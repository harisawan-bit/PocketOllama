import Foundation
import Combine
import Metal
import llama

public enum SamplingPreset: String, CaseIterable, Identifiable {
    case reasoning = "Reasoning / DeepSeek"
    case coding = "Coding & Agents"
    case creative = "Creative & Chat"
    case eval = "Deterministic Eval"

    public var id: String { rawValue }
}

public enum ThermalProfile: String, CaseIterable, Identifiable {
    case performance = "Max Performance"
    case balanced = "Balanced (Overnight)"
    case cool = "Silent & Cool"

    public var id: String { rawValue }
}

public final class ConfigEngine: ObservableObject, @unchecked Sendable {
    public static let shared = ConfigEngine()

    // MARK: - User-Adjustable Settings (with Defaults)
    @Published public var contextWindowTokens: Int = 16384
    @Published public var kvQuantization: String = "q4_0"
    @Published public var kvQuantK: String = "q8_0"
    @Published public var kvQuantV: String = "q8_0"
    @Published public var allowKVBudgetOverride: Bool = false
    @Published public var enablePrefixCache: Bool = true
    @Published public var enableNGramSpeculation: Bool = true
    @Published public var threadCount: Int = 4
    @Published public var prefillBatchSize: Int = 512
    @Published public var thermalProfile: ThermalProfile = .balanced
    
    // Sampling Parameters
    @Published public var selectedPreset: SamplingPreset = .reasoning
    @Published public var temperature: Float = 0.6
    @Published public var topP: Float = 0.95
    @Published public var minP: Float = 0.05
    @Published public var topK: Int32 = 40
    @Published public var reasoningBudgetTokens: Int = 8192

    // Memory Controls
    @Published public var enableMemoryLock: Bool = true
    /// Relieves the malloc zone after a purge. Previously named for a "Darwin
    /// balloon" that allocated and discarded 64 MB without reclaiming anything;
    /// that code is gone.
    @Published public var enableAllocatorRelief: Bool = true

    // Server Controls
    @Published public var serverPort: UInt16 = 11434
    @Published public var serverHostname: String = "iphone-ai"

    // MARK: - Dynamic Recommendations (Computed per model & hardware)
    @Published public private(set) var recommendedContextTokens: Int = 16384
    @Published public private(set) var maxSafeContextTokens: Int = 32768
    @Published public private(set) var recommendedKVQuant: String = "q4_0"
    @Published public private(set) var recommendedThreads: Int = 4
    @Published public private(set) var estimatedKVRAMMB: Double = 0.0
    @Published public private(set) var latestKVBreakdown: KVBudgetBreakdown?
    @Published public private(set) var activeModelFileName: String = ""

    private var cancellables = Set<AnyCancellable>()
    public private(set) var lastKnownMetadata: GGUFMetadata?
    /// True once the user moves the context control, so a model download stops
    /// overriding it.
    public var userHasChosenContext = false

    private init() {
        let hw = HardwareAutoTuner.shared.detectProfile()
        self.threadCount = hw.optimalThreadCount
        self.recommendedThreads = hw.optimalThreadCount
        let initialKV = hw.defaultKVQuant == "q4_0" ? "q8_0" : hw.defaultKVQuant
        self.kvQuantization = hw.defaultKVQuant
        self.kvQuantK = initialKV
        self.kvQuantV = hw.defaultKVQuant
        self.recommendedKVQuant = hw.defaultKVQuant

        // Recompute recommendations on changes
        $contextWindowTokens.combineLatest($kvQuantK, $kvQuantV)
            .sink { [weak self] (ctx, k, v) in
                guard let self else { return }
                self.kvQuantization = k
                self.recalculateKVMemory(context: ctx, kvK: k, kvV: v)
            }
            .store(in: &cancellables)

        // The engine uses min(configured threads, thermal cap), so the thermal
        // governor's base has to follow the user's choice. It was set once from the
        // hardware profile and never updated, which meant the thread Stepper did
        // nothing above the detected core count.
        $threadCount
            .sink { count in ThermalGovernor.shared.setBaseThreads(count) }
            .store(in: &cancellables)
    }

    /// Updates dynamic recommendations based on newly inspected or loaded model
    public func updateForModel(metadata: GGUFMetadata) {
        let usable = effectiveUsableBudgetBytes()
        let breakdown = ModelBudget.analyzeKVBudget(
            metadata: metadata,
            requestedContext: self.contextWindowTokens,
            usableProcessRAMBytes: usable,
            typeK: self.kvQuantK,
            typeV: self.kvQuantV
        )
        let maxSafe = breakdown.maxAffordableContext

        DispatchQueue.main.async {
            self.maxSafeContextTokens = maxSafe
            self.recommendedContextTokens = breakdown.maxBalancedContext
            self.lastKnownMetadata = metadata
            let quant = GGUFHeaderParser.shared.recommendKVQuant(
                metadata: metadata,
                desiredContext: self.recommendedContextTokens,
                usableProcessRAMBytes: usable
            )
            self.kvQuantization = quant
            self.recommendedKVQuant = quant
            if !self.userHasChosenContext {
                self.kvQuantK = quant == "q4_0" ? "q8_0" : quant
                self.kvQuantV = quant
                self.contextWindowTokens = self.recommendedContextTokens
            }
            self.recalculateKVMemory(context: self.contextWindowTokens, kvK: self.kvQuantK, kvV: self.kvQuantV, meta: metadata)
        }
    }

    /// Updates dynamic recommendations from a loaded llama_model (authoritative metadata)
    public func updateForLoadedModel(model: OpaquePointer, modelFileSize: UInt64, loadedContext: Int, fileName: String = "") {
        let nCtxTrain = Int(llama_model_n_ctx_train(model))
        let nLayers = Int(llama_model_n_layer(model))
        let nEmbd = Int(llama_model_n_embd(model))
        let nHeadKV = Int(llama_model_n_head_kv(model))
        let nHead = Int(llama_model_n_head(model))

        var buf = [CChar](repeating: 0, count: 256)
        llama_model_desc(model, &buf, 256)
        let desc = String(cString: buf)

        // Preserve any extended header fields (keyLength, valueLength, SWA) if already parsed
        let existing = lastKnownMetadata
        let meta = GGUFMetadata(
            architecture: Self.archFromDesc(desc),
            contextLengthTrained: nCtxTrain,
            layerCount: nLayers,
            embeddingLength: nEmbd,
            headCountKV: nHeadKV,
            headCount: nHead,
            fileSizeBytes: modelFileSize,
            estimatedParamCountBillion: 12.0 * Double(nEmbd) * Double(nEmbd) * Double(nLayers) / 1_000_000_000.0,
            keyLength: existing?.keyLength,
            valueLength: existing?.valueLength,
            perLayerHeadCountKV: existing?.perLayerHeadCountKV,
            slidingWindow: existing?.slidingWindow,
            slidingWindowPattern: existing?.slidingWindowPattern
        )

        let usable = effectiveUsableBudgetBytes()
        let breakdown = ModelBudget.analyzeKVBudget(
            metadata: meta,
            requestedContext: loadedContext,
            usableProcessRAMBytes: usable,
            typeK: self.kvQuantK,
            typeV: self.kvQuantV
        )
        let maxSafe = breakdown.maxAffordableContext

        DispatchQueue.main.async {
            if !fileName.isEmpty { self.activeModelFileName = fileName }
            self.maxSafeContextTokens = maxSafe
            self.recommendedContextTokens = breakdown.maxBalancedContext
            self.lastKnownMetadata = meta
            self.contextWindowTokens = loadedContext
            self.latestKVBreakdown = breakdown
            self.estimatedKVRAMMB = Double(breakdown.kvBytes) / (1024.0 * 1024.0)
        }
    }

    public func effectiveUsableBudgetBytes() -> UInt64 {
        let hw = HardwareAutoTuner.shared.detectProfile()
        var budget = hw.maxSafeRAMLimitBytes
        if let metalDev = MTLCreateSystemDefaultDevice() {
            let metalCap = UInt64(Double(metalDev.recommendedMaxWorkingSetSize) * 0.90)
            if metalCap > 0 { budget = min(budget, metalCap) }
        }
        return budget
    }

    public func savePerModelKVSettings(modelName: String) {
        guard !modelName.isEmpty else { return }
        let prefix = "poModelKV.\(modelName)."
        UserDefaults.standard.set(contextWindowTokens, forKey: prefix + "ctx")
        UserDefaults.standard.set(kvQuantK, forKey: prefix + "k")
        UserDefaults.standard.set(kvQuantV, forKey: prefix + "v")
    }

    public func loadPerModelKVSettings(modelName: String) {
        guard !modelName.isEmpty else { return }
        let prefix = "poModelKV.\(modelName)."
        let savedCtx = UserDefaults.standard.integer(forKey: prefix + "ctx")
        let savedK = UserDefaults.standard.string(forKey: prefix + "k")
        let savedV = UserDefaults.standard.string(forKey: prefix + "v")
        DispatchQueue.main.async {
            self.activeModelFileName = modelName
            if let k = savedK, !k.isEmpty { self.kvQuantK = k }
            if let v = savedV, !v.isEmpty { self.kvQuantV = v }
            if savedCtx >= 512 {
                self.userHasChosenContext = true
                self.contextWindowTokens = savedCtx
            }
        }
    }

    private static func archFromDesc(_ desc: String) -> String {
        let lower = desc.lowercased()
        if lower.contains("qwen") { return "qwen2" }
        if lower.contains("mistral") { return "mistral" }
        if lower.contains("gemma") { return "gemma" }
        return "llama"
    }

    public func applyPreset(_ preset: SamplingPreset) {
        selectedPreset = preset
        switch preset {
        case .reasoning:
            temperature = 0.6
            topP = 0.95
            minP = 0.05
            topK = 0
            reasoningBudgetTokens = 8192
        case .coding:
            temperature = 0.2
            topP = 0.90
            minP = 0.05
            topK = 40
            reasoningBudgetTokens = 4096
        case .creative:
            temperature = 0.8
            topP = 0.95
            minP = 0.02
            topK = 50
            reasoningBudgetTokens = 2048
        case .eval:
            temperature = 0.0
            topP = 1.0
            minP = 0.0
            topK = 1
            reasoningBudgetTokens = 0
        }
    }

    private func recalculateKVMemory(context: Int, kvK: String? = nil, kvV: String? = nil, meta: GGUFMetadata? = nil) {
        guard let m = meta ?? lastKnownMetadata else { return }
        let k = kvK ?? kvQuantK
        let v = kvV ?? kvQuantV
        let usable = effectiveUsableBudgetBytes()
        let breakdown = ModelBudget.analyzeKVBudget(
            metadata: m,
            requestedContext: context,
            usableProcessRAMBytes: usable,
            typeK: k,
            typeV: v
        )
        let mb = Double(breakdown.kvBytes) / (1024.0 * 1024.0)
        DispatchQueue.main.async {
            self.maxSafeContextTokens = breakdown.maxAffordableContext
            self.recommendedContextTokens = breakdown.maxBalancedContext
            self.latestKVBreakdown = breakdown
            self.estimatedKVRAMMB = mb
        }
    }
}
