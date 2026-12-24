import CarPlay
import Foundation
import PocketCastsDataModel
import PocketCastsUtils

// MARK: - Queue tab (fork)
//
// The Queue tab is the world switcher — CarPlay has no separate Sessions tab. Playback lives
// in one of two "worlds": the Up Next queue, or a Session that plays off to the side (see
// PlaybackManager's startPlaybackSession / endPlaybackSession). The tab shows Up Next first,
// the most recent session under it as a tile row, and every remaining session below that —
// every session row opens its episode list (with a "Play Session" row) rather than playing
// straight away, and the active world carries the playing indicator and a "Now Playing" subtitle.

/// A session paired with its store playlist and its chooser row.
typealias CarPlaySessionRow = (session: Session, store: EpisodeFilter, row: SessionListRow)

extension CarPlaySceneDelegate {

    /// A session paired with its store playlist, in the phone chooser's order and honouring
    /// its "Show" toggles — `SessionListRows` is the single source of truth for which
    /// sessions exist and how they're ordered (it already drops the global Inbox, the hidden
    /// feeder stores, and sessions whose store playlist is gone).
    /// Fork: the built `SessionListRow` rides along, so counts match the phone's (unfinished only).
    ///
    /// Building them loads every session's lineup, so the result is kept until a session, playlist
    /// or playback-state notification drops it (`sessionRowsCache` is cleared in the notification
    /// handlers) — one list reload, or one Now Playing update, builds them at most once. The age
    /// limit is a backstop for the settings that shape the list but announce nothing.
    private var sessionRows: [CarPlaySessionRow] {
        if let cached = validSessionRowsCache { return cached }
        let rows: [CarPlaySessionRow] = SessionListRows.current(sort: .recentlyPlayed, filters: .unfiltered)
            .compactMap { row in
                guard let session = SessionStore.shared.session(uuid: row.sessionUuid),
                      let storeUuid = row.storeUuid,
                      let store = DataManager.shared.findPlaylist(uuid: storeUuid) else { return nil }
                return (session, store, row)
            }
        sessionRowsCache = (rows, Date())
        return rows
    }

    private var validSessionRowsCache: [CarPlaySessionRow]? {
        guard let cache = sessionRowsCache, Date().timeIntervalSince(cache.builtAt) < 10 else { return nil }
        return cache.rows
    }

    /// Whether `sessionRows` would have any row — without building them.
    ///
    /// Asks the rows already built when there are some. Otherwise it applies the rules that decide
    /// whether a session gets a row at all (`SessionListRows.current` with `.unfiltered`): not the
    /// global Inbox, not opted out, its store exists and isn't hidden feed machinery, not a
    /// podcast session a smart playlist covers (when that is hidden), and — with "Hide empty
    /// sessions" on — something left to play; the active session always counts. Emptiness is one
    /// grouped count for all stores, not a lineup load per session.
    private var hasSessionRows: Bool {
        if let cached = validSessionRowsCache { return !cached.isEmpty }

        let activeUuid = Settings.playbackSession?.uuid
        let hidePodcastsInSmart = Settings.hidePodcastSessionsInSmartPlaylist()
        let hideEmpty = Settings.hideEmptySessions
        var feederUuids: Set<String>?
        var smartCoveredPodcasts: Set<String>?
        var storesToCount = [EpisodeFilter]()

        for session in SessionStore.shared.sessions {
            guard !SessionManager.isOptedOut(feeder: session.feeder),
                  session.uuid != SessionStore.globalInboxUuid,
                  let storeUuid = session.storePlaylistUuid else { continue }
            let isActive = activeUuid == storeUuid
            if !isActive, hidePodcastsInSmart, case .podcast(let podcastUuid) = session.feeder {
                let covered = smartCoveredPodcasts ?? SessionManager.shared.smartPlaylistCoveredPodcastUuids()
                smartCoveredPodcasts = covered
                if covered.contains(podcastUuid) { continue }
            }
            let feeders = feederUuids ?? SessionStore.shared.feederPlaylistUuids
            feederUuids = feeders
            guard !feeders.contains(storeUuid),
                  let store = DataManager.shared.findPlaylist(uuid: storeUuid) else { continue }

            if isActive || !hideEmpty { return true }
            storesToCount.append(store)
        }

        guard !storesToCount.isEmpty else { return false }
        return PlaylistListVisibility.emptySessionStoreUuids(among: storesToCount).count < storesToCount.count
    }

    /// True while a session (not the queue) owns playback.
    private var sessionWorldActive: Bool {
        Settings.playbackSession != nil && !Settings.playbackSessionPaused
    }

    /// The one tab that carries every world: two tile rows — Up Next and the most recent
    /// session, in whichever order `worldSections` puts them — then every other session as a
    /// plain row that opens its episode list. The two tile rows are ONE image-row item each — the title line carries CarPlay's standard chevron
    /// and drills into that world's full episode list, with its episodes as artwork tiles
    /// beneath (tap a tile to play it in that world).
    var queueTabSections: [CPListSection] {
        let rows = sessionRows
        // Fork: the phone's notion of "current" — the active session (playing or parked), else the
        // most recently played one, so the session you last listened to still leads when idle.
        let current = rows.first { $0.row.isActive } ?? rows.first

        // The playing episode belongs to whichever world owns playback — while a session
        // plays, it must NOT appear under Up Next.
        let queueEpisodes = PlaybackManager.shared.allEpisodesInQueue(includeNowPlaying: !sessionWorldActive)
        let upNextItem = worldTilesItem(title: L10n.upNext,
                                        episodes: Array(queueEpisodes.prefix(8)),
                                        onTileTap: { [weak self] episode in self?.episodeTapped(episode) },
                                        onRowTap: { [weak self] in self?.upNextTapped(showNowPlaying: true) })
        let upNextSection = CPListSection(items: [upNextItem])

        var sessionSection: CPListSection?
        if let current {
            let lineup = Array(upcomingEpisodes(store: current.store, isActive: current.row.isActive).prefix(8))
            let item = worldTilesItem(title: current.store.playlistName,
                                      episodes: lineup,
                                      onTileTap: { [weak self] episode in self?.playEpisodeInSession(episode, session: current.session) },
                                      onRowTap: { [weak self] in self?.sessionEpisodesTapped(session: current.session, store: current.store) })
            sessionSection = CPListSection(items: [item])
        }

        var sections = worldSections(upNext: upNextSection, session: sessionSection, leaderStoreUuid: current?.store.uuid)

        let others = rows.filter { $0.store.uuid != current?.store.uuid }.prefix(Constants.Limits.maxCarplayItems)
        if !others.isEmpty {
            let items: [CPListTemplateItem] = others.map(switchRow)
            sections.append(CPListSection(items: items))
        }
        return sections
    }

    /// Whichever world you're in leads: while a session owns playback its tile row sits on
    /// top, otherwise Up Next does and the most recent session follows. Nothing else about
    /// the two rows changes — only which of them you reach first.
    private func worldSections(upNext: CPListSection, session: CPListSection?, leaderStoreUuid: String?) -> [CPListSection] {
        guard let session else { return [upNext] }
        // The swap needs the leading row to BE the session that owns playback. A parked
        // pointer still counts as the session world, but the most-recent row can be a
        // different session — promoting that one would put a session you aren't in on top.
        let leads = sessionWorldActive && leaderStoreUuid == Settings.playbackSession?.uuid
        return leads ? [session, upNext] : [upNext, session]
    }

    /// One world as one item: title line (standard chevron, opens the details list) with the
    /// episode tiles directly beneath it.
    private func worldTilesItem(title: String, episodes: [BaseEpisode], onTileTap: @escaping (BaseEpisode) -> Void, onRowTap: @escaping () -> Void) -> CPListImageRowItem {
        let images = episodes.map { CarPlayImageHelper.image(for: $0, maxSize: CPListImageRowItem.maximumImageSize) }
        let item = CPListImageRowItem(text: title, images: images)
        item.listImageRowHandler = { _, index, completion in
            if let episode = episodes[safe: index] { onTileTap(episode) }
            completion()
        }
        item.handler = { _, completion in
            onRowTap()
            completion()
        }
        return item
    }


    /// The session's full episode list: a "Play Session" row that hands playback to this
    /// session's world, then its episodes (tapping one plays it within the session).
    private func sessionEpisodesTapped(session: Session, store: EpisodeFilter) {
        let tapMode = CarPlayEpisodeTapMode()
        let listTemplate = CarPlayListData.template(title: store.playlistName, emptyTitle: L10n.sessionEmptyToast, tapMode: tapMode) { [weak self] in
            guard let self else { return nil }

            let episodes: [BaseEpisode] = DataManager.shared.playlistEpisodes(for: store, limit: Constants.Limits.maxCarplayItems)
            let episodeItems = self.convertToListItems(episodes: episodes, showArtwork: true, playlist: .filter(uuid: store.uuid), session: session, tapMode: tapMode)

            // "Play Session" only offers a switch — once this session already owns playback
            // there is nothing to switch to, so the row hides.
            let isPlaying = self.sessionWorldActive && Settings.playbackSession?.uuid == store.uuid
            guard !isPlaying else { return [CPListSection(items: episodeItems)] }

            let playItem = CPListItem(text: L10n.playlistPlayAsSession, detailText: nil, image: UIImage(named: "car_filter_play"))
            playItem.handler = { [weak self] _, completion in
                self?.switchToSession(session, store: store)
                completion()
            }

            return [CPListSection(items: [playItem]), CPListSection(items: episodeItems)]
        }
        interfaceController?.push(listTemplate)
    }

    /// One session as a plain row: tap opens its episode list, where "Play Session" or an
    /// episode hands playback over.
    private func switchRow(for row: CarPlaySessionRow) -> CPListItem {
        let isActive = sessionWorldActive && row.store.uuid == Settings.playbackSession?.uuid
        // Fork: what's still to play, counted as the phone counts it — not every store member.
        let remaining = row.row.episodeCount
        let detail = isActive ? L10n.nowPlaying : L10n.episodeCountPluralFormat(remaining.localized())
        let item = CPListItem(text: row.store.playlistName, detailText: detail, image: row.store.grid())
        item.isPlaying = isActive
        item.playingIndicatorLocation = .trailing
        item.handler = { [weak self] _, completion in
            self?.sessionEpisodesTapped(session: row.session, store: row.store)
            completion()
        }
        return item
    }

    func createQueueTab() -> CPListTemplate {
        CarPlayListData.template(title: L10n.upNext, emptyTitle: L10n.carplayNoSessions, image: UIImage(systemName: "rectangle.stack")) { [weak self] in
            self?.queueTabSections
        }
    }

    /// Fork: the episodes the session would actually play, in play order — unfinished only, starting
    /// at its resume episode (active) or its next one, wrapping like playback does.
    private func upcomingEpisodes(store: EpisodeFilter, isActive: Bool) -> [BaseEpisode] {
        let remaining = PlaybackSession(type: .playlist, uuid: store.uuid).remainingEpisodes(excluding: nil)
        let start = isActive ? SessionListRows.resumeEpisode(in: remaining, lastPlayedUuid: Settings.playbackSessionLastEpisodeUuid) : remaining.first
        return SessionListRows.playOrder(of: remaining, startingAt: start?.uuid)
    }

    // MARK: - World switching

    /// Hands playback to a session's world, mirroring the app's Switch Session sheet: start it if
    /// it isn't the active session, resume it if it's parked, otherwise just play.
    func switchToSession(_ session: Session, store: EpisodeFilter) {
        AnalyticsPlaybackHelper.shared.currentSource = .carPlay
        let target = PlaybackSession(type: .playlist, uuid: store.uuid)
        // Recency is stamped when audio starts (SessionManager.sessionPlaybackStarted) —
        // CarPlay's switch always plays, so it needs no stamp of its own.

        if target != Settings.playbackSession {
            SessionManager.shared.play(session: session) // guards empty, then startPlaybackSession
        } else if Settings.playbackSessionPaused {
            // Fork: resume where the phone does — the last-played episode, else the first unfinished.
            if let episode = SessionListRows.resumeEpisode(of: target) {
                PlaybackManager.shared.play(sessionEpisode: episode)
            }
        } else if !PlaybackManager.shared.isPlaying {
            PlaybackManager.shared.play()
        }
        interfaceController?.showNowPlaying()
    }

    /// Returns playback to the Up Next queue, mirroring the app's Switch Session sheet.
    func switchToUpNextWorld() {
        AnalyticsPlaybackHelper.shared.currentSource = .carPlay
        if Settings.playbackSession != nil {
            PlaybackManager.shared.endPlaybackSession()
        }
        if !PlaybackManager.shared.isPlaying {
            if PlaybackManager.shared.currentEpisode != nil {
                PlaybackManager.shared.play()
            } else if let first = PlaybackManager.shared.queue.allEpisodes(includeNowPlaying: false).first {
                PlaybackManager.shared.load(episode: first, autoPlay: true, overrideUpNext: false)
            }
        }
        interfaceController?.showNowPlaying()
    }

    /// Plays an episode inside a session's world (keeps the session as the playback source).
    func playEpisodeInSession(_ episode: BaseEpisode, session: Session) {
        AnalyticsPlaybackHelper.shared.currentSource = .carPlay
        SessionManager.shared.play(episode: episode, in: session)
        interfaceController?.showNowPlaying()
    }

    // MARK: - Now Playing world switcher

    /// A Now Playing button that opens the same switcher the Queue tab shows — Up Next, the
    /// current session, then the recent sessions; tap one to open it. Nil when no
    /// session exists, because a one-row "Up Next" picker would switch nothing.
    func worldSwitchButton() -> CPNowPlayingButton? {
        guard hasSessionRows, let image = UIImage(systemName: "rectangle.stack") else { return nil }
        return CPNowPlayingImageButton(image: image) { [weak self] _ in
            DispatchQueue.main.async { self?.presentWorldSwitcher() }
        }
    }

    /// Switching pops straight back to Now Playing (showNowPlaying pops-to, since it's in the
    /// stack beneath this list).
    private func presentWorldSwitcher() {
        let template = CarPlayListData.template(title: L10n.playbackSessionSwitchShort, emptyTitle: L10n.carplayNoSessions) { [weak self] in
            self?.queueTabSections
        }
        interfaceController?.push(template)
    }
}
