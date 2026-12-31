import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Detail page for a custom game or application, aligned with Steam's
/// `GameDetailPage`: hero artwork reaching under the glass bar, matched cover
/// transition, `GameLaunchRow` with `GameMetrics`, gear management menu,
/// Windows installer shortcut discovery, and an inline Launch Settings / About
/// segmented toggle (defaulting to Launch Settings).
struct CustomGameDetailView: View {
    @Bindable var model: CustomGamesModel
    let game: CustomGame
    @State private var appeared = false
    @State private var detailTab: GameDetailTab = .launchSettings
    @State private var isCompact = false
    @State private var cropTarget: ArtworkCropTarget?
    @State private var renaming = false
    @State private var newTitle = ""
    @State private var shortcuts: [CustomPrefixShortcut] = []
    @State private var asking: GameAction?
    @State private var pickingInstall: GameAction?
    @Environment(\.gameTransition) private var transition
    @Environment(\.storefrontBar) private var bar
    @Environment(AppModel.self) private var appModel: AppModel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private static var heroHeight: CGFloat { ObeliskStyle.libraryHeroHeight }
    private static var coverOverlap: CGFloat { 150 }
    @MainActor private static let achievements = GameAchievementsModel(
        storeID: LibrarySection.custom.rawValue,
        describe: { _ in "" }
    )

    private var currentGame: CustomGame {
        model.games.first(where: { $0.id == game.id }) ?? game
    }

    private var isRevealed: Bool { appeared || transition?.source == nil }

    private func reveal(_ delay: Double) -> Animation? {
        guard transition?.source != nil else { return nil }
        return reduceMotion ? .easeOut(duration: 0.2) : ObeliskStyle.pageAnimation(reduceMotion: false).delay(delay)
    }

    var body: some View {
        StorefrontScrollView {
            VStack(alignment: .leading, spacing: 0) {
                hero
                header
                details
                    .opacity(isRevealed ? 1 : 0)
                    .offset(y: isRevealed || reduceMotion ? 0 : 36)
                    .animation(reveal(0.1), value: isRevealed)
            }
        }
        .onScrollGeometryChange(for: Bool.self, of: { $0.contentOffset.y + $0.contentInsets.top > Self.heroHeight }) { _, under in
            bar?.showsBackdrop = under
        }
        .onScrollGeometryChange(for: Bool.self, of: { $0.contentOffset.y + $0.contentInsets.top > Self.heroHeight - 40 }) { _, scrolled in
            bar?.showsGameTitle = scrolled
        }
        .onGeometryChange(for: Bool.self, of: { $0.size.width < 760 }) { isCompact = $0 }
        .background {
            ObeliskPalette(colorScheme: colorScheme).background
                .opacity(isRevealed ? 1 : 0)
                .animation(reveal(0), value: isRevealed)
                .ignoresSafeArea()
        }
        .ignoresSafeArea(.container, edges: .top)
        .onAppear {
            appeared = true
            refreshShortcuts()
        }
        .onChange(of: model.isRunning(currentGame)) { wasRunning, isRunning in
            // After an installer exits, rescan its Wine prefix for newly created shortcuts.
            if wasRunning && !isRunning {
                refreshShortcuts()
            }
        }
        .sheet(item: $cropTarget) { target in
            ArtworkCropSheet(target: target) { croppedPath in
                var updated = currentGame
                if target.isCover {
                    updated.customCoverPath = croppedPath
                } else {
                    updated.customBannerPath = croppedPath
                }
                model.updateGame(updated)
            }
        }
        .alert(L10n.string("ui.added.rename"), isPresented: $renaming) {
            TextField(L10n.string("ui.added.name"), text: $newTitle)
            Button(L10n.string("ui.common.cancel"), role: .cancel) {}
            Button(L10n.string("ui.added.rename_save")) {
                model.rename(currentGame, to: newTitle)
            }
        }
        .forceQuitConfirmation(currentGame.title, for: asking ?? .none, asking: $asking)
        .installDestinationPicker(currentGame.title, picking: $pickingInstall, gamesFolder: appModel?.gamesFolder)
        .onGamepadCommand(priority: 10, hints: .gameDetail(hasVR: false, isCustom: true)) { command in
            switch command {
            case .confirm:
                let action = model.gameAction(for: currentGame, place: .page)
                if action.isAvailable {
                    action.run(asking: $asking, pickingInstall: $pickingInstall, gamesFolder: appModel?.gamesFolder)
                }
                return true
            case .secondary:
                model.editingGame = currentGame
                return true
            case .tertiary:
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                    detailTab = detailTab == .launchSettings ? .storefront : .launchSettings
                }
                return true
            case .cancel:
                withAnimation(ObeliskStyle.pageAnimation(reduceMotion: reduceMotion)) {
                    model.selectedGame = nil
                    if appModel?.homeGame?.section == .custom {
                        appModel?.homeGame = nil
                    }
                }
                return true
            default:
                return false
            }
        }
    }

    // MARK: - Hero & Header

    private var hero: some View {
        HeroBackdrop {
            CustomGameBannerView(game: currentGame)
                .scaleEffect(isRevealed || reduceMotion ? 1 : 1.08)
                .blur(radius: isRevealed || reduceMotion ? 0 : 16)
                .opacity(isRevealed ? 1 : 0)
                .animation(reveal(0), value: isRevealed)
        }
        .heroFrame()
    }

    private var header: some View {
        HStack(alignment: .top, spacing: isCompact ? 20 : 28) {
            coverView
                .zIndex(1)
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: Self.coverOverlap)
                GameLaunchRow(metrics: metrics) {
                    GameActionButton(
                        action: model.gameAction(for: currentGame, place: .page),
                        gameName: currentGame.title
                    )
                    managementMenu
                }
                .padding(.top, 18)
                .opacity(isRevealed ? 1 : 0)
                .offset(y: isRevealed || reduceMotion ? 0 : 24)
                .animation(reveal(0.07), value: isRevealed)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, ObeliskStyle.contentPadding)
        .padding(.top, -Self.coverOverlap)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var coverView: some View {
        let shape = RoundedRectangle(cornerRadius: ObeliskStyle.coverCornerRadius, style: .continuous)
        let flies = transition?.source == .cover && !reduceMotion
        let shown = isRevealed || flies
        return Color.clear
            .aspectRatio(ObeliskStyle.coverAspectRatio, contentMode: .fit)
            .overlay { CustomGameCoverView(game: currentGame) }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(.white.opacity(colorScheme == .dark ? 0.12 : 0.3), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .modifier(GameCoverMatch(game: AnyHashable(currentGame.id), isPage: true))
            .frame(width: isCompact ? 150 : 190)
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.5 : 0.3), radius: 24, y: 14)
            .opacity(shown ? 1 : 0)
            .scaleEffect(shown || reduceMotion ? 1 : 0.9, anchor: .bottom)
            .offset(y: shown || reduceMotion ? 0 : 30)
            .animation(flies ? nil : reveal(0.03), value: shown)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(currentGame.title)
            .accessibilityAddTraits(.isHeader)
    }

    private var metrics: GameMetrics {
        GameMetrics(
            isInstalled: model.canLaunch(currentGame),
            size: nil,
            lastPlayed: GameFormatting.lastPlayed(currentGame.lastPlayed),
            playtime: GameFormatting.playtime(currentGame.playtimeDuration ?? .zero),
            cloud: nil,
            achievements: Self.achievements,
            compatibility: nil
        )
    }

    private var managementMenu: some View {
        let busy = model.isRunning(currentGame)
        return Menu {
            Button {
                model.editingGame = currentGame
            } label: {
                Label(L10n.string("ui.custom.edit_game"), systemImage: "pencil")
            }

            Button {
                newTitle = currentGame.title
                renaming = true
            } label: {
                Label(L10n.string("ui.added.rename"), systemImage: "textformat")
            }

            Menu(L10n.string("ui.added.artwork"), systemImage: "photo") {
                Button(L10n.string("ui.added.choose_cover")) { pickArtwork(isCover: true) }
                Button(L10n.string("ui.added.choose_hero")) { pickArtwork(isCover: false) }
                if let cover = currentGame.customCoverPath, FileManager.default.fileExists(atPath: cover) {
                    Button(L10n.string("ui.custom.crop_cover")) { cropTarget = .cover(path: cover) }
                }
                if let banner = currentGame.customBannerPath, FileManager.default.fileExists(atPath: banner) {
                    Button(L10n.string("ui.custom.crop_banner")) { cropTarget = .banner(path: banner) }
                }
                if currentGame.customCoverPath != nil || currentGame.customBannerPath != nil {
                    Divider()
                }
                if currentGame.customCoverPath != nil {
                    Button(L10n.string("ui.added.reset_cover")) {
                        _ = model.setArtwork(from: nil, isCover: true, for: currentGame)
                    }
                }
                if currentGame.customBannerPath != nil {
                    Button(L10n.string("ui.added.reset_hero")) {
                        _ = model.setArtwork(from: nil, isCover: false, for: currentGame)
                    }
                }
            }

            if !currentGame.isApp {
                Button {
                    pickInstalledExecutable()
                } label: {
                    Label(L10n.string("ui.added.choose_program"), systemImage: "app.badge")
                }
                .disabled(busy)
            }

            Divider()

            Button {
                NSWorkspace.shared.selectFile(currentGame.executablePath, inFileViewerRootedAtPath: "")
            } label: {
                Label(L10n.string("ui.game.show_files"), systemImage: "folder")
            }

            if !currentGame.isApp {
                let prefix = model.resolvedPrefixPath(for: currentGame)
                if FileManager.default.fileExists(atPath: prefix) {
                    Button {
                        NSWorkspace.shared.selectFile(prefix, inFileViewerRootedAtPath: "")
                    } label: {
                        Label(L10n.string("ui.custom.show_prefix_in_finder"), systemImage: "folder.badge.gearshape")
                    }
                }
            }

            Divider()

            Button(role: .destructive) {
                model.gamePendingRemoval = currentGame
            } label: {
                Label(L10n.string("ui.custom.remove_game"), systemImage: "trash")
            }
            .disabled(busy)
        } label: {
            StorefrontGlassIcon(systemName: "gearshape.fill", size: 15)
                .foregroundStyle(.primary)
        }
        .menuStyle(.button)
        .obeliskButtonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(L10n.string("ui.game.manage_named", currentGame.title))
        .accessibilityIdentifier("custom-management-menu")
        .help(L10n.string("ui.game.manage"))
    }

    // MARK: - Lower Section (Launch Settings / About)

    private var details: some View {
        VStack(alignment: .leading, spacing: 26) {
            if !FileManager.default.fileExists(atPath: currentGame.executablePath) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(L10n.string("ui.custom.executable_missing"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    GlassCapsuleButton(title: L10n.string("ui.custom.edit_game"), systemImage: "pencil",
                                       identifier: "custom-missing-edit") {
                        model.editingGame = currentGame
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .modifier(StorefrontPanelGlass(cornerRadius: 16, tint: .orange.opacity(0.12)))
            }

            if currentGame.isInstaller {
                installerSection
            }

            VStack(alignment: .leading, spacing: 20) {
                GameDetailSectionSwitch(
                    selection: $detailTab,
                    showsLaunchSettings: true,
                    showsWorkshop: false,
                    secondaryTitle: L10n.string("ui.game.about"),
                    secondarySymbol: "info.circle"
                )

                switch detailTab {
                case .launchSettings, .workshop:
                    CustomInlineLaunchSettingsView(model: model, game: currentGame)
                case .storefront:
                    aboutSection
                }
            }
        }
        .padding(.horizontal, ObeliskStyle.contentPadding)
        .padding(.top, 34)
        .padding(.bottom, 44)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var installerSection: some View {
        GamePageSection(title: L10n.string("ui.added.installer_title")) {
            VStack(alignment: .leading, spacing: 14) {
                Text(L10n.string(shortcuts.isEmpty ? "ui.added.installer_message" : "ui.added.installer_found"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !shortcuts.isEmpty {
                    ObeliskCard {
                        ForEach(Array(shortcuts.enumerated()), id: \.offset) { index, shortcut in
                            if index > 0 { ObeliskCardDivider() }
                            ObeliskRow(title: shortcut.name) {
                                SymbolTile(name: "app", colors: TileColors.graphite, size: 28)
                            } detail: {
                                Text(verbatim: shortcut.program)
                                    .font(.system(size: 11, design: .monospaced))
                                    .lineLimit(1)
                            } accessory: {
                                GlassCapsuleButton(
                                    title: L10n.string("ui.added.choose"),
                                    identifier: "custom-installer-choose-\(index)"
                                ) {
                                    model.chooseProgram(
                                        URL(fileURLWithPath: shortcut.program),
                                        arguments: shortcut.arguments,
                                        for: currentGame
                                    )
                                }
                            }
                        }
                    }
                }
                HStack(spacing: 10) {
                    GlassCapsuleButton(
                        title: L10n.string("ui.added.browse_drive"),
                        systemImage: "folder",
                        identifier: "custom-installer-browse-drive",
                        action: pickInstalledExecutable
                    )
                    GlassCapsuleButton(
                        title: L10n.string("ui.common.refresh"),
                        systemImage: "arrow.clockwise",
                        identifier: "custom-installer-rescan",
                        action: refreshShortcuts
                    )
                }
            }
        }
    }

    private var aboutSection: some View {
        VStack(alignment: .leading, spacing: 20) {
            GameAboutSection(summary: "", facts: aboutFacts)
                .environment(\.hidesDetailSectionTitle, true)

            ObeliskCard {
                ObeliskRow(title: L10n.string("ui.custom.executable_path")) {
                    SymbolTile(name: "terminal.fill", colors: TileColors.graphite)
                } detail: {
                    Text(verbatim: currentGame.executablePath)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } accessory: {
                    GlassCapsuleButton(
                        title: L10n.string("ui.custom.show_in_finder"),
                        systemImage: "folder",
                        identifier: "custom-executable-finder"
                    ) {
                        NSWorkspace.shared.selectFile(currentGame.executablePath, inFileViewerRootedAtPath: "")
                    }
                }

                if !currentGame.isApp {
                    ObeliskCardDivider()
                    let prefix = model.resolvedPrefixPath(for: currentGame)
                    ObeliskRow(title: L10n.string("ui.custom.wine_prefix")) {
                        SymbolTile(name: "folder.badge.gearshape", colors: TileColors.blue)
                    } detail: {
                        Text(verbatim: currentGame.winePrefixPath ?? prefix)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } accessory: {
                        if FileManager.default.fileExists(atPath: prefix) {
                            GlassCapsuleButton(
                                title: L10n.string("ui.custom.show_in_finder"),
                                systemImage: "folder",
                                identifier: "custom-prefix-finder"
                            ) {
                                NSWorkspace.shared.selectFile(prefix, inFileViewerRootedAtPath: "")
                            }
                        }
                    }
                }
            }
        }
    }

    private var aboutFacts: [GameAboutSection.Fact] {
        let kind: String = if currentGame.isApp {
            L10n.string("ui.added.kind_mac")
        } else if currentGame.isInstaller {
            L10n.string("ui.added.kind_installer")
        } else {
            L10n.string("ui.added.kind_windows")
        }

        var facts: [GameAboutSection.Fact] = [
            .init(label: L10n.string("ui.added.kind"), value: kind),
            .init(
                label: L10n.string("ui.added.added_on"),
                value: currentGame.dateAdded.formatted(.dateTime.day().month(.wide).year().locale(L10n.locale))
            ),
        ]
        if !currentGame.isApp {
            facts.append(.init(label: L10n.string("ui.custom.engine"), value: Self.engineLabel(currentGame.engine)))
            facts.append(.init(
                label: L10n.string("ui.custom.graphics"),
                value: currentGame.graphics == .d3dMetal
                    ? L10n.string("ui.custom.graphics_d3dmetal")
                    : L10n.string("ui.custom.graphics_dxmt")
            ))
        }
        return facts
    }

    static func engineLabel(_ engine: LaunchEngine) -> String {
        switch engine {
        case .rosetta: L10n.string("ui.custom.engine_rosetta")
        case .linux: L10n.string("ui.custom.engine_linux")
        case .protonExperimental: L10n.string("ui.custom.engine_proton_experimental")
        case .protonGe: L10n.string("ui.custom.engine_proton_ge")
        case .arm64: L10n.string("ui.launch_settings.engine.arm64")
        }
    }

    // MARK: - Actions

    private func refreshShortcuts() {
        guard currentGame.isInstaller && !currentGame.isApp else {
            shortcuts = []
            return
        }
        let prefix = model.resolvedPrefixPath(for: currentGame)
        let engine = currentGame.engine
        Task {
            let found = await Task.detached(priority: .utility) {
                findCustomPrefixShortcuts(prefix: prefix, engine: engine)
            }.value
            if !Task.isCancelled {
                shortcuts = found
            }
        }
    }

    private func pickArtwork(isCover: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [UTType.png, UTType.jpeg, UTType.webP].compactMap { $0 }
        if panel.runModal() == .OK, let url = panel.url,
           let saved = model.setArtwork(from: url, isCover: isCover, for: currentGame) {
            cropTarget = isCover ? .cover(path: saved) : .banner(path: saved)
        }
    }

    private func pickInstalledExecutable() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowsOtherFileTypes = true
        panel.prompt = L10n.string("ui.custom.executable_select_prompt")
        if let drive = model.prefixDriveFolder(for: currentGame) {
            panel.directoryURL = drive
        }
        if let exeType = UTType(filenameExtension: "exe") {
            panel.allowedContentTypes = [exeType, .executable, .unixExecutable]
        }
        if panel.runModal() == .OK, let url = panel.url {
            model.chooseProgram(url, for: currentGame)
            shortcuts = []
        }
    }
}

/// Inline Launch Settings view embedded directly inside `CustomGameDetailView`
/// (matching `LaunchSettingsInlineView` on Steam/storefront game pages).
private struct CustomInlineLaunchSettingsView: View {
    @Bindable var model: CustomGamesModel
    let game: CustomGame

    @State private var launchArguments: String
    @State private var documentPath: String
    @State private var winePrefixPath: String
    @State private var runnerPath: String
    @State private var hasNativeVcpp = false
    @State private var isInstallingVcpp = false
    @State private var vcppError: String?

    init(model: CustomGamesModel, game: CustomGame) {
        self.model = model
        self.game = game
        _launchArguments = State(initialValue: game.launchArguments)
        _documentPath = State(initialValue: game.documentPath ?? "")
        _winePrefixPath = State(initialValue: game.winePrefixPath ?? "")
        _runnerPath = State(initialValue: game.runnerPath ?? "")
    }

    private var offersMetalFX: Bool {
        game.engine != .rosetta && (game.runnerPath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    }

    private var effectivePrefixPath: String {
        model.resolvedPrefixPath(for: game, override: winePrefixPath)
    }

    private var vcppProbeKey: String {
        "\(effectivePrefixPath)|\(game.engine)"
    }

    private func update(_ mutate: (inout CustomGame) -> Void) {
        var edited = game
        mutate(&edited)
        model.saveEdits(edited)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            argumentsCard

            if game.isApp {
                appDocumentCard
            } else {
                engineAndGraphicsCard
                displayAndMetalFXCard
                prefixAndRuntimeCard
            }
        }
        .onChange(of: game.id) { _, _ in
            launchArguments = game.launchArguments
            documentPath = game.documentPath ?? ""
            winePrefixPath = game.winePrefixPath ?? ""
            runnerPath = game.runnerPath ?? ""
        }
        .task(id: vcppProbeKey) {
            await refreshVcppStatus()
        }
    }

    private var argumentsCard: some View {
        ObeliskCard {
            ObeliskRow(title: L10n.string("ui.custom.launch_arguments")) {
                SymbolTile(name: "terminal.fill", colors: TileColors.graphite)
            } detail: {
                Text(L10n.string(game.isApp
                    ? "ui.custom.launch_arguments_app_description"
                    : "ui.custom.launch_arguments_description"))
            } accessory: {
                TextField(L10n.string("ui.custom.launch_arguments_placeholder"), text: $launchArguments)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .frame(width: 260)
                    .onSubmit { saveArguments() }
                    .onChange(of: launchArguments) { _, _ in saveArguments() }
            }
        }
    }

    private var appDocumentCard: some View {
        ObeliskCard {
            ObeliskRow(title: L10n.string("ui.custom.app_document")) {
                SymbolTile(name: "doc.fill", colors: TileColors.blue)
            } detail: {
                Text(verbatim: documentPath.isEmpty ? L10n.string("ui.custom.app_document_none") : documentPath)
                    .font(.system(size: 12, design: documentPath.isEmpty ? .default : .monospaced))
                    .lineLimit(2)
            } accessory: {
                HStack(spacing: 8) {
                    GlassCapsuleButton(title: L10n.string("ui.custom.document_choose"),
                                       identifier: "custom-inline-doc-choose", action: pickDocument)
                    if !documentPath.isEmpty {
                        GlassCapsuleButton(title: L10n.string("ui.custom.document_clear"),
                                           identifier: "custom-inline-doc-clear") {
                            documentPath = ""
                            update { $0.documentPath = nil }
                        }
                    }
                }
            }
        }
    }

    private var engineAndGraphicsCard: some View {
        ObeliskCard {
            ObeliskRow(title: L10n.string("ui.custom.engine")) {
                SymbolTile(name: "cpu", colors: TileColors.violet)
            } detail: {
                Text(model.isEngineInstalled
                    ? L10n.string("ui.custom.engine_installed", model.installedEngineVersion ?? "Voile")
                    : L10n.string("ui.custom.engine_not_installed"))
                    .foregroundStyle(model.isEngineInstalled ? Color.secondary : Color.orange)
            } accessory: {
                HStack(spacing: 10) {
                    if !model.isEngineInstalled {
                        if model.isDownloadingEngine {
                            ProgressView().controlSize(.small)
                        } else {
                            GlassCapsuleButton(title: L10n.string("ui.custom.download_engine"),
                                               identifier: "custom-inline-download-engine") {
                                Task { await model.downloadEngine() }
                            }
                        }
                    }
                    Picker(
                        L10n.string("ui.custom.engine"),
                        selection: Binding(
                            get: { game.engine },
                            set: { newEngine in
                                update {
                                    $0.engine = newEngine
                                    if newEngine == .rosetta {
                                        $0.metalfxSpatial = false
                                        $0.metalfxFramegen = false
                                    }
                                }
                            }
                        )
                    ) {
                        Text(L10n.string("ui.custom.engine_rosetta")).tag(LaunchEngine.rosetta)
                        Text(L10n.string("ui.custom.engine_linux")).tag(LaunchEngine.linux)
                        if model.offersProtonExperimental || game.engine == .protonExperimental {
                            Text(L10n.string("ui.custom.engine_proton_experimental")).tag(LaunchEngine.protonExperimental)
                        }
                        if model.offersProtonGe || game.engine == .protonGe {
                            Text(L10n.string("ui.custom.engine_proton_ge")).tag(LaunchEngine.protonGe)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
            }

            ObeliskCardDivider()

            ObeliskRow(title: L10n.string("ui.custom.graphics")) {
                SymbolTile(name: "display", colors: TileColors.blue)
            } detail: {
                Text(game.graphics == .d3dMetal
                    ? L10n.string("ui.custom.graphics_d3dmetal")
                    : L10n.string("ui.custom.graphics_dxmt"))
            } accessory: {
                Picker(
                    L10n.string("ui.custom.graphics"),
                    selection: Binding(
                        get: { game.graphics },
                        set: { newGraphics in update { $0.graphics = newGraphics } }
                    )
                ) {
                    Text(L10n.string("ui.custom.graphics_d3dmetal")).tag(LaunchGraphics.d3dMetal)
                    Text(L10n.string("ui.custom.graphics_dxmt")).tag(LaunchGraphics.dxmt)
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            ObeliskCardDivider()

            ObeliskRow(title: L10n.string("ui.custom.ray_tracing")) {
                SymbolTile(name: "rays", colors: TileColors.gold)
            } detail: {
                EmptyView()
            } accessory: {
                Toggle(
                    L10n.string("ui.custom.ray_tracing"),
                    isOn: Binding(get: { game.rayTracing }, set: { val in update { $0.rayTracing = val } })
                )
                .toggleStyle(.switch)
                .labelsHidden()
                .pointerCursor()
            }

            ObeliskCardDivider()

            ObeliskRow(title: L10n.string("ui.custom.performance_hud")) {
                SymbolTile(name: "gauge.with.dots.needle.67percent", colors: TileColors.green)
            } detail: {
                EmptyView()
            } accessory: {
                Toggle(
                    L10n.string("ui.custom.performance_hud"),
                    isOn: Binding(get: { game.performanceHud }, set: { val in update { $0.performanceHud = val } })
                )
                .toggleStyle(.switch)
                .labelsHidden()
                .pointerCursor()
            }
        }
    }

    private var displayAndMetalFXCard: some View {
        ObeliskCard {
            ObeliskRow(title: L10n.string("ui.custom.render_resolution", Int64(game.renderPercent))) {
                SymbolTile(name: "viewfinder", colors: TileColors.blue)
            } detail: {
                EmptyView()
            } accessory: {
                Slider(
                    value: Binding(
                        get: { Double(min(100, max(25, game.renderPercent))) },
                        set: { val in update { $0.renderPercent = UInt32(val) } }
                    ),
                    in: 25...100,
                    step: 5
                )
                .frame(width: 180)
            }

            if offersMetalFX {
                ObeliskCardDivider()

                ObeliskRow(title: L10n.string("ui.launch_settings.metalfx_spatial")) {
                    SymbolTile(name: "wand.and.sparkles", colors: TileColors.blue)
                } detail: {
                    Text(L10n.string("ui.launch_settings.metalfx_spatial_detail"))
                } accessory: {
                    Toggle(
                        L10n.string("ui.launch_settings.metalfx_spatial"),
                        isOn: Binding(get: { game.metalfxSpatial }, set: { val in update { $0.metalfxSpatial = val } })
                    )
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .pointerCursor()
                    .accessibilityIdentifier("custom-inline-metalfx-spatial")
                }

                if #available(macOS 26.0, *) {
                    ObeliskCardDivider()

                    ObeliskRow(title: L10n.string("ui.launch_settings.metalfx_framegen")) {
                        SymbolTile(name: "bolt.horizontal.fill", colors: TileColors.gold)
                    } detail: {
                        Text(L10n.string("ui.launch_settings.metalfx_framegen_detail"))
                    } accessory: {
                        Toggle(
                            L10n.string("ui.launch_settings.metalfx_framegen"),
                            isOn: Binding(get: { game.metalfxFramegen }, set: { val in update { $0.metalfxFramegen = val } })
                        )
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .pointerCursor()
                        .accessibilityIdentifier("custom-inline-metalfx-framegen")
                    }
                }
            }
        }
    }

    private var prefixAndRuntimeCard: some View {
        ObeliskCard {
            ObeliskRow(title: L10n.string("ui.custom.wine_prefix")) {
                SymbolTile(name: "folder.badge.gearshape", colors: TileColors.blue)
            } detail: {
                Text(verbatim: winePrefixPath.isEmpty ? L10n.string("ui.custom.wine_prefix_default") : winePrefixPath)
                    .font(.system(size: 12, design: winePrefixPath.isEmpty ? .default : .monospaced))
                    .lineLimit(1)
            } accessory: {
                HStack(spacing: 8) {
                    GlassCapsuleButton(title: L10n.string("ui.custom.wine_prefix_browse"),
                                       identifier: "custom-inline-prefix-browse", action: pickWinePrefix)
                    if !winePrefixPath.isEmpty {
                        GlassCapsuleButton(title: L10n.string("ui.custom.document_clear"),
                                           identifier: "custom-inline-prefix-clear") {
                            winePrefixPath = ""
                            update { $0.winePrefixPath = nil }
                        }
                    }
                }
            }

            ObeliskCardDivider()

            ObeliskRow(title: L10n.string("ui.custom.custom_runner")) {
                SymbolTile(name: "wrench.and.screwdriver.fill", colors: TileColors.graphite)
            } detail: {
                Text(verbatim: runnerPath.isEmpty ? L10n.string("ui.custom.custom_runner_placeholder") : runnerPath)
                    .font(.system(size: 12, design: runnerPath.isEmpty ? .default : .monospaced))
                    .lineLimit(1)
            } accessory: {
                HStack(spacing: 8) {
                    GlassCapsuleButton(title: L10n.string("ui.custom.custom_runner_browse"),
                                       identifier: "custom-inline-runner-browse", action: pickRunner)
                    if !runnerPath.isEmpty {
                        GlassCapsuleButton(title: L10n.string("ui.custom.document_clear"),
                                           identifier: "custom-inline-runner-clear") {
                            runnerPath = ""
                            update { $0.runnerPath = nil }
                        }
                    }
                }
            }

            ObeliskCardDivider()

            VStack(alignment: .leading, spacing: 6) {
                ObeliskRow(title: L10n.string("ui.custom.vcpp_title")) {
                    SymbolTile(name: "shippingbox.fill", colors: hasNativeVcpp ? TileColors.green : TileColors.blue)
                } detail: {
                    Text(hasNativeVcpp
                        ? L10n.string("ui.custom.vcpp_installed")
                        : L10n.string("ui.custom.vcpp_missing"))
                } accessory: {
                    if isInstallingVcpp {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text(L10n.string("ui.custom.vcpp_installing"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        GlassCapsuleButton(
                            title: L10n.string("ui.custom.vcpp_install_button"),
                            identifier: "custom-inline-install-vcpp",
                            action: installVcppRuntime
                        )
                    }
                }
                if let vcppError {
                    Text(vcppError)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .padding(.horizontal, 18)
                        .padding(.bottom, 10)
                }
            }
        }
    }

    private func saveArguments() {
        let trimmed = launchArguments.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed != game.launchArguments {
            update { $0.launchArguments = trimmed }
        }
    }

    private func pickDocument() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            documentPath = url.path
            update { $0.documentPath = url.path }
        }
    }

    private func pickWinePrefix() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            winePrefixPath = url.path
            update { $0.winePrefixPath = url.path }
        }
    }

    private func pickRunner() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            runnerPath = url.path
            update {
                $0.runnerPath = url.path
                $0.metalfxSpatial = false
                $0.metalfxFramegen = false
            }
        }
    }

    private func refreshVcppStatus() async {
        guard !game.isApp else { return }
        let prefix = effectivePrefixPath
        let selectedEngine = game.engine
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
        let selectedEngine = game.engine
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
}
