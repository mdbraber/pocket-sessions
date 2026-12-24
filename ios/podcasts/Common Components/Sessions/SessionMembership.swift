import Foundation
import PocketCastsDataModel
import PocketCastsServer

/// Fork: an in-memory cache of "which episodes are in any session".
///
/// The source of truth is the session stores (synced manual playlists); this only **memoizes** the
/// union so the "in a session" badge and Group-By-Session don't re-run the (indexed, but still
/// repeated) membership query on every list reload. It is never persisted and never synced — it is
/// invalidated whenever membership can change, then lazily rebuilt on next read. Worst case it is
/// stale for one runloop until the notification lands; there is nothing to reconcile because it owns
/// no data.
final class SessionMembership {
    static let shared = SessionMembership()

    private let lock = NSLock()
    private var cache: Set<String>?
    /// Bumped by every `invalidate()`, so a rebuild that started before one doesn't store its result.
    private var generation = 0

    private init() {
        let center = NotificationCenter.default
        // Any of these can change which episodes sit in a session store. Fork: SessionStore.changed
        // too — a session arriving or leaving (remote applies post nothing else) changes which
        // stores count.
        for name in [Constants.Notifications.playlistChanged,
                     Constants.Notifications.manyEpisodesChanged,
                     ServerNotifications.syncCompleted,
                     SessionStore.changed] {
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.invalidate()
            }
        }
    }

    /// Every episode uuid that belongs to any session's store. O(1) after the first build.
    ///
    /// The rebuild query runs OUTSIDE the lock, so a main-thread reader never waits behind a rebuild
    /// on another thread — at worst two threads rebuild at once and both get a correct answer. A
    /// result computed before an invalidation is returned to its caller but not stored.
    var inAnySession: Set<String> {
        lock.lock()
        if let cache {
            lock.unlock()
            return cache
        }
        let startedAt = generation
        lock.unlock()

        let stores = SessionStore.shared.sessions.compactMap(\.storePlaylistUuid)
        let set: Set<String> = stores.isEmpty ? [] : DataManager.shared.playlistEpisodeUuids(forPlaylistUuids: stores)

        lock.lock()
        if generation == startedAt {
            cache = set
        }
        lock.unlock()
        return set
    }

    /// Drop the cache; the next `inAnySession` read rebuilds it from the stores.
    func invalidate() {
        lock.lock()
        generation &+= 1
        cache = nil
        lock.unlock()
    }
}
