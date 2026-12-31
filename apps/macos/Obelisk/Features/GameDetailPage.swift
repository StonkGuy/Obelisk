import SwiftUI

extension EnvironmentValues {
    /// Set by `GameDetailPage` when the Launch Settings / News (or About)
    /// toggle replaces the storefront section's standalone heading.
    @Entry var hidesDetailSectionTitle = false
}

/// A storefront's game page: the game's wide artwork reaching under the
/// browser's glass bar, its cover overlapping the artwork's lower edge, its
/// launch row and metrics beside the cover, then what only the storefront shows.
/// Opened from the library, the page reveals itself around the cover flying
/// in: the artwork settles, then the header and the content rise.
struct GameDetailPage<Model: LibraryStorefront, HeroArtwork: View, Cover: View, Status: View, Workshop: View, Content: View>: View {
    @Bindable var model: Model
    let game: Model.Game
    let size: String?
    /// Whether a game never played says so, rather than showing no last
    /// played date and no playtime.
    let showsUnplayed: Bool
    /// Whether the Workshop pill tab is shown to the right of Launch Settings.
    let showsWorkshop: Bool
    /// Title & SF Symbol for the secondary tab beside Launch Settings (e.g.
    /// "News" on Steam, "About" on Epic / GOG / Xbox).
    let secondaryTabTitle: String
    let secondaryTabSymbol: String
    private let context: GamePageContext<HeroArtwork, Cover>
    private let status: Status
    private let workshop: Workshop
    private let content: Content
    @State private var appeared = false
    /// Active lower section tab when an installed Windows build is selected.
    @State private var detailTab: GameDetailTab = .launchSettings
    /// Inline launch settings model for the currently selected installed Windows build.
    @State private var inlineLaunchSettings: LaunchSettingsModel?
    @State private var inlineLaunchSettingsKey: String?
    /// Browsing the Versions sheet leaves the page's selection in place.
    @State private var versions: GameVersionsModel?
    @State private var versionLayout: GameVersionLayout?
    @Namespace private var versionCovers
    @State private var isCompact = false
    /// Whether the installed Windows build supports VR (or has VR enabled) and its saved mode.
    @State private var showsVRSwitch = false
    @State private var savedVRMode: LaunchVrMode = .off
    @State private var showingVRminNotes = false
    /// Post-crash diagnosis for the latest abnormal exit of this game.
    @State private var crashDiagnosis: CrashDiagnosis?
    @State private var diagnosedSessionId: String?
    /// Note shown when DLSS-to-MetalFX was automatically reverted after a rapid crash.
    @State private var dlssRevertedMessage: String?
    @State private var asking: GameAction?
    @State private var pickingInstall: GameAction?
    @Environment(\.gameTransition) private var transition
    @Environment(\.storefrontBar) private var bar
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(CompatibilityRatings.self) private var ratings: CompatibilityRatings?
    @Environment(AppModel.self) private var appModel: AppModel?

    /// The artwork's height below the bar it reaches under, as a library hero's.
    private static var heroHeight: CGFloat { ObeliskStyle.libraryHeroHeight }
    /// How much of the cover rises over the artwork.
    private static var coverOverlap: CGFloat { 150 }

    init(
        model: Model,
        game: Model.Game,
        context: GamePageContext<HeroArtwork, Cover>,
        size: String?,
        showsUnplayed: Bool = false,
        showsWorkshop: Bool = false,
        secondaryTabTitle: String = L10n.string("ui.game.about"),
        secondaryTabSymbol: String = "info.circle",
        @ViewBuilder status: () -> Status,
        @ViewBuilder workshop: () -> Workshop,
        @ViewBuilder content: () -> Content
    ) {
        self.model = model
        self.game = game
        self.context = context
        self.size = size
        self.showsUnplayed = showsUnplayed
        self.showsWorkshop = showsWorkshop
        self.secondaryTabTitle = secondaryTabTitle
        self.secondaryTabSymbol = secondaryTabSymbol
        self.status = status()
        self.workshop = workshop()
        self.content = content()
    }

    init(
        model: Model,
        game: Model.Game,
        context: GamePageContext<HeroArtwork, Cover>,
        size: String?,
        showsUnplayed: Bool = false,
        secondaryTabTitle: String = L10n.string("ui.game.about"),
        secondaryTabSymbol: String = "info.circle",
        @ViewBuilder status: () -> Status,
        @ViewBuilder content: () -> Content
    ) where Workshop == EmptyView {
        self.init(
            model: model,
            game: game,
            context: context,
            size: size,
            showsUnplayed: showsUnplayed,
            showsWorkshop: false,
            secondaryTabTitle: secondaryTabTitle,
            secondaryTabSymbol: secondaryTabSymbol,
            status: status,
            workshop: { EmptyView() },
            content: content
        )
    }

    init(
        model: Model,
        game: Model.Game,
        context: GamePageContext<HeroArtwork, Cover>,
        size: String?,
        showsUnplayed: Bool = false,
        secondaryTabTitle: String = L10n.string("ui.game.about"),
        secondaryTabSymbol: String = "info.circle",
        @ViewBuilder content: () -> Content
    ) where Status == EmptyView, Workshop == EmptyView {
        self.init(
            model: model,
            game: game,
            context: context,
            size: size,
            showsUnplayed: showsUnplayed,
            showsWorkshop: false,
            secondaryTabTitle: secondaryTabTitle,
            secondaryTabSymbol: secondaryTabSymbol,
            status: { EmptyView() },
            workshop: { EmptyView() },
            content: content
        )
    }

    private var installations: GameInstallations<Model.Store> { model.installations }
    private var name: String { game.title }

    /// Whether the page shows whole: at once, unless it opened with motion.
    private var isRevealed: Bool { appeared || transition?.source == nil }

    /// One step of the page's reveal, `delay` seconds after the cover leaves.
    private func reveal(_ delay: Double) -> Animation? {
        guard transition?.source != nil else { return nil }
        return reduceMotion ? .easeOut(duration: 0.2) : ObeliskStyle.pageAnimation(reduceMotion: false).delay(delay)
    }

    var body: some View {
        @Bindable var achievements = model.achievements
        return StorefrontScrollView {
            VStack(alignment: .leading, spacing: 0) {
                hero
                header
                details
                    .opacity(isRevealed ? 1 : 0)
                    .offset(y: isRevealed || reduceMotion ? 0 : 36)
                    .animation(reveal(0.1), value: isRevealed)
            }
        }
        // The bar's backdrop shows once the artwork scrolled under it, and the
        // game's title once its own scrolled past the bar.
        .onScrollGeometryChange(for: Bool.self, of: { $0.contentOffset.y + $0.contentInsets.top > Self.heroHeight }) { _, under in
            bar?.showsBackdrop = under
        }
        .onScrollGeometryChange(
            for: Bool.self,
            of: { $0.contentOffset.y + $0.contentInsets.top > Self.heroHeight - 40 }
        ) { _, scrolled in
            bar?.showsGameTitle = scrolled
        }
        .onGeometryChange(for: Bool.self, of: { $0.size.width < 760 }) { isCompact = $0 }
        // Hides the library beneath while the page is revealed, and leaving.
        .background {
            ObeliskPalette(colorScheme: colorScheme).background
                .opacity(isRevealed ? 1 : 0)
                .animation(reveal(0), value: isRevealed)
                .ignoresSafeArea()
        }
        .ignoresSafeArea(.container, edges: .top)
        .onAppear {
            appeared = true
            ratings?.refresh()
        }
        .sheet(isPresented: $achievements.isPresented) {
            GameAchievementsView(model: achievements, gameName: name, retry: model.reloadAchievements)
        }
        .sheet(item: $versions) { GameVersionsSheet(model: $0, gameName: name) }
        .sheet(isPresented: $showingVRminNotes) {
            if let vr = appModel?.vr, let release = vr.latestVRminRelease {
                VRminReleaseNotesSheet(
                    release: release,
                    device: vr.detectedQuestDevice,
                    canUpdate: vr.isVRminUpdateAvailable && vr.canUpdateDetectedQuest,
                    isUpdating: vr.isUpdatingVRmin,
                    onUpdate: {
                        showingVRminNotes = false
                        vr.installLatestVRmin()
                    }
                )
            }
        }
        .task(id: selectedWindowsReceiptKey) {
            syncInlineLaunchSettingsModel()
            await loadVRModeState()
        }
        .onChange(of: game.id) { _, _ in
            detailTab = selectedWindowsReceipt != nil ? .launchSettings : .storefront
            crashDiagnosis = nil
            diagnosedSessionId = nil
            dlssRevertedMessage = nil
        }
        .task(id: abnormalExitSessionId) {
            await handleAbnormalExitIfNeeded()
        }
        .onChange(of: inlineLaunchSettings?.settings?.vrMode) { _, mode in
            if let mode {
                savedVRMode = mode
            }
        }
        .forceQuitConfirmation(name, for: asking ?? .none, asking: $asking)
        .installDestinationPicker(name, picking: $pickingInstall, gamesFolder: appModel?.gamesFolder)
        .onGamepadCommand(
            priority: 10,
            hints: .gameDetail(
                hasVR: selectedWindowsReceipt != nil && (showsVRSwitch || savedVRMode != .off),
                isCustom: false
            )
        ) { command in
            switch command {
            case .confirm:
                if let action = installations.selectedAction, action.isAvailable {
                    action.run(asking: $asking, pickingInstall: $pickingInstall, gamesFolder: appModel?.gamesFolder)
                }
                return true
            case .secondary:
                if let receipt = selectedWindowsReceipt,
                   showsVRSwitch || savedVRMode != .off,
                   installations.selectedAction?.isAvailable == true {
                    applyVRSwitch(!willLaunchInVR, for: receipt)
                    return true
                }
                return false
            case .tertiary:
                let tabs = availableDetailTabs
                if tabs.count > 1, let index = tabs.firstIndex(of: effectiveDetailTab) {
                    let next = tabs[(index + 1) % tabs.count]
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                        detailTab = next
                    }
                    return true
                }
                return false
            case .cancel:
                withAnimation(ObeliskStyle.pageAnimation(reduceMotion: reduceMotion)) {
                    if appModel?.homeGame != nil {
                        appModel?.closeHomeGame()
                    } else {
                        model.closeGame()
                    }
                }
                return true
            default:
                return false
            }
        }
    }

    private var selectedWindowsReceipt: InstallationReceipt<Model.Store.GameID>? {
        guard let receipt = installations.selectedReceipt, receipt.platform == .windows else { return nil }
        return receipt
    }

    private var availableDetailTabs: [GameDetailTab] {
        var tabs: [GameDetailTab] = []
        if selectedWindowsReceipt != nil {
            tabs.append(.launchSettings)
        }
        if showsWorkshop {
            tabs.append(.workshop)
        }
        tabs.append(.storefront)
        return tabs
    }

    private var effectiveDetailTab: GameDetailTab {
        if availableDetailTabs.contains(detailTab) {
            return detailTab
        }
        return selectedWindowsReceipt != nil ? .launchSettings : .storefront
    }

    private var selectedWindowsReceiptKey: String {
        guard let receipt = selectedWindowsReceipt else { return "" }
        return "\(receipt.id)|\(receipt.directory)"
    }

    private func syncInlineLaunchSettingsModel() {
        guard let receipt = selectedWindowsReceipt else {
            inlineLaunchSettings = nil
            inlineLaunchSettingsKey = nil
            return
        }
        let key = "\(receipt.id)|\(receipt.directory)"
        guard inlineLaunchSettingsKey != key || inlineLaunchSettings == nil else { return }
        inlineLaunchSettingsKey = key
        inlineLaunchSettings = LaunchSettingsModel(
            load: { [installations] in try await installations.launchSettings(receipt) },
            save: { [installations] in
                try await installations.setLaunchSettings(receipt, choices: $0)
            }
        )
    }

    private func showVersions() {
        versions = GameVersionsModel(store: model, game: game)
    }

    /// The game's other installations on either platform, beside the cover.
    @ViewBuilder
    private func versionShelf(_ versions: ShownVersions<Model.Store>?) -> some View {
        if let versions, versions.showsShelf {
            GameVersionShelf(others: versions.others, namespace: versionCovers,
                             versionName: model.versionName,
                             cover: context.cover, isLocked: installations.activeTransferGame == versions.game,
                             choose: { installations.chooseVersion($0.version, platform: $0.platform) },
                             addVersion: { showVersions() })
                .padding(.bottom, 14)
                .opacity(isRevealed ? 1 : 0)
                .animation(reveal(0.1), value: isRevealed)
        }
    }

    private var hero: some View {
        HeroBackdrop {
            context.heroArtwork
                // The artwork settles from a little closer as it sharpens.
                .scaleEffect(isRevealed || reduceMotion ? 1 : 1.08)
                .blur(radius: isRevealed || reduceMotion ? 0 : 16)
                .opacity(isRevealed ? 1 : 0)
                .animation(reveal(0), value: isRevealed)
        }
        .heroFrame()
    }

    /// The cover overlapping the artwork, then its launch row and metrics
    /// beside it, below the artwork.
    private var header: some View {
        let versions = ShownVersions(installations, previous: versionLayout)
        let switchesCover = versions?.layout.exchangesCover(with: versionLayout, reduceMotion: reduceMotion) == true
        let versionsAction: (() -> Void)? = versions.map { _ in { showVersions() } }
        return HStack(alignment: .top, spacing: isCompact ? 20 : 28) {
            coverView(version: versions?.coverVersion, installation: versions?.layout.main)
                .zIndex(1)
            VStack(alignment: .leading, spacing: 0) {
                // Leave room for the game's other installations over the artwork.
                Color.clear.frame(height: Self.coverOverlap)
                    .overlay(alignment: .bottomLeading) { versionShelf(versions) }
                GameLaunchRow(metrics: metrics, note: note) {
                    GamePageAction(model: model, game: game)
                    if let receipt = installations.selectedReceipt,
                       receipt.platform == .windows,
                       showsVRSwitch || savedVRMode != .off {
                        GameVRModeSwitch(
                            willLaunchInVR: willLaunchInVR,
                            isLocked: installations.selectedAction?.isAvailable != true,
                            desktopHelp: desktopModeHelp,
                            vrHelp: vrModeHelp
                        ) { enableVR in
                            applyVRSwitch(enableVR, for: receipt)
                        }
                    }
                    if let id = Model.Store.storeGameID(game.id) {
                        GameReportButton(
                            subject: .game(
                                store: Model.Store.storefront,
                                id: id,
                                name: name,
                                installDirectory: installations.selectedReceipt?.directory
                            ),
                            gameName: name
                        )
                    }
                    if let receipt = installations.selectedReceipt {
                        GameManagementButton(
                            gameName: name,
                            canVerify: installations.canVerifySelectedGame,
                            canRemove: installations.canUninstallSelectedGame,
                            verify: { installations.verify(receipt) },
                            remove: { installations.uninstall(receipt) },
                            directory: receipt.directory,
                            versions: versionsAction
                        )
                        .id(receipt.id + receipt.directory)
                    } else if let incomplete = installations.selectedIncompleteReceipt {
                        GameManagementButton(
                            gameName: name,
                            canVerify: false,
                            canRemove: installations.canDiscardSelectedGame,
                            verify: nil,
                            remove: { installations.discard(incomplete) },
                            directory: incomplete.directory,
                            removal: .download
                        )
                        .id(incomplete.id + incomplete.directory)
                    } else if versions?.hasOffer == true {
                        StorefrontGlassButton(systemName: "gearshape.fill", size: 15,
                                              label: L10n.string("ui.game.download_settings_named", name),
                                              help: L10n.string("ui.game.download_settings"),
                                              identifier: "game-download-settings") { showVersions() }
                    }
                    if let vr = appModel?.vr,
                       installations.selectedReceipt?.platform == .windows,
                       showsVRSwitch || savedVRMode != .off,
                       vr.shouldShowVRminUpdateBanner {
                        GameVRminUpdatePill(vr: vr) {
                            showingVRminNotes = true
                        }
                    }
                }
                .padding(.top, 18)
                .animation(nil, value: versions?.layout.main)
                .opacity(isRevealed ? 1 : 0)
                .offset(y: isRevealed || reduceMotion ? 0 : 24)
                .animation(reveal(0.07), value: isRevealed)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .animation(switchesCover ? ObeliskStyle.selectionAnimation : nil, value: versions?.layout.main)
        .onChange(of: versions?.layout, initial: true) { _, layout in versionLayout = layout }
        .padding(.horizontal, ObeliskStyle.contentPadding)
        .padding(.top, -Self.coverOverlap)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The cover, naming `version` when the page shows several.
    private func coverView(version coverVersion: GameVersion?, installation: String?) -> some View {
        let shape = RoundedRectangle(cornerRadius: ObeliskStyle.coverCornerRadius, style: .continuous)
        // A cover flown from the library shows whole all along; one opened
        // from the hero rises into place with the header.
        let flies = transition?.source == .cover && !reduceMotion
        let shown = isRevealed || flies
        return Color.clear
            .aspectRatio(ObeliskStyle.coverAspectRatio, contentMode: .fit)
            .overlay { context.cover }
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(.white.opacity(colorScheme == .dark ? 0.12 : 0.3), lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .overlay(alignment: .bottom) {
                if let coverVersion {
                    GameVersionBadge(version: coverVersion)
                        .padding(10)
                }
            }
            .modifier(VersionCoverMatch(installation: installation, namespace: versionCovers))
            .modifier(GameCoverMatch(game: AnyHashable(game.id), isPage: true))
            .frame(width: isCompact ? 150 : 190)
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.5 : 0.3), radius: 24, y: 14)
            .opacity(shown ? 1 : 0)
            .scaleEffect(shown || reduceMotion ? 1 : 0.9, anchor: .bottom)
            .offset(y: shown || reduceMotion ? 0 : 30)
            .animation(flies ? nil : reveal(0.03), value: shown)
            // The page's heading: the artwork shows no name.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(name)
            .accessibilityAddTraits(.isHeader)
    }

    private var lastPlayed: String? {
        let date = model.library.lastPlayed(of: game)
        return showsUnplayed ? GameFormatting.lastPlayed(date) : date.map(GameFormatting.lastPlayed)
    }

    private var playtime: String? {
        let playtime = model.library.playtime(of: game)
        return showsUnplayed ? GameFormatting.playtime(playtime ?? .zero) : playtime.map(GameFormatting.playtime)
    }

    /// Obelisk's note on the game, in Obelisk's language.
    private var note: String? {
        gameNote(storefront: Model.Store.storefront, id: Model.Store.name(game.id), language: L10n.languageCode)
    }

    private var compatibility: GameCompatibilityButton? {
        guard let ratings, let id = Model.Store.storeGameID(game.id),
              let selection = installations.shownSelection() else { return nil }
        // Obelisk FX is specifically tuned for VRChat; upstream compatibility reports do not apply.
        if Model.Store.storefront == .steam && id == "438100" { return nil }
        let ratedGame = RatedGame(store: Model.Store.storefront, id: id, platform: selection.platform)
        return GameCompatibilityButton(game: ratedGame, name: name, ratings: ratings,
                                       installation: installations.ratingInstallation(for: game.id))
    }

    private var metrics: GameMetrics {
        GameMetrics(
            isInstalled: installations.selectedReceipt != nil,
            size: size,
            lastPlayed: lastPlayed,
            playtime: playtime,
            cloud: installations.cloudIndicator.map {
                CloudIndicatorButton(presentation: $0, canSync: installations.canSyncCloud, sync: model.syncCloud)
            },
            achievements: model.achievements,
            compatibility: compatibility
        )
    }

    /// Notices, then either the Launch Settings / News (or About) toggle for
    /// installed Windows builds or the storefront's section on its own.
    private var details: some View {
        VStack(alignment: .leading, spacing: 26) {
            StorefrontWarningBanner(message: $model.storageWarning)
            if let reverted = dlssRevertedMessage {
                CrashDiagnosisBanner(
                    title: L10n.string("ui.launch.dlss_reverted.title"),
                    summary: reverted,
                    suggestion: nil,
                    onDismiss: { dlssRevertedMessage = nil }
                )
            }
            if let diagnosis = crashDiagnosis {
                CrashDiagnosisBanner(
                    title: diagnosis.title,
                    summary: diagnosis.summary,
                    suggestion: diagnosis.suggestion,
                    onDismiss: { crashDiagnosis = nil }
                )
            }
            if let message = model.gameSessionMessage {
                Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            status
            if availableDetailTabs.count > 1 {
                VStack(alignment: .leading, spacing: 20) {
                    GameDetailSectionSwitch(
                        selection: Binding(
                            get: { effectiveDetailTab },
                            set: { detailTab = $0 }
                        ),
                        showsLaunchSettings: selectedWindowsReceipt != nil,
                        showsWorkshop: showsWorkshop,
                        secondaryTitle: secondaryTabTitle,
                        secondarySymbol: secondaryTabSymbol
                    )
                    switch effectiveDetailTab {
                    case .launchSettings:
                        if let launchSettingsModel = inlineLaunchSettings {
                            LaunchSettingsInlineView(
                                model: launchSettingsModel,
                                installDirectory: selectedWindowsReceipt?.directory,
                                isLaunchingInVR: willLaunchInVR
                            )
                        }
                    case .workshop:
                        workshop
                    case .storefront:
                        content
                            .environment(\.hidesDetailSectionTitle, true)
                    }
                }
            } else {
                content
            }
        }
        .padding(.horizontal, ObeliskStyle.contentPadding)
        .padding(.top, 34)
        .padding(.bottom, 40)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var vrStreamRunning: Bool {
        appModel?.vr.isRunning ?? false
    }

    private var willLaunchInVR: Bool {
        savedVRMode != .off && (vrStreamRunning || savedVRMode != .auto)
    }

    private var desktopModeHelp: String {
        if savedVRMode == .auto && !vrStreamRunning {
            return L10n.string("ui.game.vr_switch.desktop_auto_stopped_help")
        }
        return L10n.string("ui.game.vr_switch.desktop_help")
    }

    private var vrModeHelp: String {
        if willLaunchInVR {
            return L10n.string("ui.game.vr_switch.vr_active_help")
        }
        return L10n.string("ui.game.vr_switch.vr_help")
    }

    private func loadVRModeState() async {
        guard let receipt = installations.selectedReceipt, receipt.platform == .windows else {
            showsVRSwitch = false
            savedVRMode = .off
            return
        }
        let directory = receipt.directory
        let isVR = await Task.detached(priority: .utility) {
            detectGameVr(installPath: directory).isVr
        }.value
        let settings = try? await installations.launchSettings(receipt)
        guard !Task.isCancelled else { return }
        showsVRSwitch = isVR
        savedVRMode = settings?.vrMode ?? .off
    }

    private var abnormalExitSessionId: String? {
        guard let exit = installations.sessions.lastAbnormalExit, exit.game == game.id else { return nil }
        return exit.sessionId
    }

    private func handleAbnormalExitIfNeeded() async {
        guard let exit = installations.sessions.lastAbnormalExit,
              exit.game == game.id,
              diagnosedSessionId != exit.sessionId else { return }
        diagnosedSessionId = exit.sessionId

        if let storeId = Model.Store.storeGameID(game.id) {
            let locations = ObeliskLocations.live
            let subject = DiagnosticsSubject.game(storefront: Model.Store.storefront, id: storeId)
            let diagnosis = await Task.detached(priority: .utility) {
                diagnoseGameCrash(locations: locations, subject: subject)
            }.value
            if !Task.isCancelled {
                crashDiagnosis = diagnosis
            }
        }

        // Auto-revert DLSS-to-MetalFX if a crash was diagnosed within 180 seconds of launch.
        if crashDiagnosis != nil, exit.durationSeconds <= 180, let receipt = selectedWindowsReceipt {
            if let current = try? await installations.launchSettings(receipt),
               current.dlssMetalfx {
                if let inlineLaunchSettings, inlineLaunchSettings.settings != nil {
                    inlineLaunchSettings.choose { $0.dlssMetalfx = false }
                } else {
                    var choices = current.choices
                    choices.dlssMetalfx = false
                    _ = try? await installations.setLaunchSettings(receipt, choices: choices)
                }
                if !Task.isCancelled {
                    dlssRevertedMessage = L10n.string("ui.launch.dlss_reverted.message")
                }
            }
        }
    }

    private func applyVRSwitch(_ enableVR: Bool, for receipt: InstallationReceipt<Model.Store.GameID>) {
        if enableVR {
            appModel?.vr.ensureRunning()
        }
        let targetMode: LaunchVrMode = enableVR ? (savedVRMode == .off ? .auto : savedVRMode) : .off
        savedVRMode = targetMode
        if let inlineLaunchSettings, inlineLaunchSettings.settings != nil {
            inlineLaunchSettings.choose { $0.vrMode = targetMode == .off ? nil : targetMode }
            return
        }
        Task {
            guard let current = try? await installations.launchSettings(receipt) else { return }
            var choices = current.choices
            choices.vrMode = targetMode
            if let updated = try? await installations.setLaunchSettings(receipt, choices: choices) {
                savedVRMode = updated.vrMode
            }
        }
    }
}

/// The game's Game action. It reads the action in its own body, and its button
/// the progress, so neither redraws the page.
struct GamePageAction<Model: LibraryStorefront>: View {
    let model: Model
    let game: Model.Game
    @State private var launchOptions: [StoreLaunchOption] = []

    private var installations: GameInstallations<Model.Store> { model.installations }

    private var launchOptionsReceiptKey: String {
        guard let receipt = installations.selectedReceipt else { return "" }
        return "\(receipt.id)|\(receipt.directory)"
    }

    var body: some View {
        Group {
            if let action = installations.selectedAction {
                GameActionButton(action: action, gameName: game.title, subtitle: subtitle(for: action),
                                 buildMenu: buildMenu(for: action),
                                 launchOptionsMenu: launchOptionsMenu(for: action))
            }
        }
        .task(id: launchOptionsReceiptKey) {
            guard let receipt = installations.selectedReceipt else {
                launchOptions = []
                return
            }
            let options = await installations.launchOptions(receipt)
            if !Task.isCancelled {
                launchOptions = options
            }
        }
    }

    /// An installation on another platform or branch leaves Download's menu available.
    func buildMenu(for action: GameAction) -> GameBuildMenu? {
        guard action.build != nil, let choice = installations.downloadBuildChoice else { return nil }
        return GameBuildMenu(choice: choice, choose: installations.chooseBuild, versionName: versionName)
    }

    /// Alternate publisher launch options (e.g. Configure / DX9 / DX11) on Play.
    func launchOptionsMenu(for action: GameAction) -> GameLaunchOptionsMenu? {
        guard action.kind == .launch, launchOptions.count > 1,
              let receipt = installations.selectedReceipt else { return nil }
        return GameLaunchOptionsMenu(options: launchOptions, isAvailable: action.isAvailable) { optionIndex in
            installations.launch(receipt, optionIndex: optionIndex)
        }
    }

    private func versionName(for platform: GamePlatform) -> String? {
        let version = installations.shownVersion(of: game.id, platform: platform)
        return model.versionName(for: version, platform: platform)
    }

    func subtitle(for action: GameAction) -> String? {
        action.build.map { $0.label(detail: versionName(for: $0)) }
    }
}

/// Reports a game's failed or cancelled Transfer, or another game's operation
/// holding the storefront.
struct GameOperationStatus<Store: InstallationStorefront>: View {
    let installations: GameInstallations<Store>
    let game: Store.GameID

    var body: some View {
        if let message {
            Text(message).font(.system(size: 12)).foregroundStyle(.secondary)
        }
    }

    private var message: String? {
        if let transfer = installations.transfer(for: game), transfer.state == .failed || transfer.state == .cancelled {
            return transfer.message.isEmpty ? transfer.activityTitle : L10n.message(transfer.message)
        }
        // Another game's operation matters only when it keeps this one waiting.
        if let activeGame = installations.activeTransferGame ?? installations.launchGame, activeGame != game,
           installations.selectedAction?.isAvailable != true {
            return L10n.string(Store.otherGameOperation)
        }
        return nil
    }
}

/// A titled section of a game's page.
struct GamePageSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title)
                .font(.system(size: 22, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            content
        }
    }
}

/// A game page's card: a rounded surface, concentric with the covers.
struct GamePageCard: ViewModifier {
    let padding: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    init(padding: CGFloat = 18) {
        self.padding = padding
    }

    func body(content: Content) -> some View {
        let palette = ObeliskPalette(colorScheme: colorScheme)
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.surface, in: shape)
            .overlay { shape.strokeBorder(palette.border, lineWidth: 1).allowsHitTesting(false) }
    }
}
/// Dismissible diagnostic banner shown on a game's page after an abnormal exit.
private struct CrashDiagnosisBanner: View {
    let title: String
    let summary: String
    let suggestion: String?
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(summary)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let suggestion, !suggestion.isEmpty {
                    Text(suggestion)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary.opacity(0.85))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 8)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(6)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.string("ui.common.close"))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.orange.opacity(0.32), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }
}
