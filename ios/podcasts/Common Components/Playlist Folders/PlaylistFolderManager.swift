import Foundation
import PocketCastsDataModel

/// Fork: a Playlist Folder — groups playlists the way podcast folders group podcasts.
/// Device-local: the server has no such concept, so folders and memberships live in
/// UserDefaults keyed by playlist uuid (which survives full-sync playlist rebuilds).
struct PlaylistFolder: Codable, Equatable, Identifiable {
    let uuid: String
    var name: String
    var color: Int32
    var sortPosition: Int32

    var id: String { uuid }
}

class PlaylistFolderManager {
    static let shared = PlaylistFolderManager()

    static let foldersChanged = NSNotification.Name(rawValue: "SJPlaylistFoldersChanged")

    private static let foldersKey = "SJPlaylistFolders"
    private static let membershipKey = "SJPlaylistFolderMembership" // playlistUuid -> folderUuid

    // MARK: - In-memory copy

    /// What UserDefaults holds, decoded once. A reload of the Playlists page asks for the folders
    /// and for a playlist's folder once per playlist; each ask used to decode the folders JSON and
    /// bridge the whole membership dictionary again.
    ///
    /// UserDefaults stays the source of truth. The copy is dropped on every write made here and
    /// whenever UserDefaults changes at all (settings sync writes these keys directly), so the
    /// next read goes back to the store.
    private struct Snapshot {
        /// Sorted by `sortPosition`.
        var folders: [PlaylistFolder]?
        var folderUuids: Set<String>?
        var membership: [String: String]?
    }

    private let lock = NSLock()
    private var snapshot = Snapshot()
    private var defaultsObserver: NSObjectProtocol?

    private init() {
        // Posted for any change to the defaults, from any thread — including the settings sync
        // applying another device's folders, which writes the keys without going through here.
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { [weak self] _ in
            self?.invalidateCache()
        }
    }

    /// Drops the in-memory copy; the next read decodes UserDefaults again.
    func invalidateCache() {
        lock.lock()
        snapshot = Snapshot()
        lock.unlock()
    }

    // MARK: - Folders

    func allFolders() -> [PlaylistFolder] {
        lock.lock()
        defer { lock.unlock() }
        return lockedFolders()
    }

    /// Call with `lock` held.
    private func lockedFolders() -> [PlaylistFolder] {
        if let folders = snapshot.folders { return folders }
        var folders = [PlaylistFolder]()
        if let data = UserDefaults.standard.data(forKey: Self.foldersKey),
           let decoded = try? JSONDecoder().decode([PlaylistFolder].self, from: data) {
            folders = decoded.sorted { $0.sortPosition < $1.sortPosition }
        }
        snapshot.folders = folders
        snapshot.folderUuids = Set(folders.map(\.uuid))
        return folders
    }

    /// Call with `lock` held.
    private func lockedMembership() -> [String: String] {
        if let membership = snapshot.membership { return membership }
        let membership = UserDefaults.standard.dictionary(forKey: Self.membershipKey) as? [String: String] ?? [:]
        snapshot.membership = membership
        return membership
    }

    func folder(uuid: String) -> PlaylistFolder? {
        allFolders().first { $0.uuid == uuid }
    }

    @discardableResult
    func createFolder(name: String, color: Int32, playlistUuids: [String]) -> PlaylistFolder {
        let folder = PlaylistFolder(uuid: UUID().uuidString, name: name, color: color,
                                    sortPosition: (allFolders().map(\.sortPosition).max() ?? -1) + 1)
        persist(folders: allFolders() + [folder])
        var membership = membershipMap()
        for playlistUuid in playlistUuids {
            membership[playlistUuid] = folder.uuid
        }
        persist(membership: membership)
        notifyChanged()
        return folder
    }

    func save(folder: PlaylistFolder) {
        save(folders: [folder])
    }

    /// Fork: batch upsert — persist every folder and notify ONCE. Reordering saved each folder
    /// individually, so each `notifyChanged()` fired a table reload mid-drag-commit, intermittently
    /// reverting the move ("folders don't stick"). One notification after all writes fixes that.
    func save(folders updated: [PlaylistFolder]) {
        guard !updated.isEmpty else { return }
        var folders = allFolders()
        for folder in updated {
            if let index = folders.firstIndex(where: { $0.uuid == folder.uuid }) {
                folders[index] = folder
            } else {
                folders.append(folder)
            }
        }
        persist(folders: folders)
        notifyChanged()
    }

    /// Deleting a folder releases its playlists back to the top level.
    func delete(folderUuid: String) {
        persist(folders: allFolders().filter { $0.uuid != folderUuid })
        persist(membership: membershipMap().filter { $0.value != folderUuid })
        notifyChanged()
    }

    // MARK: - Membership

    func folderUuid(forPlaylist playlistUuid: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let uuid = lockedMembership()[playlistUuid] else { return nil }
        // A membership pointing at a deleted folder means top level.
        _ = lockedFolders()
        return snapshot.folderUuids?.contains(uuid) == true ? uuid : nil
    }

    func setFolder(_ folderUuid: String?, forPlaylist playlistUuid: String) {
        var membership = membershipMap()
        membership[playlistUuid] = folderUuid
        persist(membership: membership)
        notifyChanged()
    }

    /// Replaces a folder's entire membership with the given playlists.
    func setPlaylists(_ playlistUuids: [String], inFolder folderUuid: String) {
        var membership = membershipMap().filter { $0.value != folderUuid }
        for playlistUuid in playlistUuids {
            membership[playlistUuid] = folderUuid
        }
        persist(membership: membership)
        notifyChanged()
    }

    func playlistUuids(inFolder folderUuid: String) -> [String] {
        membershipMap().filter { $0.value == folderUuid }.map(\.key)
    }

    /// The folder's playlists, in the playlists page's own order.
    func playlists(inFolder folderUuid: String) -> [EpisodeFilter] {
        let members = Set(playlistUuids(inFolder: folderUuid))
        return DataManager.shared.allPlaylists(includeDeleted: false).filter { members.contains($0.uuid) }
    }

    /// Fork: the playlists actually SHOWN when the folder is opened — the "Session Playlists"
    /// visibility prefs (hidden stores, mirrored smart feeders, empty sessions) apply inside folders
    /// too. The count under the folder row must use THIS, not the raw membership, which otherwise
    /// counts hidden session stores/feeders (the reported wrong count).
    func visiblePlaylists(inFolder folderUuid: String) -> [EpisodeFilter] {
        PlaylistListVisibility.visible(playlists(inFolder: folderUuid))
    }

    // MARK: - Storage

    private func membershipMap() -> [String: String] {
        lock.lock()
        defer { lock.unlock() }
        return lockedMembership()
    }

    private func persist(folders: [PlaylistFolder]) {
        if let data = try? JSONEncoder().encode(folders) {
            UserDefaults.standard.set(data, forKey: Self.foldersKey)
        }
        // After the write (whose own change notification may already have dropped the copy):
        // the next read decodes what was just stored.
        invalidateCache()
    }

    private func persist(membership: [String: String]) {
        UserDefaults.standard.set(membership, forKey: Self.membershipKey)
        invalidateCache()
    }

    private func notifyChanged() {
        NotificationCenter.postOnMainThread(notification: Self.foldersChanged)
    }
}

/// Fork: which playlists the Playlists world shows, per the "Session Playlists" preferences — the
/// three rules the overview, its grid and the folder pages all apply, answered for a whole list at
/// once instead of with queries per playlist.
enum PlaylistListVisibility {
    /// `playlists` without the ones the preferences hide: session stores whose kind is switched
    /// off, a smart-playlist session's store when its smart playlist is itself listed, and — with
    /// "Hide empty sessions" on — session stores with nothing left to play. Order is kept.
    ///
    /// Queries the database (a few grouped queries in total).
    static func visible(_ playlists: [EpisodeFilter]) -> [EpisodeFilter] {
        guard !playlists.isEmpty else { return [] }
        let byUuid = Dictionary(playlists.map { ($0.uuid, $0) }, uniquingKeysWith: { first, _ in first })
        let shown = playlists
            .filter { SessionManager.shared.sessionStoreVisible(playlistUuid: $0.uuid) }
            .filter { !storeHasVisibleSmartFeeder($0, knownPlaylists: byUuid) }
        guard Settings.hideEmptySessions else { return shown }
        let empty = emptySessionStoreUuids(among: shown)
        return shown.filter { !empty.contains($0.uuid) }
    }

    /// `SessionManager.storeHasVisibleSmartFeeder`, resolving the feeder from playlists already in
    /// hand where it can (that method looks the feeder up once per store).
    private static func storeHasVisibleSmartFeeder(_ playlist: EpisodeFilter, knownPlaylists: [String: EpisodeFilter]) -> Bool {
        guard let session = SessionStore.shared.session(forStore: playlist.uuid),
              case .smartPlaylist(let feederUuid) = session.feeder,
              let feeder = knownPlaylists[feederUuid] ?? DataManager.shared.findPlaylist(uuid: feederUuid) else { return false }
        return !feeder.playlistName.hasSuffix(" — feed")
    }

    /// The session stores among `playlists` with nothing left to play — what
    /// `SessionManager.sessionIsEmpty` answers one store (and one full lineup load) at a time.
    ///
    /// A store is a manual playlist, and a manual playlist's session plays its members (the first
    /// `maxFilterItems` of them): it is empty exactly when none is unfinished and unarchived, which
    /// one grouped count answers for every store. Anything that isn't such a playlist (not manual,
    /// or longer than that cap) is still asked the original way.
    static func emptySessionStoreUuids(among playlists: [EpisodeFilter]) -> Set<String> {
        let stores = playlists.filter { SessionStore.shared.session(forStore: $0.uuid) != nil }
        guard !stores.isEmpty else { return [] }

        let manualUuids = stores.filter(\.manual).map(\.uuid)
        let rowCounts = DataManager.shared.playlistRowCounts(forPlaylistUuids: manualUuids)
        let countable = Set(manualUuids.filter { (rowCounts[$0] ?? 0) <= Constants.Limits.maxFilterItems })
        let unfinished = DataManager.shared.unfinishedEpisodeCounts(inPlaylistUuids: Array(countable))

        var empty = Set<String>()
        for store in stores {
            let isEmpty = countable.contains(store.uuid)
                ? (unfinished[store.uuid] ?? 0) == 0
                : SessionManager.shared.sessionIsEmpty(storePlaylistUuid: store.uuid)
            if isEmpty { empty.insert(store.uuid) }
        }
        return empty
    }
}
