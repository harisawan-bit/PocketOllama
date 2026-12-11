import Foundation
import Combine

public enum ThermalSafetyTier: String, Sendable {
    case nominal = "Nominal • Peak Speed"
    case fair = "Fair • Optimal"
    case serious = "Serious • Throttled"
    case critical = "Critical • Cooldown"
}

public final class ThermalGovernor: ObservableObject, @unchecked Sendable {
    public static let shared = ThermalGovernor()

    @Published public private(set) var currentThermalTier: ThermalSafetyTier = .nominal
    @Published public private(set) var activeThreadCount: Int = 4
    @Published public private(set) var interTokenCooldownMs: UInt32 = 0
    @Published public private(set) var isThrottled: Bool = false
    @Published public private(set) var isCoolingPaused: Bool = false

    private var criticalClearedAt: Date?
    private var baseThreadCount: Int = 4
    private var cancellables = Set<AnyCancellable>()

    private init() {
        let profile = HardwareAutoTuner.shared.detectProfile()
        self.baseThreadCount = profile.optimalThreadCount
        self.activeThreadCount = profile.optimalThreadCount

        NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)
            .sink { [weak self] _ in
                self?.evaluateThermalState()
            }
            .store(in: &cancellables)

        evaluateThermalState()
    }

    /// Hop to the main thread before touching @Published state. This is reached
    /// from ConfigEngine's Combine sink and from the inference actor, neither of
    /// which is the main thread, and publishing from a background thread trips
    /// SwiftUI's main-thread assertion.
    public func setBaseThreads(_ count: Int) {
        let clamped = max(1, count)
        if Thread.isMainThread {
            apply(base: clamped)
        } else {
            DispatchQueue.main.async { [weak self] in self?.apply(base: clamped) }
        }
    }

    private func apply(base: Int) {
        self.baseThreadCount = base
        evaluateThermalState()
    }

    public func evaluateThermalState() {
        let state = ProcessInfo.processInfo.thermalState

        switch state {
        case .nominal:
            currentThermalTier = .nominal
            activeThreadCount = baseThreadCount
            interTokenCooldownMs = 0
            isThrottled = false
            
        case .fair:
            currentThermalTier = .fair
            activeThreadCount = baseThreadCount
            interTokenCooldownMs = 0
            isThrottled = false
            
        case .serious:
            currentThermalTier = .serious
            activeThreadCount = max(2, baseThreadCount - 1)
            interTokenCooldownMs = 6
            isThrottled = true

        case .critical:
            currentThermalTier = .critical
            activeThreadCount = 2
            interTokenCooldownMs = 20
            isThrottled = true
            criticalClearedAt = nil

        @unknown default:
            break
        }

        if state != .critical, isCoolingPaused, criticalClearedAt == nil {
            criticalClearedAt = Date()
        }
        let elapsed = criticalClearedAt.map { Date().timeIntervalSince($0) } ?? 0
        isCoolingPaused = Self.nextCoolingPauseState(
            currentlyPaused: isCoolingPaused,
            tier: currentThermalTier,
            elapsedSinceCriticalSec: elapsed
        )
        if !isCoolingPaused { criticalClearedAt = nil }

        let tierLabel = shortThermalLabel(currentThermalTier)
        let paused = isCoolingPaused
        DispatchQueue.main.async {
            TelemetryManager.shared.thermalStateLabel = tierLabel
            TelemetryManager.shared.isCoolingPaused = paused
        }
    }

    public static func nextCoolingPauseState(
        currentlyPaused: Bool,
        tier: ThermalSafetyTier,
        elapsedSinceCriticalSec: TimeInterval
    ) -> Bool {
        if tier == .critical { return true }
        if !currentlyPaused { return false }
        // 30s hysteresis after leaving .critical before resuming full speed
        return elapsedSinceCriticalSec < 30.0
    }

    private func shortThermalLabel(_ tier: ThermalSafetyTier) -> String {
        switch tier {
        case .nominal: return "NOMINAL"
        case .fair: return "FAIR"
        case .serious: return "SERIOUS"
        case .critical: return "CRITICAL"
        }
    }

    public func yieldIfThrottled() async {
        if isCoolingPaused {
            try? await Task.sleep(nanoseconds: 250_000_000)
            evaluateThermalState()
        } else if interTokenCooldownMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(interTokenCooldownMs) * 1_000_000)
        }
    }
}
