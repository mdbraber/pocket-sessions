import UIKit
import PocketCastsDataModel
import SwipeCellKit

/// Fork: one triage swipe action, independent of how it's presented: episode lists show it
/// as a native `UIContextualAction`, the always-editing Up Next table (where UIKit offers no
/// swipes) as a SwipeCellKit `SwipeAction`. Either way the swipe closes after `handler` runs.
struct TriageSwipe {
    let image: UIImage?
    let backgroundColor: UIColor
    let accessibilityLabel: String
    let handler: () -> Void

    func contextualAction() -> UIContextualAction {
        let action = UIContextualAction(style: .normal, title: nil) { _, _, completion in
            handler()
            completion(true)
        }
        action.image = image
        action.backgroundColor = backgroundColor
        action.accessibilityLabel = accessibilityLabel
        return action
    }

    func swipeKitAction() -> SwipeAction {
        let action = SwipeAction(style: .default, title: nil) { action, _ in
            handler()
            // Closes the swipe after a full-swipe expansion; without it the cell hangs open
            // when the row doesn't get deleted.
            action.fulfill(with: .reset)
        }
        action.image = image
        action.backgroundColor = backgroundColor
        action.accessibilityLabel = accessibilityLabel
        action.hidesWhenSelected = true
        return action
    }
}

extension Array where Element == TriageSwipe {
    /// The native configuration. `fullSwipe: false` keeps a long swipe from firing the
    /// edge action (the Inbox's trailing side, where it would be Remove).
    func configuration(fullSwipe: Bool = true) -> UISwipeActionsConfiguration {
        let configuration = UISwipeActionsConfiguration(actions: map { $0.contextualAction() })
        configuration.performsFirstActionWithFullSwipe = fullSwipe
        return configuration
    }
}

/// Fork: the one triage swipe vocabulary, used by every inbox surface.
/// Left: Add to Session (green) · Add to… (green, a picker). Right: Remove Session
/// (red) · Archive · Mark as (Un)Seen (blue). All state-aware.
enum TriageSwipes {
    /// Two shades of the session green so the two left-swipe adds read apart, the way
    /// move-to-top and move-to-bottom use two blues. "Add to Session" (the specific verb)
    /// keeps the base session green; "Add to…" (the picker) is a lighter tint of it.
    static var addToSessionGreen: UIColor { ThemeColor.support02() }
    /// "Add to…" (the picker) is blue — distinct from the green "Add to Session" verb.
    static var addToPickerBlue: UIColor { ThemeColor.support01() }

    /// Left swipe: Add to Session (green) — only when the episode is NOT in *this page's* session —
    /// then Add to… (the shared destination picker). (Remove from Session is the right
    /// swipe, shown when it IS.) `canAddToSession: false` drops the green verb entirely —
    /// unsubscribed podcasts never get a session, so pages without one offer only Add to….
    static func leftActions(for episode: BaseEpisode,
                            inLocalSession: Bool,
                            canAddToSession: Bool = true,
                            presenting: UIViewController,
                            source: String = "swipe",
                            addToSession: @escaping () -> Void) -> [TriageSwipe] {
        var leading = [TriageSwipe]()
        if canAddToSession, !inLocalSession {
            leading.append(TriageSwipe(image: sessionAddImage,
                                       backgroundColor: addToSessionGreen, // deeper session green
                                       accessibilityLabel: L10n.playlistAddToLineup,
                                       handler: addToSession))
        }

        return leading + [addToSwipe(for: episode, presenting: presenting, source: source)]
    }

    /// "Add to…" — the shared second left-swipe action, everywhere. It never acts
    /// directly: it closes the swipe and asks where the episode should go (the top or
    /// the bottom of the Up Next queue, or a manual playlist).
    ///
    /// - Parameter onPlaylistChooser: overrides how the manual-playlist chooser is
    ///   opened (the Up Next screen has to dismiss itself first); by default the
    ///   standard `NavigationManager` route is used.
    static func addToSwipe(for episode: BaseEpisode,
                           presenting: UIViewController,
                           source: String = "swipe",
                           themeOverride: Theme.ThemeType? = nil,
                           onPlaylistChooser: (() -> Void)? = nil) -> TriageSwipe {
        let uuid = episode.uuid
        // White glyph on the blue, matching the "Add to Session" icon (the asset is
        // otherwise its own colour).
        return TriageSwipe(image: UIImage(named: "plus-circle")?.withRenderingMode(.alwaysTemplate).withTintColor(.white, renderingMode: .alwaysOriginal),
                           backgroundColor: addToPickerBlue,
                           accessibilityLabel: L10n.swipeAddTo) { [weak presenting] in
            guard let presenting else { return }
            presentAddToPicker(episodeUuid: uuid,
                               presenting: presenting,
                               source: source,
                               themeOverride: themeOverride,
                               onPlaylistChooser: onPlaylistChooser)
        }
    }

    /// `addToSwipe` for the SwipeCellKit-driven Up Next table.
    static func addToAction(for episode: BaseEpisode,
                            presenting: UIViewController,
                            source: String = "swipe",
                            themeOverride: Theme.ThemeType? = nil,
                            onPlaylistChooser: (() -> Void)? = nil) -> SwipeAction {
        addToSwipe(for: episode, presenting: presenting, source: source, themeOverride: themeOverride, onPlaylistChooser: onPlaylistChooser).swipeKitAction()
    }

    private static func presentAddToPicker(episodeUuid uuid: String,
                                           presenting: UIViewController,
                                           source: String,
                                           themeOverride: Theme.ThemeType?,
                                           onPlaylistChooser: (() -> Void)?) {
        let picker = OptionsPicker(title: L10n.swipeAddToTitle.localizedUppercase, themeOverride: themeOverride)

        picker.addAction(action: OptionAction(label: L10n.addToUpNextTop, icon: "list_playnext") {
            guard let fresh = DataManager.shared.findBaseEpisode(uuid: uuid) else { return }
            PlaybackManager.shared.addToUpNext(episode: fresh, ignoringQueueLimit: true, toTop: true, userInitiated: true)
            SessionLinking.mirrorQueueAdd(episodes: [fresh])
            Analytics.track(.episodeSwipeActionPerformed, properties: ["action": "up_next_add_top", "source": source])
        })

        picker.addAction(action: OptionAction(label: L10n.addToUpNextBottom, icon: "list_playlast") {
            guard let fresh = DataManager.shared.findBaseEpisode(uuid: uuid) else { return }
            PlaybackManager.shared.addToUpNext(episode: fresh, ignoringQueueLimit: true, toTop: false, userInitiated: true)
            SessionLinking.mirrorQueueAdd(episodes: [fresh])
            Analytics.track(.episodeSwipeActionPerformed, properties: ["action": "up_next_add_bottom", "source": source])
        })

        // User episodes can't live in a manual playlist, so only offer it for podcast episodes.
        if DataManager.shared.findEpisode(uuid: uuid) != nil {
            // One-tap repeat: the most recently used playlist target, when it still exists
            // and doesn't already hold the episode. Makes building a playlist episode-by-episode
            // (e.g. from an unsubscribed podcast's back catalog) a two-tap flow with no navigation.
            if let lastUuid = Settings.lastManualPlaylistAddedTo(),
               let last = DataManager.shared.findPlaylist(uuid: lastUuid),
               last.manual, !last.wasDeleted,
               !DataManager.shared.manualPlaylistUUIDs(for: uuid).contains(lastUuid) {
                picker.addAction(action: OptionAction(label: L10n.swipeAddToLastPlaylist(last.playlistName), icon: "plus-circle") {
                    guard let fresh = DataManager.shared.findEpisode(uuid: uuid) else { return }
                    let currentCount = DataManager.shared.allPlaylistEpisodeCount(for: last, episodeUuidToAdd: nil, includingArchivedEpisodes: true)
                    guard currentCount < Constants.Limits.maxFilterItems else {
                        Toast.show(L10n.playlistManualAddEpisodesAlmostFullToast)
                        return
                    }
                    // Routed so a session store honors its "Position in Session" (and pins,
                    // unarchives, marks seen — the full explicit-add semantics).
                    guard SessionManager.shared.addToManualPlaylist(episodes: [fresh], playlist: last) else { return }
                    last.syncStatus = SyncStatus.notSynced.rawValue
                    DataManager.shared.save(playlist: last)
                    NotificationCenter.postOnMainThread(notification: Constants.Notifications.playlistChanged, object: last)
                    Toast.show(L10n.playlistEpisodesAddedToSinglePlaylist(last.playlistName))
                    Analytics.track(.episodeSwipeActionPerformed, properties: ["action": "add_to_last_playlist", "source": source])
                })
            }
            picker.addAction(action: OptionAction(label: L10n.playlistManualEpisodeAddToPlaylist, icon: "plus-circle") {
                if let onPlaylistChooser {
                    onPlaylistChooser()
                    return
                }
                guard let fresh = DataManager.shared.findEpisode(uuid: uuid) else { return }
                NavigationManager.shared.navigateTo(
                    NavigationManager.manualPlaylistsChooserKey,
                    data: [
                        NavigationManager.manualPlaylistsChooserEpisodeKey: fresh
                    ]
                )
            })
        }

        picker.present(from: presenting)
    }

    /// The session glyph family (play.square.stack) with a plus: "add to the stack".
    static var sessionAddImage: UIImage? {
        sessionAddTemplateImage?.withTintColor(.white, renderingMode: .alwaysOriginal)
    }

    /// Template variant for surfaces that tint themselves (settings rows).
    static var sessionAddTemplateImage: UIImage? {
        UIImage(systemName: "rectangle.stack.badge.plus",
                withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .bold))
    }

    /// The remove counterpart: the session stack with an xmark badged top-right,
    /// knocked out with a ring of empty space (episode-removenext style). Template
    /// image — tint it per surface.
    ///
    /// Composited once per point size: it is a template drawn in black, so it depends on nothing but
    /// the size (not on the theme), and it used to be re-rendered for every swipe.
    static func sessionRemoveImage(pointSize: CGFloat = 17) -> UIImage? {
        let key = NSNumber(value: Double(pointSize))
        if let cached = sessionRemoveImageCache.object(forKey: key) { return cached }
        guard let image = renderSessionRemoveImage(pointSize: pointSize) else { return nil }
        sessionRemoveImageCache.setObject(image, forKey: key)
        return image
    }

    private static let sessionRemoveImageCache = NSCache<NSNumber, UIImage>()

    private static func renderSessionRemoveImage(pointSize: CGFloat) -> UIImage? {
        let baseConfig = UIImage.SymbolConfiguration(pointSize: pointSize, weight: .bold)
        let xConfig = UIImage.SymbolConfiguration(pointSize: pointSize * 0.42, weight: .black)
        guard let base = UIImage(systemName: "rectangle.stack", withConfiguration: baseConfig),
              let xmark = UIImage(systemName: "xmark", withConfiguration: xConfig) else { return nil }

        let overhang = pointSize * 0.18
        let canvasSize = CGSize(width: base.size.width + overhang, height: base.size.height + overhang)
        let renderer = UIGraphicsImageRenderer(size: canvasSize)
        let image = renderer.image { context in
            base.withTintColor(.black).draw(at: CGPoint(x: 0, y: overhang))

            let xOrigin = CGPoint(x: canvasSize.width - xmark.size.width, y: 0)
            let xCenter = CGPoint(x: xOrigin.x + xmark.size.width / 2, y: xOrigin.y + xmark.size.height / 2)
            let radius = max(xmark.size.width, xmark.size.height) / 2 + pointSize * 0.14
            context.cgContext.setBlendMode(.clear)
            context.cgContext.fillEllipse(in: CGRect(x: xCenter.x - radius, y: xCenter.y - radius, width: radius * 2, height: radius * 2))
            context.cgContext.setBlendMode(.normal)
            xmark.withTintColor(.black).draw(at: xOrigin)
        }
        return image.withRenderingMode(.alwaysTemplate)
    }

    static func rightActions(for episode: BaseEpisode, inLocalSession: Bool = false, removeLabel: String = L10n.sessionRemoveFrom, removeImage: UIImage? = nil, removeFromSession: @escaping () -> Void = {}, reload: @escaping () -> Void) -> [TriageSwipe] {
        var actions = [TriageSwipe]()

        // Remove from Session (red) leads the trailing swipe when the episode is in this page's session.
        if inLocalSession {
            actions.append(TriageSwipe(image: (removeImage ?? sessionRemoveImage())?.withTintColor(.white, renderingMode: .alwaysOriginal),
                                       backgroundColor: ThemeColor.support05(), // red
                                       accessibilityLabel: removeLabel,
                                       handler: removeFromSession))
        }

        // Mutations always load a FRESH episode object: the table's cached one must
        // keep its old values so the diff-reload actually sees a change and redraws
        // the cell.
        if let episode = episode as? Episode {
            actions.append(archiveToggle(for: episode, reload: reload))
        }

        actions.append(seenToggle(for: episode, reload: reload))
        return actions
    }

    /// Archive, or Unarchive for an archived episode.
    static func archiveToggle(for episode: Episode, reload: @escaping () -> Void) -> TriageSwipe {
        let uuid = episode.uuid
        let archived = episode.archived
        return TriageSwipe(image: UIImage(named: archived ? "list_unarchive" : "list_archive"),
                           backgroundColor: ThemeColor.support06(),
                           accessibilityLabel: archived ? L10n.unarchive : L10n.archive) {
            if let fresh = DataManager.shared.findEpisode(uuid: uuid) {
                if archived {
                    EpisodeManager.unarchiveEpisode(episode: fresh, fireNotification: true)
                } else {
                    EpisodeManager.archiveEpisode(episode: fresh, fireNotification: true)
                    // Archiving takes an episode out of the Inbox. The sweep does that 0.3 s after
                    // the archive notification; doing it here means the `reload()` below already
                    // sees the Inbox without it, instead of the row lingering until the sweep.
                    if InboxManager.shared.isUnseen(episodeUuid: uuid) {
                        InboxManager.shared.markSeen(episodeUuids: [uuid])
                    }
                }
            }
            reload()
        }
    }

    static func seenToggle(for episode: BaseEpisode, reload: @escaping () -> Void) -> TriageSwipe {
        let uuid = episode.uuid
        // Asked once per swipe: the same answer picks the icon, the label and the action.
        let unseen = InboxManager.shared.isUnseen(episodeUuid: uuid)
        return TriageSwipe(image: seenImage(unseen: unseen),
                           backgroundColor: ThemeColor.support01(), // blue, echoing the unread dot
                           accessibilityLabel: unseen ? L10n.episodeMarkSeen : L10n.episodeMarkUnseen) {
            if unseen {
                InboxManager.shared.markSeen(episodeUuids: [uuid])
            } else {
                InboxManager.shared.markUnseen(episodeUuids: [uuid])
            }
            reload()
        }
    }

    /// The seen iconography, everywhere — blue, a circle echoing the unread dot: a filled circle when
    /// unseen (the dot you're clearing), a hollow one when seen (the dot you'd add back).
    static func seenImage(for episode: BaseEpisode) -> UIImage? {
        seenImage(unseen: InboxManager.shared.isUnseen(episodeUuid: episode.uuid))
    }

    static func seenImage(unseen: Bool) -> UIImage? {
        UIImage(systemName: unseen ? "circle.fill" : "circle",
                       withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .bold))?
            .withTintColor(.white, renderingMode: .alwaysOriginal)
    }
}

extension MultiSelectAction {
    /// The resolved icon: composed images first, then asset names, then SF symbols.
    /// Lives app-side — Enumerations.swift also compiles into the watch target.
    func iconImage() -> UIImage? {
        if self == .removeFromSession {
            return TriageSwipes.sessionRemoveImage(pointSize: 20)
        }
        return UIImage(named: iconName()) ?? UIImage(systemName: iconName())
    }
}

private extension UIColor {
    /// Blend toward white by `amount` (0 = unchanged, 1 = white) — a "lighter" tint that
    /// reads apart from the base even at small values, unlike a plain brightness bump.
    func lightened(by amount: CGFloat) -> UIColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        let t = min(1, max(0, amount))
        return UIColor(red: r + (1 - r) * t, green: g + (1 - g) * t, blue: b + (1 - b) * t, alpha: a)
    }
}
