import PocketCastsDataModel
#if !os(watchOS)
import Firebase
#endif
import PocketCastsServer
import UIKit
import SwiftUI
import PocketCastsUtils

/// Per-podcast override for the fork's linked-adds switches.
enum MirrorOverride: Int, CaseIterable {
    case followGlobal = 0
    case on = 1
    case off = 2
}

/// Fork: what the video player shows as captions. Stored as a string so an embedded track can
/// remember its language.
enum VideoCaptionChoice: Equatable, RawRepresentable {
    case off
    /// A caption track carried by the video itself. `languageTag` is the track the user last picked
    /// (a BCP 47 tag such as "en" or "nl-NL"); `nil` means "the best match for my languages".
    case embedded(languageTag: String?)
    /// The episode transcript, drawn over the video by the video player.
    case transcript

    init?(rawValue: String) {
        switch rawValue {
        case "off": self = .off
        case "transcript": self = .transcript
        case "embedded": self = .embedded(languageTag: nil)
        default:
            guard rawValue.hasPrefix("embedded:") else { return nil }
            self = .embedded(languageTag: String(rawValue.dropFirst("embedded:".count)))
        }
    }

    var rawValue: String {
        switch self {
        case .off: return "off"
        case .transcript: return "transcript"
        case .embedded(let languageTag?): return "embedded:\(languageTag)"
        case .embedded(nil): return "embedded"
        }
    }
}

class Settings: NSObject {

#if !os(watchOS)
    static var debugPlaylistsLimit = Constants.Limits.maxFilterItems
#endif

    static var isLockScreenScrubbingDisabled: Bool {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.isLockScreenScrubbingDisabled)
            NotificationCenter.default.post(name: Constants.Notifications.remoteCommandSettingsChanged, object: nil)
        }
        get {
            return UserDefaults.standard.bool(forKey: Constants.UserDefaults.isLockScreenScrubbingDisabled)
        }
    }

    /// Fork: the caption choice made in the video player, `nil` until the user makes one.
    static var videoCaptionChoice: VideoCaptionChoice? {
        set {
            UserDefaults.standard.set(newValue?.rawValue, forKey: Constants.UserDefaults.videoCaptionChoice)
        }
        get {
            UserDefaults.standard.string(forKey: Constants.UserDefaults.videoCaptionChoice).flatMap(VideoCaptionChoice.init(rawValue:))
        }
    }

    /// The caption choice to apply. Until the user picks one in the video player, the system
    /// "Closed Captions + SDH" accessibility setting decides whether captions start on.
    static var effectiveVideoCaptionChoice: VideoCaptionChoice {
        if let videoCaptionChoice { return videoCaptionChoice }
        #if os(watchOS)
        return .off
        #else
        return UIAccessibility.isClosedCaptioningEnabled ? .embedded(languageTag: nil) : .off
        #endif
    }

    static var openLinks: Bool {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.openLinksInExternalBrowser)
        }
        get {
            UserDefaults.standard.bool(forKey: Constants.UserDefaults.openLinksInExternalBrowser)
        }
    }

    // MARK: - Library Type

    static let podcastLibraryGridTypeKey = "SJPodcastLibraryGridType"
    private static var cachedlibrarySortType: LibraryType?
    static var libraryType: LibraryType {
        get {
            if let type = cachedlibrarySortType {
                return type
            }

            let storedValue = UserDefaults.standard.integer(forKey: Settings.podcastLibraryGridTypeKey)
            if let type = LibraryType(oldValue: storedValue) {
                cachedlibrarySortType = type

                return type
            }

            return LibraryType.threeByThree // default value
        }
        set(type) {
            UserDefaults.standard.set(type.old.rawValue, forKey: Settings.podcastLibraryGridTypeKey)
            cachedlibrarySortType = type
        }
    }

    // MARK: - Podcast Badge

    static let badgeKey = "SJBadgeType"
    static var podcastBadgeType: BadgeType {
        get {
            let storedBadgeType = UserDefaults.standard.integer(forKey: Settings.badgeKey)

            if let type = BadgeType(rawValue: Int32(storedBadgeType)) {
                return type
            }

            return .off
        }
        set(badgeType) {
            UserDefaults.standard.set(badgeType.rawValue, forKey: Settings.badgeKey)
        }
    }

    // MARK: - Played Podcasts

    private static let hidePlayedPodcastsKey = "HidePlayedPodcasts"
    static var hidePlayedPodcasts: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.hidePlayedPodcastsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Settings.hidePlayedPodcastsKey)
        }
    }

    /// The podcasts to leave out of the Podcasts tab and folders, based on `hidePlayedPodcasts`.
    static func hiddenPodcastUuids() -> Set<String> {
        FeatureFlag.hidePlayedPodcasts.enabled && hidePlayedPodcasts ? DataManager.shared.playedPodcastUuids() : []
    }

    // MARK: - Up Next Auto Download

    private static let autoDownloadUpNext = "SJAutoDownloadUpNext"
    static var downloadUpNextEpisodes: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.autoDownloadUpNext)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Settings.autoDownloadUpNext)
            trackValueToggled(.settingsAutoDownloadUpNextToggled, enabled: newValue)
        }
    }

    // MARK: - Mobile Data

    static let allowCellularDownloadKey = "SJUserCellular"
    class func mobileDataAllowed() -> Bool {
        UserDefaults.standard.bool(forKey: Settings.allowCellularDownloadKey)
    }

    class func setMobileDataAllowed(_ allow: Bool, userInitiated: Bool = false) {
        UserDefaults.standard.set(allow, forKey: Settings.allowCellularDownloadKey)

        guard userInitiated else { return }
        trackValueToggled(.settingsStorageWarnBeforeUsingDataToggled, enabled: allow)
    }

    // MARK: - Auto Download Mobile Data

    private static let allowCellularAutoDownloadKey = "SJUserCellularAutoDownload"
    class func autoDownloadMobileDataAllowed() -> Bool {
        UserDefaults.standard.bool(forKey: Settings.allowCellularAutoDownloadKey)
    }

    class func setAutoDownloadMobileDataAllowed(_ allow: Bool, userInitiated: Bool = false) {
        UserDefaults.standard.set(allow, forKey: Settings.allowCellularAutoDownloadKey)

        guard userInitiated else { return }
        trackValueToggled(.settingsAutoDownloadOnlyOnWifiToggled, enabled: !allow)
    }

    // MARK: - Auto Download

    private static let autoDownloadEnabledKey = "AutoDownloadEnabled"
    class func autoDownloadEnabled() -> Bool {
        guard UserDefaults.standard.object(forKey: Settings.autoDownloadEnabledKey) != nil else {
            return FeatureFlag.autoDownloadOnSubscribe.enabled
        }
        return UserDefaults.standard.bool(forKey: Settings.autoDownloadEnabledKey)
    }

    class func setAutoDownloadEnabled(_ allow: Bool, userInitiated: Bool = false) {
        UserDefaults.standard.set(allow, forKey: Settings.autoDownloadEnabledKey)

        guard userInitiated else { return }
        trackValueToggled(.settingsAutoDownloadNewEpisodesToggled, enabled: allow)
    }

    private static let autoDownloadOnFollowKey = "AutoDownloadOnFollow"
    class func autoDownloadOnFollow() -> Bool {
        guard UserDefaults.standard.object(forKey: Settings.autoDownloadOnFollowKey) != nil else {
            return false
        }
        return UserDefaults.standard.bool(forKey: Settings.autoDownloadOnFollowKey)
    }

    class func setAutoDownloadOnFollow(_ allow: Bool, userInitiated: Bool = false) {
        UserDefaults.standard.set(allow, forKey: Settings.autoDownloadOnFollowKey)

        guard userInitiated else { return }
        trackValueToggled(.settingsAutoDownloadOnFollowPodcastToggled, enabled: allow)
    }

    private static let autoDownloadLimitKey = "AutoDownloadLimit"
    static var autoDownloadLimits: AutoDownloadLimit {
        get {
            AutoDownloadLimit(rawValue: UserDefaults.standard.integer(forKey: Settings.autoDownloadLimitKey)) ?? .two
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: Settings.autoDownloadLimitKey)
            trackValueChanged(.settingsAutoDownloadLimitDownloadsChanged, value: newValue.rawValue)
        }
    }

    class func setShouldDeleteWhenPlayed(_ shouldDelete: Bool) {
        let finishedAction = shouldDelete ? PodcastFinishedAction.delete : PodcastFinishedAction.doNothing

        UserDefaults.standard.setValue(finishedAction.rawValue, forKey: Constants.UserDefaults.episodeFinishedAction)
    }

    // MARK: - Default Archive Hiding

    static let defaultArchiveBehaviour = "SJDefaultArchive"
    static var showArchivedDefault: Bool {
        get {
            UserDefaults.standard.bool(forKey: defaultArchiveBehaviour)
        }
        set(showArchived) {
            UserDefaults.standard.set(showArchived, forKey: defaultArchiveBehaviour)

            trackValueChanged(.settingsGeneralArchivedEpisodesChanged, value: showArchived ? "show" : "hide")
        }
    }

    // MARK: - Primary Row Action

    static let primaryRowActionKey = "SJRowAction"
    private static var cachedPrimaryRowAction: PrimaryRowAction? // we cache this because it's used in lists
    static var primaryRowAction: PrimaryRowAction {
        get {
            if let action = cachedPrimaryRowAction { return action }
            let storedValue = UserDefaults.standard.integer(forKey: primaryRowActionKey)
            let action = PrimaryRowAction(rawValue: Int32(storedValue)) ?? .stream
            cachedPrimaryRowAction = action
            return action
        }
        set(action) {
            UserDefaults.standard.set(
                action.rawValue,
                forKey: primaryRowActionKey
            )
            cachedPrimaryRowAction = action

            trackValueChanged(.settingsGeneralRowActionChanged, value: action)
        }
    }

    // MARK: - Podcast Sort Order

    static var homeFolderSortOrder: LibrarySort {
        get {
            let sortInt = ServerSettings.homeGridSortOrder()
            if let librarySort = LibrarySort(oldValue: sortInt) {
                return librarySort
            }

            return .dateAddedNewestToOldest
        }
        set(order) {
            ServerSettings.setHomeGridSortOrder(order.old.rawValue, syncChange: true)
        }
    }

    // MARK: - Podcast Grouping Default

    static let podcastGroupingDefaultKey = "SJDefaultPodcastGrouping"
    private static var cachedPodcastGrouping: PodcastGrouping?
    static var defaultPodcastGrouping: PodcastGrouping {
        get {
            if let grouping = cachedPodcastGrouping { return grouping }

            let storedValue = UserDefaults.standard.integer(forKey: podcastGroupingDefaultKey)
            let defaultGrouping = PodcastGrouping(rawValue: Int32(storedValue)) ?? .none
            cachedPodcastGrouping = defaultGrouping

            return defaultGrouping
        }
        set(grouping) {
            UserDefaults.standard.set(grouping.rawValue, forKey: podcastGroupingDefaultKey)
            cachedPodcastGrouping = grouping

            trackValueChanged(.settingsGeneralEpisodeGroupingChanged, value: grouping)
        }
    }

    // MARK: - Primary Up Next Swipe Action

    static let primaryUpNextSwipeActionKey = "SJUpNextSwipe"
    private static var cachedPrimaryUpNextSwipeAction: PrimaryUpNextSwipeAction? // we cache this because it's used in lists
    static var primaryUpNextSwipeAction: PrimaryUpNextSwipeAction {
        get {
            if let action = cachedPrimaryUpNextSwipeAction { return action }

            let storedValue = UserDefaults.standard.integer(forKey: primaryUpNextSwipeActionKey)
            let primaryAction = PrimaryUpNextSwipeAction(rawValue: Int32(storedValue)) ?? .playNext
            cachedPrimaryUpNextSwipeAction = primaryAction

            return primaryAction
        }
        set(action) {
            UserDefaults.standard.set(action.rawValue, forKey: primaryUpNextSwipeActionKey)
            cachedPrimaryUpNextSwipeAction = action

            trackValueChanged(.settingsGeneralUpNextSwipeChanged, value: action)
        }
    }

    // MARK: - Play Up Next On Tap

    static let playUpNextOnTapKey = "SJPlayUpNextOnTap"
    static var playUpNextOnTap: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.playUpNextOnTapKey)
        }
        set(isOn) {
            UserDefaults.standard.set(isOn, forKey: Settings.playUpNextOnTapKey)
        }
    }

    static let upNextShuffleKey = "SJUpNextShuffleKey"
    class func upNextShuffleToggle() {
        let isOn = upNextShuffleEnabled()
        UserDefaults.standard.set(!isOn, forKey: Settings.upNextShuffleKey)

        NotificationCenter.postOnMainThread(notification: Constants.Notifications.upNextShuffleToggle)
    }

    class func upNextShuffleEnabled() -> Bool {
        if !SubscriptionHelper.hasActiveSubscription() || !SyncManager.isUserLoggedIn() {
            return false
        }
        return UserDefaults.standard.bool(forKey: Settings.upNextShuffleKey)
    }

    static let playlistsBadgeKey = "SJPlaylistsBadgeType"

    /// Fork: the Playlists overview's badge type — same option set as the podcast
    /// badges.
    static var playlistsBadgeType: BadgeType {
        get {
            return BadgeType(rawValue: Int32(UserDefaults.standard.integer(forKey: Settings.playlistsBadgeKey))) ?? .off
        }
        set(badgeType) {
            UserDefaults.standard.set(badgeType.rawValue, forKey: Settings.playlistsBadgeKey)
        }
    }

    // MARK: - Fork: linked adds (Up Next ⇄ Session)

    static let mirrorUpNextToSessionKey = "SJMirrorUpNextToSession"
    static let mirrorSessionToUpNextKey = "SJMirrorSessionToUpNext"

    static var mirrorUpNextToSession: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.mirrorUpNextToSessionKey)
        }
        set(on) {
            UserDefaults.standard.set(on, forKey: Settings.mirrorUpNextToSessionKey)
        }
    }

    static var mirrorSessionToUpNext: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.mirrorSessionToUpNextKey)
        }
        set(on) {
            UserDefaults.standard.set(on, forKey: Settings.mirrorSessionToUpNextKey)
        }
    }

    /// Per-podcast override: follow the global switch (live) or pin On/Off.
    class func mirrorOverride(key: String, podcastUuid: String) -> MirrorOverride {
        MirrorOverride(rawValue: UserDefaults.standard.integer(forKey: "\(key)-\(podcastUuid)")) ?? .followGlobal
    }

    class func setMirrorOverride(_ override: MirrorOverride, key: String, podcastUuid: String) {
        UserDefaults.standard.set(override.rawValue, forKey: "\(key)-\(podcastUuid)")
    }

    class func resolvedMirrorUpNextToSession(podcastUuid: String) -> Bool {
        switch mirrorOverride(key: Settings.mirrorUpNextToSessionKey, podcastUuid: podcastUuid) {
        case .followGlobal: return mirrorUpNextToSession
        case .on: return true
        case .off: return false
        }
    }

    class func resolvedMirrorSessionToUpNext(podcastUuid: String) -> Bool {
        switch mirrorOverride(key: Settings.mirrorSessionToUpNextKey, podcastUuid: podcastUuid) {
        case .followGlobal: return mirrorSessionToUpNext
        case .on: return true
        case .off: return false
        }
    }

    // MARK: - Which session playlists show in the Playlists tab

    static let showManualSessionsKey = "SJShowManualSessions"
    static let showSmartPlaylistSessionsKey = "SJShowSmartPlaylistSessions"
    static let showPodcastSessionFoldersKey = "SJShowPodcastSessionFolders"
    static let hideEmptySessionsKey = "SJHideEmptySessions"

    /// Hide sessions/playlists that have nothing left to play (all episodes finished). Governs
    /// both the Playlists grid and the Up Next session chooser, since they share the sheet.
    static var hideEmptySessions: Bool {
        get {
            UserDefaults.standard.bool(forKey: hideEmptySessionsKey)
        }
        set(on) {
            UserDefaults.standard.set(on, forKey: hideEmptySessionsKey)
        }
    }

    static let hideEmptyUpNextKey = "SJHideEmptyUpNext"

    /// Hide the pinned Up Next row in the session chooser while the queue is empty. Separate from
    /// `hideEmptySessions`: Up Next is a permanent lane, not one of the sessions in the pool, so
    /// hiding empty sessions must not silently take the queue away with them.
    static var hideEmptyUpNext: Bool {
        get {
            UserDefaults.standard.bool(forKey: hideEmptyUpNextKey)
        }
        set(on) {
            UserDefaults.standard.set(on, forKey: hideEmptyUpNextKey)
        }
    }

    // MARK: Fork: Pocket Sessions sync

    /// How Sessions data (sessions, seen state, presets) syncs — entirely separate from the
    /// Pocket Casts account, which always keeps syncing podcasts/progress/playlists/Up Next.
    enum SessionSyncMode: String, CaseIterable {
        case server, icloud, local

        var title: String {
            switch self {
            case .server: return L10n.sessionSyncModeServer
            case .icloud: return L10n.sessionSyncModeIcloud
            case .local: return L10n.sessionSyncModeLocal
            }
        }
    }

    private static let sessionSyncModeKey = "SJSessionSyncMode"
    static var sessionSyncMode: SessionSyncMode {
        get {
            if let raw = UserDefaults.standard.string(forKey: sessionSyncModeKey), let mode = SessionSyncMode(rawValue: raw) {
                return mode
            }
            // Pre-setting installs: a configured server URL implied server sync, else iCloud.
            return sessionServerURL() != nil ? .server : .icloud
        }
        set(mode) {
            UserDefaults.standard.set(mode.rawValue, forKey: sessionSyncModeKey)
        }
    }

    /// The Pocket Casts Sessions (PCS) server base URL. Also settable from the terminal for simulator testing:
    ///   xcrun simctl spawn booted defaults write <bundle-id> SJSessionServerURL http://localhost:8080
    private static let sessionServerURLKey = "SJSessionServerURL"
    class func sessionServerURL() -> URL? {
        guard let raw = UserDefaults.standard.string(forKey: sessionServerURLKey), !raw.isEmpty else { return nil }
        return URL(string: raw)
    }
    class func setSessionServerURL(_ url: String?) {
        UserDefaults.standard.set(url, forKey: sessionServerURLKey)
    }

    private static let sessionServerTokenKey = "SJSessionServerToken"
    static var sessionServerToken: String? {
        get {
            guard let token = UserDefaults.standard.string(forKey: sessionServerTokenKey), !token.isEmpty else { return nil }
            return token
        }
        set(token) {
            UserDefaults.standard.set(token, forKey: sessionServerTokenKey)
        }
    }

    /// Fork: whether Pocket Casts API traffic is routed through the PCS relay
    /// (`<sessionServer>/pcapi/*`) so the server can keep a replica of the sync data. Off by
    /// default, and inert unless both a server URL and a device token exist — see
    /// `PCAPIRelaySettings.apply()`, which is what actually hands the config to the transport.
    private static let sessionServerRelayAPIKey = "SJSessionServerRelayAPI"
    static var sessionServerRelayAPI: Bool {
        get {
            UserDefaults.standard.bool(forKey: sessionServerRelayAPIKey)
        }
        set(enabled) {
            UserDefaults.standard.set(enabled, forKey: sessionServerRelayAPIKey)
        }
    }

    /// Whether the relay can be turned on at all: without a server and a token there is nothing to
    /// relay through, and no token to authenticate with.
    class func sessionServerRelayAvailable() -> Bool {
        sessionServerURL() != nil && sessionServerToken != nil
    }

    /// Whether the active playback session follows across devices via the PCS server:
    /// the leader publishes its session pointer + current episode, and idle devices
    /// adopt it AND load the episode into the mini player (paused). Off by default.
    private static let sessionSyncPlaybackKey = "SJSessionSyncPlayback"
    static var sessionSyncPlayback: Bool {
        get {
            UserDefaults.standard.bool(forKey: sessionSyncPlaybackKey)
        }
        set(enabled) {
            UserDefaults.standard.set(enabled, forKey: sessionSyncPlaybackKey)
        }
    }

    /// The raw APNs device token (hex), for the PCS server's silent-push fan-out.
    private static let sessionAPNSTokenKey = "SJSessionAPNSToken"
    static var sessionAPNSToken: String? {
        get {
            guard let token = UserDefaults.standard.string(forKey: sessionAPNSTokenKey), !token.isEmpty else { return nil }
            return token
        }
        set(token) {
            UserDefaults.standard.set(token, forKey: sessionAPNSTokenKey)
        }
    }

    /// A stable per-install device id — the server's push fan-out excludes the originator by it.
    private static let sessionServerDeviceIdKey = "SJSessionServerDeviceId"
    class func sessionServerDeviceId() -> String {
        if let existing = UserDefaults.standard.string(forKey: sessionServerDeviceIdKey) { return existing }
        let created = UUID().uuidString
        UserDefaults.standard.set(created, forKey: sessionServerDeviceIdKey)
        return created
    }

    /// Fork: the most recently used "Add to Playlist" target, surfaced as a one-tap
    /// "Add to <name>" row in the Add to… swipe picker.
    private static let lastManualPlaylistAddedToKey = "SJLastManualPlaylistAddedTo"
    class func lastManualPlaylistAddedTo() -> String? {
        UserDefaults.standard.string(forKey: lastManualPlaylistAddedToKey)
    }
    class func setLastManualPlaylistAddedTo(uuid: String) {
        UserDefaults.standard.set(uuid, forKey: lastManualPlaylistAddedToKey)
    }

    static let upNextInSessionListKey = "SJUpNextInSessionList"
    /// Fork: where the "Up Next" row sits on the session-list screen. False (default) = pinned at the
    /// top with its own accent box. True = a normal session row in the list (no separate styling).
    static var upNextInSessionList: Bool {
        get {
            UserDefaults.standard.bool(forKey: upNextInSessionListKey)
        }
        set(on) {
            UserDefaults.standard.set(on, forKey: upNextInSessionListKey)
        }
    }

    /// Hand-built (manual) session playlists.
    static var showManualSessions: Bool {
        get {
            UserDefaults.standard.object(forKey: showManualSessionsKey) as? Bool ?? true
        }
        set(on) {
            UserDefaults.standard.set(on, forKey: showManualSessionsKey)
        }
    }

    /// Sessions fed by a smart playlist (also folder / all-podcasts feeders, which are smart under the hood).
    static var showSmartPlaylistSessions: Bool {
        get {
            UserDefaults.standard.object(forKey: showSmartPlaylistSessionsKey) as? Bool ?? true
        }
        set(on) {
            UserDefaults.standard.set(on, forKey: showSmartPlaylistSessionsKey)
        }
    }

    /// Per-podcast sessions show for podcasts whose folder is selected here (e.g. "Series")…
    static var showPodcastSessionFolders: Set<String> {
        get {
            Set(UserDefaults.standard.stringArray(forKey: showPodcastSessionFoldersKey) ?? [])
        }
        set(uuids) {
            UserDefaults.standard.set(Array(uuids), forKey: showPodcastSessionFoldersKey)
        }
    }

    static let showPodcastSessionPodcastsKey = "SJShowPodcastSessionPodcasts"

    /// …or for individually selected podcasts.
    static var showPodcastSessionPodcasts: Set<String> {
        get {
            Set(UserDefaults.standard.stringArray(forKey: showPodcastSessionPodcastsKey) ?? [])
        }
        set(uuids) {
            UserDefaults.standard.set(Array(uuids), forKey: showPodcastSessionPodcastsKey)
        }
    }

    static let playlistsOptedOutOfSessionKey = "SJPlaylistsOptedOutOfSession"

    /// Fork: smart playlists the user has declared "not a session playlist". Every smart
    /// playlist can back a session by default; opting out hides its Session tab, its
    /// "Play Session" button and its chooser/CarPlay row, and stops one being created.
    /// The session's store and lineup are left untouched, so opting back in restores it.
    class func playlistsOptedOutOfSession() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: playlistsOptedOutOfSessionKey) ?? [])
    }

    class func playlistOptedOutOfSession(uuid: String) -> Bool {
        playlistsOptedOutOfSession().contains(uuid)
    }

    class func setPlaylistOptedOutOfSession(_ optedOut: Bool, uuid: String) {
        var uuids = playlistsOptedOutOfSession()
        if optedOut { uuids.insert(uuid) } else { uuids.remove(uuid) }
        UserDefaults.standard.set(Array(uuids), forKey: playlistsOptedOutOfSessionKey)
    }

    static let sessionAutoAddLimitKey = "SJSessionAutoAddLimit"

    /// Fork: auto-add to Session stops once a session's lineup holds this many
    /// episodes (manual adds are never capped). Mirrors the Up Next auto-add limit.
    static var sessionAutoAddLimit: Int {
        get {
            let limit = UserDefaults.standard.integer(forKey: Settings.sessionAutoAddLimitKey)
            return limit > 0 ? limit : 100
        }
        set(limit) {
            UserDefaults.standard.set(limit, forKey: Settings.sessionAutoAddLimitKey)
        }
    }

    static let sessionEpisodeLimitKey = "SJSessionEpisodeLimit"

    /// Fork: "Episodes per session" — in every session, this podcast keeps only its newest N
    /// episodes (0 = unlimited). Older ones leave the lineup; unlike Auto Archive's episode
    /// limit, nothing is archived.
    class func sessionEpisodeLimit(podcastUuid: String) -> Int {
        UserDefaults.standard.integer(forKey: "\(sessionEpisodeLimitKey)-\(podcastUuid)")
    }

    class func setSessionEpisodeLimit(_ limit: Int, podcastUuid: String) {
        let key = "\(sessionEpisodeLimitKey)-\(podcastUuid)"
        if limit > 0 {
            UserDefaults.standard.set(limit, forKey: key)
        } else {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    /// Every podcast with a limit set, so a sweep can skip the work when there are none.
    class func podcastsWithSessionEpisodeLimit() -> [String] {
        let prefix = "\(sessionEpisodeLimitKey)-"
        return UserDefaults.standard.dictionaryRepresentation().keys
            .filter { $0.hasPrefix(prefix) }
            .map { String($0.dropFirst(prefix.count)) }
    }

    // Fork: collapsed episode-group headers per podcast (keyed by group title, which
    // is stable within a grouping mode). Purely a per-podcast display preference.
    private static func collapsedGroupsKey(_ podcastUuid: String) -> String {
        "SJPodcastCollapsedGroups-\(podcastUuid)"
    }

    class func collapsedEpisodeGroups(podcastUuid: String) -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: collapsedGroupsKey(podcastUuid)) ?? [])
    }

    class func toggleEpisodeGroupCollapsed(podcastUuid: String, groupTitle: String) {
        var set = collapsedEpisodeGroups(podcastUuid: podcastUuid)
        if set.contains(groupTitle) { set.remove(groupTitle) } else { set.insert(groupTitle) }
        UserDefaults.standard.set(Array(set), forKey: collapsedGroupsKey(podcastUuid))
    }

    static let playbackSessionTypeKey = "SJPlaybackSessionType"
    static let playbackSessionUuidKey = "SJPlaybackSessionUuid"

    /// The active playback session, or nil when the Up Next queue plays normally. The pointer
    /// (type + uuid) syncs via ForkSettingsSync so idle devices adopt the same session framing;
    /// a device actively playing its own session is never yanked off it (see `pull`).
    static var playbackSession: PlaybackSession? {
        get {
            guard let typeValue = UserDefaults.standard.string(forKey: Settings.playbackSessionTypeKey),
                  let type = PlaybackSessionType(rawValue: typeValue),
                  let uuid = UserDefaults.standard.string(forKey: Settings.playbackSessionUuidKey)
            else {
                return nil
            }

            return PlaybackSession(type: type, uuid: uuid)
        }
        set(session) {
            if let session {
                UserDefaults.standard.set(session.type.rawValue, forKey: Settings.playbackSessionTypeKey)
                UserDefaults.standard.set(session.uuid, forKey: Settings.playbackSessionUuidKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Settings.playbackSessionTypeKey)
                UserDefaults.standard.removeObject(forKey: Settings.playbackSessionUuidKey)
            }
            UserDefaults.standard.removeObject(forKey: Settings.playbackSessionPausedKey)
            UserDefaults.standard.removeObject(forKey: Settings.playbackSessionLastEpisodeKey)

            NotificationCenter.postOnMainThread(notification: Constants.Notifications.playbackSessionChanged)
        }
    }


    static let playbackSessionLastEpisodeKey = "SJPlaybackSessionLastEpisode"

    /// The most recently played session episode — a paused session's collapsed view offers
    /// it as the "resume here" row.
    static var playbackSessionLastEpisodeUuid: String? {
        get {
            UserDefaults.standard.string(forKey: Settings.playbackSessionLastEpisodeKey)
        }
        set(uuid) {
            if let uuid {
                UserDefaults.standard.set(uuid, forKey: Settings.playbackSessionLastEpisodeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Settings.playbackSessionLastEpisodeKey)
            }
        }
    }

    static let playbackSessionFramedSessionKey = "SJPlaybackSessionFramedSession"
    static let playbackSessionFramedEpisodeKey = "SJPlaybackSessionFramedEpisode"
    static let playbackSessionFramedEpisodeQueuedKey = "SJPlaybackSessionFramedEpisodeQueued"

    /// Fork: which episode is playing FROM a session rather than from Up Next, and which session
    /// (its playback uuid). Local only (never synced): `PlaybackManager` owns it and treats the
    /// current episode as session-sourced only while this matches both the current episode and
    /// the active pointer — so a pointer changed from anywhere (sync, another device, a delete)
    /// or an Up Next head replaced by sync can never leave a stale "from session" framing behind,
    /// and a relaunch restores the framing instead of guessing it.
    static var playbackSessionFramedEpisode: (sessionUuid: String, episodeUuid: String)? {
        get {
            guard let sessionUuid = UserDefaults.standard.string(forKey: playbackSessionFramedSessionKey),
                  let episodeUuid = UserDefaults.standard.string(forKey: playbackSessionFramedEpisodeKey) else { return nil }
            return (sessionUuid, episodeUuid)
        }
        set {
            if let newValue {
                UserDefaults.standard.set(newValue.sessionUuid, forKey: playbackSessionFramedSessionKey)
                UserDefaults.standard.set(newValue.episodeUuid, forKey: playbackSessionFramedEpisodeKey)
            } else {
                UserDefaults.standard.removeObject(forKey: playbackSessionFramedSessionKey)
                UserDefaults.standard.removeObject(forKey: playbackSessionFramedEpisodeKey)
                UserDefaults.standard.removeObject(forKey: playbackSessionFramedEpisodeQueuedKey)
            }
        }
    }

    /// Fork: whether the framed session episode's Up Next row (it sits at the queue head while it
    /// plays) is a GENUINE Up Next entry — it was already queued before the session played it, or
    /// the user added it to Up Next while it played — rather than session-parking bookkeeping.
    /// A genuine row is kept queued when the episode leaves the head; a parked one is deleted.
    static var playbackSessionFramedEpisodeQueued: Bool {
        get { UserDefaults.standard.bool(forKey: playbackSessionFramedEpisodeQueuedKey) }
        set { UserDefaults.standard.set(newValue, forKey: playbackSessionFramedEpisodeQueuedKey) }
    }

    static let playbackSessionPausedKey = "SJPlaybackSessionPaused"

    /// Whether the saved session is paused: it stays collapsed in Up Next while the queue
    /// plays normally, and playing one of its episodes resumes it.
    static var playbackSessionPaused: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.playbackSessionPausedKey)
        }
        set(paused) {
            UserDefaults.standard.set(paused, forKey: Settings.playbackSessionPausedKey)
            NotificationCenter.postOnMainThread(notification: Constants.Notifications.playbackSessionChanged)
        }
    }

    // MARK: - Discover Region

    private static let chartRegion = "SJChartRegion"
    class func discoverRegion(discoverLayout: DiscoverLayout) -> String {
        return convertRegion(userRegion: userRegion(), discoverLayout: discoverLayout)
    }

    class func userRegion() -> String? {
        var userRegion: String?
        if let savedRegion = UserDefaults.standard.string(forKey: chartRegion) {
            userRegion = savedRegion.lowercased()
        } else if let region = (Locale.current as NSLocale).object(forKey: NSLocale.Key.countryCode) as? String {
            userRegion = region.lowercased()
        }
        return userRegion
    }

    private class func convertRegion(userRegion: String?, discoverLayout: DiscoverLayout) -> String {
        guard let userRegion else { return discoverLayout.defaultRegionCode }

        if let _ = discoverLayout.regions?[userRegion.lowercased()] {
            return userRegion
        }

        return discoverLayout.defaultRegionCode
    }

    class func setDiscoverRegion(region: String) {
        UserDefaults.standard.set(region, forKey: chartRegion)

        NotificationCenter.postOnMainThread(notification: Constants.Notifications.chartRegionChanged)

        if FeatureFlag.enableLocalizationHeaders.enabled {
            LocalizationHelper.update(userRegion: region)
        }
    }

    // MARK: - Auto Archiving

    static let autoArchivePlayedAfterKey = "AutoArchivePlayedAfer"
    class func autoArchivePlayedAfter() -> TimeInterval {
        UserDefaults.standard.double(forKey: Settings.autoArchivePlayedAfterKey)
    }

    class func setAutoArchivePlayedAfter(_ after: TimeInterval, userInitiated: Bool = false) {
        UserDefaults.standard.set(after, forKey: Settings.autoArchivePlayedAfterKey)

        guard userInitiated else { return }
        if let archiveTime = AutoArchiveAfterTime(rawValue: after) {
            trackValueChanged(.settingsAutoArchivePlayedChanged, value: archiveTime)
        }
    }

    static let autoArchiveInactiveAfterKey = "AutoArchiveInactiveAfer"
    class func autoArchiveInactiveAfter() -> TimeInterval {
        UserDefaults.standard.double(forKey: Settings.autoArchiveInactiveAfterKey)
    }

    class func setAutoArchiveInactiveAfter(_ after: TimeInterval, userInitiated: Bool = false) {
        UserDefaults.standard.set(after, forKey: Settings.autoArchiveInactiveAfterKey)

        guard userInitiated else { return }
        if let archiveTime = AutoArchiveAfterTime(rawValue: after) {
            trackValueChanged(.settingsAutoArchiveInactiveChanged, value: archiveTime)
        }
    }

    static let archiveStarredEpisodesKey = "ArchiveStarredEpisodes"
    class func archiveStarredEpisodes() -> Bool {
        UserDefaults.standard.bool(forKey: Settings.archiveStarredEpisodesKey)
    }

    class func setArchiveStarredEpisodes(_ archive: Bool, userInitiated: Bool = false) {
        UserDefaults.standard.set(archive, forKey: Settings.archiveStarredEpisodesKey)

        guard userInitiated else { return }
        trackValueToggled(.settingsAutoArchiveIncludeStarredToggled, enabled: archive)
    }

    // MARK: - App Info

    @objc class func appVersion() -> String {
        guard let infoDictionary = Bundle.main.infoDictionary, let shortVersion = infoDictionary["CFBundleShortVersionString"] as? String else {
            return "6.0" // this should never fail, but it's a nicer API to not return nil
        }

        return shortVersion
    }

    class func displayableVersion() -> String {
#if STAGING
        return L10n.appVersion(Settings.appVersion(), Settings.buildNumber()) + " - STAGING"
#else
        return L10n.appVersion(Settings.appVersion(), Settings.buildNumber())
#endif
    }

    class func buildNumber() -> String {
        guard let infoDictionary = Bundle.main.infoDictionary, let buildNumber = infoDictionary[kCFBundleVersionKey as String] as? String else {
            return "1" // this should never fail, but it's a nicer API to not return nil
        }

        return buildNumber
    }

    // MARK: - Sleep Time

    private static let customSleepTimeKey = "CustomSleepTime"
    static var customSleepTime: TimeInterval {
        get {
            let savedTime = UserDefaults.standard.double(forKey: Settings.customSleepTimeKey)
            if savedTime < Constants.Limits.minSleepTime { return Constants.Limits.minSleepTime }

            return savedTime
        }
        set {
            let adjustedTime = newValue < Constants.Limits.minSleepTime ? Constants.Limits.minSleepTime : newValue
            UserDefaults.standard.set(adjustedTime, forKey: Settings.customSleepTimeKey)
        }
    }

    static var sleepTimerNumberOfEpisodes: Int {
        get {
            UserDefaults.standard.object(forKey: "sleep_timer_custom_number_of_episodes") as? Int ?? 1
        }
        set {
            UserDefaults.standard.set(newValue, forKey: "sleep_timer_custom_number_of_episodes")
        }
    }

    // MARK: - CarPlay/Lock Screen actions

    static let mediaSessionActionsKey = "MediaSessionActions"
    static var extraMediaSessionActionsEnabled: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.mediaSessionActionsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Settings.mediaSessionActionsKey)

            NotificationCenter.postOnMainThread(notification: Constants.Notifications.extraMediaSessionActionsChanged)

            Settings.trackValueToggled(.settingsGeneralExtraPlaybackActionsToggled, enabled: newValue)
        }
    }

    // MARK: - Legacy Bluetooth Support

    static let legacyBtSupportKey = "LegacyBtSupport"
    static var legacyBluetoothModeEnabled: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.legacyBtSupportKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Settings.legacyBtSupportKey)
            Settings.trackValueToggled(.settingsGeneralLegacyBluetoothToggled, enabled: newValue)
        }
    }

    // MARK: - Publish Chapter Titles

    static let publishChapterTitlesKey = "PublishChapterTitles"
    static var publishChapterTitlesEnabled: Bool {
        get {
            if let isEnabled = UserDefaults.standard.value(forKey: Settings.publishChapterTitlesKey) as? Bool {
                return isEnabled
            }

            return true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Settings.publishChapterTitlesKey)
        }
    }

    // MARK: - User Episode Settings

    public static let userEpisodeSortByKey = "UserEpisodeSortBy"
    static var userEpisodeSortBy: Int32 {
        get {
            Int32(UserDefaults.standard.integer(forKey: userEpisodeSortByKey))
        }
        set {
            UserDefaults.standard.set(newValue, forKey: userEpisodeSortByKey)
        }
    }

    private static let userEpisodeAutoUploadKey = "UserEpisodeAutoUpload"
    class func userFilesAutoUpload() -> Bool {
        UserDefaults.standard.bool(forKey: userEpisodeAutoUploadKey)
    }

    class func setUserEpisodeAutoUpload(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: userEpisodeAutoUploadKey)
        trackValueToggled(.settingsFilesAutoUploadToCloudToggled, enabled: value)
    }

    static let userEpisodeAutoAddToUpNextKey = "UserEpisodeAutoAddToUpNext"
    static var userEpisodeAutoAddToUpNext: Bool {
        get {
            UserDefaults.standard.bool(forKey: userEpisodeAutoAddToUpNextKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: userEpisodeAutoAddToUpNextKey)
            trackValueToggled(.settingsFilesAutoAddUpNextToggled, enabled: newValue)
        }
    }

    static let userEpisodeRemoveFileAfterPlayingKey = "UserEpisodeRemoveFileAfterPlaying"
    static var userEpisodeRemoveFileAfterPlaying: Bool {
        get {
            UserDefaults.standard.bool(forKey: userEpisodeRemoveFileAfterPlayingKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: userEpisodeRemoveFileAfterPlayingKey)
            trackValueToggled(.settingsFilesDeleteLocalFileAfterPlayingToggled, enabled: newValue)
        }
    }

    static let userEpisodeRemoveFromCloudAfterPlayingKey = "UserEpisodeRemoveFromCloudAfterPlaying"
    class func userEpisodeRemoveFromCloudAfterPlaying() -> Bool {
        UserDefaults.standard.bool(forKey: userEpisodeRemoveFromCloudAfterPlayingKey)
    }

    class func setUserEpisodeRemoveFromCloudAfterPlayingKey(_ value: Bool) {
        UserDefaults.standard.set(value, forKey: userEpisodeRemoveFromCloudAfterPlayingKey)
        trackValueToggled(.settingsFilesDeleteCloudFileAfterPlayingToggled, enabled: value)
    }

    // MARK: Subscription Cancelled Acknowledgement

    private static let subscriptionCancelledAcknowledgedKey = "SJCancelledAcknowledged"
    static var subscriptionCancelledAcknowledged: Bool {
        get {
            UserDefaults.standard.bool(forKey: subscriptionCancelledAcknowledgedKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: subscriptionCancelledAcknowledgedKey)
        }
    }

    private static let subscriptionCancelledSurveyShowedKey = "SJCancelledSurveyShowed"
    static var subscriptionCancelledSurveyShown: Bool {
        get {
            UserDefaults.standard.bool(forKey: subscriptionCancelledSurveyShowedKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: subscriptionCancelledSurveyShowedKey)
        }
    }

    // MARK: Promotion Finished Acknowledgement

    static var promotionFinishedAcknowledged: Bool {
        get {
            UserDefaults.standard.bool(forKey: Constants.UserDefaults.promotionFinishedAcknowledged)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.promotionFinishedAcknowledged)
        }
    }

    // MARK: Plus Info Closed

    private static let plusInfoFilesSettingsClosedKey = "PlusInfoClosedFileSettings"
    static var plusInfoDismissedOnFilesSettings: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.plusInfoFilesSettingsClosedKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Settings.plusInfoFilesSettingsClosedKey)
        }
    }

    private static let plusInfoFilesAddClosedKey = "PlusInfoClosedFileAdd"
    static var plusInfoDismissedOnFilesAdd: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.plusInfoFilesAddClosedKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Settings.plusInfoFilesAddClosedKey)
        }
    }

    private static let plusInfoAppearanceClosedKey = "PlusInfoClosedAppearance"
    static var plusInfoDismissedOnAppearance: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.plusInfoAppearanceClosedKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Settings.plusInfoAppearanceClosedKey)
        }
    }

    private static let plusInfoWatchClosedKey = "PlusInfoClosedWatch"
    static var plusInfoDismissedOnWatch: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.plusInfoWatchClosedKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Settings.plusInfoWatchClosedKey)
        }
    }

    private static let plusInfoProfileClosedKey = "PlusInfoClosedProfile"
    static var plusInfoDismissedOnProfile: Bool {
        get {
            UserDefaults.standard.bool(forKey: Settings.plusInfoProfileClosedKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Settings.plusInfoProfileClosedKey)
        }
    }

    class func uniqueAppId() -> String? {
        if let appId = UserDefaults.standard.object(forKey: Constants.UserDefaults.appId) as? String {
            return appId
        }

        return nil
    }

    // MARK: What's new

    private static let whatsNewLastAcknowledgedKey = "SJWhatsNewLastAcknowledged"

    static var whatsNewLastAcknowledged: Int {
        get {
            UserDefaults.standard.integer(forKey: whatsNewLastAcknowledgedKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: whatsNewLastAcknowledgedKey)
        }
    }


    private static let lastWhatsNewShownKey = "LastWhatsNewShown"
    class var lastWhatsNewShown: String? {
        set {
            UserDefaults.standard.setValue(newValue, forKey: lastWhatsNewShownKey)
        }

        get {
            UserDefaults.standard.string(forKey: lastWhatsNewShownKey)
        }
    }

    static var shouldFollowSystemTheme: Bool {
        get {
            UserDefaults.standard.bool(forKey: Constants.UserDefaults.shouldFollowSystemThemeKey)
        }
        set(value) {
            UserDefaults.standard.set(value, forKey: Constants.UserDefaults.shouldFollowSystemThemeKey)
        }
    }

    // MARK: Player Actions

    fileprivate static let playerActionsKey = "PlayerActions"
    class func playerActions() -> [PlayerAction] {
        let defaultActions = PlayerAction.defaultActions.filter { $0.isAvailable }

        let playerActions = UserDefaults.standard.playerActions ?? defaultActions

        return playerActions + defaultActions.filter { !playerActions.contains($0) }
    }

    class func updatePlayerActions(_ actions: [PlayerAction]) {
        let actionInts = actions.map(\.intValue)
        UserDefaults.standard.set(actionInts, forKey: Settings.playerActionsKey)

        NotificationCenter.postOnMainThread(notification: Constants.Notifications.playerActionsUpdated)
    }

    // MARK: Multi Select Gesture

    static let multiSelectGestureKey = "MultiSelectGestureEnabled"
    class func multiSelectGestureEnabled() -> Bool {
        UserDefaults.standard.bool(forKey: multiSelectGestureKey)
    }

    class func setMultiSelectGestureEnabled(_ enabled: Bool, userInitiated: Bool = false) {
        UserDefaults.standard.set(enabled, forKey: multiSelectGestureKey)

        guard userInitiated else { return }
        Settings.trackValueToggled(.settingsGeneralMultiSelectGestureToggled, enabled: enabled)
    }

    // MARK: Multi Select Actions

    private static let multiSelectActionsKey = "MultiSelectActions"
    class func multiSelectActions() -> [MultiSelectAction] {
        let defaultActions: [MultiSelectAction] = [.addToSession, .removeFromSession, .markAsSeen, .markAsUnseen, .playNext, .playLast, .removeFromUpNext, .addToPlaylist, .download, .archive, .share, .markAsPlayed, .markAsUnplayed, .star]
        guard let savedInts = UserDefaults.standard.object(forKey: Settings.multiSelectActionsKey) as? [Int32] else {
            return defaultActions
        }

        let actions = savedInts.compactMap { MultiSelectAction(rawValue: $0) }

        // Make sure new items are shown
        return actions + defaultActions.filter { !actions.contains($0) }
    }

    class func updateMultiSelectActions(_ actions: [MultiSelectAction]) {
        let actionInts = actions.map(\.rawValue)
        UserDefaults.standard.set(actionInts, forKey: Settings.multiSelectActionsKey)
    }

    private static let listeningHistoryMultiSelectActionsKey = "ListeningHistoryMultiSelectActions"
    class func listeningHistoryMultiSelectActions() -> [MultiSelectAction] {
        let defaultActions: [MultiSelectAction] = [.addToSession, .playNext, .playLast, .removeFromUpNext, .download, .archive, .share, .removeListeningHistory, .markAsPlayed, .star]
        guard let savedInts = UserDefaults.standard.object(forKey: Settings.listeningHistoryMultiSelectActionsKey) as? [Int32] else {
            return defaultActions
        }

        let actions = savedInts.compactMap { MultiSelectAction(rawValue: $0) }

        // Make sure new items are shown
        return actions + defaultActions.filter { !actions.contains($0) }
    }

    class func updateListeningHistoryMultiSelectActions(_ actions: [MultiSelectAction]) {
        let actionInts = actions.map(\.rawValue)
        UserDefaults.standard.set(actionInts, forKey: Settings.listeningHistoryMultiSelectActionsKey)
    }

    private static let filesMultiSelectActionsKey = "FilesMultiSelectActionsV2"
    class func fileMultiSelectActions() -> [MultiSelectAction] {
        guard let savedInts = UserDefaults.standard.object(forKey: Settings.filesMultiSelectActionsKey) as? [Int32] else {
            return [.playNext, .playLast, .download, .markAsPlayed, .delete]
        }

        let actions = savedInts.compactMap { MultiSelectAction(rawValue: $0) }

        return actions
    }

    class func updateFilesMultiSelectActions(_ actions: [MultiSelectAction]) {
        let actionInts = actions.map(\.rawValue)
        UserDefaults.standard.set(actionInts, forKey: Settings.filesMultiSelectActionsKey)
    }

    // Fork: multi-select actions for session rows — aligned with the session swipe
    // actions (no queue moves/removal; sessions aren't queue rows).
    private static let sessionMultiSelectActionsKey = "SessionMultiSelectActions"
    class func sessionMultiSelectActions() -> [MultiSelectAction] {
        let defaultActions: [MultiSelectAction] = [.removeFromSession, .playNext, .playLast, .download, .markAsPlayed, .archive, .addToPlaylist, .star]
        // Everything here is already in a session, and session rows aren't queue rows — so
        // "Add to Session" and the queue-structural moves never make sense in this world.
        // Filtering here (not just in the default) also scrubs a stale or synced saved list.
        let excluded: Set<MultiSelectAction> = [.addToSession, .moveToTop, .moveToBottom, .removeFromUpNext]
        let saved = (UserDefaults.standard.object(forKey: Settings.sessionMultiSelectActionsKey) as? [Int32])?.compactMap { MultiSelectAction(rawValue: $0) }
        let actions = saved ?? defaultActions
        // Keep saved order, append any newly added defaults, then drop the inapplicable ones.
        return (actions + defaultActions.filter { !actions.contains($0) }).filter { !excluded.contains($0) }
    }

    class func updateSessionMultiSelectActions(_ actions: [MultiSelectAction]) {
        let actionInts = actions.map(\.rawValue)
        UserDefaults.standard.set(actionInts, forKey: Settings.sessionMultiSelectActionsKey)
    }

    private static let upNextMultiSelectActionsKey = "UpNextMultiSelectActions"
    class func upNextMultiSelectActions() -> [MultiSelectAction] {
        let defaultActions: [MultiSelectAction] = [.moveToTop, .moveToBottom, .removeFromUpNext, .addToSession, .download, .markAsPlayed, .archive, .addToPlaylist, .star]
        // Everything here is already queued, so "Add to Up Next" (Play Next / Play Last) is
        // redundant with the move actions and never makes sense in this world. Filtering here
        // (not just in the default) also scrubs a stale or synced saved list.
        let excluded: Set<MultiSelectAction> = [.playNext, .playLast]
        let saved = (UserDefaults.standard.object(forKey: Settings.upNextMultiSelectActionsKey) as? [Int32])?.compactMap { MultiSelectAction(rawValue: $0) }
        let actions = saved ?? defaultActions
        // Keep saved order, append any newly added defaults, then drop the inapplicable ones.
        return (actions + defaultActions.filter { !actions.contains($0) }).filter { !excluded.contains($0) }
    }

    class func updateUpNextMultiSelectActions(_ actions: [MultiSelectAction]) {
        let actionInts = actions.map(\.rawValue)
        UserDefaults.standard.set(actionInts, forKey: Settings.upNextMultiSelectActionsKey)
    }

    // MARK: - Password changed and watch requires update

    class func loginDetailsUpdated() -> Bool {
        UserDefaults.standard.bool(forKey: Constants.UserDefaults.loginDetailsUpdated)
    }

    class func clearLoginDetailsUpdated() {
        UserDefaults.standard.set(false, forKey: Constants.UserDefaults.loginDetailsUpdated)
    }

    class func setLoginDetailsUpdated() {
        UserDefaults.standard.set(true, forKey: Constants.UserDefaults.loginDetailsUpdated)
    }

    // MARK: - Watch number of episodes to auto sync from the Up Next queue

    static var watchAutoDownloadUpNextEnabled: Bool {
        get {
            guard let isEnabled = UserDefaults.standard.object(forKey: Constants.UserDefaults.watchAutoDownloadUpNextEnabled) as? Bool else {
                return false
            }

            return isEnabled
        }
        set(isEnabled) {
            UserDefaults.standard.set(isEnabled, forKey: Constants.UserDefaults.watchAutoDownloadUpNextEnabled)

            trackValueToggled(.settingsAppleWatchAutoDownloadUpNextToggled, enabled: isEnabled)
        }
    }

    static var watchAutoDownloadUpNextCount: Int {
        get {
            guard let numEpisodes = UserDefaults.standard.object(forKey: Constants.UserDefaults.watchAutoDownloadUpNextCount) as? Int else {
                return 3
            }

            return numEpisodes
        }
        set(numEpisodes) {
            UserDefaults.standard.set(numEpisodes, forKey: Constants.UserDefaults.watchAutoDownloadUpNextCount)
            trackValueChanged(.settingsAppleWatchAutoDownloadEpisodesChanged, value: numEpisodes)
        }
    }

    static var watchAutoDeleteUpNext: Bool {
        get {
            guard let isEnabled = UserDefaults.standard.object(forKey: Constants.UserDefaults.watchAutoDeleteUpNext) as? Bool else {
                return true
            }

            return isEnabled
        }
        set(isEnabled) {
            UserDefaults.standard.set(isEnabled, forKey: Constants.UserDefaults.watchAutoDeleteUpNext)
            trackValueToggled(.settingsAppleWatchAutoDownloadDeleteDownloadsToggled, enabled: isEnabled)
        }
    }

    // MARK: - App Store Review Requests

    class func addReviewRequested() {
        var reviewRequestDates = Self.reviewRequestDates()
        reviewRequestDates.append(Date())
        UserDefaults.standard.set(reviewRequestDates, forKey: Constants.UserDefaults.reviewRequestDates)
    }

    class func reviewRequestDates() -> [Date] {
        UserDefaults.standard.array(forKey: Constants.UserDefaults.reviewRequestDates) as? [Date] ?? [Date]()
    }

    class func resetReviewRequests() {
        UserDefaults.standard.removeObject(forKey: Constants.UserDefaults.reviewRequestDates)
    }

    // MARK: - User Satisfaction Survey

    class func addSurveyPresented() {
        var surveyDates = Self.surveyPresentationDates()
        surveyDates.append(Date())
        UserDefaults.standard.set(surveyDates, forKey: Constants.UserDefaults.surveyPresentationDates)
    }

    class func surveyPresentationDates() -> [Date] {
        UserDefaults.standard.array(forKey: Constants.UserDefaults.surveyPresentationDates) as? [Date] ?? [Date]()
    }

    class func lastSurveyNotReallyDate() -> Date? {
        UserDefaults.standard.object(forKey: Constants.UserDefaults.lastSurveyNotReallyDate) as? Date
    }

    class func setSurveyNotReallyResponse() {
        UserDefaults.standard.set(Date(), forKey: Constants.UserDefaults.lastSurveyNotReallyDate)
    }

    class func resetSurveyData() {
        UserDefaults.standard.removeObject(forKey: Constants.UserDefaults.surveyPresentationDates)
        UserDefaults.standard.removeObject(forKey: Constants.UserDefaults.lastSurveyNotReallyDate)
    }

    // MARK: - Tracks

    class func setAnalytics(optOut: Bool) {
        UserDefaults.standard.set(optOut, forKey: Constants.UserDefaults.analyticsOptOut)
    }

    class func analyticsOptOut() -> Bool {
        UserDefaults.standard.bool(forKey: Constants.UserDefaults.analyticsOptOut)
    }

    // MARK: - Sleep Timer (internal)

    class var sleepTimerFinishedDate: Date? {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.sleepTimerFinishedDate)
        }

        get {
            UserDefaults.standard.object(forKey: Constants.UserDefaults.sleepTimerFinishedDate) as? Date
        }
    }

    class var sleepTimerLastSetting: SleepTimerManager.SleepTimerSetting? {
        set {
            UserDefaults.standard.setJSONObject(newValue, forKey: Constants.UserDefaults.sleepTimerSetting)
        }

        get {
            try? UserDefaults.standard.jsonObject(SleepTimerManager.SleepTimerSetting.self, forKey: Constants.UserDefaults.sleepTimerSetting)
        }
    }

    // MARK: - End of Year 2022

    class func showBadgeForEndOfYear(_ year: Int) -> Bool {
        let key = String(format: Constants.UserDefaults.showBadgeForEndOfYear, year)
        return UserDefaults.standard.bool(forKey: key)
    }

    class func setShowBadgeForEndOfYear(_ newValue: Bool, year: Int) {
        let key = String(format: Constants.UserDefaults.showBadgeForEndOfYear, year)
        UserDefaults.standard.set(newValue, forKey: key)
    }

    class func hasShownModalForEndOfYear(_ year: Int) -> Bool {
        let key = String(format: Constants.UserDefaults.modalHasBeenShown, year)
        return UserDefaults.standard.bool(forKey: key)
    }

    class func setHasShownModalForEndOfYear(_ newValue: Bool, year: Int) {
        let key = String(format: Constants.UserDefaults.modalHasBeenShown, year)
        UserDefaults.standard.set(newValue, forKey: key)
    }

    class func hasSyncedEpisodesForPlayback(year: Int) -> Bool {
        let key = String(format: Constants.UserDefaults.hasSyncedEpisodesForPlayback, year)
        return UserDefaults.standard.bool(forKey: key)
    }

    class func setHasSyncedEpisodesForPlayback(_ newValue: Bool, year: Int) {
        let key = String(format: Constants.UserDefaults.hasSyncedEpisodesForPlayback, year)
        UserDefaults.standard.set(newValue, forKey: key)
    }

    class func hasSyncedEpisodesForPlaybackAsPlusUser(year: Int) -> Bool {
        let key = String(format: Constants.UserDefaults.hasSyncedEpisodesForPlaybackAsPlusUser, year)
        return UserDefaults.standard.bool(forKey: key)
    }

    /// Whether the user was plus or not by the time the sync happened
    class func setHasSyncedEpisodesForPlaybackAsPlusUser(_ newValue: Bool, year: Int) {
        let key = String(format: Constants.UserDefaults.hasSyncedEpisodesForPlaybackAsPlusUser, year)
        UserDefaults.standard.set(newValue, forKey: key)
    }

    class var top5PodcastsListLink: String? {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.top5PodcastsListLink)
        }

        get {
            UserDefaults.standard.string(forKey: Constants.UserDefaults.top5PodcastsListLink)
        }
    }

    static var shouldShowInitialOnboardingFlow: Bool {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.shouldShowInitialOnboardingFlow)
        }
        get {
            UserDefaults.standard.bool(forKey: Constants.UserDefaults.shouldShowInitialOnboardingFlow)
        }
    }

    static var hasSeenInitialOnboardingBefore: Bool {
        get {
            UserDefaults.standard.object(forKey: Constants.UserDefaults.shouldShowInitialOnboardingFlow) != nil
        }
    }

    // MARK: - Embedded Artwork

    static var loadEmbeddedImages: Bool {
        get {
            UserDefaults.standard.bool(forKey: Constants.UserDefaults.loadEmbeddedImages)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.loadEmbeddedImages)
            Settings.trackValueToggled(.settingsAppearanceUseEmbeddedArtworkToggled, enabled: newValue)
        }
    }

    // MARK: - Autoplay

    static var autoplay: Bool {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.autoplay)
        }
        get {
            UserDefaults.standard.bool(forKey: Constants.UserDefaults.autoplay)
        }
    }

    // MARK: - Audio only

    /// When enabled, video episodes play as audio only. Backed by `ServerSettings` so it syncs with the server.
    static var audioOnly: Bool {
        set {
            ServerSettings.setAudioOnly(newValue)
        }
        get {
            ServerSettings.audioOnly()
        }
    }

    // MARK: - Generated chapters

    /// When enabled, AI-generated chapters are hidden from the player. Stored as the inverse of the positive
    /// "Generated chapters" toggle and backed by `ServerSettings` so it syncs globally with the server.
    static var disableAiChapters: Bool {
        set {
            ServerSettings.setDisableAiChapters(newValue)
        }
        get {
            ServerSettings.disableAiChapters()
        }
    }

    private static let translateGeneratedChaptersKey = "TranslateGeneratedChapters"

    /// Fork: translate generated chapter titles, which Pocket Casts only produces in English, into the
    /// podcast's own language. On by default; local to the device.
    static var translateGeneratedChapters: Bool {
        get {
            UserDefaults.standard.object(forKey: translateGeneratedChaptersKey) as? Bool ?? true
        }
        set {
            UserDefaults.standard.set(newValue, forKey: translateGeneratedChaptersKey)
        }
    }

    // MARK: - What's New

    /// Whether Profile shows a dot when What's New has unread messages. Turning it off leaves the messages
    /// unread. Backed by `ServerSettings` so it syncs globally with the server.
    static var showWhatsNewDot: Bool {
        set {
            ServerSettings.setShowWhatsNewDot(newValue)
        }
        get {
            ServerSettings.showWhatsNewDot()
        }
    }

    // MARK: - Sleep Timer

    static var autoRestartSleepTimer: Bool {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.autoRestartSleepTimer)
        }
        get {
            UserDefaults.standard.object(forKey: Constants.UserDefaults.autoRestartSleepTimer) as? Bool ?? true
        }
    }

    static var shakeToRestartSleepTimer: Bool {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.shakeToRestartSleepTimer)
        }
        get {
            UserDefaults.standard.bool(forKey: Constants.UserDefaults.shakeToRestartSleepTimer)
        }
    }

    // MARK: - Headphone Controls

    static var headphonesPreviousAction: HeadphoneControlAction {
        get {
            Constants.UserDefaults.headphones.previousAction.unlockedValue
        }

        set {
            Constants.UserDefaults.headphones.previousAction.save(newValue)
        }
    }

    static var headphonesNextAction: HeadphoneControlAction {
        get {
            Constants.UserDefaults.headphones.nextAction.unlockedValue
        }

        set {
            Constants.UserDefaults.headphones.nextAction.save(newValue)
        }
    }


    /// Returns whether the bookmark creation sound option is enabled
    static var isPlayBookmarkCreationSoundAvailable: Bool {
        [Settings.headphonesNextAction, Settings.headphonesPreviousAction].contains(.addBookmark)
    }

    /// Determines if we should play the sound when a bookmark is created
    static var shouldPlayBookmarkSound: Bool {
        isPlayBookmarkCreationSoundAvailable && playBookmarkCreationSound
    }

    static var playBookmarkCreationSound: Bool {
        get {
            Constants.UserDefaults.bookmarks.creationSound.value
        }

        set {
            Constants.UserDefaults.bookmarks.creationSound.save(newValue)
        }
    }

    static var darkUpNextTheme: Bool {
        get {
            Constants.UserDefaults.appearance.darkUpNextTheme.value
        }

        set {
            Constants.UserDefaults.appearance.darkUpNextTheme.save(newValue)
        }
    }

    static var tabBarMinimizingEnabled: Bool {
        get { Constants.UserDefaults.appearance.tabBarMinimizingEnabled.value }
        set { Constants.UserDefaults.appearance.tabBarMinimizingEnabled.save(newValue) }
    }

    static var skipBackTime: Int {
        get {
            ServerSettings.skipBackTime()
        }
        set {
            ServerSettings.setSkipBackTime(newValue)
        }
    }

    static var skipForwardTime: Int {
        get {
            ServerSettings.skipForwardTime()
        }
        set {
            ServerSettings.setSkipForwardTime(newValue)
        }
    }

    static var playerBookmarksSort: Binding<BookmarkSortOption> {
        Binding {
            Constants.UserDefaults.bookmarks.playerSort.value
        } set: { newValue in
            Constants.UserDefaults.bookmarks.playerSort.save(newValue)
        }
    }

    static var episodeBookmarksSort: Binding<BookmarkSortOption> {
        Binding {
            Constants.UserDefaults.bookmarks.episodeSort.value
        } set: { newValue in
            Constants.UserDefaults.bookmarks.episodeSort.save(newValue)
        }
    }

    static var podcastBookmarksSort: Binding<BookmarkSortOption> {
        Binding {
            Constants.UserDefaults.bookmarks.podcastSort.value
        } set: { newValue in
            Constants.UserDefaults.bookmarks.podcastSort.save(newValue)
        }
    }

    static var profileBookmarksSort: Binding<BookmarkSortOption> {
        Binding {
            Constants.UserDefaults.bookmarks.profileSort.value
        } set: { newValue in
            Constants.UserDefaults.bookmarks.profileSort.save(newValue)
        }
    }

    static var appBadge: AppBadge? {
        get {
            AppBadge(rawValue: Int32(UserDefaults.standard.integer(forKey: Constants.UserDefaults.appBadge)))
        }
        set {
            UserDefaults.standard.set(newValue?.rawValue, forKey: Constants.UserDefaults.appBadge)
        }
    }

    static var appBadgeFilterUuid: String? {
        get {
            UserDefaults.standard.string(forKey: Constants.UserDefaults.appBadgeFilterUuid)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.appBadgeFilterUuid)
        }
    }

    // MARK: - Kids Profile

    static var shouldHideBanner: Bool {
        get {
            UserDefaults.standard.bool(forKey: Constants.UserDefaults.kidsProfile.shouldHideBanner)
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.kidsProfile.shouldHideBanner)
        }
    }

    // MARK: - Referrals Show Tip

    static var referralURL: String? {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.referrals.claimURL) as? String
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.referrals.claimURL)
        }
    }

    // MARK: - Podcast Feed Reload

    static var shouldShowPodcastFeeReloadTip: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.podcastFeedReload.showTip) as? Bool ?? true
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.podcastFeedReload.showTip)
        }
    }

    // MARK: - Manage Downloads

    class var manageDownloadsLastCheckDate: Date? {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.manageDownloads.lastCheckDate)
        }

        get {
            UserDefaults.standard.object(forKey: Constants.UserDefaults.manageDownloads.lastCheckDate) as? Date
        }
    }

    // MARK: - Smart Folders Upsell display
    class var suggestedFoldersLastUpsellDate: Date? {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.suggestedFolders.lastUpsellDate)
        }

        get {
            UserDefaults.standard.object(forKey: Constants.UserDefaults.suggestedFolders.lastUpsellDate) as? Date
        }
    }

    class var suggestedFoldersUpsellCount: Int {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.suggestedFolders.upsellCount)
        }

        get {
            UserDefaults.standard.object(forKey: Constants.UserDefaults.suggestedFolders.upsellCount) as? Int ?? 0
        }
    }

    class var suggestedFoldersLastPodcastsUsed: String? {
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.suggestedFolders.lastPodcastsUsed)
        }

        get {
            UserDefaults.standard.object(forKey: Constants.UserDefaults.suggestedFolders.lastPodcastsUsed) as? String
        }
    }

    // MARK: - Podcast View Changes Tip

    static var shouldShowPodcastViewChangesTip: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.podcastViewChanges.showTip) as? Bool ?? true
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.podcastViewChanges.showTip)
        }
    }

    // MARK: - Recent Played Sorting Tip

    static var shouldShowRecentlyPlayedSortingTip: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.shouldShowRecentlyPlayedSortingTip) as? Bool ?? true
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.shouldShowRecentlyPlayedSortingTip)
        }
    }

    // MARK: - Up Next Sort by Duration Tip

    // Defaults to true so upgrading users are told about the new duration sort once; AppDelegate suppresses it for fresh installs.
    static var shouldShowUpNextSortDurationTip: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.shouldShowUpNextSortDurationTip) as? Bool ?? true
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.shouldShowUpNextSortDurationTip)
        }
    }

    // MARK: - Smart Bookmarks Promo

    static var shouldShowBookmarksPlayerTip: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.bookmarks.showPlayerTip) as? Bool ?? true
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.bookmarks.showPlayerTip)
        }
    }

    // MARK: - Playlists

    static var shouldShowNewFilterTip: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.newFilterTip) as? Bool ?? true
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.newFilterTip)
        }
    }

    static var shouldShowNewFilterTipInCreationView: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.newFilterTipCreationView) as? Bool ?? true
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.newFilterTipCreationView)
        }
    }

    static var shouldShowDragAndDropTip: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.playlistDragAndDropTip) as? Bool ?? false
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.playlistDragAndDropTip)
        }
    }

    static var shouldShowPlaylistsOnboarding: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.playlistsOnboarding) as? Bool ?? true
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.playlistsOnboarding)
        }
    }

    static var firstTimePlaylistCreated: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.firstTimePlaylistCreated) as? Bool ?? true
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.firstTimePlaylistCreated)
        }
    }

    static var saveCurrentUpNextQueueIntoPlaylist: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.saveCurrentUpNextQueueIntoPlaylist) as? Bool ?? true
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.saveCurrentUpNextQueueIntoPlaylist)
        }
    }

    static var shouldResultEndOfYearSyncStatus: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.shouldResultEndOfYearSyncStatus) as? Bool ?? true
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.shouldResultEndOfYearSyncStatus)
        }
    }

    // MARK: - Debug IAP in TF builds

    static var shouldEnableIAPInTestFlightBuilds: Bool = false

    // MARK: - Informational Banner
#if !os(watchOS) && !APPCLIP && !os(tvOS)
    static func dismissBanner(for type: InformationalBannerType) {
        UserDefaults.standard.set(true, forKey: "kInformational\(type.rawValue.capitalized)Banner")
    }

    static func shouldShowBanner(for type: InformationalBannerType) -> Bool {
        return !UserDefaults.standard.bool(forKey: "kInformational\(type.rawValue.capitalized)Banner")
    }
#endif

    // MARK: - Notifications
    static var notificationsNewEpisodes: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.notifications.newEpisodes) as? Bool ?? false
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.notifications.newEpisodes)
        }
    }

    static var notificationsDailyReminders: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.notifications.dailyReminders) as? Bool ?? false
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.notifications.dailyReminders)
        }
    }

    static var notificationsNewFeaturesAndTips: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.notifications.newFeaturesAndTips) as? Bool ?? false
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.notifications.newFeaturesAndTips)
        }
    }

    static var notificationsRecommendations: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.notifications.recommendations) as? Bool ?? false
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.notifications.recommendations)
        }
    }

    static var notificationsOffers: Bool {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.notifications.offers) as? Bool ?? false
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.notifications.offers)
        }
    }

    static var notificationsLastTriggerDate: [String: Date] {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.notifications.triggerDates) as? [String: Date] ?? [:]
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.notifications.triggerDates)
        }
    }

    // MARK: - Encourage Account Creation

    /// Anchor for the Encourage Account Creation modal cadence; reset when shown. Not reset on
    /// sign-out (targets any logged-out user); set once on fresh install for a full grace interval.
    static var encourageAccountCreationReferenceDate: Date? {
        get {
            UserDefaults.standard.value(forKey: Constants.UserDefaults.encourageAccountCreationReferenceDate) as? Date
        }
        set {
            UserDefaults.standard.setValue(newValue, forKey: Constants.UserDefaults.encourageAccountCreationReferenceDate)
        }
    }

    /// How long to wait between showings of the Encourage Account Creation modal (60 days).
    static let encourageAccountCreationInterval: TimeInterval = 60.days

    /// Whether to show the modal this launch: on the first eligible launch, once the interval elapses,
    /// or when the anchor is ahead of `now` (a restored future date). Params injectable for tests.
    static func shouldShowEncourageAccountCreationModal(
        now: Date = Date(),
        isEligible: Bool = FeatureFlag.encourageAccountCreation.enabled && !SyncManager.isUserLoggedIn(),
        referenceDate: Date? = encourageAccountCreationReferenceDate,
        interval: TimeInterval = encourageAccountCreationInterval
    ) -> Bool {
        guard isEligible else { return false }
        guard let referenceDate else { return true }
        let elapsed = now.timeIntervalSince(referenceDate)
        return elapsed >= interval || elapsed < 0 // anchor ahead of now (clock/backup skew)
    }

    // MARK: - VoiceBoostN

    static var isVoiceBoostNEnabled: Bool {
        get {
            guard FeatureFlag.voiceBoostN.enabled else { return false }
            if UserDefaults.standard.object(forKey: Constants.UserDefaults.voiceBoostNEnabled) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Constants.UserDefaults.voiceBoostNEnabled)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Constants.UserDefaults.voiceBoostNEnabled)
            FileLog.shared.addMessage("[Settings] VoiceBoostN \(newValue ? "enabled" : "disabled")")
        }
    }

    // MARK: - Database (internal)

    class var upgradedIndexes: Bool {
        set {
            UserDefaults.standard.setValue(newValue, forKey: "upgraded_indexes_v4")
        }

        get {
            UserDefaults.standard.bool(forKey: "upgraded_indexes_v4")
        }
    }

    class var lastAppVersionThatRunVacuum: String? {
        set {
            UserDefaults.standard.setValue(newValue, forKey: "last_app_version_that_run_vacuum")
        }

        get {
            UserDefaults.standard.string(forKey: "last_app_version_that_run_vacuum")
        }
    }

    // MARK: - Variables that are loaded/changed through Firebase

    #if !os(watchOS)
        class func minTimeBetweenProgressSaves() -> TimeInterval {
            remoteMsToTime(key: Constants.RemoteParams.periodicSaveTimeMs)
        }

        class func podcastSearchDebounceTime() -> TimeInterval {
            if FeatureFlag.searchPredictive.enabled {
                return 0.2
            } else {
                return remoteMsToTime(key: Constants.RemoteParams.podcastSearchDebounceMs)
            }
        }

        class func episodeSearchDebounceTime() -> TimeInterval {
            remoteMsToTime(key: Constants.RemoteParams.episodeSearchDebounceMs)
        }

        static var endOfYearRequireAccount: Bool {
            let remote = RemoteConfig.remoteConfig().configValue(forKey: Constants.RemoteParams.endOfYearRequireAccount)
            return remote.boolValue
        }

        static var addMissingEpisodes: Bool {
            let remote = RemoteConfig.remoteConfig().configValue(forKey: Constants.RemoteParams.addMissingEpisodes)
            return remote.boolValue
        }

        static var plusCloudStorageLimit: Int {
            RemoteConfig.remoteConfig().configValue(forKey: Constants.RemoteParams.customStorageLimitGB).numberValue.intValue
        }

        static var patronCloudStorageLimit: Int {
            RemoteConfig.remoteConfig().configValue(forKey: Constants.RemoteParams.patronCloudStorageGB).numberValue.intValue
        }

        static var errorLogoutHandling: Bool {
            return RemoteConfig.remoteConfig().configValue(forKey: Constants.RemoteParams.errorLogoutHandling).boolValue
        }

    static var slumberPromoCode: String? {
        RemoteConfig.remoteConfig().configValue(forKey: Constants.RemoteParams.slumberStudiosPromoCode).stringValue
    }

        private class func remoteMsToTime(key: String) -> TimeInterval {
            let remoteMs = RemoteConfig.remoteConfig().configValue(forKey: key)

            return TimeInterval(remoteMs.numberValue.doubleValue / 1000)
        }
    #endif
}

extension Settings {
    static func trackValueChanged(_ event: AnalyticsEvent, value: Any) {
        Analytics.track(event, properties: ["value": value])
    }

    static func trackValueToggled(_ event: AnalyticsEvent, enabled: Bool) {
        Analytics.track(event, properties: ["enabled": enabled])
    }
}

#if !os(watchOS) && !os(tvOS)
extension L10n {
    static var plusCloudStorageLimit: String {
        plusCloudStorageLimitFormat(Settings.plusCloudStorageLimit.localized())
    }

    static var patronCloudStorageLimit: String {
        plusCloudStorageLimitFormat(Settings.patronCloudStorageLimit.localized())
    }
}
#endif

extension HeadphoneControl {
    init(action: HeadphoneControlAction) {
        switch action {
        case .addBookmark:
            self = .addBookmark
        case .nextChapter:
            self = .nextChapter
        case .previousChapter:
            self = .previousChapter
        case .skipBack:
            self = .skipBack
        case .skipForward:
            self = .skipForward
        }
    }

    var action: HeadphoneControlAction {
        switch self {
        case .addBookmark:
            return .addBookmark
        case .nextChapter:
            return .nextChapter
        case .previousChapter:
            return .previousChapter
        case .skipBack:
            return .skipBack
        case .skipForward:
            return .skipForward
        }
    }
}

extension UserDefaults {
    var playerActions: [PlayerAction]? {
        guard let savedInts = UserDefaults.standard.object(forKey: Settings.playerActionsKey) as? [Int] else {
            return nil
        }

        return savedInts
            .compactMap { PlayerAction(int: $0) }
            .filter { $0.isAvailable }
    }
}

// MARK: - Playback Session

enum PlaybackSessionType: String {
    case podcast
    case playlist
    case smartPlaylist
}

/// Supplies a session's episodes in display order. The main app injects an implementation
/// at launch (`EpisodesDataManager`); targets without one simply never advance a session.
protocol PlaybackSessionEpisodeSource {
    func orderedEpisodes(for session: PlaybackSession) -> [BaseEpisode]
}

/// A temporary playback source that plays instead of the Up Next queue: a podcast (in its
/// own sort order), a manual playlist, or a smart playlist. The queue is never modified;
/// when the session runs out of unfinished episodes, playback returns to the queue.
struct PlaybackSession: Equatable {
    let type: PlaybackSessionType
    let uuid: String

    /// Injected by the app at launch; see `PlaybackSessionEpisodeSource`.
    static var episodeSource: PlaybackSessionEpisodeSource?

    var title: String? {
        switch type {
        case .podcast:
            return DataManager.shared.findPodcast(uuid: uuid, includeUnsubscribed: true)?.title
        case .playlist, .smartPlaylist:
            return DataManager.shared.findPlaylist(uuid: uuid)?.playlistName
        }
    }

    /// The session's full episode list in display order (empty without an injected source).
    func orderedEpisodes() -> [BaseEpisode] {
        Self.episodeSource?.orderedEpisodes(for: self) ?? []
    }

    /// Whether an episode is still to be played: not finished and not archived. A manual
    /// playlist's session keeps its played and archived episodes, so playback skips them.
    static func isPlayable(_ episode: BaseEpisode) -> Bool {
        !episode.played() && !episode.archived
    }

    /// The session's unfinished episodes in order, excluding the given (currently playing)
    /// one. Episodes only leave the session when they finish — jumping around the list
    /// doesn't discard the ones skipped over.
    func remainingEpisodes(excluding episodeUuid: String?) -> [BaseEpisode] {
        orderedEpisodes().filter { Self.isPlayable($0) && $0.uuid != episodeUuid }
    }

    /// The episode to play after the given one finishes: the first unfinished episode
    /// after it in the session's order, wrapping back to earlier unfinished episodes when
    /// the tail is done. nil only when everything is finished (the session is over).
    ///
    /// Fork: `excluding` skips further episodes too — e.g. ones being removed from the lineup at
    /// the same time, so the next episode can be picked BEFORE the removal (once `episodeUuid` is
    /// gone from the lineup it can no longer anchor the search, which would restart from the top).
    func nextEpisode(after episodeUuid: String?, excluding: Set<String> = []) -> BaseEpisode? {
        let episodes = orderedEpisodes()
        let isCandidate: (BaseEpisode) -> Bool = { Self.isPlayable($0) && $0.uuid != episodeUuid && !excluding.contains($0.uuid) }
        let startIndex = episodeUuid.flatMap { uuid in episodes.firstIndex(where: { $0.uuid == uuid }).map { $0 + 1 } } ?? 0
        if startIndex < episodes.count, let next = episodes[startIndex...].first(where: isCandidate) {
            return next
        }
        return episodes.first(where: isCandidate)
    }

    /// Fork: where this session picks up when it's resumed — the stored resume point
    /// (`Settings.playbackSessionLastEpisodeUuid`, only meaningful while this is the active
    /// pointer) when it's still an unfinished member, else the next unfinished episode after it
    /// (the first one when there's no usable resume point). `excluding` skips an episode, e.g. the
    /// one being removed. nil when nothing is left to play.
    func resumeEpisode(excluding episodeUuid: String? = nil) -> BaseEpisode? {
        let resumeUuid = Settings.playbackSession == self ? Settings.playbackSessionLastEpisodeUuid : nil
        if let resumeUuid, resumeUuid != episodeUuid,
           let resume = orderedEpisodes().first(where: { $0.uuid == resumeUuid }), Self.isPlayable(resume) {
            return resume
        }
        return nextEpisode(after: resumeUuid, excluding: episodeUuid.map { [$0] } ?? [])
    }

    func remainingCount(excluding episodeUuid: String?) -> Int {
        remainingEpisodes(excluding: episodeUuid).count
    }
}
