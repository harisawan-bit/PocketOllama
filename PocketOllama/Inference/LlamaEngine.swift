import Foundation
import os
import llama

public struct InferenceConfig: Sendable {
    public var temperature: Float = 0.6
    public var topP: Float = 0.95
    public var minP: Float = 0.05
    public var topK: Int32 = 40
    public var maxTokens: Int = 2048
    public var returnLogprobs: Bool = false
    public var stopTokens: [String] = []
    public var seed: UInt32? = nil

    public init() {}

    public init(engine: ConfigEngine) {
        temperature = engine.temperature
        topP = engine.topP
        minP = engine.minP
        topK = engine.topK
        maxTokens = engine.reasoningBudgetTokens > 0 ? min(engine.reasoningBudgetTokens, 4096) : 2048
    }
}

public struct TokenDelta: Sendable {
    public let text: String
    public let reasoningText: String?
    public let isThinking: Bool
    public let isFinished: Bool
}

public enum LlamaEngineError: LocalizedError {
    case fileNotFound(String)
    case loadFailed(String)
    case contextInitFailed(String)
    case notLoaded
    case busy
    case tokenizeFailed(String)
    case decodeFailed

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let p):      return "Model file not found at \(p)"
        case .loadFailed(let d):        return "Could not load the model: \(d)"
        case .contextInitFailed(let d): return "Could not create the inference context: \(d)"
        case .notLoaded:                return "No model is loaded. Download one and tap Load first."
        case .busy:                     return "A request is already in progress. Wait for it to finish."
        case .tokenizeFailed:           return "The prompt could not be tokenised by this model."
        case .decodeFailed:             return "Inference failed while decoding."
        }
    }
}


public actor LlamaEngine {
    public static let shared = LlamaEngine()

    private var model: OpaquePointer?
    private var ctx: OpaquePointer?
    private var vocab: OpaquePointer?
    private var loadedModelPath = ""
    private var activeContextSize = 4096
    private var isGenerating = false
    private var lastPromptTokens = 0

    private init() {
        llama_backend_init()
    }

    deinit {
        if let c = ctx { llama_free(c) }
        if let m = model { llama_model_free(m) }
    }

    public var isModelReady: Bool { ctx != nil }

    /// Prompt and completion token counts from the most recent generation.
    public var lastUsage: (prompt: Int, completion: Int) { (lastPromptTokens, lastCompletionTokens) }
    private var lastCompletionTokens = 0
    private let cancelLock = OSAllocatedUnfairLock(initialState: false)
    private var cachedTokens: [Int] = []
    private var waitQueue: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []
    private let maxQueueDepth = 8
    public var isBusy: Bool { isGenerating }

    /// Stops the current generation at the next token boundary without waiting on the actor.
    nonisolated public func cancelGeneration() {
        cancelLock.withLock { $0 = true }
    }

    nonisolated private var isCancelRequested: Bool {
        cancelLock.withLock { $0 }
    }

    private func resetCancelFlag() {
        cancelLock.withLock { $0 = false }
    }

    public func clearPrefixCache() {
        cachedTokens.removeAll()
        if let ctx {
            llama_memory_clear(llama_get_memory(ctx), true)
        }
        DispatchQueue.main.async {
            TelemetryManager.shared.kvUsedTokens = 0
        }
    }
    public var contextSize: Int { activeContextSize }

    public var activeModelName: String {
        loadedModelPath.isEmpty ? "No model loaded" : (loadedModelPath as NSString).lastPathComponent
    }

    public func loadModel(path: String, targetContext: Int? = nil) async throws {
        guard FileManager.default.fileExists(atPath: path) else {
            throw LlamaEngineError.fileNotFound(path)
        }
        guard !isGenerating else { throw LlamaEngineError.busy }

        await unloadModel()

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? UInt64) ?? 0
        let ctxTokens = targetContext ?? ConfigEngine.shared.contextWindowTokens

        // Advisory only. The model shape is unknown here, so this is sized from the
        // device tier and was rejecting small models at large contexts that fit
        // fine. The authoritative check runs after the model is loaded, using the
        // real dimensions, before any context memory is committed.
        let budget = JetsamShield.shared.validateMemoryBudget(
            modelFileSizeBytes: fileSize,
            requestedContextTokens: ctxTokens,
            kvQuant: ConfigEngine.shared.kvQuantization
        )
        if !budget.isSafe {
            print("[PocketOllama] Pre-load memory estimate is pessimistic: \(budget.errorMessage ?? "")")
        }

        var mparams = llama_model_default_params()
        // Every layer on the GPU: a negative value means "all layers", which is
        // more robust than a sentinel that a very large model could exceed.
        mparams.n_gpu_layers = -1
        mparams.split_mode = LLAMA_SPLIT_MODE_NONE
        mparams.main_gpu = 0

        // Honour the mlock setting. llama.cpp gates this on device support, so a
        // device that cannot lock pages silently falls back to plain mmap.
        if ConfigEngine.shared.enableMemoryLock, llama_supports_mlock() {
            mparams.load_mode = LLAMA_LOAD_MODE_MMAP_MLOCK
        } else {
            mparams.load_mode = LLAMA_LOAD_MODE_MMAP
        }

        guard let m = llama_model_load_from_file(path, mparams) else {
            throw LlamaEngineError.loadFailed((path as NSString).lastPathComponent)
        }

        // Exact memory check now that the real dimensions are known. The pre-load
        // check has to guess the model shape, which rejected small models at large
        // contexts that actually fitted comfortably.
        let exactKV = GGUFHeaderParser.shared.calculateKVCacheBytes(
            metadata: GGUFMetadata(
                architecture: "", contextLengthTrained: 0,
                layerCount: Int(llama_model_n_layer(m)),
                embeddingLength: Int(llama_model_n_embd(m)),
                headCountKV: Int(llama_model_n_head_kv(m)),
                headCount: Int(llama_model_n_head(m)),
                fileSizeBytes: fileSize, estimatedParamCountBillion: 0
            ),
            contextTokens: ctxTokens,
            kvQuant: ConfigEngine.shared.kvQuantization
        )
        // Only enforce when the kernel actually reported a figure. Apple documents
        // that os_proc_available_memory returns 0 for "cannot determine", and 0 was
        // being compared directly, which failed every load on a healthy device.
        if let availableNow = MemoryScavenger.shared.availableMemoryOrNil(),
           availableNow < exactKV + JetsamShield.shared.safetyMarginBytes {
            llama_model_free(m)
            throw NSError(domain: "PocketOllama", code: 413, userInfo: [NSLocalizedDescriptionKey:
                "Not enough free memory for a \(ctxTokens)-token context at this KV quantisation: "
                + "needs \(exactKV / (1024 * 1024)) MB for the cache plus "
                + "\(JetsamShield.shared.safetyMarginBytes / (1024 * 1024)) MB headroom, "
                + "but only \(availableNow / (1024 * 1024)) MB is free. Reduce the context or use a smaller model."])
        }

        let sizes = ContextSizing.cappedUbatch(
            requested: ConfigEngine.shared.prefillBatchSize,
            availableMemoryBytes: MemoryScavenger.shared.availableMemoryOrNil(),
            modelFileSizeBytes: fileSize
        )
        let reqK = ConfigEngine.shared.kvQuantK
        let reqV = ConfigEngine.shared.kvQuantV

        guard let created = Self.createContextWithFallback(
            model: m,
            requestedCtx: ctxTokens,
            typeK: reqK,
            typeV: reqV,
            batch: sizes.batch,
            ubatch: sizes.ubatch
        ) else {
            llama_model_free(m)
            throw LlamaEngineError.contextInitFailed(
            "llama_init_from_model returned nonzero. The model may be truncated, "
            + "incompatible with this build, or the context may not fit in memory.")
        }

        model = m
        ctx = created.ctx
        vocab = llama_model_get_vocab(m)
        loadedModelPath = path
        activeContextSize = created.actualCtx
        cachedTokens.removeAll()

        let fileName = (path as NSString).lastPathComponent
        ConfigEngine.shared.updateForLoadedModel(model: m, modelFileSize: fileSize, loadedContext: created.actualCtx, fileName: fileName)
        let actK = created.actualK
        let actV = created.actualV
        let actCtx = created.actualCtx
        DispatchQueue.main.async {
            TelemetryManager.shared.kvMaxTokens = actCtx
            TelemetryManager.shared.kvUsedTokens = 0
            TelemetryManager.shared.kvQuantK = actK
            TelemetryManager.shared.kvQuantV = actV
        }

        // Remember this choice so the next launch restores the model the user
        // actually had loaded rather than an arbitrary one from the folder.
        UserDefaults.standard.set(fileName, forKey: "poLastLoadedModel")
    }

    /// Hot-swaps only the KV context while keeping mmapped model weights resident.
    public func reconfigureContext(targetContext: Int, kvK: String, kvV: String) async throws {
        guard let m = model, !loadedModelPath.isEmpty else { throw LlamaEngineError.notLoaded }
        guard !isGenerating else { throw LlamaEngineError.busy }

        if let c = ctx { llama_free(c); ctx = nil }
        cachedTokens.removeAll()

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: loadedModelPath)[.size] as? UInt64) ?? 0
        let sizes = ContextSizing.cappedUbatch(
            requested: ConfigEngine.shared.prefillBatchSize,
            availableMemoryBytes: MemoryScavenger.shared.availableMemoryOrNil(),
            modelFileSizeBytes: fileSize
        )
        guard let created = Self.createContextWithFallback(
            model: m,
            requestedCtx: targetContext,
            typeK: kvK,
            typeV: kvV,
            batch: sizes.batch,
            ubatch: sizes.ubatch
        ) else {
            throw LlamaEngineError.contextInitFailed("Could not allocate context at \(targetContext) tokens.")
        }

        ctx = created.ctx
        activeContextSize = created.actualCtx
        let fileName = (loadedModelPath as NSString).lastPathComponent
        ConfigEngine.shared.updateForLoadedModel(model: m, modelFileSize: fileSize, loadedContext: created.actualCtx, fileName: fileName)
        let actK = created.actualK
        let actV = created.actualV
        let actCtx = created.actualCtx
        DispatchQueue.main.async {
            TelemetryManager.shared.kvMaxTokens = actCtx
            TelemetryManager.shared.kvUsedTokens = 0
            TelemetryManager.shared.kvQuantK = actK
            TelemetryManager.shared.kvQuantV = actV
        }
    }

    private static func createContextWithFallback(
        model m: OpaquePointer,
        requestedCtx: Int,
        typeK: String,
        typeV: String,
        batch: Int,
        ubatch: Int
    ) -> (ctx: OpaquePointer, actualCtx: Int, actualK: String, actualV: String)? {
        let candidates: [(Int, String, String)] = [
            (requestedCtx, typeK, typeV),
            (requestedCtx, typeK, "f16"),
            (requestedCtx, "f16", "f16"),
            (max(512, requestedCtx / 2), "f16", "f16")
        ]
        let threads = ContextSizing.effectiveThreads(
            configured: ConfigEngine.shared.threadCount,
            thermalCap: ThermalGovernor.shared.activeThreadCount
        )
        for (ctxSize, kq, vq) in candidates {
            var cparams = llama_context_default_params()
            cparams.n_ctx = UInt32(ctxSize)
            cparams.n_batch = UInt32(batch)
            cparams.n_ubatch = UInt32(ubatch)
            cparams.offload_kqv = true
            cparams.op_offload = true
            cparams.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_AUTO
            cparams.n_threads = Int32(threads)
            cparams.n_threads_batch = Int32(threads)
            cparams.type_k = ggmlType(forKVQuant: kq)
            cparams.type_v = ggmlType(forKVQuant: vq)
            if let c = llama_init_from_model(m, cparams) {
                return (c, ctxSize, kq, vq)
            }
        }
        return nil
    }

    public func unloadModel() async {
        if let c = ctx { llama_free(c); ctx = nil }
        if let m = model { llama_model_free(m); model = nil }
        vocab = nil
        loadedModelPath = ""
        cachedTokens.removeAll()
        DispatchQueue.main.async {
            TelemetryManager.shared.kvUsedTokens = 0
            TelemetryManager.shared.kvMaxTokens = 0
        }
        MemoryScavenger.shared.purgeAndScavengeRAM(aggressive: ConfigEngine.shared.enableAllocatorRelief)
    }

    /// What the library reports about offload, so the UI can state facts.
    /// There is no llama_model_n_gpu_layers in this build, so the count is what
    /// was requested against the model's real layer count.
    public func offloadStatus() -> (gpuOffload: Bool, layersRequested: Int, layersInModel: Int) {
        guard let m = model else { return (llama_supports_gpu_offload(), 0, 0) }
        return (llama_supports_gpu_offload(), Int(llama_model_n_layer(m)), Int(llama_model_n_layer(m)))
    }

    public func loadedModelInfo() -> (desc: String, nCtxTrain: Int, nLayers: Int, nEmbd: Int, nHeadKV: Int, nVocab: Int)? {
        guard let m = model, let v = vocab else { return nil }
        var buf = [CChar](repeating: 0, count: 256)
        llama_model_desc(m, &buf, 256)
        return (
            String(cString: buf),
            Int(llama_model_n_ctx_train(m)),
            Int(llama_model_n_layer(m)),
            Int(llama_model_n_embd(m)),
            Int(llama_model_n_head_kv(m)),
            Int(llama_vocab_n_tokens(v))
        )
    }

    private func acquireGenerationSlot() async throws {
        if !isGenerating {
            isGenerating = true
            return
        }
        guard waitQueue.count < maxQueueDepth else {
            throw LlamaEngineError.busy
        }
        let id = UUID()
        let queuedDepth = waitQueue.count + 1
        DispatchQueue.main.async {
            TelemetryManager.shared.queueDepth = queuedDepth
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                waitQueue.append((id: id, continuation: cont))
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelQueuedRequest(id: id)
            }
        }
        let remainingDepth = waitQueue.count
        DispatchQueue.main.async {
            TelemetryManager.shared.queueDepth = remainingDepth
        }
    }

    private func cancelQueuedRequest(id: UUID) {
        if let idx = waitQueue.firstIndex(where: { $0.id == id }) {
            let entry = waitQueue.remove(at: idx)
            entry.continuation.resume(throwing: CancellationError())
            let depth = waitQueue.count
            DispatchQueue.main.async {
                TelemetryManager.shared.queueDepth = depth
            }
        }
    }

    private func releaseGenerationSlot() {
        if !waitQueue.isEmpty {
            let next = waitQueue.removeFirst()
            let depth = waitQueue.count
            DispatchQueue.main.async {
                TelemetryManager.shared.queueDepth = depth
            }
            next.continuation.resume()
        } else {
            isGenerating = false
            DispatchQueue.main.async {
                TelemetryManager.shared.queueDepth = 0
            }
        }
    }

    public func streamInference(prompt: String, config: InferenceConfig = InferenceConfig()) -> AsyncThrowingStream<TokenDelta, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    try await acquireGenerationSlot()
                } catch {
                    continuation.finish(throwing: error)
                    return
                }
                defer { releaseGenerationSlot() }

                guard let ctx, let model, let vocab else {
                    continuation.finish(throwing: LlamaEngineError.notLoaded)
                    return
                }
                resetCancelFlag()
                lastPromptTokens = 0
                lastCompletionTokens = 0

                do {
                    try await generate(
                        prompt: prompt,
                        config: config,
                        ctx: ctx,
                        model: model,
                        vocab: vocab,
                        contextWindow: activeContextSize,
                        into: continuation
                    )
                } catch {
                    continuation.finish(throwing: error)
                    return
                }
                continuation.finish()
            }
            continuation.onTermination = { [weak self] _ in
                self?.cancelGeneration()
            }
        }
    }

    /// Maps a KV quantisation name onto a ggml type, falling back to f16.
    private static func ggmlType(forKVQuant name: String) -> ggml_type {
        switch name.lowercased() {
        case "q4_0": return GGML_TYPE_Q4_0
        case "q8_0": return GGML_TYPE_Q8_0
        default: return GGML_TYPE_F16
        }
    }

    private func generate(
        prompt: String,
        config: InferenceConfig,
        ctx: OpaquePointer,
        model: OpaquePointer,
        vocab: OpaquePointer,
        contextWindow: Int,
        into continuation: AsyncThrowingStream<TokenDelta, Error>.Continuation
    ) async throws {
        let formatted = Self.formatPrompt(prompt, model: model)
        let byteCount = formatted.utf8.count
        guard byteCount > 0 else { throw LlamaEngineError.tokenizeFailed("the prompt is empty or exceeds the context window") }

        var tokens = [llama_token](repeating: 0, count: max(64, byteCount + 32))
        var n = llama_tokenize(vocab, formatted, Int32(byteCount), &tokens, Int32(tokens.count), true, true)
        if n < 0 {
            tokens = [llama_token](repeating: 0, count: Int(-n) + 32)
            n = llama_tokenize(vocab, formatted, Int32(byteCount), &tokens, Int32(tokens.count), true, true)
        }
        guard n > 0 else { throw LlamaEngineError.tokenizeFailed("the prompt is empty or exceeds the context window") }

        // Leave headroom in the KV cache so generation cannot overflow it.
        let reserve = min(config.maxTokens, 1024)
        let promptBudget = max(1, contextWindow - reserve)
        if Int(n) > promptBudget {
            // Dropping the leading tokens would delete the system prompt and the
            // start of the conversation, so drop from the middle instead and keep
            // the instructions at the head and the question at the tail.
            let trimmed = PromptCompaction.compactTokenWindow(tokens, limit: promptBudget)
            tokens = trimmed
            n = Int32(trimmed.count)
        }

        let newTokensInt = tokens.prefix(Int(n)).map { Int($0) }
        var lcp = 0
        let mem = llama_get_memory(ctx)
        if ConfigEngine.shared.enablePrefixCache, !cachedTokens.isEmpty {
            lcp = PrefixCache.commonPrefixLength(cachedTokens, newTokensInt)
            if lcp >= newTokensInt.count && lcp > 0 {
                lcp = newTokensInt.count - 1
            }
            if lcp > 0 {
                _ = llama_memory_seq_rm(mem, 0, Int32(lcp), -1)
                DispatchQueue.main.async {
                    TelemetryManager.shared.prefixCacheHits += 1
                }
            } else {
                llama_memory_clear(mem, true)
            }
        } else {
            llama_memory_clear(mem, true)
        }
        lastPromptTokens = Int(n)
        let promptUsed = Int(n)
        DispatchQueue.main.async {
            TelemetryManager.shared.kvUsedTokens = promptUsed
        }

        var i = lcp
        let ubatch = Int(ContextSizing.batchSizes(
            prefillBatch: ConfigEngine.shared.prefillBatchSize).ubatch)
        while i < Int(n) {
            if Task.isCancelled || isCancelRequested {
                cachedTokens.removeAll()
                return
            }
            let chunk = min(ubatch, Int(n) - i)
            let batch = llama_batch_get_one(&tokens[i], Int32(chunk))
            if llama_decode(ctx, batch) != 0 {
                cachedTokens.removeAll()
                throw LlamaEngineError.decodeFailed
            }
            i += chunk
        }

        let chain = llama_sampler_chain_init(llama_sampler_chain_default_params())
        defer { llama_sampler_free(chain) }
        if config.topK > 0 {
            llama_sampler_chain_add(chain, llama_sampler_init_top_k(config.topK))
        }
        llama_sampler_chain_add(chain, llama_sampler_init_top_p(config.topP, 1))
        llama_sampler_chain_add(chain, llama_sampler_init_min_p(config.minP, 1))
        llama_sampler_chain_add(chain, llama_sampler_init_temp(config.temperature))
        let seed = config.seed ?? UInt32.random(in: 1...UInt32.max)
        llama_sampler_chain_add(chain, llama_sampler_init_dist(seed))

        var produced = 0
        var generatedTokensInt: [Int] = []
        var ngramCache = NGramDrafting.Cache()
        let useNGram = ConfigEngine.shared.enableNGramSpeculation && config.temperature <= 0.2
        if useNGram {
            NGramDrafting.update(&ngramCache, generated: newTokensInt, newTokenCount: newTokensInt.count)
        }
        var full = ""
        var splitter = ReasoningSplitter()
        var utf8Buffer = PartialUTF8Decoder()
        // Allocated once. These were rebuilt on every single token, which is a
        // heap allocation per token for the lifetime of a generation.
        var pieceBuf = [UInt8](repeating: 0, count: 256)
        var pieceBufCount = 0

        let maxAllowedNew = max(1, min(config.maxTokens, contextWindow - Int(n) - 1))
        while produced < maxAllowedNew {
            if Task.isCancelled || isCancelRequested {
                lastCompletionTokens = produced
        cachedTokens = newTokensInt + generatedTokensInt
        let finalKV = Int(n) + produced
        DispatchQueue.main.async { TelemetryManager.shared.kvUsedTokens = finalKV }
                cachedTokens = newTokensInt + generatedTokensInt
                return
            }

            await ThermalGovernor.shared.yieldIfThrottled()

            // Speculative n-gram lookup when greedy/low-temp and thermally cool
            if useNGram, !ThermalGovernor.shared.isThrottled {
                let history = newTokensInt + generatedTokensInt
                let drafts = NGramDrafting.draft(generated: history, alreadyDrafted: [], cache: ngramCache, maxDraft: 4)
                if !drafts.isEmpty, produced + drafts.count + 1 < maxAllowedNew {
                    var draftBatch = llama_batch_init(Int32(drafts.count + 1), 0, 1)
                    defer { llama_batch_free(draftBatch) }
                    // Verify drafts + bonus slot
                    draftBatch.n_tokens = Int32(drafts.count)
                    for dIdx in 0..<drafts.count {
                        draftBatch.token?[dIdx] = Int32(drafts[dIdx])
                        draftBatch.pos?[dIdx] = Int32(Int(n) + produced + dIdx)
                        draftBatch.n_seq_id?[dIdx] = 1
                        draftBatch.seq_id?[dIdx]?[0] = 0
                        draftBatch.logits?[dIdx] = 1
                    }
                    // Wait: first sample the token from the *previous* position (-1)
                    let firstId = llama_sampler_sample(chain, ctx, -1)
                    if llama_vocab_is_eog(vocab, firstId) { break }
                    if Int(firstId) == drafts[0], llama_decode(ctx, draftBatch) == 0 {
                        llama_sampler_accept(chain, firstId)
                        generatedTokensInt.append(Int(firstId))
                        produced += 1
                        var accepted = 1
                        for dIdx in 1..<drafts.count {
                            let sampled = llama_sampler_sample(chain, ctx, Int32(dIdx - 1))
                            if llama_vocab_is_eog(vocab, sampled) || Int(sampled) != drafts[dIdx] {
                                break
                            }
                            llama_sampler_accept(chain, sampled)
                            generatedTokensInt.append(Int(sampled))
                            produced += 1
                            accepted += 1
                        }
                        if accepted < drafts.count {
                            _ = llama_memory_seq_rm(mem, 0, Int32(Int(n) + produced), -1)
                        }
                        // Emit pieces for all accepted tokens
                        for tok in generatedTokensInt.suffix(accepted) {
                            let pLen = pieceBuf.withUnsafeMutableBytes { raw -> Int in
                                guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return 0 }
                                return Int(llama_token_to_piece(vocab, Int32(tok), base, Int32(raw.count), 0, false))
                            }
                            if pLen > 0 {
                                utf8Buffer.append(contentsOf: pieceBuf[0..<pLen])
                                let piece = utf8Buffer.drainDecodable()
                                if !piece.isEmpty {
                                    full += piece
                                    let parts = splitter.push(piece)
                                    if !parts.text.isEmpty || parts.reasoning != nil {
                                        continuation.yield(TokenDelta(
                                            text: parts.text,
                                            reasoningText: parts.reasoning,
                                            isThinking: parts.isThinking,
                                            isFinished: false
                                        ))
                                    }
                                }
                            }
                        }
                        NGramDrafting.update(&ngramCache, generated: newTokensInt + generatedTokensInt, newTokenCount: accepted)
                        let usedNow = Int(n) + produced
                        DispatchQueue.main.async { TelemetryManager.shared.kvUsedTokens = usedNow }
                        if let stop = StopMatching.match(full, stopTokens: config.stopTokens) {
                            let trimmed = String(full.dropLast(stop.count))
                            let finalSplit = ReasoningSplitter().replay(trimmed)
                            lastCompletionTokens = produced
        cachedTokens = newTokensInt + generatedTokensInt
        let finalKV = Int(n) + produced
        DispatchQueue.main.async { TelemetryManager.shared.kvUsedTokens = finalKV }
                            cachedTokens = newTokensInt + generatedTokensInt
                            continuation.yield(TokenDelta(
                                text: finalSplit.text,
                                reasoningText: finalSplit.reasoning,
                                isThinking: finalSplit.isThinking,
                                isFinished: true
                            ))
                            return
                        }
                        continue
                    }
                }
            }

            let id = llama_sampler_sample(chain, ctx, -1)
            if llama_vocab_is_eog(vocab, id) { break }
            llama_sampler_accept(chain, id)
            generatedTokensInt.append(Int(id))
            if useNGram {
                NGramDrafting.update(&ngramCache, generated: newTokensInt + generatedTokensInt, newTokenCount: 1)
            }

            // Decode straight into the reusable buffer. The previous form also
            // allocated a second array per token to convert CChar to UInt8.
            //
            // llama_token_to_piece returns a NEGATIVE count when the buffer was
            // too small, and the magnitude is the size that would have been
            // needed. Treating that as "empty" silently discarded the token,
            // which showed up as intermittent empty answers: the text was
            // generated, the token was dropped, and nothing reported it. On a
            // negative return the buffer is grown and the call retried.
            //
            // Only the length is taken from inside the exclusive-access closure;
            // reading the slice there would be an overlapping access.
            let pieceLen = pieceBuf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return 0 }
                return Int(llama_token_to_piece(vocab, id, base, Int32(raw.count), 0, false))
            }
            if pieceLen < 0 {
                // llama_token_to_piece returned a negative count whose magnitude is
                // the size the buffer needed. Grow and retry using the shared rule,
                // capped so a nonsense return cannot request a huge allocation.
                let want = -min(pieceLen, Int.max - 8)
                let needed = min(PieceBufferSizing.retryBufferSize(needed: want), 1 << 20)
                guard needed > 0 else { continue }
                pieceBuf = [UInt8](repeating: 0, count: needed)
                let grown = pieceBuf.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return 0 }
                    return Int(llama_token_to_piece(vocab, id, base, Int32(raw.count), 0, false))
                }
                guard grown > 0 else { continue }
                pieceBufCount = grown
            } else {
                pieceBufCount = pieceLen
            }
            let pieceBytes = pieceBufCount > 0 ? pieceBuf[0..<pieceBufCount] : ArraySlice<UInt8>()
            // Byte-fallback BPE splits multi-byte characters across tokens, so the
            // tail of a piece may be an incomplete sequence. Hold it back until
            // the continuation token completes it.
            utf8Buffer.append(contentsOf: pieceBytes)
            let piece = utf8Buffer.drainDecodable()

            var next = id
            let batch = llama_batch_get_one(&next, 1)
            if llama_decode(ctx, batch) != 0 {
                cachedTokens.removeAll()
                throw LlamaEngineError.decodeFailed
            }
            produced += 1
            let usedNow = Int(n) + produced
            if produced % 4 == 0 {
                DispatchQueue.main.async { TelemetryManager.shared.kvUsedTokens = usedNow }
            }

            guard !piece.isEmpty else { continue }

            full += piece
            if let stop = StopMatching.match(full, stopTokens: config.stopTokens) {
                let trimmed = String(full.dropLast(stop.count))
                let finalSplit = ReasoningSplitter().replay(trimmed)
                lastCompletionTokens = produced
        cachedTokens = newTokensInt + generatedTokensInt
        let finalKV = Int(n) + produced
        DispatchQueue.main.async { TelemetryManager.shared.kvUsedTokens = finalKV }
                continuation.yield(TokenDelta(
                    text: finalSplit.text,
                    reasoningText: finalSplit.reasoning,
                    isThinking: finalSplit.isThinking,
                    isFinished: true
                ))
                return
            }

            let parts = splitter.push(piece)
            if !parts.text.isEmpty || parts.reasoning != nil {
                continuation.yield(TokenDelta(
                    text: parts.text,
                    reasoningText: parts.reasoning,
                    isThinking: parts.isThinking,
                    isFinished: false
                ))
            }
        }

        lastCompletionTokens = produced
        cachedTokens = newTokensInt + generatedTokensInt
        let finalKV = Int(n) + produced
        DispatchQueue.main.async { TelemetryManager.shared.kvUsedTokens = finalKV }

        let tail = splitter.flush()
        continuation.yield(TokenDelta(
            text: tail.text,
            reasoningText: tail.reasoning,
            isThinking: tail.isThinking,
            isFinished: true
        ))
    }

    

    private static func formatPrompt(_ prompt: String, model: OpaquePointer) -> String {
        // "chatml" is a registered builtin template NAME, verified against the 54
        // entries in src/llama-chat.cpp, so it is a correct fallback for a model
        // that ships no template of its own.
        let template = llama_model_chat_template(model, nil).map { String(cString: $0) } ?? "chatml"

        var messages: [llama_chat_message] = []
        var owned: [UnsafeMutablePointer<CChar>] = []

        func append(role: String, content: String) {
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            guard let r = strdup(role), let c = strdup(trimmed) else { return }
            owned.append(r)
            owned.append(c)
            messages.append(llama_chat_message(role: UnsafePointer(r), content: UnsafePointer(c)))
        }

        // The server hands us role-prefixed blocks. Unlabelled blocks stay with the current role.
        let knownRoles = ["system", "user", "assistant", "tool"]
        var currentRole = "user"
        var buffer = ""

        func flush() {
            if !buffer.isEmpty {
                append(role: currentRole, content: buffer)
                buffer = ""
            }
        }

        for block in prompt.components(separatedBy: "\n\n") {
            let trimmed = block.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            let head = trimmed.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            if head.count == 2 {
                let label = head[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let body = String(head[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                if knownRoles.contains(label) {
                    flush()
                    currentRole = label
                    append(role: label, content: body)
                    continue
                }
            }
            buffer += (buffer.isEmpty ? "" : "\n\n") + trimmed
        }
        flush()

        if messages.isEmpty {
            append(role: "user", content: prompt)
        }

        defer { owned.forEach { free($0) } }

        var bufSize = max(4096, prompt.utf8.count * 2 + 1024)
        var buf = [CChar](repeating: 0, count: bufSize)
        var needed = llama_chat_apply_template(template, messages, messages.count, true, &buf, Int32(bufSize))

        // The header's contract: the return is the byte count on success, and a
        // NEGATIVE number on failure whose magnitude is what would have been
        // needed. The previous code only tested "needed >= bufSize", which is
        // false for a negative, so a failure skipped the retry and returned the
        // raw prompt with its role prefixes still attached.
        if needed < 0 || Int(needed) >= bufSize {
            // Saturating arithmetic: negating Int32.min traps, and a nonsense
            // return must not drive a huge allocation.
            let want = (needed < 0)
                ? Int(min(-Int64(needed), 1 << 20))
                : Int(needed)
            bufSize = max(want + 1, bufSize * 2)
            buf = [CChar](repeating: 0, count: bufSize)
            needed = llama_chat_apply_template(template, messages, messages.count, true, &buf, Int32(bufSize))
        }

        // String(cString:) requires a NUL terminator. The API fills exactly
        // `needed` bytes and does not add one, so when the count equals the buffer
        // size the read ran past the end. Bound by the returned count instead.
        guard needed > 0, Int(needed) <= bufSize else { return prompt }
        let producedCount = Int(needed)
        let produced = buf.withUnsafeBufferPointer { p -> String in
            guard let base = p.baseAddress else { return "" }
            return String(decoding: UnsafeRawBufferPointer(start: base, count: producedCount)
                            .bindMemory(to: UInt8.self), as: UTF8.self)
        }
        return produced
    }
}

/// Splits a token stream into visible content and reasoning traces, holding back partial tags.
struct ReasoningSplitter {
    private static let openTags = ["<thinking>", "<think>", "<scratchpad>", "<plan>"]
    private static let closeTags = ["</thinking>", "</think>", "</scratchpad>", "</plan>"]

    private var inside = false
    private var pending = ""

    mutating func push(_ piece: String) -> (text: String, reasoning: String?, isThinking: Bool) {
        pending += piece
        let emit = drain()
        if inside {
            return ("", emit.isEmpty ? nil : emit, true)
        }
        return (emit, nil, false)
    }

    /// Re-derive the split for a corrected (stop-trimmed) text. Used once, at the end.
    func replay(_ fullText: String) -> (text: String, reasoning: String?, isThinking: Bool) {
        var outText = ""
        var outReasoning = ""
        var scan = Substring(fullText)
        var isIn = false

        while let found = nextTag(in: String(scan)) {
            let before = String(scan[..<found.range.lowerBound])
            if isIn { outReasoning += before } else { outText += before }
            isIn = found.isOpen
            scan = scan[found.range.upperBound...]
        }
        let rest = String(scan)
        if isIn { outReasoning += rest } else { outText += rest }

        return (outText, outReasoning.isEmpty ? nil : outReasoning, isIn)
    }

    mutating func flush() -> (text: String, reasoning: String?, isThinking: Bool) {
        let emit = pending
        pending = ""
        if inside {
            return ("", emit.isEmpty ? nil : emit, true)
        }
        return (emit, nil, false)
    }

    private mutating func drain() -> String {
        var out = ""
        while let found = nextTag(in: pending) {
            out += String(pending[..<found.range.lowerBound])
            inside = found.isOpen
            pending = String(pending[found.range.upperBound...])
        }

        // Hold back a tail that could begin a tag so it is never split across tokens.
        let candidates = inside ? (Self.closeTags + Self.openTags) : (Self.openTags + Self.closeTags)
        for tag in candidates {
            let maxKeep = min(tag.count - 1, pending.count)
            guard maxKeep > 0 else { continue }
            for keep in stride(from: maxKeep, through: 1, by: -1) {
                if pending.hasSuffix(String(tag.prefix(keep))) {
                    out += String(pending.dropLast(keep))
                    pending = String(pending.suffix(keep))
                    return out
                }
            }
        }
        out += pending
        pending = ""
        return out
    }

    private func nextTag(in s: String) -> (range: Range<String.Index>, isOpen: Bool)? {
        var best: (Range<String.Index>, Bool)?
        for tag in Self.openTags {
            if let r = s.range(of: tag), best == nil || r.lowerBound < best!.0.lowerBound {
                best = (r, true)
            }
        }
        for tag in Self.closeTags {
            if let r = s.range(of: tag), best == nil || r.lowerBound < best!.0.lowerBound {
                best = (r, false)
            }
        }
        return best
    }
}
