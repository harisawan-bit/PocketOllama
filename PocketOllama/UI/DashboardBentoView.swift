import SwiftUI

public struct DashboardBentoView: View {
    @ObservedObject var server = LLMServer.shared
    @ObservedObject var telemetry = TelemetryManager.shared
    @ObservedObject var thermal = ThermalGovernor.shared
    @ObservedObject var config = ConfigEngine.shared
    @ObservedObject var logger = RequestLogger.shared
    @ObservedObject var benchmark = BenchmarkEngine.shared

    @State private var showingNightstand = false
    @State private var showingSettings = false
    @State private var showingKVControl = false
    @State private var showingQRConnect = false
    @State private var copyNotification: String? = nil
    @State private var reloadingForContext: Bool = false
    @State private var contextReloadError: String? = nil
    @State private var bonjourError: String? = nil
    /// Whether a model is loaded. The server toggle and the benchmark both depend
    /// on it: neither did before, so both ran with no model and reported failure
    /// in a way that looked like a device problem.
    @State private var isModelReady: Bool = false

    let hardware = HardwareAutoTuner.shared.detectProfile()

    public var body: some View {
        ZStack {
            PocketTheme.bgDeep.ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(spacing: 12) {
                    if !isModelReady {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                            Text("NO MODEL LOADED. The server will answer 503 until you load one.")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                        }
                        .foregroundColor(PocketTheme.roseAlert)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                    }

                    // Top System Status Bar
                    topSystemBar

                    // Gateway Endpoint Card & Quick Copy Actions
                    gatewayCard

                    // High-Precision Telemetry Grid
                    telemetryGrid

                    // Active Model & Context Allocation HUD
                    modelContextHUD

                    // On-Device Diagnostic Benchmark HUD
                    benchmarkHUD

                    // Live HTTP Server Console
                    liveConsoleCard

                    // Pro Controls & Insomnia Triggers
                    bottomActionRow
                }
                .padding(.horizontal, 14)
                .padding(.top, 10)
                .padding(.bottom, 20)
            }
        }
        .fullScreenCover(isPresented: $showingNightstand) {
            InsomniaOvernightView(isPresented: $showingNightstand)
        }
        .sheet(isPresented: $showingSettings) {
            AdvancedSettingsView()
        }
        .sheet(isPresented: $showingKVControl) {
            KVCacheControlView()
        }
        .sheet(isPresented: $showingQRConnect) {
            QRConnectSheet(endpointURL: server.apiEndpointURL, hostname: config.serverHostname)
        }
        .onAppear {
            watchBonjour()
            refreshModelState()
            pollModelState()
        }
    }

    // MARK: - Model state

    /// Reads the engine's readiness once.
    private func refreshModelState() {
        Task { @MainActor in
            self.isModelReady = await LlamaEngine.shared.isModelReady
        }
    }

    /// Keeps the loaded/unloaded state current. The engine is an actor, so this
    /// cannot be observed directly; a short poll is the simplest correct answer.
    private func pollModelState() {
        Task { @MainActor in
            while !Task.isCancelled {
                let ready = await LlamaEngine.shared.isModelReady
                if self.isModelReady != ready { self.isModelReady = ready }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    // MARK: - Top System Status Bar
    private var topSystemBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(server.isRunning ? PocketTheme.terminalGreen : PocketTheme.roseAlert)
                    .frame(width: 8, height: 8)
                Text(server.isRunning ? "LISTENING" : "STOPPED")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(server.isRunning ? PocketTheme.terminalGreen : PocketTheme.roseAlert)
            }

            Spacer()

            Text("\(hardware.socName) • \(String(format: "%.0f", hardware.totalRAMGB))GB • \(hardware.gpuName)")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundColor(PocketTheme.textSecondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .devCard(cornerRadius: 8)
    }

    // MARK: - Gateway Endpoint Card
    private var gatewayCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("API GATEWAY // HTTP & WEB CONSOLE")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(PocketTheme.textMuted)
                Spacer()
                if let notif = copyNotification {
                    Text(notif)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(PocketTheme.terminalGreen)
                }
            }

            Text(server.apiEndpointURL)
                .font(.system(size: 14, weight: .semibold, design: .monospaced))
                .foregroundColor(PocketTheme.devCyan)
                .lineLimit(1)
                .minimumScaleFactor(0.8)

            if let err = bonjourError {
                Text(err)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(PocketTheme.amberWarning)
                    .fixedSize(horizontal: false, vertical: true)
            }

            // Quick Copy & QR Strip
            HStack(spacing: 8) {
                quickActionButton(label: "QR Connect", icon: "qrcode") {
                    showingQRConnect = true
                }
                quickActionButton(label: "Copy URL", icon: "doc.on.doc") {
                    copyToClipboard(text: server.apiEndpointURL, label: "URL")
                }
                quickActionButton(label: "Copy cURL", icon: "terminal") {
                    copyToClipboard(text: "curl \(server.apiEndpointURL)/models", label: "cURL")
                }
            }

            // Server Start / Stop Toggle Button
            //
            // Starting with no model loaded is allowed, but the button then says so
            // instead of implying the server is ready. /health reports
            // model_loaded:false, and chat requests return 503 rather than
            // silently doing nothing.
            Button(action: {
                withAnimation(.easeInOut(duration: 0.15)) {
                    if server.isRunning {
                        server.stop()
                        UIApplication.shared.isIdleTimerDisabled = false
                    } else {
                        server.start(preferredPort: config.serverPort)
                        UIApplication.shared.isIdleTimerDisabled = true
                    }
                }
            }) {
                HStack(spacing: 8) {
                    Image(systemName: server.isRunning ? "stop.fill" : "play.fill")
                        .font(.system(size: 12, weight: .black))
                    Text(server.isRunning
                         ? "Stop AI Server"
                         : (isModelReady
                            ? "Start Local Server (Port \(config.serverPort))"
                            : "Start Server (No Model Loaded)"))
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(server.isRunning ? PocketTheme.roseAlert.opacity(0.15) : PocketTheme.terminalGreen.opacity(0.15))
                .foregroundColor(server.isRunning ? PocketTheme.roseAlert : PocketTheme.terminalGreen)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(server.isRunning ? PocketTheme.roseAlert.opacity(0.4) : PocketTheme.terminalGreen.opacity(0.4), lineWidth: 1)
                )
            }
        }
        .padding(12)
        .devCard(cornerRadius: 10)
    }

    private func quickActionButton(label: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                Text(label)
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(PocketTheme.bgSurfaceHover)
            .foregroundColor(PocketTheme.textSecondary)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(PocketTheme.borderSubtle, lineWidth: 1)
            )
        }
    }

    private func copyToClipboard(text: String, label: String) {
        UIPasteboard.general.string = text
        copyNotification = "Copied \(label)"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copyNotification = nil }
    }

    // MARK: - Telemetry Grid
    private var telemetryGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
            telemetryCell(label: "DECODE THROUGHPUT", value: String(format: "%.1f tok/s", telemetry.tokensPerSecond), accent: PocketTheme.devCyan)
            telemetryCell(label: "FREE PROCESS RAM", value: String(format: "%.0f MB", telemetry.ramAvailableMB), accent: PocketTheme.terminalGreen)
            telemetryCell(label: "THERMAL STATE", value: thermal.currentThermalTier.rawValue.uppercased(), accent: thermal.isThrottled ? PocketTheme.amberWarning : PocketTheme.terminalGreen)
            telemetryCell(label: "ACTIVE THREADS", value: "\(effectiveThreadCount) of \(cores.performance) P-Cores", accent: PocketTheme.textPrimary)
        }
    }

    private func telemetryCell(label: String, value: String, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 8, weight: .black, design: .monospaced))
                .foregroundColor(PocketTheme.textMuted)
            Text(value)
                .font(.system(size: 14, weight: .bold, design: .monospaced))
                .foregroundColor(accent)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .devCard(cornerRadius: 8)
    }

    /// Report an mDNS registration failure instead of showing a .local name that
    /// silently never resolves.
    private func watchBonjour() {
        BonjourAdvertiser.shared.onPublishError = { message in
            DispatchQueue.main.async { self.bonjourError = message }
        }
    }

    /// Lower bound for the context control, shared with ModelBudget so the range
    /// offered and the value produced cannot disagree.
    private var contextFloor: Int { ContextSizing.floorContext(0) }

    /// Real core counts from the OS, not the lookup table.
    private var cores: HardwareAutoTuner.CoreCounts {
        HardwareAutoTuner.detectCoreCounts()
    }

    /// The thread count the loaded context actually runs with. The thermal
    /// governor's own number was displayed here but never applied to the context.
    private var effectiveThreadCount: Int {
        min(config.threadCount, max(1, thermal.activeThreadCount))
    }

    /// Re-initialises the llama context at the newly chosen window size.
    /// The window is fixed when llama_init_from_model runs, so a slider move
    /// without a reload would silently do nothing.
    private func reloadModelForContext() async {
        do {
            try await LlamaEngine.shared.reconfigureContext(
                targetContext: config.contextWindowTokens,
                kvK: config.kvQuantK,
                kvV: config.kvQuantV
            )
            await MainActor.run {
                reloadingForContext = false
                contextReloadError = nil
            }
        } catch {
            await MainActor.run {
                reloadingForContext = false
                contextReloadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    // MARK: - Active Model & Context Allocation HUD
    private var modelContextHUD: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("CONTEXT & KV CACHE")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(PocketTheme.textMuted)
                Spacer()
                Button("KV Control") {
                    showingKVControl = true
                }
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(PocketTheme.devCyan)
                .padding(.trailing, 6)
                Text("\(config.contextWindowTokens) Tokens")
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundColor(PocketTheme.devCyan)
            }

            Slider(
                value: Binding(
                    get: { Double(config.contextWindowTokens) },
                    set: { newValue in
                        let target = Int(newValue)
                        guard target != config.contextWindowTokens else { return }
                        config.contextWindowTokens = target
                        config.userHasChosenContext = true
                        // The context window is fixed when llama_init_from_model runs, so
                        // changing it requires a reload to take effect.
                        if LlamaEngine.shared.isModelReady {
                            reloadingForContext = true
                            Task { await reloadModelForContext() }
                        }
                    }
                ),
                // The floor is the shared one, not a hardcoded number: a 2048
                // minimum left the low-RAM bands (a 2 GB A11, or any device that
                // hits the memory guard) with a minimum above their safe maximum.
                in: Double(contextFloor)...Double(max(contextFloor, config.maxSafeContextTokens)),
                step: 512
            )
            .disabled(reloadingForContext)
            .accentColor(PocketTheme.devCyan)

            if reloadingForContext {
                HStack(spacing: 6) {
                    ProgressView().scaleEffect(0.5).tint(PocketTheme.devCyan)
                    Text("Reloading model at \(config.contextWindowTokens) tokens...")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(PocketTheme.devCyan)
                }
            } else if let err = contextReloadError {
                Text(err)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(PocketTheme.roseAlert)
            }

            HStack {
                Text("Max Safe: \(config.maxSafeContextTokens) · K:\(config.kvQuantK.uppercased()) V:\(config.kvQuantV.uppercased())")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(PocketTheme.textSecondary)
                Spacer()
                Text("Est. KV RAM: ~\(Int(config.estimatedKVRAMMB)) MB")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(PocketTheme.textMuted)
            }
        }
        .padding(12)
        .devCard(cornerRadius: 10)
    }

    // MARK: - On-Device Diagnostic Benchmark HUD
    private var benchmarkHUD: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("ON-DEVICE HARDWARE BENCHMARK")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(PocketTheme.textMuted)
                Spacer()

                Button(action: {
                    Task {
                        _ = await benchmark.runBenchmark()
                    }
                }) {
                    HStack(spacing: 4) {
                        if benchmark.isRunning {
                            ProgressView()
                                .scaleEffect(0.6)
                                .tint(PocketTheme.devCyan)
                        } else {
                            Image(systemName: "gauge.with.dots.needle.bottom.50percent")
                        }
                        Text(benchmark.isRunning ? "Testing..." : "Run Test")
                    }
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(PocketTheme.devCyan.opacity(0.12))
                    .foregroundColor(PocketTheme.devCyan)
                    .cornerRadius(4)
                }
                // The benchmark needs a loaded model. Without this it ran anyway,
                // hit the engine's not-loaded guard, and reported 0 tok/s, which
                // looked like a broken phone rather than a missing model.
                .disabled(benchmark.isRunning || !isModelReady)
            }

            if !isModelReady {
                Text("Load a model to run the benchmark")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(PocketTheme.roseAlert)
            }

            if let res = benchmark.lastResult {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("TTFT")
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundColor(PocketTheme.textMuted)
                        Text(String(format: "%.0f ms", res.ttftMs))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(PocketTheme.devCyan)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("THROUGHPUT")
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundColor(PocketTheme.textMuted)
                        Text(String(format: "%.1f tok/s", res.tokensPerSecond))
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(PocketTheme.terminalGreen)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text("SOC RATING")
                            .font(.system(size: 8, weight: .bold, design: .monospaced))
                            .foregroundColor(PocketTheme.textMuted)
                        Text(res.socName)
                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                            .foregroundColor(PocketTheme.textPrimary)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(12)
        .devCard(cornerRadius: 10)
    }

    // MARK: - Live HTTP Server Console
    private var liveConsoleCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("LIVE HTTP REQUEST LOG")
                    .font(.system(size: 10, weight: .black, design: .monospaced))
                    .foregroundColor(PocketTheme.textMuted)
                Spacer()
                if !logger.recentLogs.isEmpty {
                    Button("Clear") {
                        logger.clear()
                    }
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(PocketTheme.textMuted)
                }
            }

            if logger.recentLogs.isEmpty {
                Text("Waiting for requests from client or playground...")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundColor(PocketTheme.textMuted)
                    .padding(.vertical, 6)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(logger.recentLogs.prefix(5)) { entry in
                        HStack(spacing: 6) {
                            Text(entry.formattedTime)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(PocketTheme.textMuted)
                            Text(entry.method)
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundColor(PocketTheme.devCyan)
                            Text(entry.path)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(PocketTheme.textPrimary)
                                .lineLimit(1)
                            Spacer()
                            Text("\(entry.statusCode)")
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundColor(entry.statusCode == 200 ? PocketTheme.terminalGreen : PocketTheme.roseAlert)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(12)
        .devCard(cornerRadius: 10)
    }

    // MARK: - Bottom Action Row
    private var bottomActionRow: some View {
        HStack(spacing: 8) {
            Button(action: {
                showingSettings = true
            }) {
                HStack(spacing: 6) {
                    Image(systemName: "slider.horizontal.3")
                    Text("Pro Tuning")
                }
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(PocketTheme.bgSurface)
                .foregroundColor(PocketTheme.textPrimary)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(PocketTheme.borderSubtle, lineWidth: 1)
                )
            }

            Button(action: {
                showingNightstand = true
            }) {
                HStack(spacing: 6) {
                    Image(systemName: "moon.fill")
                    Text("Insomnia Mode")
                }
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(PocketTheme.bgSurface)
                .foregroundColor(PocketTheme.textPrimary)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(PocketTheme.borderSubtle, lineWidth: 1)
                )
            }
        }
    }
}
