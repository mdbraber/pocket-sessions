import CarPlay
import Foundation
import PocketCastsDataModel
import PocketCastsServer
import UIKit
import PocketCastsUtils

class CarPlaySceneDelegate: CustomObserver, CPTemplateApplicationSceneDelegate, CPNowPlayingTemplateObserver {
    var interfaceController: CPInterfaceController?

    // Reloading
    var debouncer: Debounce = .init(delay: 0.2)
    weak var visibleTemplate: CPTemplate?

    /// Fork: the Queue tab's session rows as last built (see `sessionRows` in +Sessions). Building
    /// them loads every session's lineup, and both the Queue tab and the Now Playing buttons ask
    /// for them on each playback change. Main thread only.
    var sessionRowsCache: (rows: [CarPlaySessionRow], builtAt: Date)?

    /// Notifications that reload the visible list but cannot change which sessions there are,
    /// their order, or how many episodes each has left — the cached rows survive them.
    private static let notificationsKeepingSessionRows: Set<Notification.Name> = [
        Constants.Notifications.playbackPositionSaved,
        Constants.Notifications.episodeDownloaded,
        Constants.Notifications.episodeDownloadStatusChanged,
        NSNotification.Name.artworkDownloaded
    ]

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene, didConnect interfaceController: CPInterfaceController) {
        FileLog.shared.addMessage("CarPlay: didConnect")

        self.interfaceController = interfaceController
        interfaceController.delegate = self

        let tabTemplate = CPTabBarTemplate(templates: [createQueueTab(), createPodcastsTab(), createMoreTab()])
        setupNowPlaying()

        interfaceController.setRootTemplate(tabTemplate, animated: true) { [weak interfaceController] _, error in
            if let error {
                FileLog.shared.addMessage("[CarPlay] Could not set the root template to \(tabTemplate.debugTitle). Error: \(error)")
                return
            }

            // Open on the playing episode, with the tabs behind it.
            if PlaybackManager.shared.isPlaying {
                interfaceController?.showNowPlaying()
            }
        }

        self.visibleTemplate = tabTemplate.selectedTemplate
    }

    func templateApplicationScene(_ templateApplicationScene: CPTemplateApplicationScene, didDisconnectInterfaceController interfaceController: CPInterfaceController) {
        FileLog.shared.addMessage("CarPlay: didDisconnect")
        removeAllCustomObservers()
        self.interfaceController?.delegate = nil
        self.interfaceController = nil

        CPNowPlayingTemplate.shared.remove(self)
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        // The traits are only set after the scene is active, and needed to size the images properly
        CarPlayImageHelper.carTraitCollection = interfaceController?.carTraitCollection
        self.visibleTemplate?.reloadData()

        appDelegate()?.handleBecomeActive()
        addChangeListeners()
    }

    private func addChangeListeners() {
        let notifications = [
            // Podcast Changes
            ServerNotifications.podcastsRefreshed,
            Constants.Notifications.opmlImportCompleted,

            // Filters
            Constants.Notifications.playlistChanged,

            // Fork: sessions created, deleted, re-ordered or synced in
            SessionStore.changed,

            // Episode changes
            Constants.Notifications.playbackPositionSaved,
            Constants.Notifications.episodeDownloaded,
            Constants.Notifications.episodePlayStatusChanged,
            Constants.Notifications.episodeArchiveStatusChanged,
            Constants.Notifications.episodeDurationChanged,
            Constants.Notifications.episodeDownloadStatusChanged,
            ServerNotifications.episodeTypeOrLengthChanged,
            Constants.Notifications.manyEpisodesChanged,

            // Up Next Changes
            Constants.Notifications.upNextQueueChanged,
            Constants.Notifications.upNextEpisodeAdded,
            Constants.Notifications.upNextEpisodeRemoved,

            // User Episodes
            Constants.Notifications.userEpisodeUpdated,
            Constants.Notifications.userEpisodeDeleted,
            ServerNotifications.userEpisodesRefreshed,

            // Artwork that was missing when the list was built
            NSNotification.Name.artworkDownloaded,
        ]

        for notification in notifications {
            addCustomObserver(notification, selector: #selector(handleDataUpdated(_:)))
        }

        let playbackNotifications = [
            Constants.Notifications.playbackTrackChanged,
            Constants.Notifications.playbackEnded,
            Constants.Notifications.podcastChaptersDidUpdate,
            Constants.Notifications.playbackStarted,
            Constants.Notifications.episodeStarredChanged,
            // Fork: the Up Next ↔ Session world changed — refresh the Sessions tab's "Now Playing" marker.
            Constants.Notifications.playbackSessionChanged
        ]

        for notification in playbackNotifications {
            addCustomObserver(notification, selector: #selector(handlePlaybackStateChanged))
        }
    }

    @objc private func handlePlaybackStateChanged() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }

            // Playback state decides which session is active and what is left to play.
            self.sessionRowsCache = nil

            let nowPlayingTemplate = CPNowPlayingTemplate.shared
            self.updateNowPlayingButtons(template: nowPlayingTemplate)

            // Also update the episode list if needed, this makes sure its updated when the episode ends
            self.scheduleVisibleTemplateReload()
        }
    }

    @objc private func handleDataUpdated(_ notification: Notification) {
        let keepsSessionRows = Self.notificationsKeepingSessionRows.contains(notification.name)
        DispatchQueue.main.async {
            if !keepsSessionRows {
                self.sessionRowsCache = nil
            }
            self.scheduleVisibleTemplateReload()
        }
    }

    /// Main thread only.
    private func scheduleVisibleTemplateReload() {
        // Prevent updating too often when multiple notifications fire at once
        debouncer.call {
            self.reloadVisibleTemplate()
        }
    }

    func reloadVisibleTemplate() {
        visibleTemplate?.reloadData()
    }

    private func setupNowPlaying() {
        let nowPlayingTemplate = CPNowPlayingTemplate.shared
        nowPlayingTemplate.isUpNextButtonEnabled = true
        nowPlayingTemplate.isAlbumArtistButtonEnabled = true
        nowPlayingTemplate.add(self)

        updateNowPlayingButtons(template: nowPlayingTemplate)
    }

    private func updateNowPlayingButtons(template: CPNowPlayingTemplate) {
        // Fork: timed, as the list rebuilds are — this runs on every playback change.
        let started = Date()
        defer {
            let elapsed = Date().timeIntervalSince(started)
            if elapsed > 0.1 {
                FileLog.shared.addMessage("CarPlay: updating Now Playing buttons took \(Int(elapsed * 1000))ms")
            }
        }
        var buttons = [CPNowPlayingButton]()

        if let image = UIImage(named: "car_markasplayed") {
            let markPlayedBtn = CPNowPlayingImageButton(image: image) { _ in
                guard let episode = PlaybackManager.shared.currentEpisode else { return }
                AnalyticsEpisodeHelper.shared.currentSource = .carPlay

                EpisodeManager.markAsPlayed(episode: episode, fireNotification: true)
            }
            buttons.append(markPlayedBtn)
        }

        let rateButton = CPNowPlayingPlaybackRateButton { [weak self] _ in
            self?.speedTapped()
        }

        buttons.append(rateButton)

        // show the chapter picker if there are chapters
        if PlaybackManager.shared.chapterCount() > 0, let chapterImage = UIImage(named: "car_chapters") {
            let chapterButton = CPNowPlayingImageButton(image: chapterImage) { [weak self] _ in
                self?.chaptersTapped()
            }

            buttons.append(chapterButton)
        }

        if let starButton = starButton() {
            buttons.append(starButton)
        }

        // Fork: Up Next ↔ Session world toggle. CarPlay caps Now Playing at 5 buttons, so
        // it rides in the last slot (with chapters shown that makes exactly 5).
        if let worldButton = worldSwitchButton() {
            buttons.append(worldButton)
        }

        template.updateNowPlayingButtons(buttons)
    }

    private func starButton() -> CPNowPlayingImageButton? {
        let episode = PlaybackManager.shared.currentEpisode as? Episode

        let starImageName = episode?.keepEpisode == true ? "star_filled" : "star_empty"

        // Should never happen
        guard let image = UIImage(named: starImageName) else { return nil }

        let starButton = CPNowPlayingImageButton(image: image) { _ in
            guard let episode else { return }

            AnalyticsEpisodeHelper.shared.currentSource = .carPlay

            EpisodeManager.setStarred(!episode.keepEpisode, episode: episode, updateSyncStatus: SyncManager.isUserLoggedIn())
        }

        // This shouldn't happen, but disable the button if it does since the action won't do anything
        starButton.isEnabled = episode != nil

        return starButton
    }

    // MARK: - CPNowPlayingTemplateObserver

    func nowPlayingTemplateUpNextButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        upNextTapped(showNowPlaying: false)
    }

    func nowPlayingTemplateAlbumArtistButtonTapped(_ nowPlayingTemplate: CPNowPlayingTemplate) {
        guard let playingEpisode = PlaybackManager.shared.currentEpisode else { return }

        if let episode = playingEpisode as? Episode, let podcast = episode.parentPodcast() {
            podcastTapped(podcast)
        } else if playingEpisode is UserEpisode {
            filesTapped()
        }
    }
}

// MARK: - CPInterfaceControllerDelegate
extension CarPlaySceneDelegate: CPInterfaceControllerDelegate {
    func templateDidAppear(_ template: CPTemplate, animated: Bool) {
        // We ignore the tab template because we only want to get the selected tab template
        // This will be called for both the tab template, and the selected tab
        guard (template as? CPTabBarTemplate) == nil, visibleTemplate != template else {
            return
        }

        visibleTemplate = template
        template.didAppear()
    }

    func templateDidDisappear(_ template: CPTemplate, animated: Bool) {
        template.didDisappear()
    }
}
