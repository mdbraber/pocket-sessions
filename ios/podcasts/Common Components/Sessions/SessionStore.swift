import CryptoKit
import Foundation
import PocketCastsDataModel
import PocketCastsUtils
import UIKit

/// Fork: what feeds a session — candidates come from a podcast, a smart playlist's rules,
/// every followed podcast (the global Inbox), or nothing (a static store). Descriptors
/// reference stable synced uuids only.
///
/// There was once a `.folder` feeder too. A smart playlist scoped to a folder does the same
/// job and is editable, so folder feeders were dropped rather than kept as a second way to
/// say the same thing. A stored session still carrying one no longer decodes; `LenientlyDecoded`
/// drops that one row rather than the document (see `Session.init(from:)`).
enum SessionFeeder: Codable, Equatable {
    case none
    case podcast(uuid: String)
    case smartPlaylist(uuid: String)
    case allPodcasts

    /// A single podcast's own list — the surfaces that ignore a preset's podcast/folder scope.
    var isSinglePodcast: Bool {
        if case .podcast = self { return true }
        return false
    }

    /// Fork: the stable identity of "this session" across devices — nil for manual sessions,
    /// whose only identity is the store playlist they were created with.
    var identityKey: String? {
        switch self {
        case .podcast(let uuid): return "podcast:\(uuid)"
        case .smartPlaylist(let uuid): return "smart:\(uuid)"
        case .allPodcasts: return "allPodcasts"
        case .none: return nil
        }
    }

    /// Fork: the canonical session uuid for an identity-bearing feeder — a deterministic
    /// UUIDv5-style hash (SHA-1 over a fixed namespace + the identity key), so every device
    /// minting "podcast X's session" creates the SAME record and diverged lineages can't
    /// happen by construction. Manual sessions keep random uuids: two hand-made sessions
    /// are genuinely two different sessions.
    var canonicalSessionUuid: String? {
        identityKey.map(Self.canonicalUuid(for:))
    }

    /// Fork: the canonical session uuid for a manual playlist's session — keyed by the playlist
    /// itself (the store IS a manual session's identity), so every device adopting the same
    /// playlist mints the same record.
    static func canonicalManualSessionUuid(storePlaylistUuid: String) -> String {
        canonicalUuid(for: "store:\(storePlaylistUuid)")
    }

    private static func canonicalUuid(for identityKey: String) -> String {
        var hasher = Insecure.SHA1()
        hasher.update(data: Data("pocket-casts-sessions:".utf8))
        hasher.update(data: Data(identityKey.utf8))
        var bytes = Array(hasher.finalize().prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        let hex = bytes.map { String(format: "%02X", $0) }.joined()
        return "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
    }
}

/// Fork: a Session — a thin local coordinator. The lineup itself lives in a synced
/// manual playlist (the store); this row carries the feeder, settings, and marker.
struct Session: Codable, Equatable, Identifiable {
    let uuid: String
    /// The manual playlist holding the lineup. Nil only for the global Inbox.
    var storePlaylistUuid: String?
    var feeder: SessionFeeder

    // Settings (defaults chosen at creation; all locally owned).
    var autoAdd: Bool = false
    /// Fill mode: true (Automatic) lets feeders gather covered episodes into the lineup;
    /// false (Manual) means episodes join ONLY via explicit user adds.
    var autoFill: Bool = true
    /// Where YOUR adds land (all four `PlaylistInsertMode`s). Automatic adds use `autoAddInsertMode`.
    var insertMode: Int32 = PlaylistInsertMode.top.rawValue
    /// Fork: where automatic adds land — auto-add, feeder gathers, mirrored queue adds. Only
    /// `.top` or `.bottom`: a "last added" chain is something you build by hand, so automatic
    /// adds neither follow nor move `lastInsertedUuid`.
    var autoAddInsertMode: Int32 = PlaylistInsertMode.top.rawValue
    /// The last episode YOU added — the anchor for After/Before Last Added.
    var lastInsertedUuid: String = ""
    /// When the session was last the active playback session — the Switch Session
    /// sheet orders by it, latest first.
    var lastUsed: Date? = nil
    /// Episodes the USER explicitly added to this lineup ("Add to Session" and friends).
    /// The feeder's prune (`reconcileStoreToFeeder`) never removes a pinned member —
    /// only gathered members stay prunable. Pins never outlive membership: leaving the
    /// lineup unpins, so a later re-gather behaves normally.
    var pinnedEpisodeUuids: [String] = []
    /// Fork: the user's manual position in the "recent/planned" session list. Synced (it rides
    /// the CloudKit Session record). `Int.max` = never placed → falls to the end, in creation order.
    var sortIndex = Int.max
    /// Fork: the lineup's Sort By — an `EpisodeOrder` raw value, nil = Manual (hand-ordered). Synced
    /// with the rest of the session, so every device and every surface shows one order. The order
    /// itself still lives in the store's positions; `LineupSort` keeps them sorted while this is set.
    var lineupSort: Int?
    /// Fork: the lineup's Group By — an `EpisodeGroupBy` raw value, nil = ungrouped. Like the sort it
    /// sets the PLAY order (the session plays group by group), not just the display.
    var lineupGroupBy: Int?
    /// Plays the groups in reverse order.
    var lineupGroupReversed = false
    /// The hand-made order, saved when the lineup leaves Manual, and restored when it returns (via
    /// the menu). Empty while Manual.
    var manualLineupOrder: [String] = []
    /// Fork: when a user-editable field (anything but `lastUsed`) last changed on the device that
    /// made the change. Stamped centrally by `SessionStore.mutate`, never by remote applies, and
    /// carried in the synced payload, so a playback-start `lastUsed` stamp can't make a stale copy
    /// of the pins/settings win last-writer-wins (see `merging(local:remote:localHasPendingChange:)`).
    /// Nil for records written by builds before this existed.
    var editedAt: Date?

    var id: String { uuid }

    /// Where automatic adds land: `.top` or `.bottom`.
    var autoAddPosition: PlaylistInsertMode {
        Self.autoAddEquivalent(of: autoAddInsertMode)
    }

    /// The top/bottom side `mode` puts episodes on, for automatic adds.
    static func autoAddEquivalent(of mode: Int32) -> PlaylistInsertMode {
        switch PlaylistInsertMode(rawValue: mode) {
        case .bottom, .beforeLastInserted: return .bottom
        default: return .top
        }
    }

    var lineupSortOrder: EpisodeOrder? { lineupSort.flatMap(EpisodeOrder.init(rawValue:)) }
    var lineupGrouping: EpisodeGroupBy { lineupGroupBy.flatMap(EpisodeGroupBy.init(rawValue:)) ?? .none }
    /// Neither sorted nor grouped: the lineup is in the order the user made.
    var lineupIsManual: Bool { lineupSortOrder == nil && lineupGrouping == .none }

    init(
        uuid: String,
        storePlaylistUuid: String? = nil,
        feeder: SessionFeeder,
        autoAdd: Bool = false,
        autoFill: Bool = true,
        insertMode: Int32 = PlaylistInsertMode.top.rawValue,
        autoAddInsertMode: Int32 = PlaylistInsertMode.top.rawValue,
        lastInsertedUuid: String = "",
        lastUsed: Date? = nil,
        pinnedEpisodeUuids: [String] = [],
        sortIndex: Int = Int.max,
        lineupSort: Int? = nil,
        lineupGroupBy: Int? = nil,
        lineupGroupReversed: Bool = false,
        manualLineupOrder: [String] = [],
        editedAt: Date? = nil
    ) {
        self.uuid = uuid
        self.storePlaylistUuid = storePlaylistUuid
        self.feeder = feeder
        self.autoAdd = autoAdd
        self.autoFill = autoFill
        self.insertMode = insertMode
        self.autoAddInsertMode = autoAddInsertMode
        self.lastInsertedUuid = lastInsertedUuid
        self.lastUsed = lastUsed
        self.pinnedEpisodeUuids = pinnedEpisodeUuids
        self.sortIndex = sortIndex
        self.lineupSort = lineupSort
        self.lineupGroupBy = lineupGroupBy
        self.lineupGroupReversed = lineupGroupReversed
        self.manualLineupOrder = manualLineupOrder
        self.editedAt = editedAt
    }

    enum CodingKeys: String, CodingKey {
        case uuid, storePlaylistUuid, feeder, autoAdd, autoFill, insertMode, lastInsertedUuid, lastUsed, pinnedEpisodeUuids, sortIndex, lineupSort
        case lineupGroupBy, lineupGroupReversed, manualLineupOrder, editedAt, autoAddInsertMode
    }

    // CRITICAL: same rule as Document.init(from:) — decode every defaulted key with
    // decodeIfPresent. Synthesized Decodable does NOT fall back to a property's default
    // value; it throws keyNotFound. Document decodes [Session], and decodeIfPresent only
    // returns nil for an ABSENT key — a present-but-undecodable element rethrows. So a
    // single Session missing one key used to throw all the way out of Document.init,
    // where load()'s `try?` swallowed it and reset the whole store to empty. That is the
    // bug that once wiped every session. Only uuid and feeder are genuinely required.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uuid = try c.decode(String.self, forKey: .uuid)
        feeder = try c.decode(SessionFeeder.self, forKey: .feeder)
        storePlaylistUuid = try c.decodeIfPresent(String.self, forKey: .storePlaylistUuid)
        autoAdd = try c.decodeIfPresent(Bool.self, forKey: .autoAdd) ?? false
        autoFill = try c.decodeIfPresent(Bool.self, forKey: .autoFill) ?? true
        insertMode = try c.decodeIfPresent(Int32.self, forKey: .insertMode) ?? PlaylistInsertMode.top.rawValue
        // Records from before the split carry one mode for every add: auto-adds keep landing on
        // the same side as before (Bottom and Before Last Added → bottom, the rest → top).
        autoAddInsertMode = try c.decodeIfPresent(Int32.self, forKey: .autoAddInsertMode)
            ?? Self.autoAddEquivalent(of: insertMode).rawValue
        lastInsertedUuid = try c.decodeIfPresent(String.self, forKey: .lastInsertedUuid) ?? ""
        lastUsed = try c.decodeIfPresent(Date.self, forKey: .lastUsed)
        pinnedEpisodeUuids = try c.decodeIfPresent([String].self, forKey: .pinnedEpisodeUuids) ?? []
        sortIndex = try c.decodeIfPresent(Int.self, forKey: .sortIndex) ?? Int.max
        lineupSort = try c.decodeIfPresent(Int.self, forKey: .lineupSort)
        lineupGroupBy = try c.decodeIfPresent(Int.self, forKey: .lineupGroupBy)
        lineupGroupReversed = try c.decodeIfPresent(Bool.self, forKey: .lineupGroupReversed) ?? false
        manualLineupOrder = try c.decodeIfPresent([String].self, forKey: .manualLineupOrder) ?? []
        editedAt = try c.decodeIfPresent(Date.self, forKey: .editedAt)
    }

    /// Fork: equal in everything a user edits — i.e. ignoring the `lastUsed` recency stamp and the
    /// `editedAt` bookkeeping itself.
    func hasSameEditableFields(as other: Session) -> Bool {
        var a = self, b = other
        a.lastUsed = nil; b.lastUsed = nil
        a.editedAt = nil; b.editedAt = nil
        return a == b
    }

    /// Fork: the field-wise merge a remote copy of a session applies through. The user-editable
    /// fields travel as one group, won by the newer `editedAt`; `lastUsed` always takes the later
    /// of the two. So a device that only stamped `lastUsed` (every playback start) can no longer
    /// revert another device's newer pins/sort/settings, and an unsent local edit survives a fetch
    /// of the older server copy.
    ///
    /// A side without `editedAt` (a record from an older build) can't be ordered: then the remote
    /// wins as it always did, unless this device has a local change still waiting to upload — that
    /// upload is about to win last-writer-wins on the server anyway, so reverting to the remote
    /// copy in the meantime would only flash the edit away (and, on CloudKit, re-read and upload
    /// the reverted value).
    static func merging(local: Session?, remote: Session, localHasPendingChange: Bool) -> Session {
        guard let local else { return remote }
        let localWins: Bool
        if let localEdited = local.editedAt, let remoteEdited = remote.editedAt {
            localWins = localEdited >= remoteEdited
        } else if remote.editedAt != nil {
            localWins = false
        } else {
            localWins = localHasPendingChange
        }
        var merged = localWins ? local : remote
        switch (local.lastUsed, remote.lastUsed) {
        case let (l?, r?): merged.lastUsed = max(l, r)
        case let (l, r): merged.lastUsed = l ?? r
        }
        return merged
    }
}

/// Fork: decodes `T` if it can, and yields nil instead of throwing if it can't. Wrapping
/// array elements in this means ONE corrupt row drops ONE row — it can never propagate out
/// and take the whole document with it. Belt to `Session.init(from:)`'s braces: that keeps
/// *known* schema drift lossless; this bounds the blast radius of everything else.
struct LenientlyDecoded<T: Decodable>: Decodable {
    let value: T?

    init(from decoder: Decoder) throws {
        value = try? T(from: decoder)
    }
}

/// A value snapshot of the session document, for cloud-sync diffing.
struct SessionStoreSnapshot {
    let sessions: [Session]

    fileprivate init(document: SessionStore.Document) {
        sessions = document.sessions
    }
}

/// Fork: the single owner of all session-world local state — sessions, manual seen
/// marks, and per-session dismissals — persisted as one JSON document. Nothing in here
/// is (or may become) server-synced meaning; synced objects are referenced by uuid only.
final class SessionStore {
    static let shared = SessionStore()

    static let changed = NSNotification.Name(rawValue: "SJSessionsChanged")
    static let globalInboxUuid = "global-inbox"

    struct Document: Codable, Equatable {
        var sessions: [Session] = []
        /// Fork: store playlists whose session was deleted (here or on another device) while the
        /// playlist itself may survive a while longer — so `adoptManualPlaylists` doesn't mint a
        /// fresh manual session from it and resurrect the deleted session everywhere. Local-only
        /// (never synced), bounded, and cleared for a store as soon as any session owns it again.
        var tombstonedStoreUuids: [String] = []
        private static let maxTombstonedStores = 500

        init() {}

        /// Insert-or-replace a session by uuid, in place (document-level so it can run inside a single
        /// store-queue transaction — used by both local mutations and remote applies).
        mutating func upsertSession(_ session: Session) {
            if let index = sessions.firstIndex(where: { $0.uuid == session.uuid }) {
                sessions[index] = session
            } else {
                sessions.append(session)
            }
            if let store = session.storePlaylistUuid, !tombstonedStoreUuids.isEmpty {
                tombstonedStoreUuids.removeAll { $0 == store }
            }
        }

        mutating func deleteSession(uuid: String) {
            let removed = sessions.filter { $0.uuid == uuid }
            guard !removed.isEmpty else { return }
            sessions.removeAll { $0.uuid == uuid }
            for store in removed.compactMap(\.storePlaylistUuid) where index(forStore: store) == nil {
                tombstonedStoreUuids.removeAll { $0 == store }
                tombstonedStoreUuids.append(store)
            }
            if tombstonedStoreUuids.count > Self.maxTombstonedStores {
                tombstonedStoreUuids.removeFirst(tombstonedStoreUuids.count - Self.maxTombstonedStores)
            }
        }

        /// The session owning a store. When a manual (`.none`) record and a real one both name the
        /// same store (another device's session store adopted here before its record arrived), the
        /// real one is the answer; the duplicate is merged away by `dedupeSessionsByIdentity`.
        func index(forStore storePlaylistUuid: String) -> Int? {
            var manual: Int?
            for (i, session) in sessions.enumerated() where session.storePlaylistUuid == storePlaylistUuid {
                if session.feeder != .none { return i }
                if manual == nil { manual = i }
            }
            return manual
        }

        func index(forSmartPlaylistFeeder playlistUuid: String) -> Int? {
            sessions.firstIndex {
                if case .smartPlaylist(let uuid) = $0.feeder { return uuid == playlistUuid }
                return false
            }
        }

        func index(forPodcast podcastUuid: String) -> Int? {
            sessions.firstIndex {
                if case .podcast(let uuid) = $0.feeder { return uuid == podcastUuid }
                return false
            }
        }

        /// Stamps `editedAt` on every session whose user-editable fields this mutation changed (and
        /// on brand-new rows that don't carry a stamp yet). A `lastUsed`-only change keeps its stamp.
        mutating func stampEdits(since old: Document) {
            let oldByUuid = Dictionary(old.sessions.map { ($0.uuid, $0) }, uniquingKeysWith: { first, _ in first })
            let now = Date()
            for i in sessions.indices {
                if let before = oldByUuid[sessions[i].uuid] {
                    if !before.hasSameEditableFields(as: sessions[i]) { sessions[i].editedAt = now }
                } else if sessions[i].editedAt == nil {
                    sessions[i].editedAt = now
                }
            }
        }

        enum CodingKeys: String, CodingKey {
            case sessions, tombstonedStoreUuids
        }

        // CRITICAL: decode every key with decodeIfPresent so a document written by an
        // older (or newer) build — missing some keys — still loads instead of throwing
        // and resetting the whole store to empty. Synthesized Decodable throws on any
        // missing key even when the property has a default; that once wiped sessions.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            // Element-wise lenient: a single unreadable session drops that session, not the store.
            sessions = (try c.decodeIfPresent([LenientlyDecoded<Session>].self, forKey: .sessions) ?? [])
                .compactMap(\.value)
            tombstonedStoreUuids = (try? c.decodeIfPresent([String].self, forKey: .tombstonedStoreUuids)) ?? []
        }
    }

    private var document = Document()
    private let queue = DispatchQueue(label: "au.com.pocketcasts.sessionstore")
    private let fileURL: URL
    private let writer: CoalescedFileWriter

    static var defaultFileURL: URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("sessions.json")
    }

    /// `fileURL` is injectable so the decode-safety tests can point a store at a temp file.
    init(fileURL: URL = SessionStore.defaultFileURL) {
        self.fileURL = fileURL
        writer = CoalescedFileWriter(fileURL: fileURL, label: "au.com.pocketcasts.sessionstore.io")
        load()
    }

    /// Writes any mutation still waiting for its coalesced save, synchronously. The store does this
    /// itself when the app resigns active, enters the background or terminates; tests call it before
    /// reading the file back.
    func flushPendingWrites() {
        writer.flush()
    }

    // MARK: - Sessions

    var sessions: [Session] {
        queue.sync { document.sessions }
    }

    func session(uuid: String) -> Session? {
        queue.sync { document.sessions.first { $0.uuid == uuid } }
    }

    func session(forStore storePlaylistUuid: String) -> Session? {
        queue.sync { document.index(forStore: storePlaylistUuid).map { document.sessions[$0] } }
    }

    func session(forPodcast podcastUuid: String) -> Session? {
        queue.sync { document.index(forPodcast: podcastUuid).map { document.sessions[$0] } }
    }

    /// Fork: whether a store playlist's session was deleted, so `adoptManualPlaylists` must not
    /// re-create it from the surviving playlist.
    func isStoreTombstoned(_ storePlaylistUuid: String) -> Bool {
        queue.sync { document.tombstonedStoreUuids.contains(storePlaylistUuid) }
    }

    var globalInbox: Session {
        if let existing = session(uuid: Self.globalInboxUuid) { return existing }
        let session = Session(uuid: Self.globalInboxUuid, storePlaylistUuid: nil, feeder: .allPodcasts)
        upsert(session)
        return session
    }

    /// The smart playlist uuids acting as hidden feeders — filtered out of every
    /// fork-side playlist list. Only spawned "— feed" copies hide; a visible smart
    /// playlist feeding its own session stays where it is.
    var feederPlaylistUuids: Set<String> {
        let candidates: Set<String> = queue.sync {
            Set(document.sessions.compactMap {
                if case .smartPlaylist(let uuid) = $0.feeder { return uuid }
                return nil
            })
        }
        return Set(candidates.filter {
            DataManager.shared.findPlaylist(uuid: $0)?.playlistName.hasSuffix(" — feed") ?? false
        })
    }

    func session(forSmartPlaylistFeeder playlistUuid: String) -> Session? {
        queue.sync { document.index(forSmartPlaylistFeeder: playlistUuid).map { document.sessions[$0] } }
    }

    func upsert(_ session: Session) {
        mutate { $0.upsertSession(session) }
    }

    /// Mutate a session in ONE transaction, starting from the LIVE stored row when present (falling
    /// back to the passed copy for a brand-new session). Re-reading inside the store queue means a
    /// stale captured `session` can't clobber fields another mutation changed concurrently (e.g.
    /// `lastUsed`, `sortIndex`), and lets a caller batch several field changes (lastInserted + pins)
    /// into a single save + cloud diff instead of a chain of `upsert`/`pin`/`unpin` calls.
    func mutateSession(_ session: Session, _ transform: (inout Session) -> Void) {
        mutate { document in
            var updated = document.sessions.first(where: { $0.uuid == session.uuid }) ?? session
            transform(&updated)
            document.upsertSession(updated)
        }
    }

    /// Stamps last-used for whichever session the playback-session uuid names (a
    /// store, a fed lens, or a podcast) — feeds the Switch Session sheet's recency
    /// ordering.
    ///
    /// Fork: this and the per-field mutators below resolve AND change the live row inside one
    /// store-queue transaction. They used to read a copy outside the queue and `upsert` it whole,
    /// so a concurrent mutation in between (an add on a background queue, a sync-side dedupe) was
    /// silently reverted.
    func markUsed(playbackUuid: String) {
        mutate { document in
            guard let index = document.index(forStore: playbackUuid)
                ?? document.index(forSmartPlaylistFeeder: playbackUuid)
                ?? document.index(forPodcast: playbackUuid) else { return }
            document.sessions[index].lastUsed = Date()
        }
    }

    /// Mutates the live row for `sessionUuid` in one transaction; a no-op when it doesn't exist
    /// (or when the transform changes nothing).
    func mutateExistingSession(uuid sessionUuid: String, _ transform: (inout Session) -> Void) {
        mutate { document in
            guard let index = document.sessions.firstIndex(where: { $0.uuid == sessionUuid }) else { return }
            transform(&document.sessions[index])
        }
    }

    /// Persists the fill mode for a session — Automatic (feeders gather covered
    /// episodes) vs Manual (episodes join only via explicit user adds).
    func setAutoFill(_ autoFill: Bool, for sessionUuid: String) {
        mutateExistingSession(uuid: sessionUuid) { $0.autoFill = autoFill }
    }

    /// Pins episodes in a session — a pin marks an explicit USER add, which the
    /// feeder's prune (`reconcileStoreToFeeder`) must never remove. No-op when every
    /// uuid is already pinned.
    func pin(episodeUuids: [String], for sessionUuid: String) {
        mutateExistingSession(uuid: sessionUuid) { session in
            let toAdd = episodeUuids.filter { !session.pinnedEpisodeUuids.contains($0) }
            session.pinnedEpisodeUuids.append(contentsOf: toAdd)
        }
    }

    /// Unpins episodes — called whenever members leave a lineup, so pins never
    /// outlive membership and a later re-gather behaves normally. No-op when none
    /// of the uuids are pinned.
    func unpin(episodeUuids: [String], for sessionUuid: String) {
        mutateExistingSession(uuid: sessionUuid) { session in
            session.pinnedEpisodeUuids.removeAll { episodeUuids.contains($0) }
        }
    }

    /// Removes the session row. The store playlist and any feeder playlist are the
    /// caller's to delete (they're real synced objects).
    func delete(sessionUuid: String) {
        mutate { $0.deleteSession(uuid: sessionUuid) }
    }

    /// Fork: the manual order for the "recent/planned" session list. Assigns each named session a
    /// `sortIndex` matching its position in `orderedUuids`; every other session keeps its own. The
    /// index rides the synced Session record, so the arrangement follows you across devices.
    func reorderSessions(_ orderedUuids: [String]) {
        // Build the uuid → offset map once (O(n)), then a single O(n) pass — not `firstIndex` inside
        // a loop over all uuids (which was O(n²) per drag/sort-apply).
        var offsets = [String: Int](minimumCapacity: orderedUuids.count)
        for (index, uuid) in orderedUuids.enumerated() { offsets[uuid] = index }
        mutate { document in
            for i in document.sessions.indices {
                guard let index = offsets[document.sessions[i].uuid],
                      document.sessions[i].sortIndex != index else { continue }
                document.sessions[i].sortIndex = index
            }
        }
    }


    // MARK: - Persistence

    /// Cloud sync taps every mutation here: old and new snapshots, on the store queue. Nil when sync
    /// is off; remote applies (see `applyRemoteUpsert`/`applyRemoteDelete`) never echo back.
    var cloudDiffHandler: ((_ old: SessionStoreSnapshot, _ new: SessionStoreSnapshot) -> Void)?

    /// A LOCAL mutation: persist + notify the cloud diff. Skips the file write, the cloud diff, and
    /// the change notification entirely when the block produced no change (many mutators are no-ops).
    private func mutate(_ block: (inout Document) -> Void) {
        let changed: Bool = queue.sync {
            let old = document
            block(&document)
            guard old != document else { return false }
            document.stampEdits(since: old)
            save()
            if let handler = cloudDiffHandler {
                handler(SessionStoreSnapshot(document: old), SessionStoreSnapshot(document: document))
            }
            return true
        }
        if changed { NotificationCenter.postChangedWithoutBlocking(Self.changed) }
    }

    /// A REMOTE apply: mutate + persist in a single queue-confined transaction, WITHOUT invoking the
    /// cloud diff (so it can't echo back to the sync engine). Replaces the old shared `applyingRemote`
    /// bool, which was written off-queue and could make a concurrent local mutation silently skip its
    /// own sync (a data race + lost-sync window).
    private func applyRemote(_ block: (inout Document) -> Void) {
        let changed: Bool = queue.sync {
            let old = document
            block(&document)
            guard old != document else { return false }
            save()
            return true
        }
        if changed { NotificationCenter.postChangedWithoutBlocking(Self.changed) }
    }

    func applyRemoteUpsert(_ session: Session) {
        applyRemote { $0.upsertSession(session) }
    }

    /// Fork: applies a remote copy through the field-wise merge (`Session.merging`) against the LIVE
    /// row, in one transaction. Returns what is stored afterwards. When that differs from `remote`,
    /// this device holds something the remote side lacks and the caller should upload it. With
    /// `onlyIfPresent`, a session that no longer exists locally stays absent (returns nil).
    @discardableResult
    func applyRemoteMerge(_ remote: Session, localHasPendingChange: Bool, onlyIfPresent: Bool = false) -> Session? {
        var stored: Session?
        applyRemote { document in
            let local = document.sessions.first { $0.uuid == remote.uuid }
            if onlyIfPresent, local == nil { return }
            let merged = Session.merging(local: local, remote: remote, localHasPendingChange: localHasPendingChange)
            document.upsertSession(merged)
            stored = merged
        }
        return stored
    }

    func applyRemoteDelete(sessionUuid: String) {
        var deleted: Session?
        applyRemote { document in
            deleted = document.sessions.first { $0.uuid == sessionUuid }
            document.deleteSession(uuid: sessionUuid)
        }
        if let deleted { clearPlaybackPointerIfOrphaned(by: [deleted]) }
    }

    /// One remote record, as `applyRemoteBatch` takes them.
    enum RemoteChange {
        /// Overwrite outright (`applyRemoteUpsert`).
        case upsert(Session)
        /// Field-wise merge against the live row (`applyRemoteMerge`).
        case merge(Session, localHasPendingChange: Bool)
        /// `applyRemoteDelete`.
        case delete(sessionUuid: String)
    }

    /// Fork: applies every record of one fetch in ONE transaction: one save, one change
    /// notification, however many records. Each record keeps the semantics of its single-record
    /// counterpart, and they apply in the order given. Returns, per change, what is stored for that
    /// session afterwards (nil for a delete).
    @discardableResult
    func applyRemoteBatch(_ changes: [RemoteChange]) -> [Session?] {
        guard !changes.isEmpty else { return [] }
        var stored = [Session?]()
        stored.reserveCapacity(changes.count)
        var deleted = [Session]()
        applyRemote { document in
            for change in changes {
                switch change {
                case .upsert(let session):
                    document.upsertSession(session)
                    stored.append(session)
                case .merge(let remote, let localHasPendingChange):
                    let local = document.sessions.first { $0.uuid == remote.uuid }
                    let merged = Session.merging(local: local, remote: remote, localHasPendingChange: localHasPendingChange)
                    document.upsertSession(merged)
                    stored.append(merged)
                case .delete(let sessionUuid):
                    if let existing = document.sessions.first(where: { $0.uuid == sessionUuid }) {
                        deleted.append(existing)
                    }
                    document.deleteSession(uuid: sessionUuid)
                    stored.append(nil)
                }
            }
        }
        clearPlaybackPointerIfOrphaned(by: deleted)
        return stored
    }

    /// Fork: another device deleted a session. When it was the ACTIVE one, the playback pointer would
    /// otherwise keep naming a lineup that no longer exists. Checked a beat later and against the
    /// live store, so a record that was merely re-keyed or merged (its store still owned by a
    /// surviving session, possibly arriving in the same batch) doesn't drop the pointer.
    private func clearPlaybackPointerIfOrphaned(by deleted: [Session]) {
        var candidates = Set<String>()
        for session in deleted {
            if let store = session.storePlaylistUuid { candidates.insert(store) }
            if case .smartPlaylist(let feederUuid) = session.feeder { candidates.insert(feederUuid) }
        }
        guard !candidates.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard let pointer = Settings.playbackSession, candidates.contains(pointer.uuid) else { return }
            switch pointer.type {
            case .podcast:
                return // a podcast pointer plays the podcast itself, which the delete didn't touch
            case .playlist:
                guard self.session(forStore: pointer.uuid) == nil else { return }
            case .smartPlaylist:
                // A user's own smart playlist outlives the session it fed; only a dead one orphans.
                guard self.session(forSmartPlaylistFeeder: pointer.uuid) == nil,
                      DataManager.shared.findPlaylist(uuid: pointer.uuid).map({ $0.wasDeleted }) ?? true else { return }
            }
            FileLog.shared.addMessage("SessionStore: the active session was deleted on another device, clearing the playback pointer")
            Settings.playbackSession = nil
        }
    }

    // MARK: - Remote sync readiness

    private var remoteSyncSettledFlag = false

    /// Fork: set by the active sync engine once its first fetch since launch has applied. Until then
    /// a store playlist that arrived through Pocket Casts' own sync may simply be another device's
    /// session whose record hasn't landed yet (see `SessionManager.adoptManualPlaylists`).
    var remoteSyncSettled: Bool {
        queue.sync { remoteSyncSettledFlag }
    }

    func markRemoteSyncSettled() {
        queue.sync { remoteSyncSettledFlag = true }
    }

    private func load() {
        queue.sync {
            guard let data = try? Data(contentsOf: fileURL) else { return } // no file yet — fresh store
            do {
                document = try JSONDecoder().decode(Document.self, from: data)
            } catch {
                // The file exists but won't decode (truncated / partial restore). Quarantine it before
                // the next mutation overwrites it with an empty document and loses everything.
                let quarantine = fileURL.deletingPathExtension().appendingPathExtension("corrupt.json")
                try? FileManager.default.removeItem(at: quarantine)
                try? FileManager.default.moveItem(at: fileURL, to: quarantine)
            }
        }
    }

    /// The full current state, for the cloud sync's initial upload.
    var snapshot: SessionStoreSnapshot {
        queue.sync { SessionStoreSnapshot(document: document) }
    }

    /// Called on the store queue. Only hands the new document (a value copy) to the writer: the
    /// JSON encode and the atomic file write happen later on the writer's own queue, once per burst
    /// of mutations, so neither the caller nor a reader waiting on the store queue pays for them.
    private func save() {
        let snapshot = document
        writer.schedule { try? JSONEncoder().encode(snapshot) }
    }
}

/// Fork: persistence for the JSON document stores (`SessionStore`, `InboxStore`,
/// `FilterPresetStore`). A store mutates in memory under its own queue and hands the new document
/// here; the encode and the atomic write run on a background serial queue after a short delay, so a
/// burst of mutations is one write.
///
/// Durability: whatever is pending is written synchronously when the app resigns active, enters the
/// background or is about to terminate, when `flush()` is called, and when the writer goes away.
/// Nothing is ever written unless a mutation asked for it, so a store whose file failed to load
/// is not overwritten by a flush.
final class CoalescedFileWriter {
    private let fileURL: URL
    private let delay: TimeInterval
    private let ioQueue: DispatchQueue
    private let lock = NSLock()
    /// Produces the bytes of the newest document. Guarded by `lock`.
    private var pendingEncode: (() -> Data?)?
    private var writeScheduled = false
    private var observers: [NSObjectProtocol] = []

    init(fileURL: URL, label: String, delay: TimeInterval = 0.4) {
        self.fileURL = fileURL
        self.delay = delay
        ioQueue = DispatchQueue(label: label, qos: .utility)
        let names = [UIApplication.willResignActiveNotification,
                     UIApplication.didEnterBackgroundNotification,
                     UIApplication.willTerminateNotification]
        for name in names {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.flush()
            })
        }
    }

    deinit {
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        // Not through `ioQueue`: the last reference can go away on that queue (the delayed write
        // holds one while it runs), and a sync onto the current queue would deadlock. Nothing else
        // can be writing now, because a write in progress holds a reference.
        writePending()
    }

    /// Replaces whatever was waiting with `encode`, and schedules a write unless one is already due.
    /// The delay is not restarted by later calls, so a long busy stretch cannot postpone the write
    /// forever.
    func schedule(_ encode: @escaping () -> Data?) {
        lock.lock()
        pendingEncode = encode
        let needsSchedule = !writeScheduled
        writeScheduled = true
        lock.unlock()
        guard needsSchedule else { return }
        ioQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.writePending()
        }
    }

    /// Writes what is pending, if anything, before returning.
    func flush() {
        ioQueue.sync { writePending() }
    }

    private func writePending() {
        lock.lock()
        let encode = pendingEncode
        pendingEncode = nil
        writeScheduled = false
        lock.unlock()
        guard let encode, let data = encode() else { return }
        do {
            try data.write(to: fileURL, options: .atomic)
        } catch {
            FileLog.shared.addMessage("CoalescedFileWriter: failed to write \(fileURL.lastPathComponent): \(error.localizedDescription)")
        }
    }
}

extension NotificationCenter {
    /// Posts a store-changed notification on the main thread WITHOUT ever blocking on it.
    /// The fork's document stores mutate during their own singleton init (e.g. seeding), and
    /// `postOnMainThread`'s off-main `DispatchQueue.main.sync` then deadlocks against any
    /// main-thread touch of the same `shared` static — a 0x8BADF00D watchdog kill. Observers
    /// of these notifications only refresh UI, so async delivery loses nothing.
    static func postChangedWithoutBlocking(_ name: Notification.Name) {
        if Thread.isMainThread {
            NotificationCenter.default.post(name: name, object: nil)
        } else {
            DispatchQueue.main.async { NotificationCenter.default.post(name: name, object: nil) }
        }
    }
}
