import SwiftUI
import UIKit

public struct InsomniaOvernightView: View {
    @Binding var isPresented: Bool
    @ObservedObject var server = LLMServer.shared
    @ObservedObject var telemetry = TelemetryManager.shared
    @ObservedObject var thermal = ThermalGovernor.shared
    @ObservedObject var config = ConfigEngine.shared

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage("nightPalette") private var paletteRaw: String = NightPalette.red.rawValue
    @AppStorage("nightBrightness") private var nightBrightness: Double = 0.03

    @State private var xOffset: CGFloat = 0
    @State private var yOffset: CGFloat = 0
    @State private var previousIdleTimer = false
    @State private var savedBrightness: CGFloat?
    @State private var showControls = false
    @State private var hideControlsTask: Task<Void, Never>?
    @State private var holdProgress: CGFloat = 0
    @State private var isHoldingExit = false
    @State private var holdTimer: Timer?

    private let driftTimer = Timer.publish(every: 45.0, on: .main, in: .common).autoconnect()

    private var palette: NightPalette {
        NightPalette(rawValue: paletteRaw) ?? .red
    }

    private var activeModelDisplay: String {
        config.activeModelFileName.isEmpty ? "no model loaded" : config.activeModelFileName
    }

    public var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TimelineView(.periodic(every: 1.0, by: 1.0)) { context in
                let timeString = Self.clockFormatter.string(from: context.date)
                VStack(spacing: 14) {
                    Text(timeString)
                        .font(.system(size: 88, weight: .light, design: .monospaced))
                        .monospacedDigit()
                        .foregroundColor(palette.primaryColor)
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)

                    if thermal.isCoolingPaused {
                        Text("PAUSED · COOLING")
                            .font(.caption.weight(.semibold).monospaced())
                            .foregroundColor(NightPalette.amber.primaryColor)
                    }

                    HStack(spacing: 20) {
                        Text(server.isRunning ? "RUNNING" : "STOPPED")
                        Text(String(format: "%.1f t/s", telemetry.tokensPerSecond))
                            .monospacedDigit()
                        Text(telemetry.thermalStateLabel)
                    }
                    .font(.callout.weight(.medium).monospaced())
                    .foregroundColor(palette.primaryColor)

                    HStack(spacing: 20) {
                        Text("KV \(Self.formatTokens(telemetry.kvUsedTokens)) / \(Self.formatTokens(telemetry.kvMaxTokens))")
                            .monospacedDigit()
                        Text(String(format: "RAM %.1f / %.1f GB", telemetry.ramUsedMB / 1024.0, (telemetry.ramUsedMB + telemetry.ramAvailableMB) / 1024.0))
                            .monospacedDigit()
                    }
                    .font(.caption.monospaced())
                    .foregroundColor(palette.secondaryColor)

                    Text("\(activeModelDisplay) · \(server.localIPAddress):\(server.formattedPort)")
                        .font(.caption2.monospaced())
                        .foregroundColor(palette.secondaryColor)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(24)
                .offset(x: xOffset, y: yOffset)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Overnight mode")
                .accessibilityValue(
                    "Time \(timeString), server \(server.isRunning ? "running" : "stopped"), "
                    + "\(String(format: "%.1f", telemetry.tokensPerSecond)) tokens per second, "
                    + "thermal \(telemetry.thermalStateLabel), "
                    + "KV \(telemetry.kvUsedTokens) of \(telemetry.kvMaxTokens)"
                )
                .accessibilityAction(named: "Exit overnight mode") {
                    isPresented = false
                }
            }

            if showControls {
                VStack {
                    Spacer()
                    HStack(spacing: 16) {
                        ForEach(NightPalette.allCases) { p in
                            Button(p.rawValue) {
                                paletteRaw = p.rawValue
                                scheduleControlsHide()
                            }
                            .font(.caption.weight(.semibold).monospaced())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.white.opacity(palette == p ? 0.14 : 0.05))
                            .foregroundColor(p.primaryColor.opacity(2.2))
                            .clipShape(Capsule())
                        }

                        ZStack {
                            Circle()
                                .stroke(Color.white.opacity(0.2), lineWidth: 3)
                                .frame(width: 44, height: 44)
                            Circle()
                                .trim(from: 0, to: holdProgress)
                                .stroke(palette.primaryColor.opacity(2.2), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                                .frame(width: 44, height: 44)
                                .rotationEffect(.degrees(-90))
                            Text("HOLD")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundColor(Color.white.opacity(0.65))
                        }
                        .accessibilityLabel("Hold to exit overnight mode")
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { _ in startHoldExit() }
                                .onEnded { _ in cancelHoldExit() }
                        )
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.85))
                    .overlay(Capsule().stroke(Color.white.opacity(0.15), lineWidth: 1))
                    .clipShape(Capsule())
                    .padding(.bottom, 18)
                }
                .transition(.opacity)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            revealControlsTemporarily()
        }
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .onReceive(driftTimer) { _ in
            let nextX = CGFloat.random(in: -24...24)
            let nextY = CGFloat.random(in: -18...18)
            if reduceMotion {
                xOffset = nextX
                yOffset = nextY
            } else {
                withAnimation(.easeInOut(duration: 3.0)) {
                    xOffset = nextX
                    yOffset = nextY
                }
            }
        }
        .onAppear {
            previousIdleTimer = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            lockLandscape(true)
            if savedBrightness == nil {
                savedBrightness = UIScreen.main.brightness
            }
            UIScreen.main.brightness = CGFloat(max(0.01, min(0.25, nightBrightness)))
            revealControlsTemporarily()
        }
        .onDisappear {
            cancelHoldExit()
            hideControlsTask?.cancel()
            restoreDisplayAndOrientation()
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active {
                if let saved = savedBrightness {
                    UIScreen.main.brightness = saved
                }
            } else {
                UIScreen.main.brightness = CGFloat(max(0.01, min(0.25, nightBrightness)))
            }
        }
    }

    private func revealControlsTemporarily() {
        withAnimation(.easeOut(duration: 0.2)) {
            showControls = true
        }
        scheduleControlsHide()
    }

    private func scheduleControlsHide() {
        hideControlsTask?.cancel()
        hideControlsTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            if !Task.isCancelled && !isHoldingExit {
                withAnimation(.easeIn(duration: 0.3)) {
                    showControls = false
                }
            }
        }
    }

    private func startHoldExit() {
        guard !isHoldingExit else { return }
        isHoldingExit = true
        holdProgress = 0
        holdTimer?.invalidate()
        let start = Date()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.03, repeats: true) { t in
            let elapsed = Date().timeIntervalSince(start)
            let p = min(1.0, elapsed / 1.5)
            holdProgress = CGFloat(p)
            if p >= 1.0 {
                t.invalidate()
                holdTimer = nil
                isHoldingExit = false
                isPresented = false
            }
        }
    }

    private func cancelHoldExit() {
        isHoldingExit = false
        holdTimer?.invalidate()
        holdTimer = nil
        holdProgress = 0
    }

    private func restoreDisplayAndOrientation() {
        UIApplication.shared.isIdleTimerDisabled = previousIdleTimer
        if let saved = savedBrightness {
            UIScreen.main.brightness = saved
            savedBrightness = nil
        }
        lockLandscape(false)
    }

    private func lockLandscape(_ locked: Bool) {
        let mask: UIInterfaceOrientationMask = locked ? .landscape : .allButUpsideDown
        AppDelegate.orientationLock = mask
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
            scene.windows.first?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private static func formatTokens(_ count: Int) -> String {
        if count >= 1000 {
            return String(format: "%.1fk", Double(count) / 1000.0)
        }
        return "\(count)"
    }
}
