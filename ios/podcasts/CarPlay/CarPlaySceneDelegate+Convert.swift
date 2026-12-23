import CarPlay
import Foundation
import PocketCastsDataModel
import CoreMedia

extension CarPlaySceneDelegate {
    func convertToListItems(episodes: [BaseEpisode], showArtwork: Bool, playlist: AutoplayHelper.Playlist?, session: Session? = nil, tapMode: CarPlayEpisodeTapMode? = nil) -> [CPListItem] {
        let archiveMode = tapMode?.mode == .archive
        var items = [CPListItem]()
        for episode in episodes {
            let artwork = showArtwork ? CarPlayImageHelper.image(for: episode) : nil
            let item = CPListItem(text: episode.displayableTitle(), detailText: episode.subTitle(), image: artwork)

            if episode.unplayed() {
                item.playbackProgress = 0
            } else if episode.played() {
                item.playbackProgress = 1.0
            } else {
                if episode.duration > 0 {
                    item.playbackProgress = CGFloat(min(1.0, episode.playedUpTo / episode.duration))
                } else {
                    item.playbackProgress = 0.5
                }
            }

            // On iOS 26.4 and later, CarPlay uses `playbackConfiguration` to display
            // elapsed time and duration, which lets it show playback progress correctly.
            if #available(iOS 26.4, *) {
                let duration = episode.duration
                var elapsedTime = min(episode.playedUpTo, episode.duration)
                if episode.unplayed() {
                    elapsedTime = 0
                } else if episode.played() {
                    elapsedTime = episode.duration
                }
                if duration > 0 {
                    // Fork: `.audio` makes CarPlay itself open Now Playing on selection — in Archive
                    // mode a tap archives and must stay on the list, so it presents nothing.
                    item.playbackConfiguration = CPPlaybackConfiguration(preferredPresentation: archiveMode ? .none : .audio, playbackAction: .none, elapsedTime: CMTime(seconds: elapsedTime, preferredTimescale: .audio), duration: CMTime(seconds: duration, preferredTimescale: .audio))
                }
            }

            if episode.episodeStatus != DownloadStatus.downloaded.rawValue {
                item.accessoryType = .cloud
            }

            item.isPlaying = PlaybackManager.shared.isCurrentEpisode(uuid: episode.uuid)

            // Fork: in Archive mode the trailing image says what a tap will do (it takes
            // priority over the cloud). Files can't be archived, so their rows are dimmed.
            if archiveMode {
                if let episode = episode as? Episode {
                    item.setAccessoryImage(UIImage(systemName: episode.archived ? "tray.and.arrow.up" : "archivebox"))
                } else {
                    item.isEnabled = false
                }
            }

            item.handler = { [weak self] _, completion in
                if tapMode?.mode == .archive {
                    self?.toggleArchive(episode)
                } else if let session {
                    self?.playEpisodeInSession(episode, session: session)
                } else {
                    self?.episodeTapped(episode, playlist: playlist)
                }
                completion()
            }

            items.append(item)
        }

        return items
    }

    /// Fork: Archive-mode tap. Archives the episode (which also drops it from Up Next and
    /// stops it if it's playing, as on the phone); an already archived one is unarchived,
    /// so a mistaken tap on a list that still shows it can be undone.
    func toggleArchive(_ episode: BaseEpisode) {
        // The row may have been built before the last change, so act on the stored state.
        guard let episode = DataManager.shared.findEpisode(uuid: episode.uuid) else { return }
        AnalyticsEpisodeHelper.shared.currentSource = .carPlay

        if episode.archived {
            EpisodeManager.unarchiveEpisode(episode: episode, fireNotification: true)
        } else {
            EpisodeManager.archiveEpisode(episode: episode, fireNotification: true)
        }
    }

    func convertPodcastToListItem(_ podcast: Podcast) -> CPListItem {
        let item = CPListItem(text: podcast.title, detailText: nil, image: CarPlayImageHelper.image(for: podcast))

        item.accessoryType = .disclosureIndicator
        item.handler = { [weak self] _, completion in
            self?.podcastTapped(podcast)
            completion()
        }

        return item
    }

    func createUpNextImageItem(episodes: [BaseEpisode], text: String = L10n.carplayUpNextQueue) -> CPListImageRowItem {
        let item: CPListImageRowItem
        if #available(iOS 26.0, *) {
            let elements = episodes.map { episode in
                CPListImageRowItemRowElement(
                    image: CarPlayImageHelper.image(for: episode, maxSize: CPListImageRowItemRowElement.maximumImageSize),
                    title: episode.displayableTitle(),
                    subtitle: episode.subTitle()
                )
            }
            item = CPListImageRowItem(text: text, elements: elements, allowsMultipleLines: false)
        } else {
            let images = episodes.map { CarPlayImageHelper.image(for: $0, maxSize: CPListImageRowItem.maximumImageSize) }
            if #available(iOS 17.4, *) {
                item = CPListImageRowItem(text: text, images: images, imageTitles: episodes.map { $0.displayableTitle() })
            } else {
                item = CPListImageRowItem(text: text, images: images)
            }
        }

        item.listImageRowHandler = { [weak self] _, index, completion in
            guard let episode = episodes[safe: index] else { return }

            self?.episodeTapped(episode)
            completion()
        }

        item.handler = { [weak self] _, completion in
            guard let self else { return }

            self.upNextTapped(showNowPlaying: true)
            completion()
        }

        return item
    }
}
