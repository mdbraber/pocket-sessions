import Foundation
import PocketCastsUtils
import UIKit

/// Fork: syncs the fork's settings through iCloud's key-value store — small scalar
/// keys where last-writer-wins is the right semantic (mirror switches, filters,
/// badges, per-tab sorts, and the active playback-session pointer, which other
/// devices adopt without auto-playing, exactly like stock's Up Next). Without the
/// iCloud entitlement the KV store just never propagates; the app stays local-only.
final class ForkSettingsSync {
    static let shared = ForkSettingsSync()

    /// Exact keys that sync verbatim.
    private static let exactKeys: [String] = [
        "SJEpisodesFilterOn",
        Settings.mirrorUpNextToSessionKey,
        Settings.mirrorSessionToUpNextKey,
        Settings.sessionAutoAddLimitKey,
        InboxManager.deliveredToSessionKey,
        Settings.playlistsBadgeKey,
        Settings.badgeKey,
        "SJInboxAddToSessionMode",
        "SJRemoveFromSessionMode",
        "SJPlaylistsHideSessions",
        Settings.showManualSessionsKey,
        Settings.showSmartPlaylistSessionsKey,
        Settings.showPodcastSessionFoldersKey,
        Settings.showPodcastSessionPodcastsKey,
        Settings.hideEmptySessionsKey,
        Settings.sessionListSortKey,
        Settings.sessionListGroupByKey,
        Settings.sessionListGroupsReversedKey,
        // Which smart playlists are NOT session playlists — a per-playlist opt-out, so it
        // has to travel with the playlist to every device or the Session tab reappears there.
        Settings.playlistsOptedOutOfSessionKey,
        "SJPlaylistsSortOrder",
        "SJPlaylistsLibraryType",
        "SJInboxGroupBy",
        "SJInboxGroupLimit",
        "SJGlobalInboxOptOutPodcasts",
        "SJInboxConditionalPodcasts",
        Settings.playbackSessionTypeKey,
        Settings.playbackSessionUuidKey,
        // Playlist folders are fork-only (upstream has no such concept), so they have no
        // other sync channel. Both are plist values — a JSON blob of folders and a
        // playlistUuid->folderUuid map — and low-churn, so KV last-writer-wins fits.
        "SJPlaylistFolders",
        "SJPlaylistFolderMembership"
    ]

    /// The active playback-session pointer. Synced so idle devices adopt the framing, but never
    /// applied over a device that's actively playing that session (see `pull`).
    private static let pointerKeys: Set<String> = [
        Settings.playbackSessionTypeKey,
        Settings.playbackSessionUuidKey
    ]

    /// Key families (per podcast / per page) that sync by prefix.
    private static let prefixes: [String] = [
        "\(Settings.mirrorUpNextToSessionKey)-",
        "\(Settings.mirrorSessionToUpNextKey)-",
        "\(Settings.sessionEpisodeLimitKey)-",
        "SJTabSort-"
    ]

    private let store = NSUbiquitousKeyValueStore.default
    private let debounce = Debounce(delay: 2)
    private var applyingRemote = false

    /// The per-podcast / per-page keys (see `prefixes`) known to exist in the local defaults. A push
    /// reads exactly these, plus the exact keys, instead of copying every defaults domain to find
    /// them. Seeded by one scan at start, extended by `pull`, by `noteLocalKey`, and by a rescan of
    /// the app's own domain at most every `rescanInterval`. Guarded by `knownKeysLock`.
    private var knownPrefixedKeys = Set<String>()
    private let knownKeysLock = NSLock()
    private var lastPrefixScan = Date.distantPast
    private var trailingScanScheduled = false
    /// How long a prefixed key written without `noteLocalKey` can wait to be noticed.
    private static let rescanInterval: TimeInterval = 30

    private static func isPrefixedKey(_ key: String) -> Bool {
        prefixes.contains(where: { key.hasPrefix($0) })
    }

    /// Tells the sync about a prefixed key the moment it is written, so it uploads with the next
    /// push instead of waiting for the periodic rescan. Safe from any thread; ignores other keys.
    func noteLocalKey(_ key: String) {
        guard Self.isPrefixedKey(key) else { return }
        knownKeysLock.lock()
        knownPrefixedKeys.insert(key)
        knownKeysLock.unlock()
    }

    /// Finds prefixed keys by scanning the app's own defaults domain only (not the global,
    /// argument and registration domains `dictionaryRepresentation()` also copies).
    private func rescanPrefixedKeys() {
        lastPrefixScan = Date()
        let domain = Bundle.main.bundleIdentifier.flatMap { UserDefaults.standard.persistentDomain(forName: $0) }
            ?? UserDefaults.standard.dictionaryRepresentation()
        let found = domain.keys.filter(Self.isPrefixedKey)
        knownKeysLock.lock()
        // Replaced, not merged: a key that was removed locally stops being read.
        knownPrefixedKeys = Set(found)
        knownKeysLock.unlock()
    }

    func start() {
        NotificationCenter.default.addObserver(self, selector: #selector(storeChangedExternally(_:)),
                                               name: NSUbiquitousKeyValueStore.didChangeExternallyNotification,
                                               object: store)
        NotificationCenter.default.addObserver(self, selector: #selector(defaultsChanged),
                                               name: UserDefaults.didChangeNotification, object: nil)
        store.synchronize()
        pull(keys: Array(store.dictionaryRepresentation.keys))
        pushAll()
    }

    // MARK: - Local → cloud

    @objc private func defaultsChanged() {
        guard !applyingRemote else { return }
        debounce.call { [weak self] in
            self?.pushAll()
        }
    }

    /// In server mode the PCS channel owns the playback pointer (opt-in, richer
    /// semantics: it also loads the episode) — the KV store must not fight it.
    private var syncedExactKeys: [String] {
        guard Settings.sessionSyncMode == .server else { return Self.exactKeys }
        return Self.exactKeys.filter { !Self.pointerKeys.contains($0) }
    }

    /// Runs on the main thread (from `start` and from the debounce).
    private func pushAll() {
        let defaults = UserDefaults.standard
        var changed = false
        for key in syncedExactKeys {
            changed = push(key: key, value: defaults.object(forKey: key)) || changed
        }

        // Prefixed keys: look for new ones at most every `rescanInterval`; in between, push the
        // ones already known. When a push lands inside the interval, one trailing push is
        // scheduled for its end, so a key written without `noteLocalKey` is never missed, only
        // delayed.
        let sinceScan = Date().timeIntervalSince(lastPrefixScan)
        if sinceScan >= Self.rescanInterval {
            rescanPrefixedKeys()
        } else if !trailingScanScheduled {
            trailingScanScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (Self.rescanInterval - sinceScan) + 0.1) { [weak self] in
                self?.trailingScanScheduled = false
                self?.pushAll()
            }
        }
        knownKeysLock.lock()
        let prefixedKeys = knownPrefixedKeys
        knownKeysLock.unlock()
        for key in prefixedKeys {
            // A key with no local value is skipped, as it always was (the old loop only visited
            // keys present in the defaults): removals of these keys have never been pushed.
            guard let value = defaults.object(forKey: key) else { continue }
            changed = push(key: key, value: value) || changed
        }
        if changed {
            // NSUbiquitousKeyValueStore uploads lazily — without this nudge a change made while the
            // app stays foreground (e.g. starting a playback session) may not reach other devices
            // until the app next backgrounds, which reads as "the pointer never syncs".
            store.synchronize()
        }
    }

    @discardableResult
    private func push(key: String, value: Any?) -> Bool {
        let current = store.object(forKey: key)
        guard !valuesEqual(current, value) else { return false }
        if let value {
            store.set(value, forKey: key)
        } else if current != nil {
            store.removeObject(forKey: key)
        }
        if Self.pointerKeys.contains(key) {
            FileLog.shared.addMessage("ForkSettingsSync: pushed session pointer \(key)=\(String(describing: value))")
        }
        return true
    }

    // MARK: - Cloud → local

    @objc private func storeChangedExternally(_ notification: Notification) {
        let changed = notification.userInfo?[NSUbiquitousKeyValueStoreChangedKeysKey] as? [String]
            ?? Array(store.dictionaryRepresentation.keys)
        pull(keys: changed)
    }

    private func pull(keys: [String]) {
        let synced = keys.filter { key in
            syncedExactKeys.contains(key) || Self.prefixes.contains(where: { key.hasPrefix($0) })
        }
        guard !synced.isEmpty else { return }

        applyingRemote = true
        var applied = false
        var foldersChanged = false
        var pointerChanged = false
        for key in synced {
            // The device actively playing a session owns its now-playing framing: don't let a
            // remote pointer change — another device that merely adopted the session, or cleared
            // it — clobber it and flip live session playback into Up Next. Idle devices still adopt.
            if Self.pointerKeys.contains(key), PlaybackManager.shared.isPlayingSessionEpisode {
                FileLog.shared.addMessage("ForkSettingsSync: skipped adopting pointer \(key) (this device is playing a session)")
                continue
            }
            let remote = store.object(forKey: key)
            let local = UserDefaults.standard.object(forKey: key)
            guard !valuesEqual(remote, local) else { continue }
            if Self.pointerKeys.contains(key) {
                FileLog.shared.addMessage("ForkSettingsSync: adopting session pointer \(key)=\(String(describing: remote))")
            }
            if let remote {
                UserDefaults.standard.set(remote, forKey: key)
                noteLocalKey(key)
            } else {
                UserDefaults.standard.removeObject(forKey: key)
            }
            applied = true
            if Self.pointerKeys.contains(key) { pointerChanged = true }
            if key == "SJPlaylistFolders" || key == "SJPlaylistFolderMembership" { foldersChanged = true }
        }
        // Fork: re-apply the adopted pointer through its setter, so the local-only state tied to the
        // old pointer (paused flag, resume point) resets like any other pointer change.
        if pointerChanged {
            Settings.playbackSession = Settings.playbackSession
        }
        applyingRemote = false

        guard applied else { return }
        // One broad refresh covers every synced setting's UI; the playback-session
        // pointer additionally announces itself (adopt, never auto-play).
        NotificationCenter.postOnMainThread(notification: SessionStore.changed)
        NotificationCenter.postOnMainThread(notification: Constants.Notifications.playbackSessionChanged)
        // Folder membership shapes the Playlists grid — rebuild it so a synced folder shows
        // without waiting for the next navigation.
        if foldersChanged {
            NotificationCenter.postOnMainThread(notification: Constants.Notifications.playlistChanged)
        }
    }

    private func valuesEqual(_ a: Any?, _ b: Any?) -> Bool {
        switch (a, b) {
        case (nil, nil):
            return true
        case (let a?, let b?):
            return (a as? NSObject) == (b as? NSObject)
        default:
            return false
        }
    }
}
