import Foundation

/// Context sizing maths, kept dependency-free so the CI self-check can compile
/// THIS file and catch load-fatal mistakes before they reach a phone.
public enum ContextSizing {
    /// llama.cpp requires n_ubatch <= n_batch. Violating it makes
    /// llama_init_from_model fail, so a model simply will not load.
    public static func batchSizes(prefillBatch requested: Int) -> (batch: Int, ubatch: Int) {
        let r = max(32, requested)
        let batch = max(r, 512)
        let ubatch = min(batch, max(512, min(r * 2, 2048)))
        return (batch, ubatch)
    }

    /// Floors a context budget to a clean slider step.
    ///
    /// Shares one rule with the slider so the range it offers and the value the
    /// budget produces cannot disagree.
    public static func floorContext(_ budget: Int) -> Int {
        min(262_144, max(512, (budget / 1024) * 1024))
    }

    /// 256-token step matching llama.cpp KV padding.
    public static func stepContext256(_ budget: Int) -> Int {
        min(262_144, max(512, (budget / 256) * 256))
    }

    /// Caps ubatch at 512 under memory pressure to avoid large Metal compute buffers.
    public static func cappedUbatch(
        requested: Int,
        availableMemoryBytes: UInt64?,
        modelFileSizeBytes: UInt64
    ) -> (batch: Int, ubatch: Int) {
        let base = batchSizes(prefillBatch: requested)
        let lowMem = (availableMemoryBytes ?? UInt64.max) < 1_536 * 1024 * 1024
        let bigModel = modelFileSizeBytes > 3_072 * 1024 * 1024
        if lowMem || bigModel {
            return (min(base.batch, 1024), min(base.ubatch, 512))
        }
        return base
    }

    /// Threads actually used: the configured value capped by the thermal governor.
    public static func effectiveThreads(configured: Int, thermalCap: Int) -> Int {
        max(1, min(configured, max(1, thermalCap)))
    }
}
