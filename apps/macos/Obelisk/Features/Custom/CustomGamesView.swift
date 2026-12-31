import SwiftUI

/// Custom games section: manages and launches the games and applications
/// added by hand, styled consistently with storefront libraries (hero banner,
/// filter & sort controls, matched cover transitions, and gamepad support).
struct CustomGamesView: View {
    @Bindable var model: CustomGamesModel
    @Namespace private var namespace
    @State private var bar = StorefrontBarState()
    @State private var source: GameOpeningSource?
    @State private var libraryScroll = LibraryScrollMemory()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var title: String { LibrarySection.custom.title }

    var body: some View {
        ZStack {
            if let selectedGame = model.selectedGame {
                CustomGameDetailView(model: model, game: selectedGame)
                    .id(selectedGame.id)
                    .zIndex(1)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            } else {
                CustomLibraryPage(
                    model: model,
                    scrollMemory: libraryScroll,
                    open: open,
                    add: { model.isAddingGame = true }
                )
                .transition(.asymmetric(insertion: .identity,
                                        removal: .opacity.combined(with: .scale(scale: reduceMotion ? 1 : 0.94))))
            }
        }
        .overlay(alignment: .top) {
            LibraryGlassBar(
                searchText: $model.searchText,
                searchLabel: L10n.string("ui.search.store_library", title),
                showsBackdrop: bar.showsBackdrop,
                game: model.selectedGame.map { game in
                    LibraryGlassBar.GameBar(
                        title: game.title,
                        libraryTitle: title,
                        showsTitle: bar.showsGameTitle,
                        back: back
                    )
                }
            ) {
                if model.selectedGame == nil {
                    StorefrontGlassButton(
                        systemName: "plus",
                        label: L10n.string("ui.custom.add_game"),
                        identifier: "custom-games-add-bar",
                        action: { model.isAddingGame = true }
                    )
                }
            }
        }
        .environment(\.storefrontBar, bar)
        .environment(\.gameTransition, GameTransition(namespace: namespace, source: source))
        .ignoresSafeArea(.container, edges: .top)
        .customGamePresentations(model)
    }

    private func open(_ game: CustomGame, from source: GameOpeningSource?) {
        self.source = source
        withAnimation(ObeliskStyle.pageAnimation(reduceMotion: reduceMotion)) {
            model.selectedGame = game
        }
    }

    private func back() {
        withAnimation(ObeliskStyle.pageAnimation(reduceMotion: reduceMotion)) {
            model.selectedGame = nil
        }
    }
}

/// The Custom library page: featured hero banner, header with filter pills and
/// sort menu, adaptive cover grid, and full gamepad navigation.
private struct CustomLibraryPage: View {
    @Bindable var model: CustomGamesModel
    let scrollMemory: LibraryScrollMemory
    let open: (CustomGame, GameOpeningSource) -> Void
    let add: () -> Void
    @State private var position: ScrollPosition
    @State private var gridWidth: CGFloat = 0
    @State private var asking: GameAction?
    @State private var pickingInstall: GameAction?
    @State private var actionTitle = ""
    @Environment(AppModel.self) private var appModel: AppModel?
    @Environment(GamepadNavigator.self) private var gamepad: GamepadNavigator?
    @Environment(\.storefrontBar) private var bar

    private static var columns: [GridItem] {
        [GridItem(.adaptive(minimum: 160, maximum: 220), spacing: 16, alignment: .top)]
    }

    init(model: CustomGamesModel, scrollMemory: LibraryScrollMemory,
         open: @escaping (CustomGame, GameOpeningSource) -> Void, add: @escaping () -> Void) {
        self.model = model
        self.scrollMemory = scrollMemory
        self.open = open
        self.add = add
        let offset = scrollMemory.offset
        _position = State(initialValue: offset > 0 ? ScrollPosition(y: offset) : ScrollPosition())
    }

    private var storeTitle: String { LibrarySection.custom.title }

    var body: some View {
        let hero = model.hero
        let shown = model.sortedGames
        let backdropOffset = hero == nil ? 0 : ObeliskStyle.libraryHeroHeight
        return ScrollViewReader { proxy in
            StorefrontScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let hero {
                        LibraryHero(
                            title: hero.title,
                            details: [
                                hero.lastPlayed.map { .init(symbol: "calendar", text: GameFormatting.lastPlayed($0)) },
                                hero.playtimeDuration.map { .init(symbol: "clock", text: GameFormatting.playtime($0)) },
                            ].compactMap { $0 },
                            action: model.gameAction(for: hero, place: .library),
                            open: { open(hero, .hero) }
                        ) {
                            CustomGameBannerView(game: hero)
                        } logo: {
                            CustomGameLogoView(game: hero)
                        }
                    }

                    VStack(alignment: .leading, spacing: 22) {
                        header(count: shown.count)
                        content(shown)
                    }
                    .padding(.horizontal, ObeliskStyle.contentPadding)
                    .padding(.top, hero == nil ? 12 : 30)
                    .padding(.bottom, 36)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .scrollPosition($position)
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }) { _, offset in
                scrollMemory.offset = offset
            }
            .onScrollGeometryChange(for: Bool.self, of: { $0.contentOffset.y + $0.contentInsets.top > backdropOffset }) { _, under in
                bar?.showsBackdrop = under
                bar?.showsGameTitle = false
            }
            .ignoresSafeArea(.container, edges: .top)
            .forceQuitConfirmation(actionTitle, for: asking ?? .none, asking: $asking)
            .installDestinationPicker(actionTitle, picking: $pickingInstall, gamesFolder: appModel?.gamesFolder)
            .onGamepadCommand(hints: .library(canAdd: true)) { command in
                handleGamepad(command, games: shown, proxy: proxy)
            }
        }
    }

    private func header(count: Int) -> some View {
        let title = VStack(alignment: .leading, spacing: 3) {
            Text(storeTitle)
                .font(.system(size: 22, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            if !model.games.isEmpty {
                Text(LibrarySection.custom.gameCount(count))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .fixedSize()
        let filters = LibraryFilterPicker(
            storeTitle: storeTitle,
            filters: StorefrontLibraryFilter.allCases,
            selection: $model.filter
        )
        let sortButton = LibrarySortButton(
            storeTitle: storeTitle,
            sorts: CustomGamesModel.sorts,
            selection: $model.sort
        )
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                title
                Spacer(minLength: 16)
                if !model.games.isEmpty {
                    filters
                    sortButton
                }
            }
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    title
                    Spacer(minLength: 16)
                    if !model.games.isEmpty {
                        sortButton
                    }
                }
                if !model.games.isEmpty {
                    filters
                }
            }
        }
    }

    @ViewBuilder
    private func content(_ shown: [CustomGame]) -> some View {
        if model.games.isEmpty {
            VStack(spacing: 16) {
                SymbolTile(name: "gamecontroller", colors: TileColors.violet, size: 56)
                Text(L10n.string("ui.custom.empty_title"))
                    .font(.system(size: 17, weight: .bold))
                Text(L10n.string("ui.custom.empty_description"))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                    .fixedSize(horizontal: false, vertical: true)
                AccentCapsuleButton(
                    title: L10n.string("ui.custom.add_game"),
                    systemImage: "plus",
                    size: .large,
                    identifier: "custom-games-add-empty",
                    action: add
                )
                .padding(.top, 4)
            }
            .frame(maxWidth: .infinity, minHeight: 320)
        } else if shown.isEmpty {
            StorefrontEmptyLibrary(searchText: $model.searchText, filter: $model.filter, stores: [], refresh: {})
        } else {
            LazyVGrid(columns: Self.columns, alignment: .leading, spacing: 18) {
                ForEach(shown) { game in
                    gameCard(game)
                        .id(AnyHashable(game.id))
                }
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { gridWidth = $0 }
        }
    }

    private func gameCard(_ game: CustomGame) -> some View {
        LibraryCoverCard(
            title: game.title,
            accessibilityLabel: L10n.string("ui.library.game_accessibility", game.title,
                                            GameFormatting.lastPlayed(game.lastPlayed)),
            help: [game.title, game.playtimeDuration.map(GameFormatting.playtime)]
                .compactMap { $0 }
                .joined(separator: " · "),
            action: model.gameAction(for: game, place: .library),
            matchID: AnyHashable(game.id),
            open: { open(game, .cover) }
        ) {
            CustomGameCoverView(game: game)
        }
        .contextMenu {
            let action = model.menuAction(for: game)
            Button(action: action.perform) {
                Label(action.title, systemImage: menuSymbol(action.kind))
            }
            .disabled(!action.isAvailable)
            Divider()
            Button {
                model.settingsGame = game
            } label: {
                Label(L10n.string("ui.custom.launch_settings_title"), systemImage: "slider.horizontal.3")
            }
            Button {
                model.editingGame = game
            } label: {
                Label(L10n.string("ui.custom.edit_game"), systemImage: "pencil")
            }
            Button {
                NSWorkspace.shared.selectFile(game.executablePath, inFileViewerRootedAtPath: "")
            } label: {
                Label(L10n.string("ui.custom.show_in_finder"), systemImage: "folder")
            }
            Divider()
            Button(role: .destructive) {
                model.gamePendingRemoval = game
            } label: {
                Label(L10n.string("ui.custom.remove_game"), systemImage: "trash")
            }
        }
    }

    private func handleGamepad(_ command: GamepadCommand, games: [CustomGame], proxy: ScrollViewProxy) -> Bool {
        switch command {
        case .move(let direction):
            guard !games.isEmpty else { return false }
            let current = games.firstIndex { AnyHashable($0.id) == gamepad?.focusedID }
            let cols = GamepadGridMath.columns(containerWidth: gridWidth)
            guard let next = GamepadGridMath.nextIndex(current: current, count: games.count,
                                                       columns: cols, direction: direction) else {
                return false
            }
            let targetID = AnyHashable(games[next].id)
            gamepad?.focusedID = targetID
            withAnimation(.easeOut(duration: 0.16)) {
                proxy.scrollTo(targetID, anchor: .center)
            }
            return true
        case .confirm:
            if games.isEmpty && model.games.isEmpty {
                add()
                return true
            }
            guard !games.isEmpty else { return false }
            let target = games.first { AnyHashable($0.id) == gamepad?.focusedID } ?? games[0]
            gamepad?.focusedID = AnyHashable(target.id)
            open(target, .cover)
            return true
        case .secondary:
            guard !games.isEmpty else { return false }
            let target = games.first { AnyHashable($0.id) == gamepad?.focusedID } ?? games[0]
            gamepad?.focusedID = AnyHashable(target.id)
            let action = model.gameAction(for: target, place: .library)
            guard action.isAvailable else { return true }
            actionTitle = target.title
            action.run(asking: $asking, pickingInstall: $pickingInstall, gamesFolder: appModel?.gamesFolder)
            return true
        case .tertiary:
            add()
            return true
        case .cancel:
            if !model.searchText.isEmpty {
                model.searchText = ""
                return true
            }
            if model.filter != .all {
                model.filter = .all
                return true
            }
            return false
        default:
            return false
        }
    }

    private func menuSymbol(_ kind: GameAction.Kind) -> String {
        switch kind {
        case .launch: "play.fill"
        case .running: "stop.fill"
        default: "hourglass"
        }
    }
}

extension View {
    /// What a game added by hand's page and cards present, wherever its page
    /// shows: the Custom section or Home.
    func customGamePresentations(_ model: CustomGamesModel) -> some View {
        modifier(CustomGamePresentations(model: model))
    }
}

private struct CustomGamePresentations: ViewModifier {
    @Bindable var model: CustomGamesModel

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $model.isAddingGame) {
                AddCustomGameSheet(model: model, editingGame: nil)
            }
            .sheet(item: $model.editingGame) { game in
                AddCustomGameSheet(model: model, editingGame: game)
            }
            .sheet(item: $model.settingsGame) { game in
                CustomLaunchSettingsSheet(model: model, game: game)
            }
            .errorAlert(L10n.string("ui.custom.launch_failed"), message: $model.launchFailure)
            .confirmationDialog(
                model.gamePendingRemoval.map { L10n.string("ui.custom.remove_confirm_title", $0.title) } ?? "",
                isPresented: Binding(
                    get: { model.gamePendingRemoval != nil },
                    set: { if !$0 { model.gamePendingRemoval = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let game = model.gamePendingRemoval {
                    Button(L10n.string("ui.custom.remove_confirm_action"), role: .destructive) {
                        model.removeGame(game)
                        model.gamePendingRemoval = nil
                    }
                }
                Button(L10n.string("ui.common.cancel"), role: .cancel) {
                    model.gamePendingRemoval = nil
                }
            } message: {
                if let game = model.gamePendingRemoval {
                    Text(model.removalMessage(for: game))
                }
            }
    }
}
