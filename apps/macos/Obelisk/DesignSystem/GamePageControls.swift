import AppKit
import SwiftUI

/// What a game's management menu deletes: its installation, or the files of
/// a download that stopped before it was installed.
enum GameRemoval {
    case uninstall, download

    /// The menu item and the confirmation's button.
    var action: String {
        L10n.string(self == .uninstall ? "ui.game.uninstall" : "ui.game.delete_download")
    }

    func confirmation(_ gameName: String) -> String {
        L10n.string(self == .uninstall ? "ui.game.uninstall_title" : "ui.game.delete_download_title", gameName)
    }

    var message: String {
        L10n.string(self == .uninstall ? "ui.game.uninstall_message" : "ui.game.delete_download_message")
    }
}

struct GameManagementButton: View {
    let gameName: String
    let canVerify: Bool
    let canRemove: Bool
    /// Verifies the installed game's files, repairing or updating them; nil
    /// for a download that stopped first.
    let verify: (() -> Void)?
    let remove: () -> Void
    /// The game's directory, revealed in Finder from the menu.
    let directory: String
    var removal = GameRemoval.uninstall
    /// Opens the Versions sheet of the build; nil for a storefront that
    /// offers its current version alone.
    var versions: (() -> Void)?
    /// Opens a Windows build's launch settings; nil for a Mac build.
    var launchSettings: (() -> Void)?
    @State private var confirmsRemoval = false

    /// The menu opens while either of its actions may start, and whenever a
    /// Windows build's launch settings may change.
    private var isAvailable: Bool { canVerify || canRemove || launchSettings != nil }

    var body: some View {
        Menu {
            if let launchSettings {
                Button(L10n.string("ui.launch_settings.title"), systemImage: "slider.horizontal.3",
                       action: launchSettings)
                Divider()
            }
            if let versions {
                Button(L10n.string("ui.game.versions_menu"), systemImage: "square.stack.3d.up", action: versions)
                Divider()
            }
            Button(L10n.string("ui.game.show_files"), systemImage: "folder") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: directory)
            }
            if let verify {
                Button(L10n.string("ui.game.verify_files"), systemImage: "checkmark.shield", action: verify)
                    .disabled(!canVerify)
            }
            Divider()
            Button(removal.action, systemImage: "trash", role: .destructive) {
                confirmsRemoval = true
            }
            .disabled(!canRemove)
        } label: {
            StorefrontGlassIcon(systemName: "gearshape.fill", size: 15)
                .foregroundStyle(.primary)
        }
        .menuStyle(.button)
        .obeliskButtonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!isAvailable)
        .accessibilityLabel(L10n.string("ui.game.manage_named", gameName))
        .accessibilityIdentifier("game-management-menu")
        .help(L10n.string("ui.game.manage"))
        .removalConfirmation(removal, gameName, isPresented: $confirmsRemoval, canRemove: canRemove,
                             remove: remove)
    }
}

/// The trailing part of the page's split button. Choosing a build only
/// changes what the page shows. The main button starts the action.
struct GameBuildMenu: View {
    let choice: GameBuildChoice
    let choose: @MainActor (GamePlatform) -> Void
    let versionName: (GamePlatform) -> String?
    @State private var isHovered = false

    private var title: String { L10n.string("ui.game.build") }

    var options: [StorefrontMenuOption] {
        [GamePlatform.mac, .windows].map { platform in
            StorefrontMenuOption(id: platform == .mac ? "mac" : "windows", title: label(for: platform),
                                 isSelected: choice.chosen == platform) {
                choose(platform)
            }
        }
    }

    var body: some View {
        StorefrontMenuButton(identifier: "game-build", options: options, popoverSpacing: 8) {
            Image(systemName: "chevron.down")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .padding(.trailing, 4)
                .frame(width: 42, height: GameActionButton.buttonHeight)
                .background(.white.opacity(isHovered ? 0.14 : 0))
                .overlay(alignment: .leading) {
                    Rectangle().fill(.white.opacity(0.35)).frame(width: 1, height: 24)
                }
                .contentShape(.rect)
        }
        .onHover { isHovered = $0 }
        .accessibilityLabel(title)
        .accessibilityValue(label(for: choice.chosen))
        .help(title)
    }

    private func label(for platform: GamePlatform) -> String {
        platform.label(detail: choice.installed.contains(platform)
            ? L10n.string("ui.game.build_installed") : versionName(platform))
    }
}

/// The trailing split-button menu on Play when a game ships multiple publisher
/// launch options (such as a configuration tool or alternate renderer).
struct GameLaunchOptionsMenu: View {
    let options: [StoreLaunchOption]
    let isAvailable: Bool
    let launch: @MainActor (UInt32) -> Void
    @State private var isHovered = false

    private var title: String { L10n.string("ui.game.launch_options") }

    private var menuOptions: [StorefrontMenuOption] {
        options.map { option in
            StorefrontMenuOption(
                id: String(option.index),
                title: option.title,
                isSelected: option.isDefault
            ) {
                launch(option.index)
            }
        }
    }

    var body: some View {
        StorefrontMenuButton(identifier: "game-launch-options", options: menuOptions, popoverSpacing: 8) {
            Image(systemName: "chevron.down")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white.opacity(isAvailable ? 1 : 0.6))
                .padding(.trailing, 4)
                .frame(width: 42, height: GameActionButton.buttonHeight)
                .background(.white.opacity(isHovered && isAvailable ? 0.14 : 0))
                .overlay(alignment: .leading) {
                    Rectangle().fill(.white.opacity(0.35)).frame(width: 1, height: 24)
                }
                .contentShape(.rect)
        }
        .disabled(!isAvailable)
        .onHover { isHovered = $0 }
        .accessibilityLabel(title)
        .help(title)
    }
}

/// Switches a game's lower section between Launch Settings (default for
/// installed Windows builds), Steam Workshop (when supported), and the
/// storefront's News / About view.
enum GameDetailTab: Hashable {
    case launchSettings
    case workshop
    case storefront
}

struct GameDetailSectionSwitch: View {
    @Binding var selection: GameDetailTab
    var showsLaunchSettings = true
    var showsWorkshop = false
    let secondaryTitle: String
    let secondarySymbol: String
    @Namespace private var highlight

    var body: some View {
        HStack(spacing: 2) {
            if showsLaunchSettings {
                segment(
                    tab: .launchSettings,
                    icon: "slider.horizontal.3",
                    title: L10n.string("ui.launch_settings.title"),
                    identifier: "game-detail-tab-launch-settings"
                )
            }
            if showsWorkshop {
                segment(
                    tab: .workshop,
                    icon: "puzzlepiece.extension.fill",
                    title: L10n.string("ui.game.workshop"),
                    identifier: "game-detail-tab-workshop"
                )
            }
            segment(
                tab: .storefront,
                icon: secondarySymbol,
                title: secondaryTitle,
                identifier: "game-detail-tab-secondary"
            )
        }
        .padding(3)
        .frame(height: 38)
        .modifier(StorefrontControlGlass(interactive: false))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("game-detail-section-switch")
    }

    private func segment(tab: GameDetailTab, icon: String, title: String, identifier: String) -> some View {
        let isChosen = selection == tab
        return Button {
            withAnimation(.snappy(duration: 0.2)) { selection = tab }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .semibold))
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(isChosen ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                : AnyShapeStyle(.secondary))
            .padding(.horizontal, 14)
            .frame(maxHeight: .infinity)
            .background {
                if isChosen {
                    Capsule().fill(Color(nsColor: .labelColor).opacity(0.92))
                        .matchedGeometryEffect(id: "detail-section-chosen", in: highlight)
                }
            }
            .contentShape(.capsule)
        }
        .obeliskButtonStyle(.plain)
        .pointerCursor()
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

/// Switches a VR-capable Windows game between launching in Desktop mode or VR
/// mode right beside its Play button, reflecting at a glance whether clicking
/// Play will launch in Desktop or VR right now.
struct GameVRModeSwitch: View {
    let willLaunchInVR: Bool
    let isLocked: Bool
    let desktopHelp: String
    let vrHelp: String
    let choose: (Bool) -> Void
    @Namespace private var selection

    var body: some View {
        HStack(spacing: 2) {
            segment(
                isVR: false,
                icon: "display",
                title: L10n.string("ui.game.vr_switch.desktop"),
                help: desktopHelp
            )
            segment(
                isVR: true,
                icon: "visionpro",
                title: L10n.string("ui.game.vr_switch.vr"),
                help: vrHelp
            )
        }
        .padding(3)
        .frame(height: 36)
        .modifier(StorefrontControlGlass(interactive: false))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string("ui.game.vr_switch.label"))
        .accessibilityIdentifier("game-vr-mode-switch")
    }

    private func segment(isVR: Bool, icon: String, title: String, help: String) -> some View {
        let isChosen = willLaunchInVR == isVR
        return Button {
            withAnimation(.snappy(duration: 0.2)) { choose(isVR) }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .accessibilityHidden(true)
                Text(title).font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(isChosen ? AnyShapeStyle(Color(nsColor: .windowBackgroundColor))
                : AnyShapeStyle(.secondary))
            .padding(.horizontal, 12)
            .frame(maxHeight: .infinity)
            .background {
                if isChosen {
                    Capsule().fill(Color(nsColor: .labelColor).opacity(0.92))
                        .matchedGeometryEffect(id: "vr-mode-chosen", in: selection)
                }
            }
            .contentShape(.capsule)
        }
        .obeliskButtonStyle(.plain)
        .disabled(isLocked)
        .opacity(isLocked && !isChosen ? 0.45 : 1)
        .accessibilityAddTraits(isChosen ? .isSelected : [])
        .help(help)
    }
}

/// Compact VRmin companion update chip placed to the right of the gear button on VR-capable
/// game pages, echoing the VR tab's update banner in a 36 pt frosted capsule.
struct GameVRminUpdatePill: View {
    @Bindable var vr: VRModel
    let showNotes: () -> Void

    var body: some View {
        if let release = vr.latestVRminRelease {
            HStack(spacing: 8) {
                Button(action: showNotes) {
                    HStack(spacing: 7) {
                        badgeTile
                        VStack(alignment: .leading, spacing: 0) {
                            Text(titleText(release: release))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if let sub = subtitleText {
                                Text(sub)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .obeliskButtonStyle(.plain)
                .pointerCursor()
                .help(L10n.string("ui.vr.companion.whats_new"))

                trailingAction
            }
            .padding(.leading, 6)
            .padding(.trailing, 5)
            .frame(height: 36)
            .modifier(StorefrontControlGlass(interactive: false))
            .accessibilityIdentifier("game-vrmin-update-pill")
        }
    }

    @ViewBuilder
    private var badgeTile: some View {
        let (symbol, colors): (String, [Color]) = {
            switch vr.vrminUpdatePhase {
            case .succeeded: ("checkmark.circle.fill", TileColors.green)
            case .awaitingHeadsetConfirm: ("visionpro.fill", TileColors.violet)
            case .failed: ("exclamationmark.triangle.fill", TileColors.red)
            default: ("arrow.down.circle.fill", TileColors.blue)
            }
        }()
        ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }

    private func titleText(release: VRminReleaseInfo) -> String {
        switch vr.vrminUpdatePhase {
        case .downloading(let progress):
            return "Obelisk VR \(Int((progress * 100).rounded()))%"
        case .installing:
            return L10n.string("ui.vr.companion.installing")
        case .awaitingHeadsetConfirm:
            return "Confirm in Headset"
        case .succeeded:
            return "Obelisk VR Updated"
        default:
            return "Obelisk VR \(release.versionName)"
        }
    }

    private var subtitleText: String? {
        switch vr.vrminUpdatePhase {
        case .downloading, .installing, .awaitingHeadsetConfirm, .succeeded:
            return nil
        case .failed:
            return "Update failed"
        default:
            return "Update available"
        }
    }

    @ViewBuilder
    private var trailingAction: some View {
        switch vr.vrminUpdatePhase {
        case .downloading(let progress):
            ProgressView(value: progress)
                .progressViewStyle(.linear)
                .frame(width: 48)
                .padding(.trailing, 4)
        case .installing:
            ProgressView()
                .controlSize(.small)
                .padding(.trailing, 4)
        case .awaitingHeadsetConfirm, .succeeded:
            Button {
                vr.dismissVRminUpdateBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .obeliskButtonStyle(.plain)
            .pointerCursor()
        default:
            Button {
                vr.installLatestVRmin()
            } label: {
                Text(L10n.string("ui.vr.companion.update_action"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 11)
                    .frame(height: 26)
                    .background(Capsule().fill(ObeliskStyle.accent))
            }
            .obeliskButtonStyle(.plain)
            .pointerCursor()
            .accessibilityIdentifier("game-vrmin-update-action")
        }
    }
}

extension View {
    /// Asks before `removal` deletes `gameName`'s files.
    func removalConfirmation(_ removal: GameRemoval, _ gameName: String, isPresented: Binding<Bool>,
                             canRemove: Bool, remove: @escaping () -> Void) -> some View {
        alert(removal.confirmation(gameName), isPresented: isPresented) {
            Button(L10n.string("ui.common.cancel"), role: .cancel) {}
            Button(removal.action, role: .destructive, action: remove)
                .disabled(!canRemove)
        } message: {
            Text(removal.message)
        }
    }
}

/// A game page's launch row: its launch and management buttons, then its
/// metrics, then Obelisk's note on the game, when it has one.
struct GameLaunchRow<Buttons: View>: View {
    let metrics: GameMetrics
    var note: String?
    @ViewBuilder let buttons: Buttons

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) { buttons }
            GameMetricsRow(metrics: metrics)
            if let note {
                GameNote(text: note)
            }
        }
    }
}

/// What Obelisk tells players about a game, such as what works of it and
/// what does not yet: a metric's caption over a few lines.
struct GameNote: View {
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            GameMetricSymbol(name: "info.circle")
            VStack(alignment: .leading, spacing: 4) {
                GameMetricCaption(text: L10n.string("ui.game.note"))
                Text(text)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("game-note")
    }
}

/// What a game page's metrics report. The row orders them as Steam does and,
/// when it runs out of width, drops the least useful ones first.
struct GameMetrics {
    var isInstalled: Bool
    var size: String?
    var lastPlayed: String?
    var playtime: String?
    var cloud: CloudIndicatorButton?
    var achievements: GameAchievementsModel
    var compatibility: GameCompatibilityButton?
}

/// A game page's metrics, under its launch button.
struct GameMetricsRow: View {
    let metrics: GameMetrics

    var body: some View {
        // The last level keeps only the controls. When even they do not fit,
        // the Cloud value truncates.
        ViewThatFits(in: .horizontal) {
            ForEach(0...4, id: \.self) { metricRow(dropping: $0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Each level drops one more metric: an installed game's size, then the
    /// last played date, the playtime and the space a game needs, which matters
    /// most before it is installed. Cloud, ratings and achievements are
    /// controls and stay visible.
    private func metricRow(dropping level: Int) -> some View {
        HStack(spacing: 2) {
            if let cloud = metrics.cloud { cloud }
            if !metrics.isInstalled, level < 4, let size = metrics.size {
                GameMetricLabel(caption: L10n.string("ui.game.metric.space_required")) {
                    GameMetricSymbol(name: "internaldrive")
                } value: {
                    Text(size)
                }
            }
            if level < 2, let lastPlayed = metrics.lastPlayed {
                GameMetricLabel(caption: L10n.string("ui.game.metric.last_played")) {
                    GameMetricSymbol(name: "calendar")
                } value: {
                    Text(lastPlayed)
                }
            }
            if level < 3, let playtime = metrics.playtime {
                GameMetricLabel(caption: L10n.string("ui.game.metric.playtime")) {
                    GameMetricSymbol(name: "clock")
                } value: {
                    Text(playtime)
                }
            }
            if let compatibility = metrics.compatibility { compatibility }
            GameAchievementsButton(model: metrics.achievements)
            // An installed game's size moves last, where it leaves first.
            if metrics.isInstalled, level < 1, let size = metrics.size {
                GameMetricLabel(caption: L10n.string("ui.game.metric.size")) {
                    GameMetricSymbol(name: "internaldrive")
                } value: {
                    Text(size)
                }
            }
        }
        // Aligns the first metric's symbol with the launch button's edge.
        .padding(.leading, -10)
    }
}

/// The list is available even before the first vote or the player's first run.
struct GameCompatibilityButton: View {
    let game: RatedGame
    let name: String
    let ratings: CompatibilityRatings
    var installation: RatingInstallation?
    @State private var isHovered = false

    var body: some View {
        let score = ratings.scores[game]
        let value = score?.value ?? (ratings.tableState == .available ? L10n.string("ui.rating.empty") : "—")
        Button {
            ratings.showReviews(game, name: name, installation: installation)
        } label: {
            GameMetricLabel(caption: L10n.string("ui.rating.compatibility"), isHighlighted: isHovered) {
                GameMetricSymbol(name: "star.fill", fillFraction: score.map { $0.rating / 5 } ?? 1)
            } value: {
                Text(value).monospacedDigit()
            }
        }
        .obeliskButtonStyle(.plain)
        .onHover { isHovered = $0 }
        .fixedSize()
        .accessibilityLabel(L10n.string("ui.rating.compatibility"))
        .accessibilityValue(value)
        .accessibilityIdentifier("game-compatibility")
        .help(score.map { L10n.string("ui.rating.count", $0.count) } ?? L10n.string("ui.rating.list"))
    }
}

/// The uppercase caption over a game page metric, and over the game's note.
private struct GameMetricCaption: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold))
            .tracking(0.4)
            .textCase(.uppercase)
            .foregroundStyle(.secondary)
    }
}

/// A game page metric: an uppercase caption over its value, after an optional
/// large symbol. A metric that is a control highlights under the pointer.
struct GameMetricLabel<Icon: View, Value: View>: View {
    let caption: String
    private let isHighlighted: Bool
    private let icon: Icon
    private let value: Value

    init(caption: String, isHighlighted: Bool = false, @ViewBuilder icon: () -> Icon,
         @ViewBuilder value: () -> Value) {
        self.caption = caption
        self.isHighlighted = isHighlighted
        self.icon = icon()
        self.value = value()
    }

    var body: some View {
        HStack(spacing: 9) {
            icon
            VStack(alignment: .leading, spacing: 4) {
                GameMetricCaption(text: caption)
                value
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
            }
            .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(.primary.opacity(isHighlighted ? 0.08 : 0), in: .capsule)
        .contentShape(.capsule)
    }
}

extension GameMetricLabel where Icon == EmptyView {
    init(caption: String, @ViewBuilder value: () -> Value) {
        self.init(caption: caption, icon: { EmptyView() }, value: value)
    }
}

/// The symbol before a game page metric.
struct GameMetricSymbol: View {
    let name: String
    var isWarning = false
    var fillFraction: Double = 1

    var body: some View {
        symbol
            .font(.system(size: 18, weight: .regular))
            .foregroundStyle(isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
            .frame(width: 26, height: 26)
    }

    @ViewBuilder private var symbol: some View {
        let image = Image(systemName: name)
        if fillFraction < 1 {
            // Mask the glyph before adding the fixed space around it.
            image.mask {
                Rectangle().opacity(0.24)
                    .overlay { Rectangle().scaleEffect(x: fillFraction, y: 1, anchor: .leading) }
            }
        } else {
            image
        }
    }
}

extension GamePlatform {
    /// How a game's page and its cards name the build.
    var name: String { L10n.string(self == .mac ? "ui.game.build_mac" : "ui.game.build_windows") }

    func label(detail: String?) -> String {
        guard let detail, !detail.isEmpty else { return name }
        return "\(name) · \(detail)"
    }
}
