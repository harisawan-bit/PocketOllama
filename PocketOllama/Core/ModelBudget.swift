import Foundation

/// RAM bands for devices not present in the device table.
///
/// Bands, not a single threshold. The old fallback had one 7.2 GB cut-off, so a
/// 2 GB phone and a 6 GB phone were both handed the same 3B recommendation and
/// the same 8192-token context. Dependency-free so CI can test the boundaries.
public enum RAMBands {
    public struct Band {
        public let context: Int
        public let kv: String
        public let tier: String
    }

    public static func band(totalRAMGB: Double) -> Band {
        switch totalRAMGB {
        // Under 3 GB: the A11 iPhone 8 and the A12 XR. 2k is all the KV cache a
        // 0.5B model has room for after the weights are mapped.
        case 0..<3.0:     return Band(context: 2048, kv: "q8_0", tier: "Qwen 2.5 0.5B")
        // 3 to 4.5 GB: the XR, the 11, the SE 2 and the 12 mini. A 1.5B at 4k.
        case 3.0..<4.5:   return Band(context: 4096, kv: "q8_0", tier: "Qwen 2.5 1.5B / Llama 3.2 3B")
        // 4.5 to 6.5 GB: the 12, 12 Pro, 13 and 13 Pro. 8k with a 3B.
        case 4.5..<6.5:   return Band(context: 8192, kv: "q8_0", tier: "Llama 3.2 3B / Qwen 2.5 3B")
        // 6.5 to under 8 GB: the A16 phones at 6 GB. This band used to jump to
        // 32k and the 8B tier, which a 6 GB device cannot hold: 4.9 GB of weights
        // leaves no room for a 32k cache. 16k with a 3B is what fits.
        case 6.5..<8.0:   return Band(context: 16384, kv: "q4_0", tier: "Hermes 3 3B / Llama 3.2 3B")
        default:          return Band(context: 32768, kv: "q4_0", tier: "Hermes 3 8B / DeepSeek-R1")
        }
    }
}

/// KV-cache arithmetic and context limits, in one dependency-free place.
///
/// This logic was previously duplicated across GGUFHeaderParser (twice) and
/// JetsamShield, with the copies free to disagree about head_dim. Centralising it
/// also makes it testable: the CI self-check compiles this file directly.
public enum ModelBudget {
    /// Bytes per weight for a quantised K/V cache.
    public static func bytesPerElement(kvQuant: String) -> Double {
        switch kvQuant.lowercased() {
        case "q4_0", "iq4_nl": return 18.0 / 32.0   // 0.5625
        case "q4_1":           return 20.0 / 32.0   // 0.625
        case "q5_0":           return 22.0 / 32.0   // 0.6875
        case "q5_1":           return 24.0 / 32.0   // 0.75
        case "q8_0":           return 34.0 / 32.0   // 1.0625
        case "f32":            return 4.0
        default:               return 2.0           // f16 / bf16
        }
    }

    public static func ceil256(_ tokens: Int) -> Int {
        guard tokens > 0 else { return 0 }
        return ((tokens + 255) / 256) * 256
    }

    public static func floor256(_ tokens: Int) -> Int {
        guard tokens > 0 else { return 0 }
        return (tokens / 256) * 256
    }

    /// Bytes of K/V cache one token occupies.
    ///
    /// head_dim is n_embd / n_head, NOT n_embd / n_head_kv. Under grouped-query
    /// attention the latter overstates the cache by the GQA factor, which made the
    /// safe-context estimate far too small on Llama-3-class models.
    public static func bytesPerToken(
        layerCount: Int,
        embeddingLength: Int,
        headCount: Int,
        headCountKV: Int,
        kvQuant: String
    ) -> Double {
        let kvHeads = Double(max(1, headCountKV))
        let headDim = Double(embeddingLength) / Double(max(1, headCount))
        return 2.0 * Double(max(1, layerCount)) * kvHeads * headDim * bytesPerElement(kvQuant: kvQuant)
    }

    public static func kvCacheBytes(
        metadata: GGUFBudgetFields,
        contextTokens: Int,
        kvQuant: String
    ) -> UInt64 {
        let perToken = bytesPerToken(
            layerCount: metadata.layerCount,
            embeddingLength: metadata.embeddingLength,
            headCount: metadata.headCount,
            headCountKV: metadata.headCountKV,
            kvQuant: kvQuant
        )
        return UInt64(Double(max(0, contextTokens)) * perToken)
    }

    /// The largest context that both fits in memory and stays inside what the
    /// model was trained for.
    ///
    /// Ignoring the trained length was a real defect: a model trained at 8k was
    /// handed up to 64k, which both wastes KV memory and degrades output past
    /// the point the model was trained to handle.
    public static func safeContextTokens(
        metadata: GGUFBudgetFields,
        usableProcessRAMBytes: UInt64,
        safetyBufferBytes: UInt64,
        kvQuant: String
    ) -> Int {
        let floorTokens = 2048
        guard usableProcessRAMBytes > metadata.fileSizeBytes + safetyBufferBytes else {
            return min(floorTokens, max(1, metadata.contextLengthTrained))
        }

        let availableForKV = usableProcessRAMBytes - metadata.fileSizeBytes - safetyBufferBytes
        let perToken = bytesPerToken(
            layerCount: metadata.layerCount,
            embeddingLength: metadata.embeddingLength,
            headCount: metadata.headCount,
            headCountKV: metadata.headCountKV,
            kvQuant: kvQuant
        )
        guard perToken > 0 else { return floorTokens }

        let memoryLimit = Int(Double(availableForKV) / perToken)
        // Never exceed the trained context: beyond it the model degrades and the
        // extra KV memory buys nothing.
        let trained = max(1, metadata.contextLengthTrained)
        let capped = min(memoryLimit, trained)
        // One shared rule with the slider, so the range offered and the value
        // produced cannot drift. The floor is 512 because the budget legitimately
        // returns less than 1024 on the tightest devices, and flooring those to 0
        // left no usable context at all.
        return ContextSizing.floorContext(capped)
    }

    /// Recommend a KV quantisation for this model on this device: quality where
    /// there is room, memory where there is not.
    public static func recommendKVQuant(
        metadata: GGUFBudgetFields,
        desiredContext: Int,
        usableProcessRAMBytes: UInt64,
        safetyBufferBytes: UInt64
    ) -> String {
        let free = usableProcessRAMBytes > metadata.fileSizeBytes + safetyBufferBytes
            ? usableProcessRAMBytes - metadata.fileSizeBytes - safetyBufferBytes
            : 0
        for candidate in ["q8_0", "q4_0"] {
            let need = kvCacheBytes(metadata: metadata, contextTokens: desiredContext, kvQuant: candidate)
            if UInt64(need) < free { return candidate }
        }
        return "q4_0"
    }

    // MARK: - Exact Per-Layer & SWA KV Budget

    public static func effectiveKeyLength(metadata: GGUFBudgetFields) -> Int {
        if let kl = metadata.keyLength, kl > 0 { return kl }
        return max(1, metadata.embeddingLength / max(1, metadata.headCount))
    }

    public static func effectiveValueLength(metadata: GGUFBudgetFields) -> Int {
        if let vl = metadata.valueLength, vl > 0 { return vl }
        return effectiveKeyLength(metadata: metadata)
    }

    public static func exactKVCacheBytes(
        metadata: GGUFBudgetFields,
        contextTokens: Int,
        typeK: String,
        typeV: String,
        ubatch: Int = 512,
        swaFull: Bool = false
    ) -> UInt64 {
        let layers = max(1, metadata.layerCount)
        let dk = Double(effectiveKeyLength(metadata: metadata))
        let dv = Double(effectiveValueLength(metadata: metadata))
        let bpeK = bytesPerElement(kvQuant: typeK)
        let bpeV = bytesPerElement(kvQuant: typeV)
        let paddedCtx = ceil256(max(0, contextTokens))
        let swaWindow = metadata.slidingWindow ?? 0
        let swaPattern = metadata.slidingWindowPattern ?? 0
        let swaCells = swaWindow > 0 ? min(ceil256(swaWindow + ubatch), paddedCtx) : paddedCtx

        var totalBytes: Double = 0
        for layerIdx in 0..<layers {
            let kvHeads: Int
            if let arr = metadata.perLayerHeadCountKV, layerIdx < arr.count, arr[layerIdx] > 0 {
                kvHeads = arr[layerIdx]
            } else {
                kvHeads = max(1, metadata.headCountKV)
            }
            let isSWALayer: Bool
            if swaWindow > 0 && !swaFull {
                if swaPattern > 1 {
                    // e.g. Gemma 3 uses 5:1 (every 6th layer is global)
                    isSWALayer = ((layerIdx + 1) % (swaPattern + 1)) != 0
                } else {
                    isSWALayer = true
                }
            } else {
                isSWALayer = false
            }
            let cells = isSWALayer ? swaCells : paddedCtx
            let perTokenLayer = Double(kvHeads) * (dk * bpeK + dv * bpeV)
            totalBytes += Double(cells) * perTokenLayer
        }
        return UInt64(max(0.0, totalBytes.rounded(.up)))
    }

    public static func exactBytesPerToken(
        metadata: GGUFBudgetFields,
        typeK: String,
        typeV: String,
        ubatch: Int = 512
    ) -> Double {
        let probeCtx = max(1024, metadata.contextLengthTrained > 0 ? min(metadata.contextLengthTrained, 8192) : 8192)
        let bytes = exactKVCacheBytes(
            metadata: metadata,
            contextTokens: probeCtx,
            typeK: typeK,
            typeV: typeV,
            ubatch: ubatch
        )
        return Double(bytes) / Double(probeCtx)
    }

    public static func estimatedComputeBufferBytes(
        metadata: GGUFBudgetFields,
        ubatch: Int = 512,
        flashAttention: Bool = true
    ) -> UInt64 {
        let embd = UInt64(max(512, metadata.embeddingLength))
        let u = UInt64(max(256, min(ubatch, 2048)))
        // Base Metal scratch + logits estimate (~160-380 MB for 3B-8B at ubatch 512)
        let baseScratch = max(UInt64(150 * 1024 * 1024), embd * u * 64)
        let faOverhead: UInt64 = flashAttention ? 0 : UInt64(max(1, metadata.headCount)) * u * 8192 * 4
        return min(baseScratch + faOverhead, 650 * 1024 * 1024)
    }

    public static func maxContextTokensForBudget(
        metadata: GGUFBudgetFields,
        affordableKVBytes: UInt64,
        typeK: String,
        typeV: String,
        ubatch: Int = 512,
        allowRopeExtension: Bool = false
    ) -> Int {
        let trained = max(512, metadata.contextLengthTrained)
        let hardCeiling = min(262_144, allowRopeExtension ? trained * 4 : trained)
        guard affordableKVBytes > 0 else { return 512 }

        // Binary search over 256-token multiples for exact SWA + padding fit
        var lo = 2 // 512 tokens
        var hi = max(2, hardCeiling / 256)
        var best = 512
        while lo <= hi {
            let mid = (lo + hi) / 2
            let candidate = mid * 256
            let need = exactKVCacheBytes(
                metadata: metadata,
                contextTokens: candidate,
                typeK: typeK,
                typeV: typeV,
                ubatch: ubatch
            )
            if need <= affordableKVBytes {
                best = candidate
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return max(512, min(best, hardCeiling))
    }

    public static func analyzeKVBudget(
        metadata: GGUFBudgetFields,
        requestedContext: Int,
        usableProcessRAMBytes: UInt64,
        typeK: String,
        typeV: String,
        ubatch: Int = 512,
        flashAttention: Bool = true,
        allowRopeExtension: Bool = false
    ) -> KVBudgetBreakdown {
        let headroom = max(UInt64(350 * 1024 * 1024), usableProcessRAMBytes / 12)
        let compute = estimatedComputeBufferBytes(metadata: metadata, ubatch: ubatch, flashAttention: flashAttention)
        let modelBytes = metadata.fileSizeBytes
        let fixedCost = modelBytes + compute + headroom
        let affordable = usableProcessRAMBytes > fixedCost ? (usableProcessRAMBytes - fixedCost) : 0

        let safeAffordable = UInt64(Double(affordable) * 0.80)
        let balancedAffordable = UInt64(Double(affordable) * 0.85)
        let maxAffordable = UInt64(Double(affordable) * 0.95)

        let maxSafe = maxContextTokensForBudget(
            metadata: metadata, affordableKVBytes: safeAffordable,
            typeK: typeK, typeV: typeV, ubatch: ubatch, allowRopeExtension: allowRopeExtension
        )
        let maxBalanced = maxContextTokensForBudget(
            metadata: metadata, affordableKVBytes: balancedAffordable,
            typeK: typeK, typeV: typeV, ubatch: ubatch, allowRopeExtension: allowRopeExtension
        )
        let maxAff = maxContextTokensForBudget(
            metadata: metadata, affordableKVBytes: maxAffordable,
            typeK: typeK, typeV: typeV, ubatch: ubatch, allowRopeExtension: allowRopeExtension
        )

        let reqClamped = max(512, ceil256(requestedContext))
        let kvBytes = exactKVCacheBytes(
            metadata: metadata, contextTokens: reqClamped,
            typeK: typeK, typeV: typeV, ubatch: ubatch
        )
        let bpt = exactBytesPerToken(metadata: metadata, typeK: typeK, typeV: typeV, ubatch: ubatch)

        let band: KVBudgetBand
        if kvBytes <= safeAffordable {
            band = .safe
        } else if kvBytes <= maxAffordable {
            band = .warn
        } else if kvBytes <= affordable {
            band = .danger
        } else {
            band = .override
        }

        return KVBudgetBreakdown(
            maxSafeContext: maxSafe,
            maxBalancedContext: maxBalanced,
            maxAffordableContext: maxAff,
            requestedContext: reqClamped,
            kvBytes: kvBytes,
            modelBytes: modelBytes,
            computeBytes: compute,
            headroomBytes: headroom,
            usableBudgetBytes: usableProcessRAMBytes,
            bytesPerToken: bpt,
            band: band,
            isSWA: (metadata.slidingWindow ?? 0) > 0
        )
    }
}

public enum KVBudgetBand: String, Sendable, Codable {
    case safe
    case warn
    case danger
    case override
}

public struct KVBudgetBreakdown: Sendable, Equatable {
    public let maxSafeContext: Int
    public let maxBalancedContext: Int
    public let maxAffordableContext: Int
    public let requestedContext: Int
    public let kvBytes: UInt64
    public let modelBytes: UInt64
    public let computeBytes: UInt64
    public let headroomBytes: UInt64
    public let usableBudgetBytes: UInt64
    public let bytesPerToken: Double
    public let band: KVBudgetBand
    public let isSWA: Bool
}

/// The subset of GGUF metadata the budget maths needs.
public protocol GGUFBudgetFields {
    var contextLengthTrained: Int { get }
    var layerCount: Int { get }
    var embeddingLength: Int { get }
    var headCount: Int { get }
    var headCountKV: Int { get }
    var fileSizeBytes: UInt64 { get }
    var keyLength: Int? { get }
    var valueLength: Int? { get }
    var perLayerHeadCountKV: [Int]? { get }
    var slidingWindow: Int? { get }
    var slidingWindowPattern: Int? { get }
}

public extension GGUFBudgetFields {
    var keyLength: Int? { nil }
    var valueLength: Int? { nil }
    var perLayerHeadCountKV: [Int]? { nil }
    var slidingWindow: Int? { nil }
    var slidingWindowPattern: Int? { nil }
}
