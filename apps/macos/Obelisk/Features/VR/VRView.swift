import AppKit
import SwiftUI

/// Dedicated VR hub inside Obelisk FX: manages headset streaming (Meta Quest via
/// the VRmin Quest APK protocol), SteamVR / OpenXR / OpenComposite runtime setup,
/// streaming quality, and installed VR games across all storefronts.
struct VRView: View {
    @Bindable var model: AppModel
    @State private var showAllInstalled = false
    @State private var showLogs = false
    @State private var showBannerReleaseNotes = false
    @State private var showingReleaseNotesSheet = false
    @State private var showingInstallWizard = false
    @State private var showingTongueWizard = false

    private static let contentWidth: CGFloat = 900

    private var vr: VRModel { model.vr }

    private var visibleGames: [VRGameItem] {
        showAllInstalled ? vr.games : vr.games.filter { $0.detection.isVr }
    }

    var body: some View {
        StorefrontScrollView {
            VStack(alignment: .leading, spacing: 30) {
                header
                statusSection
                if vr.shouldShowVRminUpdateBanner {
                    vrminUpdateBanner
                }
                if let code = vr.pairCode {
                    pairingCard(code: code, device: vr.pairDevice)
                }
                gamesSection
                streamingSection
                trackingSection
                headsetSection
                desktopOverlaySection
                recordingSection
                advancedSection
                attributionSection
            }
            .frame(maxWidth: Self.contentWidth, alignment: .leading)
            .padding(.horizontal, ObeliskStyle.contentPadding)
            .padding(.top, 28)
            .padding(.bottom, 40)
        }
        .onAppear {
            vr.refreshRuntimeInfo()
            vr.refreshVRminStatus()
            vr.refreshExpandedTongueInstallState()
            vr.reloadTongueCalibration()
            model.syncVRGames()
        }
        .task {
            // Gently poll USB headset & installed VRmin version while VR hub is open.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard !Task.isCancelled else { break }
                vr.refreshVRminStatus()
            }
        }
        .sheet(isPresented: $showingReleaseNotesSheet) {
            if let release = vr.latestVRminRelease {
                VRminReleaseNotesSheet(
                    release: release,
                    device: vr.detectedQuestDevice,
                    canUpdate: vr.isVRminUpdateAvailable && vr.canUpdateDetectedQuest,
                    isUpdating: vr.isUpdatingVRmin,
                    onUpdate: {
                        showingReleaseNotesSheet = false
                        vr.installLatestVRmin()
                    }
                )
            }
        }
        .sheet(isPresented: $showingInstallWizard) {
            VRminInstallWizardSheet(vr: vr)
        }
        .sheet(isPresented: $showingTongueWizard) {
            TongueCalibrationWizardSheet(vr: vr)
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .center, spacing: 16) {
            SymbolTile(name: "visionpro", colors: TileColors.violet)
                .scaleEffect(1.15)
            VStack(alignment: .leading, spacing: 4) {
                Text(L10n.string("ui.vr.title"))
                    .font(.system(size: 26, weight: .bold))
                Text(L10n.string("ui.vr.subtitle"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if vr.isRunning {
                GlassCapsuleButton(
                    title: L10n.string("ui.vr.stop_server"),
                    systemImage: "stop.fill",
                    identifier: "vr-stop-server"
                ) {
                    vr.stopServer()
                }
            } else {
                AccentCapsuleButton(
                    title: L10n.string("ui.vr.start_server"),
                    identifier: "vr-start-server"
                ) {
                    vr.startServer()
                }
            }
        }
    }

    // MARK: Status

    private var statusSection: some View {
        ObeliskCard {
            ObeliskRow(title: statusTitle) {
                let connected = vr.questConnected || vr.alvrConnected || vr.vdConnected
                SymbolTile(
                    name: connected ? "checkmark.circle.fill" : (vr.isRunning ? "dot.radiowaves.left.and.right" : "wifi.slash"),
                    colors: connected ? TileColors.green : (vr.isRunning ? TileColors.blue : TileColors.graphite)
                )
            } detail: {
                Text(statusDetail)
            } accessory: {
                if vr.needsRestartToApply {
                    AccentCapsuleButton(
                        title: L10n.string("ui.vr.apply_restart"),
                        identifier: "vr-apply-restart"
                    ) {
                        vr.restartServer()
                    }
                }
            }

            if vr.vdEnabled && vr.officialVDStreamerRunning && !vr.vdConnected {
                ObeliskCardDivider()
                ObeliskRow(title: L10n.string("ui.vr.vd.conflict_title")) {
                    SymbolTile(name: "exclamationmark.triangle.fill", colors: TileColors.gold)
                } detail: {
                    Text(L10n.string("ui.vr.vd.conflict_detail"))
                        .foregroundStyle(.orange)
                } accessory: {
                    GlassCapsuleButton(
                        title: L10n.string("ui.vr.vd.quit_streamer"),
                        systemImage: "xmark.octagon",
                        identifier: "vr-status-quit-vd-streamer"
                    ) {
                        vr.quitOfficialVDStreamer()
                    }
                }
            }

            if !vr.statsLine.isEmpty {
                ObeliskCardDivider()
                HStack(spacing: 10) {
                    Image(systemName: "waveform.path.ecg")
                        .foregroundStyle(.secondary)
                    Text(vr.statsLine)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }

            if let error = vr.lastError {
                ObeliskCardDivider()
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(error)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
        }
    }

    // MARK: Headset Transport Bridges (Virtual Desktop & ALVR)

    @ViewBuilder
    private var virtualDesktopRows: some View {
        ObeliskRow(title: "Virtual Desktop Bridge (Experimental)") {
            SymbolTile(
                name: "desktopcomputer.and.arrow.down",
                colors: vr.vdConnected ? TileColors.green : (vr.vdEnabled ? TileColors.blue : TileColors.graphite)
            )
        } detail: {
            Text(vr.vdConnected
                 ? "Connected: \(vr.vdDisplayName) (\(vr.vdPeerIP))"
                 : "Stream your macOS desktop and VR games to the official Virtual Desktop app (1.34.25+) with seamless Desktop ↔ VR switching. Sign into Virtual Desktop Streamer once, quit it, then enable this and start the VR server.")
        } accessory: {
            Toggle("Virtual Desktop Bridge (Experimental)",
                   isOn: Binding(get: { vr.vdEnabled }, set: { vr.vdEnabled = $0 }))
                .toggleStyle(.switch)
                .labelsHidden()
                .pointerCursor()
                .accessibilityIdentifier("vr-vd-toggle")
        }

        if vr.vdEnabled {
            ObeliskCardDivider()

            ObeliskRow(title: "Virtual Desktop Status") {
                SymbolTile(
                    name: vr.vdConnected ? "checkmark.circle.fill" : ((vr.vdError != nil || vr.officialVDStreamerRunning) ? "exclamationmark.triangle.fill" : "waveform.path.ecg"),
                    colors: vr.vdConnected ? TileColors.green : ((vr.vdError != nil || vr.officialVDStreamerRunning) ? TileColors.gold : TileColors.blue)
                )
            } detail: {
                if vr.vdConnected {
                    let encLabel = vr.vdEncrypted ? "AES-256" : "LAN"
                    let codecLabel = vr.vdCodec.isEmpty ? "HEVC" : vr.vdCodec.uppercased()
                    let isDesktop = vr.vdSourceMode == "desktop"
                    VStack(alignment: .leading, spacing: 4) {
                        Text(isDesktop
                             ? "Desktop Mode (\(codecLabel), \(encLabel)) · \(vr.vdPeerIP). Launch a VR game or use Switch to VR from Quest or here."
                             : "VR Mode · \(vr.eye)×\(vr.eyeH) per eye @ \(vr.fps) Hz (\(codecLabel), \(encLabel), VD Foveation) · \(vr.vdPeerIP).")
                        if let hint = vr.vdPermissionHint, !hint.isEmpty {
                            Text(hint)
                                .foregroundStyle(.orange)
                        }
                    }
                } else if let err = vr.vdError, !err.isEmpty {
                    Text(err)
                        .foregroundStyle(.orange)
                } else if vr.officialVDStreamerRunning {
                    Text(L10n.string("ui.vr.vd.conflict_detail"))
                        .foregroundStyle(.orange)
                } else if !vr.vdStreamerInstalled {
                    Text("Install Virtual Desktop Streamer.app in Applications once (for discovery protocol data), then keep it closed while Obelisk's bridge is active on UDP 38850.")
                } else if vr.vdPairing {
                    Text("Pairing armed — select this Mac from the Virtual Desktop Computers tab on your headset.")
                } else {
                    Text("Listening on your local network (UDP 38850). Open Virtual Desktop on your headset and pick this Mac, or click Pair New Headset.")
                }
            } accessory: {
                HStack(spacing: 8) {
                    if !vr.vdConnected && vr.officialVDStreamerRunning {
                        GlassCapsuleButton(
                            title: L10n.string("ui.vr.vd.quit_streamer"),
                            systemImage: "xmark.octagon",
                            identifier: "vr-vd-quit-official"
                        ) {
                            vr.quitOfficialVDStreamer()
                        }
                    }
                    if vr.vdConnected {
                        let isDesktop = vr.vdSourceMode == "desktop"
                        GlassCapsuleButton(
                            title: isDesktop ? "Switch to VR" : "Show Desktop",
                            systemImage: isDesktop ? "visionpro" : "macwindow",
                            identifier: "vr-vd-toggle-source"
                        ) {
                            vr.vdSwitchSource(isDesktop ? "vr" : "desktop")
                        }
                        GlassCapsuleButton(
                            title: "Disconnect",
                            systemImage: "xmark.circle",
                            identifier: "vr-vd-disconnect"
                        ) {
                            vr.vdDisconnect()
                        }
                    } else if !vr.isRunning {
                        AccentCapsuleButton(
                            title: "Start Server",
                            identifier: "vr-vd-start-server"
                        ) {
                            vr.startServer()
                        }
                    } else if !vr.vdPairing {
                        GlassCapsuleButton(
                            title: "Pair New Headset",
                            systemImage: "link.badge.plus",
                            identifier: "vr-vd-pair"
                        ) {
                            vr.vdStartPairing()
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var alvrRows: some View {
        ObeliskRow(title: "ALVR Bridge (Experimental)") {
            SymbolTile(
                name: "visionpro",
                colors: vr.alvrConnected ? TileColors.green : (vr.alvrEnabled ? TileColors.violet : TileColors.graphite)
            )
        } detail: {
            Text("Stream PCVR games like VRChat directly to the official ALVR app (v20.14.x) on Apple Vision Pro, Pico, Vive Focus, or Quest — no sideloading or extra app required. Supports PSVR2 Sense & standard VR controllers, 26-joint hand tracking, eye/face tracking → VRCFT OSC, and stereo audio.")
        } accessory: {
            Toggle("ALVR Bridge (Experimental)",
                   isOn: Binding(get: { vr.alvrEnabled }, set: { vr.alvrEnabled = $0 }))
                .toggleStyle(.switch)
                .labelsHidden()
                .pointerCursor()
                .accessibilityIdentifier("vr-alvr-enabled")
        }

        if vr.alvrEnabled {
            ObeliskCardDivider()

            ObeliskRow(title: vr.alvrConnected ? "Connected: \(vr.alvrDisplayName.isEmpty ? "ALVR Headset" : vr.alvrDisplayName)" : "ALVR Discovery") {
                SymbolTile(
                    name: vr.alvrConnected ? "checkmark.circle.fill" : "dot.radiowaves.left.and.right",
                    colors: vr.alvrConnected ? TileColors.green : TileColors.blue
                )
            } detail: {
                if vr.alvrConnected {
                    let batText = vr.alvrBatteryPct.map { " · \(vr.alvrBatteryPlugged ? "⚡" : "Battery ")\($0)%" } ?? ""
                    Text("Streaming over ALVR v20.14 to \(vr.alvrPeerIP)\(batText). Launch VRChat above whenever you're ready.")
                } else if let err = vr.alvrError, !err.isEmpty {
                    Text(err).foregroundStyle(.orange)
                } else if !vr.isRunning {
                    Text("Start the VR Server above, then open ALVR (v20.14.x) on your headset to connect automatically.")
                } else if vr.alvrDiscoveredDevices.isEmpty {
                    Text("Listening via Bonjour (_alvr._tcp) and UDP 9943 for Vision Pro or any ALVR v20.14.x headset on your Wi-Fi…")
                } else {
                    Text("Found \(vr.alvrDiscoveredDevices.count) ALVR headset(s) on your local network.")
                }
            } accessory: {
                if vr.alvrConnected {
                    GlassCapsuleButton(
                        title: "Disconnect",
                        systemImage: "xmark.circle",
                        identifier: "vr-alvr-disconnect"
                    ) {
                        vr.alvrDisconnect()
                    }
                } else if !vr.isRunning {
                    AccentCapsuleButton(
                        title: "Start Server",
                        identifier: "vr-alvr-start-server"
                    ) {
                        vr.startServer()
                    }
                }
            }

            ForEach(vr.alvrDiscoveredDevices) { dev in
                ObeliskCardDivider()
                ObeliskRow(title: dev.name) {
                    SymbolTile(name: "visionpro.fill", colors: TileColors.blue)
                } detail: {
                    Text("\(dev.ip) · \(dev.hostname)")
                } accessory: {
                    if vr.alvrConnected && vr.alvrPeerIP == dev.ip {
                        Text("Connected")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.green)
                    } else {
                        AccentCapsuleButton(
                            title: "Connect",
                            identifier: "vr-alvr-connect-\(dev.ip)"
                        ) {
                            vr.alvrConnect(ip: dev.ip, hostname: dev.hostname)
                        }
                    }
                }
            }

            ObeliskCardDivider()

            ObeliskRow(title: "Auto-Connect ALVR Headsets") {
                SymbolTile(name: "bolt.horizontal.fill", colors: vr.alvrAutoConnect ? TileColors.green : TileColors.graphite)
            } detail: {
                Text("Automatically trusts and connects when you open ALVR on your headset on the same Wi-Fi network.")
            } accessory: {
                Toggle("Auto-Connect ALVR Headsets",
                       isOn: Binding(get: { vr.alvrAutoConnect }, set: { vr.alvrAutoConnect = $0 }))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .pointerCursor()
                    .accessibilityIdentifier("vr-alvr-autoconnect")
            }

            ObeliskCardDivider()

            ObeliskRow(title: "Manual Headset IP") {
                SymbolTile(name: "network", colors: TileColors.graphite)
            } detail: {
                Text("Optional fallback if Bonjour/UDP discovery is blocked by your router. Check the IP shown in ALVR on your headset.")
            } accessory: {
                HStack(spacing: 8) {
                    TextField("192.168.1.50", text: Binding(get: { vr.alvrManualIP }, set: { vr.alvrManualIP = $0 }))
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 145)
                        .accessibilityIdentifier("vr-alvr-manual-ip")
                    GlassCapsuleButton(
                        title: "Connect",
                        systemImage: "arrow.right.circle",
                        identifier: "vr-alvr-manual-connect"
                    ) {
                        vr.alvrConnect(ip: vr.alvrManualIP)
                    }
                    .disabled(vr.alvrManualIP.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            ObeliskCardDivider()

            ObeliskRow(title: "ALVR Quick Setup") {
                SymbolTile(name: "list.number", colors: TileColors.gold)
            } detail: {
                Text("1. Install ALVR v20.14.x on your headset (free on the Apple Vision Pro App Store).  2. Pair controllers (e.g. PSVR2 Sense on Vision Pro) or use hand tracking.  3. Start VR Server above, open ALVR, and launch VRChat.")
            } accessory: {
                EmptyView()
            }
        }
    }

    private var statusTitle: String {
        if vr.alvrConnected {
            let name = vr.alvrDisplayName.isEmpty ? "Apple Vision Pro" : vr.alvrDisplayName
            return vr.gameStreaming ? "Streaming to \(name) (ALVR)" : "Connected · \(name) (ALVR)"
        }
        if vr.vdConnected {
            let name = vr.vdDisplayName.isEmpty ? "Virtual Desktop Headset" : vr.vdDisplayName
            if vr.vdSourceMode == "desktop" {
                return "Desktop Mode · \(name) (Virtual Desktop)"
            }
            return vr.gameStreaming ? "Streaming to \(name) (Virtual Desktop)" : "Connected · \(name) (Virtual Desktop)"
        }
        if vr.questConnected {
            return vr.gameStreaming
                ? L10n.string("ui.vr.status.streaming")
                : L10n.string("ui.vr.status.connected")
        }
        return vr.isRunning
            ? L10n.string("ui.vr.status.waiting")
            : L10n.string("ui.vr.status.stopped")
    }

    private var statusDetail: String {
        if vr.alvrConnected {
            var parts = ["ALVR v20.14 · \(vr.eye)×\(vr.eyeH) @ \(vr.fps) Hz · \(vr.mbps) Mbps (\(vr.codec.title))"]
            if !vr.alvrPeerIP.isEmpty { parts.append(vr.alvrPeerIP) }
            if let bat = vr.alvrBatteryPct { parts.append("\(vr.alvrBatteryPlugged ? "⚡" : "Battery ")\(bat)%") }
            return parts.joined(separator: " · ")
        }
        if vr.vdConnected {
            let encLabel = vr.vdEncrypted ? "AES-256" : "LAN"
            let codecLabel = vr.vdCodec.isEmpty ? vr.codec.title : vr.vdCodec.uppercased()
            var parts = [
                vr.vdSourceMode == "desktop"
                    ? "Virtual Desktop · Desktop Mode (\(codecLabel), \(encLabel))"
                    : "Virtual Desktop · VR \(vr.eye)×\(vr.eyeH) per eye @ \(vr.fps) Hz · \(vr.mbps) Mbps (\(codecLabel), \(encLabel))"
            ]
            if !vr.vdPeerIP.isEmpty { parts.append(vr.vdPeerIP) }
            return parts.joined(separator: " · ")
        }
        if vr.questConnected {
            return L10n.string("ui.vr.status.connected_detail", vr.eye, vr.fps, vr.mbps)
        }
        if vr.isRunning {
            var transports = ["Quest (Obelisk VR)"]
            if vr.alvrEnabled { transports.append("Apple Vision Pro (ALVR v20.14.x)") }
            if vr.vdEnabled { transports.append("Virtual Desktop") }
            if transports.count > 1 {
                return "Waiting for \(transports.joined(separator: ", ")) on your local network…"
            }
            return L10n.string("ui.vr.status.waiting_detail")
        }
        return L10n.string("ui.vr.status.stopped_detail")
    }

    private func pairingCard(code: String, device: String) -> some View {
        ObeliskCard {
            ObeliskRow(title: L10n.string("ui.vr.pair.title", device)) {
                SymbolTile(name: "key.fill", colors: TileColors.gold)
            } detail: {
                Text(L10n.string("ui.vr.pair.detail"))
            } accessory: {
                Text(code)
                    .font(.system(size: 24, weight: .bold, design: .monospaced))
                    .foregroundStyle(ObeliskStyle.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(ObeliskStyle.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                    .textSelection(.enabled)
            }
        }
    }

    // MARK: Non-Intrusive VRmin USB Update Banner

    @ViewBuilder
    private var vrminUpdateBanner: some View {
        if let release = vr.latestVRminRelease {
            ObeliskCard {
                ObeliskRow(title: vrminBannerTitle(release: release)) {
                    vrminBannerTile
                } detail: {
                    Text(vrminBannerDetail(release: release))
                } accessory: {
                    HStack(spacing: 8) {
                        switch vr.vrminUpdatePhase {
                        case .downloading(let progress):
                            ProgressView(value: progress)
                                .progressViewStyle(.linear)
                                .frame(width: 110)
                        case .installing:
                            ProgressView()
                                .controlSize(.small)
                        case .awaitingHeadsetConfirm:
                            Button {
                                vr.dismissVRminUpdateBanner()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.string("ui.vr.companion.dismiss"))
                            .help(L10n.string("ui.vr.companion.dismiss"))
                        case .succeeded:
                            Button {
                                vr.dismissVRminUpdateBanner()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.string("ui.vr.companion.dismiss"))
                            .help(L10n.string("ui.vr.companion.dismiss"))
                        case .idle, .checking, .failed:
                            if !release.releaseNotes.isEmpty {
                                GlassCapsuleButton(
                                    title: showBannerReleaseNotes
                                        ? L10n.string("ui.vr.companion.hide_notes")
                                        : L10n.string("ui.vr.companion.whats_new"),
                                    systemImage: showBannerReleaseNotes ? "chevron.up" : "sparkles",
                                    identifier: "vr-companion-whats-new"
                                ) {
                                    withAnimation(.easeInOut(duration: 0.18)) {
                                        showBannerReleaseNotes.toggle()
                                    }
                                }
                            }
                            if vr.canUpdateDetectedQuest {
                                let installed = vr.detectedQuestDevice?.isInstalled == true
                                AccentCapsuleButton(
                                    title: installed
                                        ? L10n.string("ui.vr.companion.update_action")
                                        : L10n.string("ui.vr.wizard.open_action"),
                                    identifier: "vr-companion-update"
                                ) {
                                    if installed {
                                        vr.installLatestVRmin()
                                    } else {
                                        showingInstallWizard = true
                                    }
                                }
                            }
                            Button {
                                showBannerReleaseNotes = false
                                vr.dismissVRminUpdateBanner()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.string("ui.vr.companion.dismiss"))
                            .help(L10n.string("ui.vr.companion.dismiss"))
                        }
                    }
                }

                if showBannerReleaseNotes && !release.releaseNotes.isEmpty {
                    ObeliskCardDivider()
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(release.title)
                                .font(.system(size: 13, weight: .semibold))
                            Spacer(minLength: 8)
                            Button {
                                NSWorkspace.shared.open(release.htmlURL)
                            } label: {
                                Label(L10n.string("ui.vr.companion.view_github"), systemImage: "arrow.up.right")
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .buttonStyle(.link)
                        }
                        ScrollView {
                            VRminReleaseNotesView(markdown: release.releaseNotes)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxHeight: 220)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .background(Color.primary.opacity(0.03))
                }
            }
        }
    }

    private var vrminBannerTile: some View {
        switch vr.vrminUpdatePhase {
        case .succeeded:
            return SymbolTile(name: "checkmark.circle.fill", colors: TileColors.green)
        case .failed:
            return SymbolTile(name: "exclamationmark.triangle.fill", colors: TileColors.gold)
        case .awaitingHeadsetConfirm:
            return SymbolTile(name: "visionpro.fill", colors: TileColors.violet)
        default:
            return SymbolTile(name: "arrow.down.circle.fill", colors: TileColors.blue)
        }
    }

    private func vrminBannerTitle(release: VRminReleaseInfo) -> String {
        switch vr.vrminUpdatePhase {
        case .downloading, .installing:
            return L10n.string("ui.vr.companion.updating_title", release.versionName)
        case .awaitingHeadsetConfirm(let version, _):
            return L10n.string("ui.vr.companion.confirm_headset_title", version.isEmpty ? release.versionName : version)
        case .succeeded(let version):
            return L10n.string("ui.vr.companion.updated_title", version)
        case .failed:
            return L10n.string("ui.vr.companion.failed_title")
        case .idle, .checking:
            if vr.detectedQuestDevice?.isInstalled == true {
                return L10n.string("ui.vr.companion.update_available_title", release.versionName)
            }
            return L10n.string("ui.vr.companion.install_available_title", release.versionName)
        }
    }

    private func vrminBannerDetail(release: VRminReleaseInfo) -> String {
        let modelName = vr.detectedQuestDevice?.modelName ?? "Meta Quest"
        let isWiFi = vr.detectedQuestDevice?.transport.isWiFi == true
        switch vr.vrminUpdatePhase {
        case .downloading(let progress):
            return L10n.string("ui.vr.companion.downloading_detail", Int((progress * 100.0).rounded()))
        case .installing:
            return isWiFi
                ? L10n.string("ui.vr.companion.installing_wifi_detail", modelName)
                : L10n.string("ui.vr.companion.installing_detail", modelName)
        case .awaitingHeadsetConfirm(_, let note):
            if let note, !note.isEmpty { return note }
            return L10n.string("ui.vr.companion.confirm_headset_detail", modelName)
        case .succeeded:
            return isWiFi
                ? L10n.string("ui.vr.companion.updated_wifi_detail", modelName)
                : L10n.string("ui.vr.companion.updated_detail", modelName)
        case .failed(let message):
            return message
        case .idle, .checking:
            if let installed = vr.detectedQuestDevice?.installedVersionName {
                return isWiFi
                    ? L10n.string("ui.vr.companion.update_available_wifi_detail", modelName, installed)
                    : L10n.string("ui.vr.companion.update_available_detail", modelName, installed)
            }
            return isWiFi
                ? L10n.string("ui.vr.companion.install_available_wifi_detail", modelName)
                : L10n.string("ui.vr.companion.install_available_detail", modelName)
        }
    }

    // MARK: Installed VR Games

    private var gamesSection: some View {
        GamePageSection(title: L10n.string("ui.vr.games.section")) {
            ObeliskCard {
                HStack {
                    Text(L10n.string("ui.vr.games.description"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Toggle(L10n.string("ui.vr.games.show_all"), isOn: $showAllInstalled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                    GlassCapsuleButton(
                        title: L10n.string("ui.vr.games.rescan"),
                        systemImage: "arrow.clockwise",
                        identifier: "vr-rescan-games"
                    ) {
                        model.syncVRGames()
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)

                if vr.isScanningGames && vr.games.isEmpty {
                    ObeliskCardDivider()
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text(L10n.string("ui.vr.games.scanning"))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .padding(18)
                } else if visibleGames.isEmpty {
                    ObeliskCardDivider()
                    Text(L10n.string("ui.vr.games.empty"))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .padding(18)
                } else {
                    ForEach(visibleGames) { item in
                        ObeliskCardDivider()
                        ObeliskRow(title: item.title) {
                            SymbolTile(
                                name: item.detection.isVr ? "visionpro.fill" : "gamecontroller.fill",
                                colors: item.detection.isVr ? TileColors.violet : TileColors.graphite
                            )
                        } detail: {
                            Text(gameSubtitle(for: item))
                        } accessory: {
                            HStack(spacing: 8) {
                                GlassCapsuleButton(
                                    title: L10n.string("ui.vr.games.open"),
                                    systemImage: "slider.horizontal.3",
                                    identifier: "vr-open-\(item.id)"
                                ) {
                                    model.openVRGame(id: item.id)
                                }
                                AccentCapsuleButton(
                                    title: L10n.string("ui.vr.games.play"),
                                    identifier: "vr-play-\(item.id)"
                                ) {
                                    model.launchVRGame(id: item.id)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func gameSubtitle(for item: VRGameItem) -> String {
        var tags: [String] = [item.storefront.title]
        if item.detection.hasOpenxr { tags.append("OpenXR") }
        if item.detection.hasOpenvr { tags.append("OpenVR") }
        if item.detection.hasOculus { tags.append("Oculus") }
        switch item.detection.engine {
        case .unity: tags.append("Unity")
        case .unreal: tags.append("Unreal")
        case .unknown: break
        }
        return tags.joined(separator: " · ")
    }

    // MARK: Streaming Quality & Audio

    private var streamingSection: some View {
        GamePageSection(title: L10n.string("ui.vr.streaming.section")) {
            ObeliskCard {
                ObeliskRow(title: L10n.string("ui.vr.streaming.preset")) {
                    SymbolTile(name: "sparkles", colors: TileColors.violet)
                } detail: {
                    Text(L10n.string("ui.vr.streaming.preset_detail"))
                } accessory: {
                    GlassMenuPicker(
                        title: L10n.string("ui.vr.streaming.preset"),
                        value: vr.preset.title,
                        selection: Binding(get: { vr.preset }, set: { vr.preset = $0 }),
                        identifier: "vr-preset"
                    ) {
                        ForEach(VRQualityPreset.allCases) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.streaming.resolution")) {
                    SymbolTile(name: "viewfinder", colors: TileColors.blue)
                } detail: {
                    if let native = vr.detectedHeadsetNative {
                        Text("Automatically defaults to your headset's native display (\(native.label): \(native.resolution.label)). Use Render Scale below to adjust GPU load with MetalFX upscaling.")
                    } else {
                        Text(L10n.string("ui.vr.streaming.resolution_detail"))
                    }
                } accessory: {
                    GlassMenuPicker(
                        title: L10n.string("ui.vr.streaming.resolution"),
                        value: vr.eyeResolutionDisplayLabel(vr.eyeResolution),
                        selection: Binding(get: { vr.eyeResolution }, set: { vr.eyeResolution = $0 }),
                        identifier: "vr-eye"
                    ) {
                        ForEach(vr.availableEyeResolutions) { res in
                            Text(vr.eyeResolutionDisplayLabel(res)).tag(res)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.streaming.render_scale")) {
                    SymbolTile(name: "arrow.up.left.and.arrow.down.right", colors: TileColors.violet)
                } detail: {
                    Text(L10n.string(
                        "ui.vr.streaming.render_scale_detail",
                        vr.renderScale,
                        vr.scaledEyeWidth,
                        vr.scaledEyeHeight,
                        vr.eye,
                        vr.eyeH
                    ))
                } accessory: {
                    HStack(spacing: 10) {
                        Slider(
                            value: Binding(get: { Double(vr.renderScale) }, set: { vr.renderScale = Int($0.rounded()) }),
                            in: 50...100,
                            step: 5
                        )
                        .frame(width: 150)
                        Text(L10n.string("ui.vr.format.percent", vr.renderScale))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .trailing)
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.streaming.fps")) {
                    SymbolTile(name: "gauge.with.needle.fill", colors: TileColors.green)
                } detail: {
                    Text(L10n.string("ui.vr.streaming.fps_detail"))
                } accessory: {
                    GlassMenuPicker(
                        title: L10n.string("ui.vr.streaming.fps"),
                        value: L10n.string("ui.vr.format.hz", vr.fps),
                        selection: Binding(get: { vr.fps }, set: { vr.fps = $0 }),
                        identifier: "vr-fps"
                    ) {
                        ForEach(VRModel.fpsOptions, id: \.self) { rate in
                            Text(L10n.string("ui.vr.format.hz", rate)).tag(rate)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.streaming.codec")) {
                    SymbolTile(name: "film", colors: TileColors.graphite)
                } detail: {
                    Text(L10n.string("ui.vr.streaming.codec_detail"))
                } accessory: {
                    GlassMenuPicker(
                        title: L10n.string("ui.vr.streaming.codec"),
                        value: vr.codec.title,
                        selection: Binding(get: { vr.codec }, set: { vr.codec = $0 }),
                        identifier: "vr-codec"
                    ) {
                        ForEach(VRCodec.allCases) { codec in
                            Text(codec.title).tag(codec)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.streaming.bitrate")) {
                    SymbolTile(name: "speedometer", colors: TileColors.blue)
                } detail: {
                    Text(L10n.string("ui.vr.streaming.bitrate_detail", vr.mbps))
                } accessory: {
                    HStack(spacing: 10) {
                        Slider(
                            value: Binding(get: { Double(vr.mbps) }, set: { vr.mbps = Int($0.rounded()) }),
                            in: 20...Double(vr.maxBitrateMbps),
                            step: 5
                        )
                        .frame(width: 150)
                        Text(L10n.string("ui.vr.format.mbps", vr.mbps))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 70, alignment: .trailing)
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.streaming.foveation")) {
                    SymbolTile(name: "eye", colors: TileColors.violet)
                } detail: {
                    Text(L10n.string("ui.vr.streaming.foveation_detail"))
                } accessory: {
                    GlassMenuPicker(
                        title: L10n.string("ui.vr.streaming.foveation"),
                        value: vr.foveation.title,
                        selection: Binding(get: { vr.foveation }, set: { vr.foveation = $0 }),
                        identifier: "vr-foveation"
                    ) {
                        ForEach(VRFoveation.allCases) { level in
                            Text(level.title).tag(level)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.streaming.audio")) {
                    SymbolTile(name: "speaker.wave.2.fill", colors: TileColors.green)
                } detail: {
                    Text(L10n.string("ui.vr.streaming.audio_detail"))
                } accessory: {
                    GlassMenuPicker(
                        title: L10n.string("ui.vr.streaming.audio"),
                        value: vr.audioRouting.title,
                        selection: Binding(get: { vr.audioRouting }, set: { vr.audioRouting = $0 }),
                        identifier: "vr-audio"
                    ) {
                        ForEach(VRAudioRouting.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Headset Microphone (Obelisk VR Mic)") {
                    SymbolTile(
                        name: vr.useQuestMic ? "mic.fill" : "mic.slash.fill",
                        colors: !vr.useQuestMic ? TileColors.graphite : (vr.micDriverInstalled ? TileColors.green : TileColors.gold)
                    )
                } detail: {
                    Text(questMicDetailText)
                } accessory: {
                    HStack(spacing: 8) {
                        if vr.isInstallingMicDriver {
                            ProgressView()
                                .controlSize(.small)
                        } else if !vr.micDriverInstalled {
                            GlassCapsuleButton(
                                title: "Install Driver",
                                systemImage: "arrow.down.circle",
                                identifier: "vr-mic-driver-install"
                            ) {
                                vr.installMicDriver()
                            }
                        }
                        Toggle("Headset Microphone",
                               isOn: Binding(
                                get: { vr.useQuestMic },
                                set: { next in
                                    vr.useQuestMic = next
                                    if next && !vr.micDriverInstalled && !vr.isInstallingMicDriver {
                                        vr.installMicDriver()
                                    }
                                }
                               ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .pointerCursor()
                    }
                }
            }
        }
    }

    private var questMicDetailText: String {
        if vr.isInstallingMicDriver {
            return "Installing Obelisk VR Mic CoreAudio driver…"
        }
        if let err = vr.micDriverError, !err.isEmpty {
            return err
        }
        if !vr.micDriverInstalled {
            return "Install the Obelisk VR Mic audio driver to route your Quest headset microphone into VR games."
        }
        if vr.useQuestMic {
            return "Automatically routes your Quest headset microphone into VR games while streaming (restores your Mac mic when done)."
        }
        return "Off — VR games will use your Mac's default microphone."
    }

    // MARK: Tracking & OSC

    private var expandedTongueDetailText: String {
        switch vr.tongueAddonPhase {
        case .downloading(let progress):
            return "Downloading CoreML stereo tongue models (\(Int((progress * 100).rounded()))%)…"
        case .installing:
            return "Verifying SHA-256 checksum and installing CoreML models…"
        case .failed(let message):
            return "Install failed: \(message)"
        case .idle:
            if vr.expandedTongueInstalled {
                if vr.hasTongueCalibration {
                    return "Installed (\(vr.expandedTongueSizeLabel)) · Personalized 2D calibration active."
                }
                return "Installed (\(vr.expandedTongueSizeLabel)) · Run calibration to tune left/right/up/down to your face."
            }
            return "Optional add-on (~\(vr.expandedTongueSizeLabel)). Adds full 2D/3D tongue tracking via Quest Pro Camera Service + CoreML ANE."
        }
    }

    private var trackingSection: some View {
        GamePageSection(title: L10n.string("ui.vr.tracking.section")) {
            ObeliskCard {
                ObeliskRow(title: L10n.string("ui.vr.streaming.face_tracking")) {
                    SymbolTile(name: "face.smiling", colors: vr.faceTrackingActive ? TileColors.green : TileColors.violet)
                } detail: {
                    Text(vr.faceTrackingActive
                         ? L10n.string("ui.vr.streaming.face_tracking_active")
                         : L10n.string("ui.vr.streaming.face_tracking_detail"))
                    if vr.vdEnabled && !vr.faceTrackingActive {
                        Text("On Quest, open Virtual Desktop → Streaming and enable Forward tracking data to PC.")
                    }
                } accessory: {
                    Toggle(L10n.string("ui.vr.streaming.face_tracking"),
                           isOn: Binding(get: { vr.faceTrackingOSC }, set: { vr.faceTrackingOSC = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Expanded Tongue Tracking (Rooted Quest Pro)") {
                    SymbolTile(
                        name: vr.expandedTongueInstalled ? "scope" : "arrow.down.circle",
                        colors: vr.expandedTongueInstalled ? TileColors.green : TileColors.graphite
                    )
                } detail: {
                    Text(expandedTongueDetailText)
                } accessory: {
                    switch vr.tongueAddonPhase {
                    case .downloading(let progress):
                        HStack(spacing: 8) {
                            ProgressView(value: progress, total: 1.0)
                                .frame(width: 90)
                            Text("\(Int((progress * 100).rounded()))%")
                                .font(.system(size: 11, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 32, alignment: .trailing)
                        }
                    case .installing:
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Installing…")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    default:
                        if vr.expandedTongueInstalled {
                            HStack(spacing: 8) {
                                GlassCapsuleButton(
                                    title: vr.hasTongueCalibration ? "Recalibrate…" : "Calibrate…",
                                    systemImage: "slider.horizontal.3",
                                    identifier: "vr-tongue-cal-open"
                                ) {
                                    showingTongueWizard = true
                                }
                                GlassCapsuleButton(
                                    title: "Offload",
                                    systemImage: "trash",
                                    identifier: "vr-tongue-addon-offload"
                                ) {
                                    vr.offloadExpandedTongueAddon()
                                }
                            }
                        } else {
                            GlassCapsuleButton(
                                title: "Install",
                                systemImage: "arrow.down.circle",
                                identifier: "vr-tongue-addon-install"
                            ) {
                                vr.installExpandedTongueAddon()
                            }
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.streaming.slimevr")) {
                    SymbolTile(name: "figure.stand", colors: TileColors.green)
                } detail: {
                    Text(L10n.string("ui.vr.streaming.slimevr_detail"))
                } accessory: {
                    Toggle(L10n.string("ui.vr.streaming.slimevr"),
                           isOn: Binding(get: { vr.slimeVRFeeder }, set: { vr.slimeVRFeeder = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                }
            }
        }
    }

    // MARK: Headset & Connection

    private var headsetSection: some View {
        GamePageSection(title: L10n.string("ui.vr.headset.section")) {
            ObeliskCard {
                ObeliskRow(title: L10n.string("ui.vr.companion.row_title")) {
                    SymbolTile(
                        name: vrminRuntimeIconName,
                        colors: vrminRuntimeTileColors
                    )
                } detail: {
                    Text(vrminRuntimeDetail)
                } accessory: {
                    HStack(spacing: 8) {
                        if vr.latestVRminRelease != nil {
                            GlassCapsuleButton(
                                title: L10n.string("ui.vr.companion.whats_new"),
                                systemImage: "doc.text",
                                identifier: "vr-companion-notes-sheet"
                            ) {
                                showingReleaseNotesSheet = true
                            }
                        }
                        if vr.isVRminUpdateAvailable && vr.canUpdateDetectedQuest && !vr.isUpdatingVRmin {
                            let installed = vr.detectedQuestDevice?.isInstalled == true
                            AccentCapsuleButton(
                                title: installed
                                    ? L10n.string("ui.vr.companion.update_action")
                                    : L10n.string("ui.vr.wizard.open_action"),
                                identifier: "vr-companion-row-update"
                            ) {
                                if installed {
                                    vr.installLatestVRmin()
                                } else {
                                    showingInstallWizard = true
                                }
                            }
                        } else if vr.detectedQuestDevice?.isInstalled != true {
                            AccentCapsuleButton(
                                title: L10n.string("ui.vr.wizard.open_action"),
                                identifier: "vr-companion-setup-wizard"
                            ) {
                                showingInstallWizard = true
                            }
                        }
                        GlassCapsuleButton(
                            title: L10n.string("ui.vr.companion.check"),
                            systemImage: "arrow.clockwise",
                            identifier: "vr-companion-check"
                        ) {
                            vr.refreshVRminStatus(forceReleaseFetch: true)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.streaming.headset_hud")) {
                    SymbolTile(name: "chart.bar.xaxis", colors: TileColors.blue)
                } detail: {
                    Text(L10n.string("ui.vr.streaming.headset_hud_detail"))
                } accessory: {
                    Toggle(L10n.string("ui.vr.streaming.headset_hud"),
                           isOn: Binding(get: { vr.showHeadsetHud }, set: { vr.showHeadsetHud = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Hide Desktop Window in VR") {
                    SymbolTile(name: "macwindow.badge.minus", colors: vr.hideDesktopWindowInVR ? TileColors.violet : TileColors.graphite)
                } detail: {
                    Text("Skips creating a 2D macOS mirror window for Linux Engine VR games (like VRChat) to maximize FPS. Takes effect on next game launch; turn off if you need to use a 2D login screen.")
                } accessory: {
                    Toggle("Hide Desktop Window in VR",
                           isOn: Binding(get: { vr.hideDesktopWindowInVR }, set: { vr.hideDesktopWindowInVR = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.streaming.cable_only")) {
                    SymbolTile(name: "cable.connector", colors: TileColors.graphite)
                } detail: {
                    Text(L10n.string("ui.vr.streaming.cable_only_detail"))
                } accessory: {
                    Toggle(L10n.string("ui.vr.streaming.cable_only"),
                           isOn: Binding(get: { vr.cableOnly }, set: { vr.cableOnly = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Floor & Play Height") {
                    SymbolTile(name: "figure.stand", colors: TileColors.blue)
                } detail: {
                    Text("Real uses your headset floor so VRChat's Seated / Standing mode works natively. Pick a height only to lift a seated view to standing height.")
                } accessory: {
                    GlassMenuPicker(
                        title: "Floor & Play Height",
                        value: VRModel.playHeightTitle(vr.playHeightM),
                        selection: Binding(get: { vr.playHeightM }, set: { vr.playHeightM = $0 }),
                        identifier: "vr-play-height"
                    ) {
                        ForEach(VRModel.playHeightOptions, id: \.self) { meters in
                            Text(VRModel.playHeightTitle(meters)).tag(meters)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Playspace Drag") {
                    SymbolTile(name: "hand.draw.fill", colors: vr.spaceDragMode == .off ? TileColors.graphite : TileColors.violet)
                } detail: {
                    Text(vr.spaceDragMode.instructions)
                } accessory: {
                    HStack(spacing: 8) {
                        if vr.spaceDragMode != .off {
                            GlassCapsuleButton(
                                title: "Reset",
                                systemImage: "arrow.counterclockwise",
                                identifier: "vr-space-drag-reset"
                            ) {
                                vr.resetSpaceDragPosition()
                            }
                        }
                        GlassMenuPicker(
                            title: "Playspace Drag",
                            value: vr.spaceDragMode.title,
                            selection: Binding(get: { vr.spaceDragMode }, set: { vr.spaceDragMode = $0 }),
                            identifier: "vr-space-drag"
                        ) {
                            ForEach(VRSpaceDragMode.allCases) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: VRmin Companion & Bundled Runtime Helpers

    private var vrminRuntimeIconName: String {
        if vr.isVRminUpdateAvailable { return "arrow.down.circle.fill" }
        if vr.detectedQuestDevice?.isInstalled == true { return "checkmark.circle.fill" }
        return vr.questConnected ? "wifi" : "cable.connector"
    }

    private var vrminRuntimeTileColors: [Color] {
        if vr.isVRminUpdateAvailable { return TileColors.blue }
        if vr.detectedQuestDevice?.isInstalled == true { return TileColors.green }
        return TileColors.graphite
    }

    private var vrminRuntimeDetail: String {
        if let device = vr.detectedQuestDevice {
            let isWiFi = device.transport.isWiFi
            guard let installed = device.installedVersionName else {
                if let latest = vr.latestVRminRelease {
                    return isWiFi
                        ? L10n.string("ui.vr.companion.row_not_installed_wifi_with_latest", device.modelName, latest.versionName)
                        : L10n.string("ui.vr.companion.row_not_installed_with_latest", device.modelName, latest.versionName)
                }
                return L10n.string("ui.vr.companion.row_not_installed", device.modelName)
            }
            if vr.isVRminUpdateAvailable, let latest = vr.latestVRminRelease {
                return isWiFi
                    ? L10n.string("ui.vr.companion.row_update_available_wifi", device.modelName, installed, latest.versionName)
                    : L10n.string("ui.vr.companion.row_update_available", device.modelName, installed, latest.versionName)
            }
            return isWiFi
                ? L10n.string("ui.vr.companion.row_up_to_date_wifi", device.modelName, installed)
                : L10n.string("ui.vr.companion.row_up_to_date", device.modelName, installed)
        }
        if !vr.adbAvailable {
            if let latest = vr.latestVRminRelease {
                return L10n.string("ui.vr.companion.row_no_adb_with_latest", latest.versionName)
            }
            return L10n.string("ui.vr.companion.row_no_adb")
        }
        if let latest = vr.latestVRminRelease {
            return L10n.string("ui.vr.companion.row_no_usb_with_latest", latest.versionName)
        }
        return L10n.string("ui.vr.companion.row_no_usb")
    }

    private var bundledReady: Bool {
        vr.runtimeInfo.rendererBundled
            && vr.runtimeInfo.openxrBundled
            && vr.runtimeInfo.opencompositeBundled
            && vr.runtimeInfo.steamvrDriverBundled
    }

    // MARK: Desktop Overlay (Wristwatch, Layout Mode & In-Game Mac Desktop Control)

    private var desktopOverlaySection: some View {
        GamePageSection(title: "Desktop Overlay") {
            ObeliskCard {
                ObeliskRow(title: "In-Game Overlay") {
                    SymbolTile(name: "rectangle.on.rectangle", colors: vr.overlayEnabled ? TileColors.blue : TileColors.graphite)
                } detail: {
                    Text("Use Layout Mode to arrange Mac windows in VR. Pin a window to keep it visible when you leave Layout Mode. Double tap Y or use the wristwatch.")
                } accessory: {
                    Toggle("In-Game Overlay",
                           isOn: Binding(get: { vr.overlayEnabled }, set: { vr.overlayEnabled = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                        .accessibilityIdentifier("vr-overlay-enabled")
                }

                if vr.overlayEnabled {
                    ObeliskCardDivider()

                    ObeliskRow(title: "Wristwatch") {
                        SymbolTile(name: "applewatch.side.right", colors: vr.overlayWatchEnabled ? TileColors.blue : TileColors.graphite)
                    } detail: {
                        Text("Glance at your wrist to fade the watch in (clock, session timer, media controls, and Layout Mode). Swap wrists anytime from the Layout Toolbar or by grabbing the watch in Layout Mode.")
                    } accessory: {
                        HStack(spacing: 10) {
                            GlassMenuPicker(
                                title: "Wristwatch Hand",
                                value: vr.overlayWatchHand.title,
                                selection: Binding(get: { vr.overlayWatchHand }, set: { vr.overlayWatchHand = $0 }),
                                identifier: "vr-overlay-hand"
                            ) {
                                ForEach(VROverlayWatchHand.allCases) { h in
                                    Text(h.title).tag(h)
                                }
                            }
                            .disabled(!vr.overlayWatchEnabled)
                            .opacity(vr.overlayWatchEnabled ? 1.0 : 0.5)

                            Toggle("Wristwatch",
                                   isOn: Binding(get: { vr.overlayWatchEnabled }, set: { vr.overlayWatchEnabled = $0 }))
                                .toggleStyle(.switch)
                                .labelsHidden()
                                .pointerCursor()
                                .accessibilityIdentifier("vr-overlay-watch-enabled")
                        }
                    }

                    ObeliskCardDivider()

                    ObeliskRow(title: "Layout Mode Shortcut") {
                        SymbolTile(name: "rectangle.on.rectangle.angled", colors: TileColors.gold)
                    } detail: {
                        Text(vr.overlayShortcut.instructions(watchEnabled: vr.overlayWatchEnabled))
                    } accessory: {
                        GlassMenuPicker(
                            title: "Layout Mode Shortcut",
                            value: vr.overlayShortcut.title,
                            selection: Binding(get: { vr.overlayShortcut }, set: { vr.overlayShortcut = $0 }),
                            identifier: "vr-overlay-shortcut"
                        ) {
                            ForEach(VROverlayShortcut.allCases) { s in
                                Text(s.title).tag(s)
                            }
                        }
                    }

                    ObeliskCardDivider()

                    ObeliskRow(title: "Overlay Opacity") {
                        SymbolTile(name: "circle.lefthalf.filled", colors: TileColors.violet)
                    } detail: {
                        Text("Adjusts transparency of floating Mac screens and windows in-game so you can keep an eye on your surroundings.")
                    } accessory: {
                        HStack(spacing: 10) {
                            Slider(
                                value: Binding(get: { Double(vr.overlayOpacity) }, set: { vr.overlayOpacity = Int($0.rounded()) }),
                                in: 50...100,
                                step: 5
                            )
                            .frame(width: 150)
                            Text("\(vr.overlayOpacity)%")
                                .font(.system(size: 12, weight: .medium).monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 44, alignment: .trailing)
                        }
                    }

                    ObeliskCardDivider()

                    ObeliskRow(title: "Default Screen Curvature") {
                        SymbolTile(name: "display", colors: TileColors.blue)
                    } detail: {
                        Text("Default curve for newly opened Mac displays and windows. Adjust any screen live with Grip + Trigger + Joystick X.")
                    } accessory: {
                        GlassMenuPicker(
                            title: "Default Screen Curvature",
                            value: vr.overlayCurve.title,
                            selection: Binding(get: { vr.overlayCurve }, set: { vr.overlayCurve = $0 }),
                            identifier: "vr-overlay-curve"
                        ) {
                            ForEach(VROverlayCurvature.allCases) { c in
                                Text(c.title).tag(c)
                            }
                        }
                    }

                    ObeliskCardDivider()

                    ObeliskRow(title: "Mac Desktop Audio in VR") {
                        SymbolTile(name: "speaker.wave.3.fill", colors: vr.overlayDeskAudio != .off ? TileColors.green : TileColors.graphite)
                    } detail: {
                        Text("Mixes Mac apps (Discord, YouTube, Spotify) into your Quest headset alongside VRChat while connected.")
                    } accessory: {
                        GlassMenuPicker(
                            title: "Mac Desktop Audio in VR",
                            value: vr.overlayDeskAudio.title,
                            selection: Binding(get: { vr.overlayDeskAudio }, set: { vr.overlayDeskAudio = $0 }),
                            identifier: "vr-overlay-audio"
                        ) {
                            ForEach(VROverlayDeskAudio.allCases) { a in
                                Text(a.title).tag(a)
                            }
                        }
                    }

                    ObeliskCardDivider()

                    ObeliskRow(title: "XSOverlay Notifications") {
                        SymbolTile(name: "bell.badge.fill", colors: vr.overlayNotifications ? TileColors.blue : TileColors.graphite)
                    } detail: {
                        Text("Listens on 127.0.0.1:42069 for standard XSOverlay JSON notifications (VRCX, Discord relays, and VRChat tools) and shows click-through floating HUD toasts in VR.")
                    } accessory: {
                        Toggle("XSOverlay Notifications",
                               isOn: Binding(get: { vr.overlayNotifications }, set: { vr.overlayNotifications = $0 }))
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .pointerCursor()
                            .accessibilityIdentifier("vr-overlay-notifications")
                    }

                    ObeliskCardDivider()

                    ObeliskRow(title: "Overlay Controls") {
                        SymbolTile(name: "gamecontroller.fill", colors: TileColors.graphite)
                    } detail: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Click with Trigger, right-click with A/X, middle-click with B/Y and scroll with the stick.")
                            Text("Hold Grip to move a window. Use the stick to push or pull it, or add Trigger to resize and curve it.")
                            Text("Save up to three layouts. Set each window’s pin, lock, anchor, opacity and frame rate in the toolbar.")
                        }
                    } accessory: {
                        EmptyView()
                    }
                }
            }
        }
    }

    // MARK: Recording (Direct Mac MP4, synced live with Quest VRmin in-game menu)

    private var recordingSection: some View {
        GamePageSection(title: "Recording") {
            ObeliskCard {
                ObeliskRow(title: vr.isRecording ? "Recording · \(vr.formattedRecordingElapsed)" : "VR Gameplay Recording") {
                    SymbolTile(
                        name: vr.isRecording ? "record.circle.fill" : "video.fill",
                        colors: vr.isRecording ? TileColors.red : TileColors.violet
                    )
                } detail: {
                    if vr.isRecording {
                        Text("Saving \(vr.recordingResolution.title) · \(vr.recordingFps.title) · \(vr.recordingMbps) Mbps (\(vr.recordingCodec.title)) directly to your Mac.")
                    } else if let err = vr.recordingError, !err.isEmpty {
                        Text(err).foregroundStyle(.orange)
                    } else if !vr.lastRecordingPath.isEmpty {
                        Text("Last saved: \(URL(fileURLWithPath: vr.lastRecordingPath).lastPathComponent). Also controllable from the in-game Obelisk VR menu.")
                    } else {
                        Text("Records clean gameplay directly to an MP4 on your Mac with hardware encoding. Start or stop from here or from the in-game Obelisk VR menu.")
                    }
                } accessory: {
                    HStack(spacing: 8) {
                        if !vr.lastRecordingPath.isEmpty && !vr.isRecording {
                            GlassCapsuleButton(
                                title: "Show Clip",
                                systemImage: "magnifyingglass",
                                identifier: "vr-rec-reveal"
                            ) {
                                vr.revealLastRecording()
                            }
                        }
                        if vr.isRecording {
                            AccentCapsuleButton(
                                title: "Stop Recording",
                                identifier: "vr-rec-stop"
                            ) {
                                vr.stopRecording()
                            }
                        } else {
                            AccentCapsuleButton(
                                title: "Start Recording",
                                identifier: "vr-rec-start"
                            ) {
                                vr.startRecording()
                            }
                            .disabled(!vr.isRunning)
                            .opacity(vr.isRunning ? 1.0 : 0.45)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Save Folder") {
                    SymbolTile(name: "folder.fill", colors: TileColors.blue)
                } detail: {
                    Text(vr.resolvedRecordingSaveDir)
                        .lineLimit(2)
                } accessory: {
                    HStack(spacing: 8) {
                        if !vr.recordingSaveDir.isEmpty {
                            GlassCapsuleButton(
                                title: "Reset",
                                systemImage: "xmark",
                                identifier: "vr-rec-dir-reset"
                            ) {
                                vr.resetRecordingFolder()
                            }
                        }
                        GlassCapsuleButton(
                            title: "Open",
                            systemImage: "arrow.up.forward.square",
                            identifier: "vr-rec-dir-open"
                        ) {
                            vr.openRecordingFolder()
                        }
                        GlassCapsuleButton(
                            title: "Choose Folder…",
                            systemImage: "folder.badge.plus",
                            identifier: "vr-rec-dir-choose"
                        ) {
                            vr.chooseRecordingFolder()
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Resolution") {
                    SymbolTile(name: "rectangle.expand.vertical", colors: TileColors.violet)
                } detail: {
                    Text("Output video resolution. Synced live with the in-game Obelisk VR recording menu.")
                } accessory: {
                    GlassMenuPicker(
                        title: "Resolution",
                        value: vr.recordingResolution.title,
                        selection: Binding(get: { vr.recordingResolution }, set: { vr.recordingResolution = $0 }),
                        identifier: "vr-rec-res"
                    ) {
                        ForEach(VRRecordingResolution.allCases) { res in
                            Text(res.title).tag(res)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Frame Rate") {
                    SymbolTile(name: "gauge.with.needle.fill", colors: TileColors.green)
                } detail: {
                    Text("60 fps is ideal for YouTube, X, and Discord; Native captures every game frame.")
                } accessory: {
                    GlassMenuPicker(
                        title: "Frame Rate",
                        value: vr.recordingFps.title,
                        selection: Binding(get: { vr.recordingFps }, set: { vr.recordingFps = $0 }),
                        identifier: "vr-rec-fps"
                    ) {
                        ForEach(VRRecordingFPS.allCases) { f in
                            Text(f.title).tag(f)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Bitrate") {
                    SymbolTile(name: "speedometer", colors: TileColors.blue)
                } detail: {
                    Text("Higher bitrate preserves sharp motion and particles at larger file sizes (25 Mbps recommended for 1080p60).")
                } accessory: {
                    HStack(spacing: 10) {
                        Slider(
                            value: Binding(get: { Double(vr.recordingMbps) }, set: { vr.recordingMbps = Int($0.rounded()) }),
                            in: 10...80,
                            step: 5
                        )
                        .frame(width: 150)
                        Text("\(vr.recordingMbps) Mbps")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 70, alignment: .trailing)
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Camera View") {
                    SymbolTile(name: "eye.fill", colors: TileColors.gold)
                } detail: {
                    Text("Left or Right Eye (16:9) crops a clean widescreen view without stretching; Side-by-Side 3D records both eyes.")
                } accessory: {
                    GlassMenuPicker(
                        title: "Camera View",
                        value: vr.recordingView.title,
                        selection: Binding(get: { vr.recordingView }, set: { vr.recordingView = $0 }),
                        identifier: "vr-rec-view"
                    ) {
                        ForEach(VRRecordingView.allCases) { view in
                            Text(view.title).tag(view)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Video Codec") {
                    SymbolTile(name: "film", colors: TileColors.graphite)
                } detail: {
                    Text("H.264 plays everywhere (Discord, X, Reddit, browsers). HEVC gives smaller files at the same quality.")
                } accessory: {
                    GlassMenuPicker(
                        title: "Video Codec",
                        value: vr.recordingCodec.title,
                        selection: Binding(get: { vr.recordingCodec }, set: { vr.recordingCodec = $0 }),
                        identifier: "vr-rec-codec"
                    ) {
                        ForEach(VRCodec.allCases) { c in
                            Text(c.title).tag(c)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Record Game Audio") {
                    SymbolTile(name: "speaker.wave.2.fill", colors: vr.recordingGameAudio ? TileColors.green : TileColors.graphite)
                } detail: {
                    Text("Captures stereo game audio directly from Wine into the MP4 (AAC 192 kbps).")
                } accessory: {
                    Toggle("Record Game Audio",
                           isOn: Binding(get: { vr.recordingGameAudio }, set: { vr.recordingGameAudio = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                        .accessibilityIdentifier("vr-rec-audio")
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Record Headset Mic") {
                    SymbolTile(name: "mic.fill", colors: vr.recordingMicAudio ? TileColors.red : TileColors.graphite)
                } detail: {
                    Text("Mixes your Quest headset microphone into the recording alongside game audio.")
                } accessory: {
                    Toggle("Record Headset Mic",
                           isOn: Binding(get: { vr.recordingMicAudio }, set: { vr.recordingMicAudio = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                        .accessibilityIdentifier("vr-rec-mic")
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Performance HUD Overlay") {
                    SymbolTile(name: "gauge.with.dots.needle.67percent", colors: vr.recordingHudOverlay ? TileColors.blue : TileColors.graphite)
                } detail: {
                    Text("Overlays live VR FPS, latency, bitrate, and Mac/Quest timings in the top-left corner of the recorded video. Can be toggled live.")
                } accessory: {
                    Toggle("Performance HUD Overlay",
                           isOn: Binding(get: { vr.recordingHudOverlay }, set: { vr.recordingHudOverlay = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                        .accessibilityIdentifier("vr-rec-hud")
                }
            }
        }
    }

    // MARK: Advanced (Transport, ABR, Display Lock, Desktop Sharpening)

    private var advancedSection: some View {
        GamePageSection(title: "Advanced") {
            ObeliskCard {
                ObeliskRow(title: "Video Transport") {
                    SymbolTile(name: "waveform.path.ecg", colors: vr.videoTransport == .tcp ? TileColors.graphite : TileColors.blue)
                } detail: {
                    if vr.linkTelemetry.isLive {
                        let t = vr.linkTelemetry
                        let modeLabel = t.transport == "udp" ? "UDP + FEC + LTR" : "TCP"
                        let linkLabel = t.usb ? "USB-C" : "Wi-Fi"
                        Text("Live: \(modeLabel) (\(linkLabel)) · \(t.abrMbps) Mbps · FEC \(t.fecPct)% · LTR \(t.ltrRef) / IDR \(t.idrRec) · Pace \(String(format: "%.1f", t.paceMs)) ms")
                    } else {
                        Text("UDP + Reed-Solomon FEC + VideoToolbox LTR eliminates Wi-Fi micro-freezes without waiting on TCP retransmissions. Falls back cleanly to TCP for older APKs.")
                    }
                } accessory: {
                    GlassMenuPicker(
                        title: "Video Transport",
                        value: vr.videoTransport.title,
                        selection: Binding(get: { vr.videoTransport }, set: { vr.videoTransport = $0 }),
                        identifier: "vr-video-transport"
                    ) {
                        ForEach(VRVideoTransport.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Adaptive Bitrate (ABR)") {
                    SymbolTile(name: "gauge.with.dots.needle.67percent", colors: vr.adaptiveBitrate ? TileColors.green : TileColors.graphite)
                } detail: {
                    Text("Starts Wi-Fi safely without bufferbloat stalls, drops bitrate quickly on congestion bursts, and ramps back to your target ceiling once calm.")
                } accessory: {
                    Toggle("Adaptive Bitrate (ABR)",
                           isOn: Binding(get: { vr.adaptiveBitrate }, set: { vr.adaptiveBitrate = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Display Lock Pacing") {
                    SymbolTile(name: "clock.arrow.trianglehead.2.counterclockwise.rotate.90", colors: vr.displayLockPacing ? TileColors.blue : TileColors.graphite)
                } detail: {
                    Text("Aligns Mac VideoToolbox encoding with the Quest compositor VSync grid so frames arrive right before pick with lower motion-to-photon latency.")
                } accessory: {
                    Toggle("Display Lock Pacing",
                           isOn: Binding(get: { vr.displayLockPacing }, set: { vr.displayLockPacing = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Desktop Text Sharpening") {
                    SymbolTile(name: "textformat.size.larger", colors: vr.desktopSharpening ? TileColors.gold : TileColors.graphite)
                } detail: {
                    Text("Uses Quest compositor Normal Sharpening, hardware VTPixelTransfer average scaling, and a dynamic QP ≤ 18 text ceiling for crisp Mac desktop panels.")
                } accessory: {
                    Toggle("Desktop Text Sharpening",
                           isOn: Binding(get: { vr.desktopSharpening }, set: { vr.desktopSharpening = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Upscale on Headset (SGSR)") {
                    SymbolTile(name: "sparkles.rectangle.stack", colors: vr.headsetUpscale ? TileColors.violet : TileColors.graphite)
                } detail: {
                    Text("When Render Resolution is below 100%, skips Mac MetalFX upscaling and encodes at the game's native rendered size, letting the Quest upscale via Snapdragon SGSR for ~10–15 ms lower latency and extra Mac GPU headroom. Upscaled image may look different from MetalFX solution. Toggle it live to compare.")
                } accessory: {
                    Toggle("Upscale on Headset (SGSR)",
                           isOn: Binding(get: { vr.headsetUpscale }, set: { vr.headsetUpscale = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                        .accessibilityIdentifier("vr-headset-upscale")
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.streaming.framegen")) {
                    SymbolTile(name: "bolt.horizontal.fill", colors: TileColors.gold)
                } detail: {
                    Text(vr.frameGenMode.detail)
                } accessory: {
                    GlassMenuPicker(
                        title: L10n.string("ui.vr.streaming.framegen"),
                        value: vr.frameGenMode.title,
                        selection: Binding(get: { vr.frameGenMode }, set: { vr.frameGenMode = $0 }),
                        identifier: "vr-framegen"
                    ) {
                        ForEach(VRFrameGenMode.allCases) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.advanced.msaa_discard")) {
                    SymbolTile(name: "square.stack.3d.down.right", colors: vr.dxmtMsaaDiscardInVR ? TileColors.violet : TileColors.graphite)
                } detail: {
                    Text(L10n.string("ui.vr.advanced.msaa_discard_detail"))
                } accessory: {
                    Toggle(L10n.string("ui.vr.advanced.msaa_discard"),
                           isOn: Binding(get: { vr.dxmtMsaaDiscardInVR }, set: { vr.dxmtMsaaDiscardInVR = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                        .accessibilityIdentifier("vr-dxmt-msaa-discard")
                }

                ObeliskCardDivider()

                ObeliskRow(title: "Auto-Fix USB-C Connection") {
                    SymbolTile(
                        name: "cable.connector",
                        colors: vr.autoFixUsbNcm ? TileColors.blue : TileColors.graphite
                    )
                } detail: {
                    Text("Automatically switches a USB-connected Quest out of File Transfer (MTP) mode into USB-C Ethernet (CDC-NCM) via ADB so Obelisk VR streams over the cable instead of falling back to Wi-Fi.")
                } accessory: {
                    Toggle("Auto-Fix USB-C Connection",
                           isOn: Binding(get: { vr.autoFixUsbNcm }, set: { vr.autoFixUsbNcm = $0 }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                        .accessibilityIdentifier("vr-auto-fix-usb-ncm")
                }

                ObeliskCardDivider()

                alvrRows

                ObeliskCardDivider()

                virtualDesktopRows

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.runtime.bundled")) {
                    SymbolTile(
                        name: bundledReady ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
                        colors: bundledReady ? TileColors.green : TileColors.gold
                    )
                } detail: {
                    Text(bundledReady
                         ? L10n.string("ui.vr.runtime.bundled_ready")
                         : L10n.string("ui.vr.runtime.bundled_missing"))
                } accessory: {
                    GlassCapsuleButton(
                        title: L10n.string("ui.vr.runtime.open_logs"),
                        systemImage: "folder",
                        identifier: "vr-open-data"
                    ) {
                        vr.openDataFolder()
                    }
                }

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.vr.runtime.steamvr")) {
                    SymbolTile(
                        name: vr.runtimeInfo.steamvrPath != nil ? "checkmark.circle.fill" : "shippingbox",
                        colors: vr.runtimeInfo.steamvrPath != nil ? TileColors.green : TileColors.blue
                    )
                } detail: {
                    Text(vr.runtimeInfo.steamvrPath
                         ?? L10n.string("ui.vr.runtime.steamvr_missing"))
                        .lineLimit(2)
                } accessory: {
                    HStack(spacing: 8) {
                        if !vr.customSteamVRPath.isEmpty {
                            GlassCapsuleButton(
                                title: L10n.string("ui.vr.runtime.clear"),
                                systemImage: "xmark",
                                identifier: "vr-clear-steamvr"
                            ) {
                                vr.clearCustomSteamVRPath()
                            }
                        }
                        GlassCapsuleButton(
                            title: L10n.string("ui.vr.runtime.choose_folder"),
                            systemImage: "folder.badge.plus",
                            identifier: "vr-choose-steamvr"
                        ) {
                            vr.chooseSteamVRFolder()
                        }
                    }
                }

                ObeliskCardDivider()

                DisclosureGroup(L10n.string("ui.vr.runtime.live_log"), isExpanded: $showLogs) {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(vr.logs.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .padding(10)
                    }
                    .frame(height: 180)
                    .background(Color.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
                    .padding(.top, 8)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
            }
        }
    }

    // MARK: Attribution (VRmin GPL-3.0 Section 7)

    private var attributionSection: some View {
        ObeliskCard {
            ObeliskRow(title: L10n.string("ui.vr.attribution.title")) {
                SymbolTile(name: "doc.text.fill", colors: TileColors.graphite)
            } detail: {
                Text(L10n.string("ui.vr.attribution.detail"))
            } accessory: {
                GlassCapsuleButton(
                    title: L10n.string("ui.vr.attribution.github"),
                    systemImage: "arrow.up.right",
                    identifier: "vr-attribution-link"
                ) {
                    NSWorkspace.shared.open(VRModel.vrminRepository)
                }
            }
        }
    }
}

/// Renders GitHub-flavored Markdown release notes cleanly with headings, bullet points, and inline formatting.
private struct VRminReleaseNotesView: View {
    let markdown: String

    private struct Block: Identifiable {
        enum Kind {
            case heading(Int)
            case bullet
            case paragraph
            case divider
        }
        let id: Int
        let kind: Kind
        let text: String
    }

    private var blocks: [Block] {
        var result: [Block] = []
        var idx = 0
        for raw in markdown.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if trimmed == "---" || trimmed == "***" {
                result.append(Block(id: idx, kind: .divider, text: ""))
            } else if trimmed.hasPrefix("### ") {
                result.append(Block(id: idx, kind: .heading(3), text: String(trimmed.dropFirst(4))))
            } else if trimmed.hasPrefix("## ") {
                result.append(Block(id: idx, kind: .heading(2), text: String(trimmed.dropFirst(3))))
            } else if trimmed.hasPrefix("# ") {
                result.append(Block(id: idx, kind: .heading(1), text: String(trimmed.dropFirst(2))))
            } else if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                result.append(Block(id: idx, kind: .bullet, text: String(trimmed.dropFirst(2))))
            } else {
                result.append(Block(id: idx, kind: .paragraph, text: trimmed))
            }
            idx += 1
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(blocks) { block in
                switch block.kind {
                case .divider:
                    Divider().padding(.vertical, 4)
                case .heading(let level):
                    inlineText(block.text)
                        .font(.system(size: level <= 2 ? 13 : 12, weight: .semibold))
                        .foregroundStyle(.primary)
                        .padding(.top, block.id == 0 ? 0 : 6)
                case .bullet:
                    HStack(alignment: .top, spacing: 7) {
                        Text(verbatim: "•")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(.secondary)
                        inlineText(block.text)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, 4)
                case .paragraph:
                    inlineText(block.text)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .textSelection(.enabled)
    }

    private func inlineText(_ text: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(text)
    }
}

/// Modal sheet displaying full VRmin Quest companion release notes ("What's New").
struct VRminReleaseNotesSheet: View {
    let release: VRminReleaseInfo
    let device: VRminHeadsetDevice?
    let canUpdate: Bool
    let isUpdating: Bool
    let onUpdate: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 12) {
                SymbolTile(name: "sparkles", colors: TileColors.blue)
                VStack(alignment: .leading, spacing: 3) {
                    Text(release.title)
                        .font(.system(size: 17, weight: .bold))
                    Text(versionSummary)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.string("ui.vr.companion.close"))
            }

            Divider()

            ScrollView {
                if release.releaseNotes.isEmpty {
                    Text(L10n.string("ui.vr.companion.no_notes"))
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    VRminReleaseNotesView(markdown: release.releaseNotes)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .frame(minHeight: 220, maxHeight: 380)

            Divider()

            HStack(spacing: 10) {
                GlassCapsuleButton(
                    title: L10n.string("ui.vr.companion.view_github"),
                    systemImage: "arrow.up.right",
                    identifier: "vr-companion-sheet-github"
                ) {
                    NSWorkspace.shared.open(release.htmlURL)
                }
                Spacer(minLength: 8)
                GlassCapsuleButton(
                    title: L10n.string("ui.vr.companion.close"),
                    systemImage: "xmark",
                    identifier: "vr-companion-sheet-close"
                ) {
                    dismiss()
                }
                if canUpdate && !isUpdating {
                    let installed = device?.isInstalled == true
                    AccentCapsuleButton(
                        title: installed
                            ? L10n.string("ui.vr.companion.update_action")
                            : L10n.string("ui.vr.companion.install_action"),
                        identifier: "vr-companion-sheet-update"
                    ) {
                        onUpdate()
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 540)
    }

    private var versionSummary: String {
        if let device, let installed = device.installedVersionName {
            return L10n.string("ui.vr.companion.sheet_installed_detail", device.modelName, installed, release.versionName)
        }
        if let device {
            return L10n.string("ui.vr.companion.sheet_not_installed_detail", device.modelName, release.versionName)
        }
        return L10n.string("ui.vr.companion.sheet_latest_detail", release.versionName)
    }
}

/// Guided 3-step setup wizard for installing VRmin on a Meta Quest headset directly from Obelisk FX.
private struct VRminInstallWizardSheet: View {
    @Bindable var vr: VRModel
    @State private var showNotes = false
    @Environment(\.dismiss) private var dismiss

    private var step1Done: Bool { vr.adbAvailable }
    private var step2Done: Bool { vr.adbQuestDevice != nil }
    private var step3Done: Bool { vr.adbQuestDevice?.isInstalled == true && !vr.isVRminUpdateAvailable }
    private var step4Done: Bool { vr.micDriverInstalled }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center, spacing: 12) {
                SymbolTile(name: "wand.and.stars", colors: TileColors.violet)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L10n.string("ui.vr.wizard.title"))
                        .font(.system(size: 17, weight: .bold))
                    Text(L10n.string("ui.vr.wizard.subtitle"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.string("ui.vr.companion.close"))
            }

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                wizardStep(
                    number: 1,
                    done: step1Done,
                    active: !step1Done,
                    title: L10n.string("ui.vr.wizard.step1_title"),
                    detail: step1Detail
                ) {
                    if !step1Done {
                        if vr.isInstallingPlatformTools {
                            HStack(spacing: 8) {
                                ProgressView(value: vr.platformToolsProgress)
                                    .progressViewStyle(.linear)
                                    .frame(width: 90)
                                Text(L10n.string("ui.vr.format.percent", Int((vr.platformToolsProgress * 100.0).rounded())))
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            AccentCapsuleButton(
                                title: L10n.string("ui.vr.wizard.install_adb"),
                                identifier: "vr-wizard-install-adb"
                            ) {
                                vr.installPlatformTools()
                            }
                        }
                    }
                }

                wizardStep(
                    number: 2,
                    done: step2Done,
                    active: step1Done && !step2Done,
                    title: L10n.string("ui.vr.wizard.step2_title"),
                    detail: step2Detail
                ) {
                    if step1Done && !step2Done {
                        GlassCapsuleButton(
                            title: L10n.string("ui.vr.companion.check"),
                            systemImage: "arrow.clockwise",
                            identifier: "vr-wizard-recheck"
                        ) {
                            vr.refreshVRminStatus(forceReleaseFetch: false)
                        }
                    }
                }

                wizardStep(
                    number: 3,
                    done: step3Done,
                    active: step1Done && step2Done && !step3Done,
                    title: step3Title,
                    detail: step3Detail
                ) {
                    if step1Done && step2Done && !step3Done {
                        switch vr.vrminUpdatePhase {
                        case .downloading(let progress):
                            ProgressView(value: progress)
                                .progressViewStyle(.linear)
                                .frame(width: 100)
                        case .installing:
                            ProgressView()
                                .controlSize(.small)
                        default:
                            AccentCapsuleButton(
                                title: L10n.string("ui.vr.wizard.install_vrmin"),
                                identifier: "vr-wizard-install-vrmin"
                            ) {
                                vr.installLatestVRmin()
                            }
                            .disabled(vr.latestVRminRelease == nil)
                        }
                    }
                }

                wizardStep(
                    number: 4,
                    done: step4Done,
                    active: step3Done && !step4Done,
                    title: "Install Quest Headset Microphone (Obelisk VR Mic)",
                    detail: step4Detail
                ) {
                    if !step4Done {
                        if vr.isInstallingMicDriver {
                            ProgressView()
                                .controlSize(.small)
                        } else if step3Done {
                            AccentCapsuleButton(
                                title: "Install Driver",
                                identifier: "vr-wizard-install-mic"
                            ) {
                                vr.installMicDriver()
                            }
                        } else {
                            GlassCapsuleButton(
                                title: "Install Driver",
                                systemImage: "mic.fill",
                                identifier: "vr-wizard-install-mic"
                            ) {
                                vr.installMicDriver()
                            }
                        }
                    }
                }
            }

            if let release = vr.latestVRminRelease, !release.releaseNotes.isEmpty {
                DisclosureGroup(L10n.string("ui.vr.companion.whats_new"), isExpanded: $showNotes) {
                    ScrollView {
                        VRminReleaseNotesView(markdown: release.releaseNotes)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 150)
                    .padding(.top, 6)
                }
                .font(.system(size: 12, weight: .medium))
            }

            Divider()

            HStack(spacing: 10) {
                if let release = vr.latestVRminRelease {
                    GlassCapsuleButton(
                        title: L10n.string("ui.vr.companion.view_github"),
                        systemImage: "arrow.up.right",
                        identifier: "vr-wizard-github"
                    ) {
                        NSWorkspace.shared.open(release.htmlURL)
                    }
                }
                Spacer(minLength: 8)
                if step3Done && step4Done {
                    AccentCapsuleButton(
                        title: L10n.string("ui.vr.wizard.done"),
                        identifier: "vr-wizard-done"
                    ) {
                        dismiss()
                    }
                } else if step3Done {
                    GlassCapsuleButton(
                        title: L10n.string("ui.vr.wizard.done"),
                        systemImage: "checkmark",
                        identifier: "vr-wizard-done"
                    ) {
                        dismiss()
                    }
                } else {
                    GlassCapsuleButton(
                        title: L10n.string("ui.vr.companion.close"),
                        systemImage: "xmark",
                        identifier: "vr-wizard-close"
                    ) {
                        dismiss()
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 560)
        .task {
            vr.refreshMicDriverStatus()
            vr.refreshVRminStatus(forceReleaseFetch: vr.latestVRminRelease == nil)
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { break }
                vr.refreshMicDriverStatus()
                vr.refreshVRminStatus(forceReleaseFetch: false)
            }
        }
    }

    private func wizardStep<Accessory: View>(
        number: Int,
        done: Bool,
        active: Bool,
        title: String,
        detail: String,
        @ViewBuilder accessory: () -> Accessory
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle()
                    .fill(done ? Color.green.opacity(0.18) : (active ? ObeliskStyle.accent.opacity(0.18) : Color.secondary.opacity(0.12)))
                    .frame(width: 28, height: 28)
                if done {
                    Image(systemName: "checkmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.green)
                } else {
                    Text(String(number))
                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                        .foregroundStyle(active ? ObeliskStyle.accent : .secondary)
                }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            accessory()
        }
        .padding(12)
        .background(Color.primary.opacity(active ? 0.05 : 0.025), in: RoundedRectangle(cornerRadius: 10))
    }

    private var step1Detail: String {
        if step1Done {
            return L10n.string("ui.vr.wizard.step1_done")
        }
        if let err = vr.platformToolsError, !err.isEmpty {
            return err
        }
        if vr.isInstallingPlatformTools {
            return L10n.string("ui.vr.wizard.step1_installing")
        }
        return L10n.string("ui.vr.wizard.step1_detail")
    }

    private var step2Detail: String {
        if let device = vr.adbQuestDevice {
            return L10n.string("ui.vr.wizard.step2_done", device.modelName)
        }
        if vr.usbQuestUnauthorized {
            return L10n.string("ui.vr.wizard.step2_unauthorized")
        }
        return L10n.string("ui.vr.wizard.step2_detail")
    }

    private var step3Title: String {
        if let release = vr.latestVRminRelease {
            return L10n.string("ui.vr.wizard.step3_title_version", release.versionName)
        }
        return L10n.string("ui.vr.wizard.step3_title")
    }

    private var step3Detail: String {
        if step3Done, let ver = vr.adbQuestDevice?.installedVersionName {
            return L10n.string("ui.vr.wizard.step3_done", ver)
        }
        switch vr.vrminUpdatePhase {
        case .downloading(let progress):
            return L10n.string("ui.vr.companion.downloading_detail", Int((progress * 100.0).rounded()))
        case .installing:
            return L10n.string("ui.vr.companion.installing_detail", vr.adbQuestDevice?.modelName ?? "Meta Quest")
        case .failed(let message):
            return message
        default:
            return L10n.string("ui.vr.wizard.step3_detail")
        }
    }

    private var step4Detail: String {
        if step4Done {
            return "Obelisk VR Mic is installed — your Quest headset microphone will be used automatically in VR games."
        }
        if vr.isInstallingMicDriver {
            return "Installing Obelisk VR Mic CoreAudio driver and reloading macOS audio…"
        }
        if let err = vr.micDriverError, !err.isEmpty {
            return err
        }
        return "Installs the virtual Obelisk VR Mic driver so VRChat and other VR games use your Quest microphone instead of your Mac's mic."
    }
}

// MARK: - Tongue Calibration Wizard Sheet

private struct TongueCalibrationWizardSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vr: VRModel

    private enum PoseStep: Int, CaseIterable, Identifiable {
        case neutral = 0
        case center = 1
        case left = 2
        case right = 3
        case up = 4
        case down = 5

        var id: Int { rawValue }

        var title: String {
            switch self {
            case .neutral: return "Neutral (Mouth Closed)"
            case .center:  return "Straight Out (Center)"
            case .left:    return "Tongue Left"
            case .right:   return "Tongue Right"
            case .up:      return "Tongue Up"
            case .down:    return "Tongue Down"
            }
        }

        var instruction: String {
            switch self {
            case .neutral: return "Relax your mouth with your tongue fully inside."
            case .center:  return "Stick your tongue straight forward in the center."
            case .left:    return "Point your tongue toward your left."
            case .right:   return "Point your tongue toward your right."
            case .up:      return "Point your tongue upward toward your upper lip."
            case .down:    return "Point your tongue downward toward your chin."
            }
        }

        /// Highlight target on the 2D radar (-1..+1), nil for neutral
        var radarTarget: CGPoint? {
            switch self {
            case .neutral: return nil
            case .center:  return CGPoint(x: 0, y: 0)
            case .left:    return CGPoint(x: -0.85, y: 0)
            case .right:   return CGPoint(x: 0.85, y: 0)
            case .up:      return CGPoint(x: 0, y: 0.85)
            case .down:    return CGPoint(x: 0, y: -0.85)
            }
        }
    }

    private enum WizardPhase: Equatable {
        case idle
        case getReady(PoseStep)
        case capturing(PoseStep)
        case completed
    }

    @State private var phase: WizardPhase = .idle
    @State private var stepProgress: Double = 0
    @State private var completedSteps: Set<PoseStep> = []
    @State private var runTask: Task<Void, Never>?
    @State private var audioCues = true
    @State private var statusMessage: String?

    private var isCameraLive: Bool {
        Date().timeIntervalSince(vr.tongueTelemetry.updatedAt) < 1.5
    }

    private var activeStep: PoseStep? {
        switch phase {
        case .getReady(let s), .capturing(let s): return s
        default: return nil
        }
    }

    private var isRunningWizard: Bool {
        activeStep != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            // Header
            HStack(spacing: 12) {
                SymbolTile(name: "scope", colors: isCameraLive ? TileColors.green : TileColors.violet)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Tongue Tracking Calibration")
                        .font(.system(size: 16, weight: .bold))
                    Text("Tunes neutral visibility and 2D left/right/up/down range to your face.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                HStack(spacing: 6) {
                    Circle()
                        .fill(isCameraLive ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(isCameraLive ? "Stereo Camera Live" : "Waiting for Camera")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isCameraLive ? .green : .orange)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background((isCameraLive ? Color.green : Color.orange).opacity(0.12), in: Capsule())
            }

            Divider()

            HStack(alignment: .top, spacing: 20) {
                // Left Column: Steps & Controls
                VStack(alignment: .leading, spacing: 12) {
                    if isRunningWizard, let step = activeStep {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Step \(step.rawValue + 1) of \(PoseStep.allCases.count): \(step.title)")
                                    .font(.system(size: 13, weight: .bold))
                                Spacer()
                                if case .getReady = phase {
                                    Text("Get Ready…")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.orange)
                                } else {
                                    Text("Capturing — Hold Still")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.green)
                                }
                            }
                            Text(step.instruction)
                                .font(.system(size: 13))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                            ProgressView(value: stepProgress, total: 1.0)
                                .tint(phase == .capturing(step) ? .green : ObeliskStyle.accent)
                        }
                        .padding(12)
                        .background(ObeliskStyle.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    } else if let msg = statusMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                            Text(msg)
                                .font(.system(size: 12))
                                .foregroundStyle(.primary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.green.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    } else if !isCameraLive {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text("Start VR Stream in Obelisk FX and make sure Quest Pro Camera Service is running on your headset.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                    }

                    // 6-Step checklist
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(PoseStep.allCases) { step in
                            let done = completedSteps.contains(step)
                            let active = activeStep == step
                            HStack(spacing: 10) {
                                ZStack {
                                    Circle()
                                        .fill(done ? Color.green.opacity(0.18) : (active ? ObeliskStyle.accent.opacity(0.20) : Color.secondary.opacity(0.12)))
                                        .frame(width: 22, height: 22)
                                    if done {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.green)
                                    } else {
                                        Text("\(step.rawValue + 1)")
                                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                                            .foregroundStyle(active ? ObeliskStyle.accent : .secondary)
                                    }
                                }
                                Text(step.title)
                                    .font(.system(size: 12, weight: active ? .semibold : .regular))
                                    .foregroundStyle(active ? .primary : .secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(active ? Color.primary.opacity(0.06) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                        }
                    }

                    // Fine-tune controls when calibrated
                    if let cal = vr.tongueCalibration, !isRunningWizard {
                        Divider()
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Fine-Tune (Live in VRChat)")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.secondary)
                            HStack(spacing: 16) {
                                Toggle("Invert Left / Right", isOn: Binding(
                                    get: { cal.invertX },
                                    set: { var next = cal; next.invertX = $0; vr.saveTongueCalibration(next) }
                                ))
                                .toggleStyle(.checkbox)
                                .font(.system(size: 12))
                                Toggle("Invert Up / Down", isOn: Binding(
                                    get: { cal.invertY },
                                    set: { var next = cal; next.invertY = $0; vr.saveTongueCalibration(next) }
                                ))
                                .toggleStyle(.checkbox)
                                .font(.system(size: 12))
                            }
                            HStack(spacing: 8) {
                                Text("Deadzone")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                                Slider(
                                    value: Binding(
                                        get: { cal.deadzone },
                                        set: { var next = cal; next.deadzone = $0; vr.saveTongueCalibration(next) }
                                    ),
                                    in: 0.0...0.25,
                                    step: 0.01
                                )
                                Text("\(Int((cal.deadzone * 100).rounded()))%")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 34, alignment: .trailing)
                            }
                        }
                    } else if !isRunningWizard {
                        Toggle("Audio beeps during countdown (hands-free in headset)", isOn: $audioCues)
                            .toggleStyle(.checkbox)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Right Column: Live 2D Radar & Telemetry
                VStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.primary.opacity(0.04))
                        Canvas { ctx, size in
                            let cx = size.width / 2
                            let cy = size.height / 2
                            let r = min(size.width, size.height) * 0.40

                            // Outer ring + crosshairs
                            let outer = Path(ellipseIn: CGRect(x: cx - r, y: cy - r, width: r * 2, height: r * 2))
                            ctx.stroke(outer, with: .color(.secondary.opacity(0.28)), lineWidth: 1)

                            var cross = Path()
                            cross.move(to: CGPoint(x: cx - r, y: cy))
                            cross.addLine(to: CGPoint(x: cx + r, y: cy))
                            cross.move(to: CGPoint(x: cx, y: cy - r))
                            cross.addLine(to: CGPoint(x: cx, y: cy + r))
                            ctx.stroke(cross, with: .color(.secondary.opacity(0.20)), lineWidth: 1)

                            // Deadzone ring
                            let dz = vr.tongueCalibration?.deadzone ?? 0
                            if dz > 0.01 {
                                let dr = r * dz
                                let dzPath = Path(ellipseIn: CGRect(x: cx - dr, y: cy - dr, width: dr * 2, height: dr * 2))
                                ctx.stroke(dzPath, with: .color(.secondary.opacity(0.25)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                            }

                            // Active target ring during guided capture
                            if let tgt = activeStep?.radarTarget {
                                let tx = cx + tgt.x * r
                                let ty = cy - tgt.y * r
                                let tRect = CGRect(x: tx - 14, y: ty - 14, width: 28, height: 28)
                                ctx.stroke(Path(ellipseIn: tRect), with: .color(.orange), lineWidth: 2.5)
                            }

                            // Live calibrated dot
                            let t = vr.tongueTelemetry
                            if isCameraLive {
                                let px = cx + max(-1, min(1, t.calX)) * r
                                let py = cy - max(-1, min(1, t.calY)) * r
                                let dotColor: Color = t.visible ? .green : .secondary.opacity(0.5)
                                let halo = CGRect(x: px - 11, y: py - 11, width: 22, height: 22)
                                ctx.fill(Path(ellipseIn: halo), with: .color(dotColor.opacity(0.22)))
                                let dot = CGRect(x: px - 5.5, y: py - 5.5, width: 11, height: 11)
                                ctx.fill(Path(ellipseIn: dot), with: .color(dotColor))
                            }
                        }
                        // Cardinal labels
                        VStack {
                            Text("UP").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                            Spacer()
                            Text("DOWN").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        }
                        .padding(6)
                        HStack {
                            Text("L").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                            Spacer()
                            Text("R").font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                        }
                        .padding(7)
                    }
                    .frame(width: 210, height: 210)

                    // Compact meters
                    VStack(alignment: .leading, spacing: 6) {
                        meterRow("Visibility", value: vr.tongueTelemetry.vis, color: vr.tongueTelemetry.visible ? .green : .secondary)
                        meterRow("Extension", value: vr.tongueTelemetry.ext, color: ObeliskStyle.accent)
                        HStack {
                            Text(String(format: "Cal: %+.2f, %+.2f", vr.tongueTelemetry.calX, vr.tongueTelemetry.calY))
                            Spacer()
                            Text(String(format: "Raw: %+.2f, %+.2f", vr.tongueTelemetry.rawH, vr.tongueTelemetry.rawV))
                        }
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                    }
                    .frame(width: 210)
                }
            }

            Divider()

            // Footer buttons
            HStack(spacing: 10) {
                if vr.hasTongueCalibration && !isRunningWizard {
                    GlassCapsuleButton(
                        title: "Reset to Default",
                        systemImage: "arrow.counterclockwise",
                        identifier: "vr-tongue-wizard-reset"
                    ) {
                        vr.resetTongueCalibration()
                        statusMessage = "Calibration reset to default."
                    }
                }
                Spacer(minLength: 8)
                if isRunningWizard {
                    GlassCapsuleButton(
                        title: "Cancel",
                        systemImage: "xmark",
                        identifier: "vr-tongue-wizard-cancel"
                    ) {
                        cancelWizard()
                    }
                } else {
                    AccentCapsuleButton(
                        title: vr.hasTongueCalibration ? "Run 6-Step Calibration Again" : "Start 6-Step Calibration",
                        identifier: "vr-tongue-wizard-start"
                    ) {
                        startWizard()
                    }
                    .disabled(!isCameraLive)

                    GlassCapsuleButton(
                        title: "Done",
                        systemImage: "checkmark",
                        identifier: "vr-tongue-wizard-done"
                    ) {
                        dismiss()
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 640)
        .onAppear {
            vr.tongueWizardOpen = true
            vr.reloadTongueCalibration()
        }
        .onDisappear {
            cancelWizard()
            vr.tongueWizardOpen = false
        }
    }

    private func meterRow(_ label: String, value: Double, color: Color) -> some View {
        HStack(spacing: 6) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .leading)
            ProgressView(value: max(0, min(1, value)), total: 1.0)
                .tint(color)
            Text(String(format: "%.2f", value))
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 28, alignment: .trailing)
        }
    }

    private func playCue(_ name: String) {
        guard audioCues else { return }
        NSSound(named: NSSound.Name(name))?.play()
    }

    private func cancelWizard() {
        runTask?.cancel()
        runTask = nil
        if phase != .idle {
            vr.sendTongueCalCommand("cancel")
        }
        phase = .idle
        stepProgress = 0
    }

    private static func trimmedMedian(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let trim = sorted.count / 5
        let slice = sorted[trim..<(sorted.count - trim)]
        let arr = slice.isEmpty ? sorted : Array(slice)
        let mid = arr.count / 2
        if arr.count % 2 == 1 { return arr[mid] }
        return (arr[mid - 1] + arr[mid]) * 0.5
    }

    private static func percentile(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let idx = min(sorted.count - 1, max(0, Int((Double(sorted.count - 1) * p).rounded())))
        return sorted[idx]
    }

    private func stepCommandKey(_ step: PoseStep) -> String {
        switch step {
        case .neutral: return "neutral"
        case .center:  return "center"
        case .left:    return "left"
        case .right:   return "right"
        case .up:      return "up"
        case .down:    return "down"
        }
    }

    private func startWizard() {
        cancelWizard()
        completedSteps = []
        statusMessage = nil
        let startNonce = vr.tongueCalResultNonce
        vr.sendTongueCalCommand("start")

        runTask = Task { @MainActor in
            var samplesByStep: [PoseStep: [VRTongueTelemetry]] = [:]

            for step in PoseStep.allCases {
                guard !Task.isCancelled else { return }

                // 1.5s Get Ready phase
                vr.sendTongueCalCommand("idle")
                phase = .getReady(step)
                stepProgress = 0
                playCue("Tink")
                let readyTicks = 15
                for tick in 1...readyTicks {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled else { return }
                    stepProgress = Double(tick) / Double(readyTicks)
                }

                // 2.0s Capture phase (ObeliskVRRenderer records full stereo IR mouth views + CoreML outputs)
                vr.sendTongueCalCommand("capture:\(stepCommandKey(step))")
                phase = .capturing(step)
                stepProgress = 0
                playCue("Pop")
                var captured: [VRTongueTelemetry] = []
                let capTicks = 40
                for tick in 1...capTicks {
                    try? await Task.sleep(for: .milliseconds(50))
                    guard !Task.isCancelled else { return }
                    let s = vr.tongueTelemetry
                    if Date().timeIntervalSince(s.updatedAt) < 1.0 {
                        captured.append(s)
                    }
                    stepProgress = Double(tick) / Double(capTicks)
                }
                vr.sendTongueCalCommand("idle")
                samplesByStep[step] = captured
                completedSteps.insert(step)
                playCue("Morse")
            }

            guard !Task.isCancelled else { return }

            let neutral = samplesByStep[.neutral] ?? []
            let center  = samplesByStep[.center] ?? []
            let left    = samplesByStep[.left] ?? []
            let right   = samplesByStep[.right] ?? []
            let up      = samplesByStep[.up] ?? []
            let down    = samplesByStep[.down] ?? []

            guard !center.isEmpty, !left.isEmpty, !right.isEmpty, !up.isEmpty, !down.isEmpty else {
                vr.sendTongueCalCommand("cancel")
                phase = .idle
                statusMessage = "Calibration interrupted — camera frames stopped arriving."
                return
            }

            // Ask ObeliskVRRenderer to fit & save the personalized 514-dim stereo visual ridge model (v3)
            vr.sendTongueCalCommand("commit")
            for _ in 0..<40 {
                if vr.tongueCalResultNonce != startNonce { break }
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled else { return }
            }

            if vr.tongueCalResultNonce != startNonce && vr.tongueCalLastOk {
                playCue("Glass")
                phase = .completed
                stepProgress = 1.0
                statusMessage = vr.tongueCalLastMessage ?? "Personalized stereo calibration saved!"
                return
            }

            // Fallback to 2D affine calibration if renderer did not respond in time
            let existing = vr.tongueCalibration
            let newCal = VRTongueCalibration(
                version: 2,
                centerH: Self.trimmedMedian(center.map(\.rawH)),
                centerV: Self.trimmedMedian(center.map(\.rawV)),
                leftH: Self.trimmedMedian(left.map(\.rawH)),
                leftV: Self.trimmedMedian(left.map(\.rawV)),
                rightH: Self.trimmedMedian(right.map(\.rawH)),
                rightV: Self.trimmedMedian(right.map(\.rawV)),
                upH: Self.trimmedMedian(up.map(\.rawH)),
                upV: Self.trimmedMedian(up.map(\.rawV)),
                downH: Self.trimmedMedian(down.map(\.rawH)),
                downV: Self.trimmedMedian(down.map(\.rawV)),
                visFloor: neutral.isEmpty ? 0 : Self.percentile(neutral.map(\.vis), 0.85),
                extFloor: neutral.isEmpty ? 0 : Self.percentile(neutral.map(\.ext), 0.85),
                invertX: existing?.invertX ?? false,
                invertY: existing?.invertY ?? false,
                deadzone: existing?.deadzone ?? 0.08
            )
            vr.saveTongueCalibration(newCal)
            playCue("Glass")
            phase = .completed
            stepProgress = 1.0
            statusMessage = "Calibration saved! Move your tongue to test on the radar and live in VRChat."
        }
    }
}
