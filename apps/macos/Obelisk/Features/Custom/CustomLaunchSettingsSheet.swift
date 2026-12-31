import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Sheet to configure how a game added by hand launches, and the compatibility layer of a Windows one.
struct CustomLaunchSettingsSheet: View {
    @Bindable var model: CustomGamesModel
    let game: CustomGame

    @State private var launchArguments: String
    @State private var winePrefixPath: String
    @State private var runnerPath: String
    @State private var engine: LaunchEngine
    @State private var graphics: LaunchGraphics
    @State private var rayTracing: Bool
    @State private var performanceHud: Bool
    @State private var renderPercent: UInt32
    @State private var metalfxSpatial: Bool
    @State private var metalfxFramegen: Bool
    @State private var hasNativeVcpp = false
    @State private var isInstallingVcpp = false
    @State private var vcppError: String?

    @Environment(\.dismiss) private var dismiss

    init(model: CustomGamesModel, game: CustomGame) {
        self.model = model
        self.game = game

        _launchArguments = State(initialValue: game.launchArguments)
        _winePrefixPath = State(initialValue: game.winePrefixPath ?? "")
        _runnerPath = State(initialValue: game.runnerPath ?? "")
        _engine = State(initialValue: game.engine)
        _graphics = State(initialValue: game.graphics)
        _rayTracing = State(initialValue: game.rayTracing)
        _performanceHud = State(initialValue: game.performanceHud)
        _renderPercent = State(initialValue: min(100, max(25, game.renderPercent)))
        _metalfxSpatial = State(initialValue: game.metalfxSpatial)
        _metalfxFramegen = State(initialValue: game.metalfxFramegen)
    }

    private var offersMetalFX: Bool {
        engine != .rosetta && runnerPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SheetHeader(
                title: L10n.string("ui.custom.launch_settings_title"),
                subtitle: game.title,
                symbol: "slider.horizontal.3",
                colors: TileColors.violet,
                close: { dismiss() },
                closeIdentifier: "custom-launch-settings-close"
            )
            .padding(.horizontal, 24)
            .padding(.top, 24)
            .padding(.bottom, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    argumentsCard
                    // An app has only its arguments: macOS opens it.
                    if !game.isApp {
                        engineCard
                        graphicsCard
                        prefixCard
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }

            Divider()

            bottomBar
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
        }
        .frame(width: 560, height: 640)
        .tint(ObeliskStyle.accent)
        .task(id: vcppProbeKey) {
            await refreshVcppStatus()
        }
    }

    private var effectivePrefixPath: String {
        model.resolvedPrefixPath(for: game, override: winePrefixPath)
    }

    private var vcppProbeKey: String {
        "\(effectivePrefixPath)|\(engine)"
    }

    private func refreshVcppStatus() async {
        guard !game.isApp else { return }
        let prefix = effectivePrefixPath
        let selectedEngine = engine
        let installed = await Task.detached(priority: .utility) {
            isCustomVcppInstalled(prefix: prefix, engine: selectedEngine)
        }.value
        if !Task.isCancelled {
            hasNativeVcpp = installed
        }
    }

    private func installVcppRuntime() {
        guard !isInstallingVcpp else { return }
        isInstallingVcpp = true
        vcppError = nil
        let prefix = effectivePrefixPath
        let selectedEngine = engine
        let trimmedRunner = runnerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let runner: String? = trimmedRunner.isEmpty ? nil : trimmedRunner
        let locations = ObeliskLocations.live
        Task {
            do {
                try await installCustomVcpp(
                    prefix: prefix,
                    engine: selectedEngine,
                    runner: runner,
                    locations: locations
                )
                hasNativeVcpp = await Task.detached(priority: .utility) {
                    isCustomVcppInstalled(prefix: prefix, engine: selectedEngine)
                }.value
            } catch {
                vcppError = error.localizedDescription
            }
            isInstallingVcpp = false
        }
    }

    private var argumentsCard: some View {
        SheetSection(title: L10n.string("ui.custom.launch_arguments")) {
            ObeliskCard {
                VStack(alignment: .leading, spacing: 6) {
                    TextField(L10n.string("ui.custom.launch_arguments_placeholder"), text: $launchArguments)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                    Text(L10n.string(game.isApp ? "ui.custom.launch_arguments_app_description" : "ui.custom.launch_arguments_description"))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .padding(14)
            }
        }
    }

    private var engineCard: some View {
        SheetSection(title: L10n.string("ui.custom.compatibility_section")) {
            ObeliskCard {
                ObeliskRow(title: L10n.string("ui.custom.engine")) {
                    SymbolTile(name: "cpu", colors: TileColors.violet)
                } detail: {
                    Text(engineLabel(engine))
                } accessory: {
                    Picker(selection: $engine) {
                        Text(L10n.string("ui.custom.engine_rosetta")).tag(LaunchEngine.rosetta)
                        Text(L10n.string("ui.custom.engine_linux")).tag(LaunchEngine.linux)
                        if model.offersProtonExperimental || engine == .protonExperimental {
                            Text(L10n.string("ui.custom.engine_proton_experimental")).tag(LaunchEngine.protonExperimental)
                        }
                        if model.offersProtonGe || engine == .protonGe {
                            Text(L10n.string("ui.custom.engine_proton_ge")).tag(LaunchEngine.protonGe)
                        }
                    } label: {
                        EmptyView()
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }

                ObeliskCardDivider()

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.isEngineInstalled
                            ? L10n.string("ui.custom.engine_installed", model.installedEngineVersion ?? "Voile")
                            : L10n.string("ui.custom.engine_not_installed"))
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(model.isEngineInstalled ? Color.secondary : Color.orange)
                    }

                    Spacer(minLength: 0)

                    if model.isDownloadingEngine {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text(L10n.string("ui.custom.downloading_engine"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        GlassCapsuleButton(
                            title: L10n.string("ui.custom.download_engine"),
                            identifier: "custom-settings-download-engine"
                        ) {
                            Task { await model.downloadEngine() }
                        }
                    }
                }
                .padding(14)

                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.custom.graphics")) {
                    SymbolTile(name: "display", colors: TileColors.blue)
                } detail: {
                    Text(graphics == .d3dMetal ? L10n.string("ui.custom.graphics_d3dmetal") : L10n.string("ui.custom.graphics_dxmt"))
                } accessory: {
                    Picker(selection: $graphics) {
                        Text(L10n.string("ui.custom.graphics_d3dmetal")).tag(LaunchGraphics.d3dMetal)
                        Text(L10n.string("ui.custom.graphics_dxmt")).tag(LaunchGraphics.dxmt)
                    } label: {
                        EmptyView()
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }

                ObeliskCardDivider()

                Toggle(isOn: $rayTracing) {
                    Text(L10n.string("ui.custom.ray_tracing"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                ObeliskCardDivider()

                Toggle(isOn: $performanceHud) {
                    Text(L10n.string("ui.custom.performance_hud"))
                        .font(.system(size: 13, weight: .semibold))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private var graphicsCard: some View {
        ObeliskCard {
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.string("ui.custom.render_resolution", Int64(renderPercent)))
                    .font(.system(size: 13, weight: .semibold))
                Slider(
                    value: Binding(
                        get: { Double(min(100, max(25, renderPercent))) },
                        set: { renderPercent = UInt32($0) }
                    ),
                    in: 25...100,
                    step: 5
                )
            }
            .padding(14)

            if offersMetalFX {
                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.launch_settings.metalfx_spatial")) {
                    SymbolTile(name: "wand.and.sparkles", colors: TileColors.blue)
                } detail: {
                    Text(L10n.string("ui.launch_settings.metalfx_spatial_detail"))
                } accessory: {
                    Toggle(L10n.string("ui.launch_settings.metalfx_spatial"), isOn: $metalfxSpatial)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                        .accessibilityIdentifier("custom-launch-settings-metalfx-spatial")
                }

                if #available(macOS 26.0, *) {
                    ObeliskCardDivider()

                    ObeliskRow(title: L10n.string("ui.launch_settings.metalfx_framegen")) {
                        SymbolTile(name: "bolt.horizontal.fill", colors: TileColors.gold)
                    } detail: {
                        Text(L10n.string("ui.launch_settings.metalfx_framegen_detail"))
                    } accessory: {
                        Toggle(L10n.string("ui.launch_settings.metalfx_framegen"), isOn: $metalfxFramegen)
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .pointerCursor()
                            .accessibilityIdentifier("custom-launch-settings-metalfx-framegen")
                    }
                }
            }
        }
    }

    private var prefixCard: some View {
        ObeliskCard {
            VStack(alignment: .leading, spacing: 6) {
                SheetFieldLabel(text: L10n.string("ui.custom.wine_prefix"))
                HStack(spacing: 10) {
                    TextField(L10n.string("ui.custom.wine_prefix_default"), text: $winePrefixPath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))

                    GlassCapsuleButton(
                        title: L10n.string("ui.custom.wine_prefix_browse"),
                        identifier: "custom-settings-browse-prefix",
                        action: pickWinePrefix
                    )
                }
            }
            .padding(14)

            ObeliskCardDivider()

            VStack(alignment: .leading, spacing: 6) {
                SheetFieldLabel(text: L10n.string("ui.custom.custom_runner"))
                HStack(spacing: 10) {
                    TextField(L10n.string("ui.custom.custom_runner_placeholder"), text: $runnerPath)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))

                    GlassCapsuleButton(
                        title: L10n.string("ui.custom.custom_runner_browse"),
                        identifier: "custom-settings-browse-runner",
                        action: pickRunner
                    )
                }
            }
            .padding(14)

            ObeliskCardDivider()

            VStack(alignment: .leading, spacing: 8) {
                ObeliskRow(title: L10n.string("ui.custom.vcpp_title")) {
                    SymbolTile(name: "shippingbox.fill", colors: hasNativeVcpp ? TileColors.green : TileColors.blue)
                } detail: {
                    Text(hasNativeVcpp
                        ? L10n.string("ui.custom.vcpp_installed")
                        : L10n.string("ui.custom.vcpp_missing"))
                } accessory: {
                    if isInstallingVcpp {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                            Text(L10n.string("ui.custom.vcpp_installing"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        GlassCapsuleButton(
                            title: L10n.string("ui.custom.vcpp_install_button"),
                            identifier: "custom-settings-install-vcpp",
                            action: installVcppRuntime
                        )
                    }
                }
                if let vcppError {
                    Text(vcppError)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }
            }
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Spacer(minLength: 0)

            GlassCapsuleButton(
                title: L10n.string("ui.common.cancel"),
                size: .large,
                identifier: "custom-settings-cancel",
                action: { dismiss() }
            )
            .keyboardShortcut(.cancelAction)

            AccentCapsuleButton(
                title: L10n.string("ui.custom.save"),
                size: .large,
                identifier: "custom-settings-save",
                action: saveSettings
            )
            .keyboardShortcut(.defaultAction)
        }
    }

    private func engineLabel(_ engine: LaunchEngine) -> String {
        switch engine {
        case .rosetta: L10n.string("ui.custom.engine_rosetta")
        case .linux: L10n.string("ui.custom.engine_linux")
        case .protonExperimental: L10n.string("ui.custom.engine_proton_experimental")
        case .protonGe: L10n.string("ui.custom.engine_proton_ge")
        case .arm64: L10n.string("ui.launch_settings.engine.arm64")
        }
    }

    private func pickWinePrefix() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false

        if panel.runModal() == .OK, let url = panel.url {
            winePrefixPath = url.path
        }
    }

    private func pickRunner() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false

        if panel.runModal() == .OK, let url = panel.url {
            runnerPath = url.path
        }
    }

    private func saveSettings() {
        var updated = game
        updated.launchArguments = launchArguments.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = winePrefixPath.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.winePrefixPath = prefix.isEmpty ? nil : prefix
        let runner = runnerPath.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.runnerPath = runner.isEmpty ? nil : runner
        updated.engine = engine
        updated.graphics = graphics
        updated.rayTracing = rayTracing
        updated.performanceHud = performanceHud
        updated.renderPercent = min(100, max(25, renderPercent))
        updated.metalfxSpatial = offersMetalFX && metalfxSpatial
        updated.metalfxFramegen = offersMetalFX && metalfxFramegen

        model.saveEdits(updated)
        dismiss()
    }
}
