import SwiftUI
import PocketCastsDataModel

#if canImport(UIKit)
import UIKit
#endif

class PlaylistCellViewModel: ObservableObject {
    enum DisplayType {
        case count
        case toggle
        case check
        case addNew
        case plain
    }

    @Published var episodesCount: Int = 0
    @Published var images: [PlaylistArtworkView.ImageItem] = []
    var additionalEpisodesCount: Int = 0

    /// Fork: a caller-supplied count that replaces the playlist's own total. The podcast page's
    /// Playlists tab shows how many of THIS PODCAST's episodes a list holds — the list's whole size
    /// would say nothing about the podcast whose page you're on.
    var overrideCount: Int?

    /// Fork: replaces the derived subtitle, so a row can say what KIND of list it is
    /// ("Smart Playlist Session") rather than the generic "Smart Playlist".
    var overrideSubtitle: String?

    var isBelowEpisodeLimit: Bool {
#if DEBUG
        episodesCount < Settings.debugPlaylistsLimit
#else
        episodesCount < Constants.Limits.maxFilterItems
#endif
    }

    static func distinctPodcasts<T>(
        from episodes: [T],
        limit: Int,
        podcastUuid: (T) -> String
    ) -> [T] {
        var seen = Set<String>()
        var results: [T] = []

        for episode in episodes {
            if seen.insert(podcastUuid(episode)).inserted {
                results.append(episode)

                if results.count == limit {
                    break
                }
            }
        }
        if !results.isEmpty, results.count < limit {
            return Array(results.prefix(1))
        }
        return results
    }

    static func gridArtworkItems<T>(
        from episodes: [T],
        limit: Int,
        imageManager: ImageManager = .shared,
        podcastUuid: (T) -> String
    ) -> [PlaylistArtworkView.ImageItem] {
        let distinctEpisodes = distinctPodcasts(from: episodes, limit: limit, podcastUuid: podcastUuid)

        return distinctEpisodes.map { episode in
            let uuid = podcastUuid(episode)
            let url = imageManager.podcastUrl(imageSize: .grid, uuid: uuid)
            return PlaylistArtworkView.ImageItem(id: uuid, url: url)
        }
    }

    private var playlist: EpisodeFilter
    private var isLoadingCount: Bool = false
    private var isLoadingImages: Bool = false

    private let dataManager: DataManager
    private let imageManager: ImageManager
    private let episodesDataManager: EpisodesDataManager

    let displayType: DisplayType

    init(
        playlist: EpisodeFilter,
        displayType: DisplayType = .count,
        dataManager: DataManager = .shared,
        imageManager: ImageManager = .shared,
        episodesDataManager: EpisodesDataManager = .init()
    ) {
        self.playlist = playlist
        self.displayType = displayType
        self.dataManager = dataManager
        self.imageManager = imageManager
        self.episodesDataManager = episodesDataManager
    }

    func playListName() -> String {
        playlist.playlistName
    }

    func isSmartPlaylist() -> Bool {
        playlist.manual == false
    }

    func loadData() {
        images.removeAll()

        // An injected count is authoritative — don't spend a query deriving one we'd discard.
        if let overrideCount {
            episodesCount = overrideCount
            loadImages()
            return
        }

        switch displayType {
        case .count, .check:
            loadCount()
            loadImages()
        case .toggle, .plain:
            loadImages()
        case .addNew:
            return
        }
    }

    private func loadCount() {
        if isLoadingCount { return }
        isLoadingCount = true
        Task { [weak self] in
            guard let self else { return }
            let count = await self.getEpisodesCount()
            await MainActor.run {
                self.episodesCount = count
                self.isLoadingCount = false
            }
        }
    }

    private func loadImages() {
        if isLoadingImages { return }
        isLoadingImages = true

        // Fork: session stores and podcast-rule smart playlists draw stable artwork
        // from their podcasts — the same tiles the playlist header shows.
        var ruleUuids = [String]()
        if let session = SessionStore.shared.session(forStore: playlist.uuid) {
            ruleUuids = session.artworkPodcastUuids
        } else if !playlist.manual, !playlist.filterAllPodcasts {
            ruleUuids = playlist.podcastUuids.components(separatedBy: ",").filter { !$0.isEmpty && $0 != "none" }
        }
        if !ruleUuids.isEmpty {
            var tiles = Array(ruleUuids.prefix(4))
            if tiles.count < 4 { tiles = Array(tiles.prefix(1)) }
            images = tiles.map { PlaylistArtworkView.ImageItem(id: $0, url: ImageManager.shared.podcastUrl(imageSize: .grid, uuid: $0)) }
            isLoadingImages = false
            return
        }

        Task { [weak self] in
            guard let self else { return }
            do {
                let list = await self.loadListEpisodes()
                let firstFourDistinct = self.firstDistinctPodcasts(from: list, limit: 4)
                let images = try await self.loadImagesURLs(episodes: firstFourDistinct)
                await MainActor.run {
                    self.images = images
                    self.isLoadingImages = false
                }
            } catch {
                await MainActor.run {
                    self.isLoadingImages = false
                }
            }
        }
    }

    private func loadListEpisodes() async -> [ListEpisode] {
        let playlist = self.playlist
        return await Task.detached(priority: .userInitiated) { [weak self] in
            self?.episodesDataManager.playlistFirstDistinctEpisodes(for: playlist) ?? []
        }.value
    }

    private func loadImagesURLs(episodes: [ListEpisode], includingEpisodeArtwork: Bool = false) async throws -> [PlaylistArtworkView.ImageItem] {
        try await withThrowingTaskGroup(of: PlaylistArtworkView.ImageItem.self) { group in
            for episode in episodes {
                group.addTask {
                    if includingEpisodeArtwork,
                       let url = try await ShowInfoCoordinator.shared.loadEpisodeArtworkUrl(podcastUuid: episode.episode.podcastUuid, episodeUuid: episode.episode.uuid) {
                        return PlaylistArtworkView.ImageItem(id: episode.episode.uuid, url: url)
                    }
                    let url = self.imageManager.podcastUrl(imageSize: .grid, uuid: episode.episode.podcastUuid)
                    return PlaylistArtworkView.ImageItem(id: episode.episode.podcastUuid, url: url)
                }
            }
            var results: [PlaylistArtworkView.ImageItem] = []
            for try await item in group {
                results.append(item)
            }

            // First position wins: a list can hold the same episode (or podcast) twice, and
            // `uniqueKeysWithValues` traps on a duplicate key.
            let mapEpisodes = Dictionary(episodes.enumerated().map { ($1.episode.uuid, $0) }, uniquingKeysWith: { first, _ in first })
            let mapPodcasts = Dictionary(episodes.enumerated().map { ($1.episode.podcastUuid, $0) }, uniquingKeysWith: { first, _ in first })

            return results.sorted { lhs, rhs in
                let lhsIndex = (mapEpisodes[lhs.id] ?? mapPodcasts[lhs.id]) ?? Int.max
                let rhsIndex = (mapEpisodes[rhs.id] ?? mapPodcasts[rhs.id]) ?? Int.max
                return lhsIndex < rhsIndex
            }
        }
    }

    private func getEpisodesCount() async -> Int {
        let playlist = self.playlist
        let dataManager = self.dataManager

        return await Task.detached(priority: .userInitiated) {
            dataManager.allPlaylistEpisodeCount(
                for: playlist,
                episodeUuidToAdd: playlist.episodeUuidToAddToQueries(),
                includingArchivedEpisodes: playlist.manual
            )
        }.value
    }

    private func firstDistinctPodcasts(from episodes: [ListEpisode], limit: Int) -> [ListEpisode] {
        Self.distinctPodcasts(from: episodes, limit: limit) { $0.episode.podcastUuid }
    }
}
