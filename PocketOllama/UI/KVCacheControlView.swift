import SwiftUI

public struct KVCacheControlView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var config = ConfigEngine.shared
    @ObservedObject var telemetry = TelemetryManager.shared

    @State private var isApplying = false
    @State private var applyError: String?
    @State private var showingOverrideConfirm = false
    @State private var exactTokensText = ""

    private let quantOptions = ["f16", "q8_0", "q4_0"]

    private var activeBreakdown: KVBudgetBreakdown {
        if let existing = config.latestKVBreakdown {
            return existing
        }
        let meta = config.lastKnownMetadata ?? GGUFMetadata(
            architecture: "llama",
            contextLengthTrained: 32768,
            layerCount: 28,
            embeddingLength: 3072,
            headCountKV: 8,
            headCount: 32,
            fileSizeBytes: 2_000_000_000,
            estimatedParamCountBillion: 3.0
        )
        return ModelBudget.analyzeKVBudget(
            metadata: meta,
            requestedContext: config.contextWindowTokens,
            usableProcessRAMBytes: config.effectiveUsableBudgetBytes(),
            typeK: config.kvQuantK,
            typeV: config.kvQuantV
        )
    }

    private var sliderUpperBound: Int {
        let b = activeBreakdown
        let trained = max(512, config.lastKnownMetadata?.contextLengthTrained ?? 32768)
        if config.allowKVBudgetOverride {
            return min(262_144, max(b.maxAffordableContext, trained))
        }
        return max(1024, b.maxAffordableContext)
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Max Affordable Context") {
                        Text("\(activeBreakdown.maxAffordableContext.formatted()) tokens")
                            .monospacedDigit()
                            .fontWeight(.semibold)
                    }
                    LabeledContent("Safe Overnight Target (80%)") {
                        Text("\(activeBreakdown.maxSafeContext.formatted()) tokens")
                            .monospacedDigit()
                    }
                    LabeledContent("Requested KV Size") {
                        Text("\(Self.formatMB(activeBreakdown.kvBytes)) (\(String(format: "%.1f", activeBreakdown.bytesPerToken / 1024.0)) KB/tok)")
                            .monospacedDigit()
                            .foregroundStyle(bandColor(activeBreakdown.band))
                    }
                    memoryBar(breakdown: activeBreakdown)
                } header: {
                    Text("Memory Budget")
                } footer: {
                    Text("Budget \(Self.formatGB(activeBreakdown.usableBudgetBytes)): Model \(Self.formatGB(activeBreakdown.modelBytes)), Compute \(Self.formatMB(activeBreakdown.computeBytes)), Headroom \(Self.formatMB(activeBreakdown.headroomBytes)).")
                }

                Section("Context Window Control") {
                    HStack {
                        Text("Tokens")
                        Spacer()
                        TextField("Tokens", text: $exactTokensText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                            .frame(width: 96)
                            .onSubmit {
                                if let val = Int(exactTokensText) {
                                    config.contextWindowTokens = ContextSizing.stepContext256(val)
                                    config.userHasChosenContext = true
                                }
                            }
                    }

                    Slider(
                        value: Binding(
                            get: { Double(min(config.contextWindowTokens, sliderUpperBound)) },
                            set: { v in
                                config.contextWindowTokens = ContextSizing.stepContext256(Int(v))
                                config.userHasChosenContext = true
                                exactTokensText = "\(config.contextWindowTokens)"
                            }
                        ),
                        in: 512...Double(max(1024, sliderUpperBound)),
                        step: 256
                    )
                    .accessibilityLabel("Context length")
                    .accessibilityValue("\(config.contextWindowTokens) tokens")

                    Stepper("Step 256: \(config.contextWindowTokens.formatted())", value: Binding(
                        get: { config.contextWindowTokens },
                        set: { v in
                            config.contextWindowTokens = ContextSizing.stepContext256(v)
                            config.userHasChosenContext = true
                            exactTokensText = "\(config.contextWindowTokens)"
                        }
                    ), in: 512...sliderUpperBound, step: 256)

                    HStack(spacing: 8) {
                        presetButton("Safe", tokens: activeBreakdown.maxSafeContext)
                        presetButton("Balanced", tokens: activeBreakdown.maxBalancedContext)
                        presetButton("Max", tokens: activeBreakdown.maxAffordableContext)
                    }

                    Toggle("Allow Budget Override (Jetsam Risk)", isOn: Binding(
                        get: { config.allowKVBudgetOverride },
                        set: { next in
                            if next {
                                showingOverrideConfirm = true
                            } else {
                                config.allowKVBudgetOverride = false
                            }
                        }
                    ))
                }

                Section {
                    Picker("K-Cache Quant", selection: $config.kvQuantK) {
                        ForEach(quantOptions, id: \.self) { q in
                            Text(q.uppercased()).tag(q)
                        }
                    }
                    Picker("V-Cache Quant", selection: $config.kvQuantV) {
                        ForEach(quantOptions, id: \.self) { q in
                            Text(q.uppercased()).tag(q)
                        }
                    }
                    HStack(spacing: 8) {
                        quantPresetButton("Quality", k: "f16", v: "f16")
                        quantPresetButton("Balanced", k: "q8_0", v: "q8_0")
                        quantPresetButton("Max Context", k: "q8_0", v: "q4_0")
                    }
                } header: {
                    Text("Independent K / V Quantization")
                } footer: {
                    Text("Quantized V-cache requires Flash Attention; if unsupported by a model, the engine automatically falls back to F16.")
                }

                Section {
                    Button {
                        applyContextNow()
                    } label: {
                        HStack {
                            if isApplying {
                                ProgressView().padding(.trailing, 6)
                            }
                            Text(isApplying ? "Reconfiguring KV Context..." : "Apply & Hot-Swap Context")
                                .fontWeight(.semibold)
                        }
                    }
                    .disabled(isApplying)

                    if let err = applyError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } footer: {
                    Text("Live KV usage: \(telemetry.kvUsedTokens.formatted()) / \(telemetry.kvMaxTokens.formatted()) tokens.")
                }
            }
            .navigationTitle("KV Cache Control")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                exactTokensText = "\(config.contextWindowTokens)"
            }
            .confirmationDialog(
                "Exceed safe memory budget?",
                isPresented: $showingOverrideConfirm,
                titleVisibility: .visible
            ) {
                Button("Enable Override", role: .destructive) {
                    config.allowKVBudgetOverride = true
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("iOS may terminate the app if memory exceeds the process limit.")
            }
        }
    }

    private func memoryBar(breakdown: KVBudgetBreakdown) -> some View {
        let total = max(1.0, Double(breakdown.usableBudgetBytes))
        let modelFrac = min(1.0, Double(breakdown.modelBytes) / total)
        let kvFrac = min(max(0.0, 1.0 - modelFrac), Double(breakdown.kvBytes) / total)
        let computeFrac = min(max(0.0, 1.0 - modelFrac - kvFrac), Double(breakdown.computeBytes) / total)

        return VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    Rectangle().fill(Color.blue).frame(width: geo.size.width * modelFrac)
                    Rectangle().fill(bandColor(breakdown.band)).frame(width: geo.size.width * kvFrac)
                    Rectangle().fill(Color.purple).frame(width: geo.size.width * computeFrac)
                    Rectangle().fill(Color.gray.opacity(0.25))
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .frame(height: 12)
            .accessibilityLabel("Memory breakdown")
            .accessibilityValue("Model \(Self.formatGB(breakdown.modelBytes)), KV \(Self.formatMB(breakdown.kvBytes))")

            HStack(spacing: 12) {
                Text("Model").foregroundStyle(.blue)
                Text("KV").foregroundStyle(bandColor(breakdown.band))
                Text("Compute").foregroundStyle(.purple)
                Text("Free").foregroundStyle(.secondary)
            }
            .font(.caption2)
        }
    }

    private func presetButton(_ title: String, tokens: Int) -> some View {
        Button(title) {
            config.contextWindowTokens = ContextSizing.stepContext256(tokens)
            config.userHasChosenContext = true
            exactTokensText = "\(config.contextWindowTokens)"
        }
        .buttonStyle(.bordered)
        .font(.caption)
    }

    private func quantPresetButton(_ title: String, k: String, v: String) -> some View {
        Button(title) {
            config.kvQuantK = k
            config.kvQuantV = v
        }
        .buttonStyle(.bordered)
        .font(.caption)
    }

    private func bandColor(_ band: KVBudgetBand) -> Color {
        switch band {
        case .safe:     return .green
        case .warn:     return .orange
        case .danger:   return .red
        case .override: return .red
        }
    }

    private func applyContextNow() {
        isApplying = true
        applyError = nil
        let target = config.contextWindowTokens
        let k = config.kvQuantK
        let v = config.kvQuantV
        if !config.activeModelFileName.isEmpty {
            config.savePerModelKVSettings(modelName: config.activeModelFileName)
        }
        Task {
            do {
                if await LlamaEngine.shared.isModelReady {
                    try await LlamaEngine.shared.reconfigureContext(targetContext: target, kvK: k, kvV: v)
                }
                await MainActor.run { isApplying = false }
            } catch {
                await MainActor.run {
                    isApplying = false
                    applyError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    private static func formatMB(_ bytes: UInt64) -> String {
        String(format: "%.0f MB", Double(bytes) / (1024.0 * 1024.0))
    }

    private static func formatGB(_ bytes: UInt64) -> String {
        String(format: "%.2f GB", Double(bytes) / (1024.0 * 1024.0 * 1024.0))
    }
}
