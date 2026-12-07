import IntentsUI
import PocketCastsDataModel
import PocketCastsServer
import PocketCastsUtils
import UIKit

extension PodcastSettingsViewController: UITableViewDataSource, UITableViewDelegate {
    private static let disclosureCellId = "DisclosureCell"
    private static let switchCellId = "SwitchCell"
    private static let timeStepperCellId = "TimeStepperCell"
    private static let createSiriShortcutCellId = "CreateSiriShortcutCell"
    private static let siriEnabledCellId = "siriEnabledCellId"
    private static let destructiveButtonCellId = "destructiveButtonCell"

    func registerCells() {
        settingsTable.register(UINib(nibName: "DisclosureCell", bundle: nil), forCellReuseIdentifier: PodcastSettingsViewController.disclosureCellId)
        settingsTable.register(UINib(nibName: "SwitchCell", bundle: nil), forCellReuseIdentifier: PodcastSettingsViewController.switchCellId)
        settingsTable.register(UINib(nibName: "TimeStepperCell", bundle: nil), forCellReuseIdentifier: PodcastSettingsViewController.timeStepperCellId)
        settingsTable.register(UINib(nibName: "SiriShortcutEnabledCell", bundle: nil), forCellReuseIdentifier: PodcastSettingsViewController.siriEnabledCellId)
        settingsTable.register(UINib(nibName: "CreateSiriShortcutCell", bundle: nil), forCellReuseIdentifier: PodcastSettingsViewController.createSiriShortcutCellId)
        settingsTable.register(UINib(nibName: "DestructiveButtonCell", bundle: nil), forCellReuseIdentifier: PodcastSettingsViewController.destructiveButtonCellId)
    }

    func numberOfSections(in tableView: UITableView) -> Int {
        tableData().count
    }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        tableData()[section].count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = tableData()[indexPath.section][indexPath.row]

        switch row {
        case .feedError:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellLabel.text = L10n.settingsFeedError
            cell.setImage(imageName: "option-alert", tintColor: podcast.iconTintColor())

            cell.cellSecondaryLabel.text = nil

            return cell
        case .autoDownload:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.switchCellId, for: indexPath) as! SwitchCell
            cell.cellLabel.text = L10n.settingsAutoDownload
            cell.cellSwitch.onTintColor = podcast.switchTintColor()
            cell.setImage(imageName: "download")
            cell.cellSwitch.isOn = podcast.autoDownloadOn() && Settings.autoDownloadEnabled()

            cell.cellSwitch.removeTarget(self, action: #selector(autoDownloadChanged(_:)), for: UIControl.Event.valueChanged)
            cell.cellSwitch.addTarget(self, action: #selector(autoDownloadChanged(_:)), for: UIControl.Event.valueChanged)

            return cell
        case .notifications:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.switchCellId, for: indexPath) as! SwitchCell
            cell.cellLabel.text = L10n.settingsNotifications
            cell.cellSwitch.onTintColor = podcast.switchTintColor()
            cell.setImage(imageName: "settings_notifications")
            cell.cellSwitch.isOn = podcast.pushEnabled && NotificationsHelper.shared.pushEnabled()

            cell.cellSwitch.removeTarget(self, action: #selector(notificationChanged(_:)), for: UIControl.Event.valueChanged)
            cell.cellSwitch.addTarget(self, action: #selector(notificationChanged(_:)), for: UIControl.Event.valueChanged)

            return cell
        case .globalInbox:
            // Fork: when new episodes of this podcast enter the global Inbox — tri-state
            // (Never / When not in Session or Up Next / Always). The Inbox wears the eye.
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellLabel.text = L10n.inboxPodcastToggle
            cell.setImage(UIImage(systemName: "eye", withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)), tintColor: podcast.iconTintColor())
            cell.showSecondaryLabel = true
            cell.cellSecondaryLabel.text = inboxPolicyTitle(SessionFeederEngine.inboxAddPolicy(forPodcast: podcast.uuid))
            return cell
        case .upNext:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.switchCellId, for: indexPath) as! SwitchCell
            cell.cellLabel.text = L10n.settingsAutoAdd
            cell.cellSwitch.onTintColor = podcast.switchTintColor()
            cell.setImage(imageName: "upnext")
            cell.cellSwitch.isOn = podcast.autoAddToUpNextOn()

            cell.cellSwitch.removeTarget(self, action: #selector(addToUpNextChanged(_:)), for: UIControl.Event.valueChanged)
            cell.cellSwitch.addTarget(self, action: #selector(addToUpNextChanged(_:)), for: UIControl.Event.valueChanged)

            return cell
        case .upNextPosition:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellLabel.text = L10n.settingsQueuePosition
            cell.setImage(imageName: nil)
            cell.showSecondaryLabel = true
            let upNextOrder = podcast.autoAddToUpNextSetting()?.rawValue
            cell.cellSecondaryLabel.text = (upNextOrder == AutoAddToUpNextSetting.addLast.rawValue) ? L10n.bottom : L10n.top

            return cell
        case .globalUpNext:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellLabel.text = L10n.settingsGlobalSettings
            cell.setImage(imageName: nil)
            cell.showSecondaryLabel = true
            cell.cellSecondaryLabel.text = L10n.settingsEpisodeLimitFormat(ServerSettings.autoAddToUpNextLimit().localized())

            return cell
        case .sessionPosition:
            // Fork: where adds land in this podcast's session — the session's own insert
            // mode, edited directly here.
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellLabel.text = L10n.sessionPositionHeading
            cell.setImage(imageName: nil)
            cell.showSecondaryLabel = true
            let mode = SessionStore.shared.session(forPodcast: podcast.uuid).flatMap { PlaylistInsertMode(rawValue: $0.insertMode) } ?? .top
            cell.cellSecondaryLabel.text = mode.description

            return cell
        case .sessionAutoAddPosition:
            // Fork: where auto-added episodes land — top or bottom only; the "last added" chain
            // belongs to your own adds (Position in Session).
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellLabel.text = L10n.sessionAutoAddPositionHeading
            cell.setImage(imageName: nil)
            cell.showSecondaryLabel = true
            let mode = SessionStore.shared.session(forPodcast: podcast.uuid)?.autoAddPosition ?? .top
            cell.cellSecondaryLabel.text = mode.description

            return cell
        case .sessionEpisodeLimit:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellLabel.text = L10n.sessionEpisodeLimitHeading
            cell.setImage(imageName: nil)
            cell.showSecondaryLabel = true
            cell.cellSecondaryLabel.text = sessionEpisodeLimitTitle(Settings.sessionEpisodeLimit(podcastUuid: podcast.uuid))

            return cell
        case .sessionAutoAdd:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.switchCellId, for: indexPath) as! SwitchCell
            cell.cellLabel.text = L10n.settingsAutoAddToSession
            cell.cellSwitch.onTintColor = podcast.switchTintColor()
            // Section lead row wears the section icon, like .upNext does.
            cell.setImage(image: UIImage(systemName: "rectangle.stack"))
            cell.cellSwitch.isOn = sessionAutoAddOn

            cell.cellSwitch.removeTarget(self, action: #selector(addToSessionChanged(_:)), for: UIControl.Event.valueChanged)
            cell.cellSwitch.addTarget(self, action: #selector(addToSessionChanged(_:)), for: UIControl.Event.valueChanged)

            return cell
        case .sessionGlobalSettings:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellLabel.text = L10n.settingsGlobalSettings
            cell.setImage(imageName: nil)
            cell.showSecondaryLabel = true
            cell.cellSecondaryLabel.text = L10n.settingsEpisodeLimitFormat(Settings.sessionAutoAddLimit.localized())

            return cell
        case .sessionLinking:
            // Fork: pushes the Session Linking detail page (per-podcast Up Next ↔ Session
            // mirror overrides), styled like the Auto Archive row below it.
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellLabel.text = L10n.sessionLinkingHeading
            cell.setImage(UIImage(systemName: "link"), tintColor: podcast.iconTintColor())
            cell.cellSecondaryLabel.text = nil
            cell.showSecondaryLabel = false
            return cell
        case .playbackEffects:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellLabel.text = PlayerAction.effects.title()
            let imageName = podcast.overrideGlobalEffects ? "podcast-effects-on" : "podcast-effects-off"
            cell.setImage(imageName: imageName, tintColor: podcast.iconTintColor())
            cell.cellSecondaryLabel.text = nil
            cell.showSecondaryLabel = false
            return cell
        case .skipFirst:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.timeStepperCellId, for: indexPath) as! TimeStepperCell
            cell.cellLabel.text = L10n.settingsSkipFirst
            cell.cellSecondaryLabel.text = L10n.timeShorthand(Int(podcast.startFrom))
            cell.timeStepper.tintColor = podcast.iconTintColor()
            cell.timeStepper.minimumValue = 0
            cell.timeStepper.maximumValue = 40.minutes
            cell.timeStepper.bigIncrements = 5.seconds
            cell.timeStepper.smallIncrements = 5.seconds
            cell.timeStepper.currentValue = TimeInterval(podcast.startFrom)
            cell.configureWithImage(imageName: "settings-skipintros", tintColor: podcast.iconTintColor())

            cell.onValueChanged = { [weak self, weak cell] value in
                guard let podcast = self?.podcast else { return }

                podcast.updateStartFromSetting(Int32(value))
                DataManager.shared.save(podcast: podcast)
                cell?.cellSecondaryLabel.text = L10n.timeShorthand(Int(podcast.startFrom))

                self?.debounce.call {
                    Analytics.track(.podcastSettingsSkipFirstChanged, properties: ["value": value])
                }
            }

            return cell
        case .skipLast:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.timeStepperCellId, for: indexPath) as! TimeStepperCell
            cell.cellLabel.text = L10n.settingsSkipLast
            cell.cellSecondaryLabel.text = L10n.timeShorthand(Int(podcast.skipLast))
            cell.timeStepper.tintColor = podcast.iconTintColor()
            cell.timeStepper.minimumValue = 0
            cell.timeStepper.maximumValue = 40.minutes
            cell.timeStepper.bigIncrements = 5.seconds
            cell.timeStepper.smallIncrements = 5.seconds
            cell.timeStepper.currentValue = TimeInterval(podcast.skipLast)
            cell.configureWithImage(imageName: "settings-skipoutros", tintColor: podcast.iconTintColor())

            cell.onValueChanged = { [weak self, weak cell] value in
                guard let podcast = self?.podcast else { return }

                podcast.updateSkipLastSetting(Int32(value))
                DataManager.shared.save(podcast: podcast)
                cell?.cellSecondaryLabel.text = L10n.timeShorthand(Int(podcast.skipLast))

                self?.debounce.call {
                    Analytics.track(.podcastSettingsSkipLastChanged, properties: ["value": value])
                }
            }

            return cell
        case .autoArchive:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellLabel.text = L10n.settingsAutoArchive
            cell.setImage(imageName: "list_archive", tintColor: podcast.iconTintColor())
            cell.cellSecondaryLabel.text = nil
            cell.showSecondaryLabel = false
            return cell
        case .inFilters:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.disclosureCellId, for: indexPath) as! DisclosureCell
            cell.cellSecondaryLabel.text = nil
            cell.showSecondaryLabel = false
            cell.setImage(
                imageName: "playlists_tab",
                tintColor: podcast.iconTintColor()
            )

            let playlistsCount = playlistUuidsPodcastAppearsIn().count
            if playlistsCount == 0 {
                cell.cellLabel.text = L10n.settingsNotInSmartPlaylists
            } else {
                cell.cellLabel.text = if playlistsCount == 1 {
                    L10n.settingsInSmartPlaylistSingular
                } else {
                    L10n.settingsInSmartPlaylistsPluralFormat(playlistsCount.localized())
                }
            }

            return cell
        case .siriShortcut:
            if existingShortcut != nil {
                let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.siriEnabledCellId) as! SiriShortcutEnabledCell
                cell.titleLabel.text = L10n.settingsSiriShortcut
                let existingShortcutPhrase = existingSiriVoiceShortcut().invocationPhrase
                cell.phraseLabel.text = "\"\(existingShortcutPhrase)\""
                return cell
            } else {
                let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.createSiriShortcutCellId) as! CreateSiriShortcutCell
                cell.buttonTitle.text = L10n.settingsCreateSiriShortcut

                return cell
            }
        case .unsubscribe:
            let cell = tableView.dequeueReusableCell(withIdentifier: PodcastSettingsViewController.destructiveButtonCellId, for: indexPath) as! DestructiveButtonCell
            cell.buttonTitle.text = L10n.unfollow
            cell.buttonTitle.textColor = ThemeColor.support05()
            return cell
        }
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)

        let row = tableData()[indexPath.section][indexPath.row]
        if row == .upNextPosition {
            showAutoAddPositionSettings()
        } else if row == .feedError {
            Analytics.track(.podcastSettingsFeedErrorTapped)

            let alert = UIAlertController(title: L10n.settingsFeedIssue, message: L10n.settingsFeedIssueMsg, preferredStyle: UIAlertController.Style.alert)

            let okAction = UIAlertAction(title: L10n.cancel, style: .cancel, handler: nil)
            alert.addAction(okAction)

            let refreshAction = UIAlertAction(title: L10n.settingsFeedFixRefresh, style: .default) { _ in
                Analytics.track(.podcastSettingsFeedErrorUpdateTapped)

                MainServerHandler.shared.refreshPodcastFeed(podcast: self.podcast) { success in
                    if success {
                        Analytics.track(.podcastSettingsFeedErrorFixSucceeded)
                        SJUIUtils.showAlert(title: L10n.settingsFeedFixRefreshSuccessTitle, message: L10n.settingsFeedFixRefreshSuccessMsg, from: self)
                    } else {
                        Analytics.track(.podcastSettingsFeedErrorFixFailed)
                        SJUIUtils.showAlert(title: L10n.settingsFeedFixRefreshFailedTitle, message: L10n.settingsFeedFixRefreshFailedMsg, from: self)
                    }
                }
            }
            alert.addAction(refreshAction)

            present(alert, animated: true, completion: nil)
        } else if row == .globalInbox {
            showInboxAddPolicyPicker()
        } else if row == .globalUpNext {
            let globalSettings = AutoAddToUpNextViewController()
            navigationController?.pushViewController(globalSettings, animated: true)
        } else if row == .sessionPosition {
            showSessionPositionPicker()
        } else if row == .sessionAutoAddPosition {
            showSessionAutoAddPositionPicker()
        } else if row == .sessionEpisodeLimit {
            showSessionEpisodeLimitPicker()
        } else if row == .sessionGlobalSettings {
            navigationController?.pushViewController(AutoAddToSessionViewController(), animated: true)
        } else if row == .sessionLinking {
            navigationController?.pushViewController(SessionLinkingViewController(podcast: podcast), animated: true)
        } else if row == .playbackEffects {
            let effectsController = PodcastEffectsViewController(podcast: podcast)
            navigationController?.pushViewController(effectsController, animated: true)
        } else if row == .autoArchive {
            let archiveController = PodcastArchiveViewController(podcast: podcast)
            navigationController?.pushViewController(archiveController, animated: true)
        } else if row == .inFilters {
            let playlistSelectionViewController = PlaylistSelectionViewController()
            playlistSelectionViewController.navigationTitle = L10n.settingsSelectSmartPlaylistsPlural
            playlistSelectionViewController.allPlaylists = playlistsPodcastCanAppearIn()
            playlistSelectionViewController.selectedPlaylists = playlistUuidsPodcastAppearsIn()
            playlistSelectionViewController.playlistSelected = { [weak self] playlist in
                guard let self else { return }

                playlist.addPodcast(podcastUuid: self.podcast.uuid)
                DataManager.shared.save(playlist: playlist)
                NotificationCenter.postOnMainThread(notification: Constants.Notifications.playlistChanged)

                Analytics.track(.filterUpdated, properties: ["group": "podcasts", "source": "podcast_settings"])
            }
            playlistSelectionViewController.playlistUnselected = { [weak self] playlist in
                guard let self else { return }

                playlist.removePodcast(podcastUuid: self.podcast.uuid)
                DataManager.shared.save(playlist: playlist)
                NotificationCenter.postOnMainThread(notification: Constants.Notifications.playlistChanged)

                Analytics.track(.filterUpdated, properties: ["group": "podcasts", "source": "podcast_settings"])
            }
            navigationController?.pushViewController(playlistSelectionViewController, animated: true)
        } else if row == .siriShortcut {
            if let voiceShortcut = existingSiriVoiceShortcut() {
                let viewController = INUIEditVoiceShortcutViewController(voiceShortcut: voiceShortcut)
                viewController.modalPresentationStyle = .formSheet
                viewController.delegate = self
                present(viewController, animated: true, completion: nil)
            } else {
                showINAddVoiceShortcutVC()
            }
        } else if row == .unsubscribe {
            unsubscribe()
        }
    }

    // MARK: - Table Config

    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        // Sections with a title size themselves; the fixed height would clip the text.
        if self.tableView(tableView, titleForHeaderInSection: section) != nil {
            return UITableView.automaticDimension
        }

        // remove the standard padding from the top of a grouped UITableView
        return section == 0 ? CGFloat.leastNonzeroMagnitude : 19
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        switch tableData()[section].first {
        case .globalInbox:
            return L10n.inboxTitle
        case .upNext:
            return L10n.upNext
        case .sessionAutoAdd:
            return L10n.playbackSessionTabSession
        default:
            return nil
        }
    }

    func tableView(_ tableView: UITableView, willDisplayHeaderView view: UIView, forSection section: Int) {
        ThemeableTable.setHeaderFooterTextColor(on: view)
    }

    // MARK: - Table Footer Text

    func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        let firstRow = tableData()[section][0]

        if firstRow == .upNext {
            let upNextLimit = ServerSettings.autoAddToUpNextLimit()
            let onLimitReached = ServerSettings.onAutoAddLimitReached()
            if onLimitReached == .addToTopOnly {
                return L10n.settingsUpNextLimitAddToTop(upNextLimit.localized())
            } else {
                return L10n.settingsUpNextLimit(upNextLimit.localized())
            }
        } else if firstRow == .globalInbox {
            return L10n.inboxPodcastFooter
        } else if firstRow == .sessionAutoAdd {
            var footer = L10n.settingsSessionLimit(Settings.sessionAutoAddLimit.localized()) + "\n\n" + L10n.sessionEpisodeLimitFooter
            if sessionAutoAddOn {
                footer += "\n\n" + L10n.sessionPositionFooter
            }
            return footer
        } else if firstRow == .feedError {
            return L10n.settingsFeedErrorMsg
        } else if firstRow == .autoArchive {
            return nil
        } else if firstRow == .playbackEffects {
            return L10n.settingsSkipMsg
        } else if firstRow == .siriShortcut, let name = podcast.title {
            let format = existingShortcut != nil ? L10n.settingsSiriShortcutMsg : L10n.settingsCreateSiriShortcutMsg
            return format(name)
        }

        return nil
    }

    func tableView(_ tableView: UITableView, willDisplayFooterView view: UIView, forSection section: Int) {
        ThemeableTable.setHeaderFooterTextColor(on: view)
    }

    // MARK: - Auto Add To Up Next

    private func showAutoAddPositionSettings() {
        let positionPicker = OptionsPicker(title: L10n.autoAdd.localizedUppercase)
        let currentSetting = podcast.autoAddToUpNextSetting()

        let topAction = OptionAction(label: L10n.top, icon: nil, selected: currentSetting == .addFirst) {
            self.setUpNext(.addFirst)
        }
        positionPicker.addAction(action: topAction)

        let bottomAction = OptionAction(label: L10n.bottom, icon: nil, selected: currentSetting == .addLast) {
            self.setUpNext(.addLast)
        }
        positionPicker.addAction(action: bottomAction)

        positionPicker.present(from: self)
    }

    private func setUpNext(_ setting: AutoAddToUpNextSetting) {
        podcast.setAutoAddToUpNext(setting: setting)
        podcast.syncStatus = SyncStatus.notSynced.rawValue
        DataManager.shared.save(podcast: podcast)
        settingsTable.reloadData()

        Analytics.track(.podcastSettingsAutoAddUpNextPositionOptionChanged, properties: ["value": setting])
    }


    // MARK: - Session

    private var sessionAutoAddOn: Bool {
        SessionStore.shared.session(forPodcast: podcast.uuid)?.autoAdd ?? false
    }


    /// Fork: where adds land in this podcast's session — edits the session's own insert
    /// mode directly (the same property the playlist's ⋯ menu edits), creating the
    /// session on first use.
    private func showSessionPositionPicker() {
        let picker = OptionsPicker(title: L10n.sessionPositionHeading.localizedUppercase)
        let current = SessionStore.shared.session(forPodcast: podcast.uuid).flatMap { PlaylistInsertMode(rawValue: $0.insertMode) } ?? .top
        for mode in PlaylistInsertMode.allCases {
            picker.addAction(action: OptionAction(label: mode.description, icon: nil, selected: current == mode) { [weak self] in
                guard let self, var session = SessionManager.shared.findOrCreateSession(forPodcast: podcast) else { return }
                session.insertMode = mode.rawValue
                SessionStore.shared.upsert(session)
                settingsTable.reloadData()
            })
        }
        picker.present(from: self)
    }

    /// Fork: where auto-added episodes land in this podcast's session — top or bottom.
    private func showSessionAutoAddPositionPicker() {
        let picker = OptionsPicker(title: L10n.sessionAutoAddPositionHeading.localizedUppercase)
        let current = SessionStore.shared.session(forPodcast: podcast.uuid)?.autoAddPosition ?? .top
        for mode in [PlaylistInsertMode.top, .bottom] {
            picker.addAction(action: OptionAction(label: mode.description, icon: nil, selected: current == mode) { [weak self] in
                guard let self, var session = SessionManager.shared.findOrCreateSession(forPodcast: podcast) else { return }
                session.autoAddInsertMode = mode.rawValue
                SessionStore.shared.upsert(session)
                settingsTable.reloadData()
            })
        }
        picker.present(from: self)
    }

    private func sessionEpisodeLimitTitle(_ limit: Int) -> String {
        limit == 0 ? L10n.settingsEpisodeLimitNoLimit : L10n.settingsEpisodeLimitLimitFormat(limit.localized())
    }

    /// Fork: Episodes per Session — applies to every session holding this podcast's episodes,
    /// so a new limit trims them all straight away.
    private func showSessionEpisodeLimitPicker() {
        let picker = OptionsPicker(title: L10n.sessionEpisodeLimitHeading.localizedUppercase)
        let current = Settings.sessionEpisodeLimit(podcastUuid: podcast.uuid)
        for limit in [0, 1, 2, 3, 5, 10] {
            picker.addAction(action: OptionAction(label: sessionEpisodeLimitTitle(limit), selected: current == limit) { [weak self] in
                guard let self else { return }
                let podcastUuid = podcast.uuid
                Settings.setSessionEpisodeLimit(limit, podcastUuid: podcastUuid)
                settingsTable.reloadData()
                DispatchQueue.global(qos: .userInitiated).async {
                    SessionManager.shared.enforceEpisodeLimit(podcastUuid: podcastUuid)
                }
            })
        }
        picker.present(from: self)
    }




    // MARK: - Settings changes

    private func inboxPolicyTitle(_ policy: SessionFeederEngine.InboxAddPolicy) -> String {
        switch policy {
        case .never: return L10n.inboxAddPolicyNever
        case .whenNotInSessionOrUpNext: return L10n.inboxAddPolicyConditional
        case .always: return L10n.inboxAddPolicyAlways
        }
    }

    private func showInboxAddPolicyPicker() {
        let picker = OptionsPicker(title: L10n.inboxPodcastToggle.localizedUppercase)
        let current = SessionFeederEngine.inboxAddPolicy(forPodcast: podcast.uuid)
        for policy in SessionFeederEngine.InboxAddPolicy.allCases {
            picker.addAction(action: OptionAction(label: inboxPolicyTitle(policy), selected: current == policy) { [weak self] in
                guard let self else { return }
                InboxManager.shared.setInboxAddPolicy(policy, podcastUuid: self.podcast.uuid)
                self.settingsTable.reloadData()
            })
        }
        picker.present(from: self)
    }

    @objc private func autoDownloadChanged(_ sender: UISwitch) {
        if sender.isOn {
            podcast.autoDownloadSetting = AutoDownloadSetting.latest.rawValue
            Settings.setAutoDownloadEnabled(true, userInitiated: true)
        } else {
            podcast.autoDownloadSetting = AutoDownloadSetting.off.rawValue
        }
        DataManager.shared.save(podcast: podcast)
        NotificationCenter.postOnMainThread(notification: Constants.Notifications.podcastUpdated, object: podcast.uuid)

        Analytics.track(.podcastSettingsAutoDownloadToggled, properties: ["enabled": sender.isOn])
    }

    @objc private func addToUpNextChanged(_ sender: UISwitch) {
        if sender.isOn {
            podcast.setAutoAddToUpNext(setting: .addLast)
        } else {
            podcast.setAutoAddToUpNext(setting: .off)
        }

        settingsTable.reloadData()
        DataManager.shared.save(podcast: podcast)
        Analytics.track(.podcastSettingsAutoAddUpNextToggled, properties: ["enabled": sender.isOn])
    }

    @objc private func addToSessionChanged(_ sender: UISwitch) {
        if sender.isOn {
            // Turning it on creates the podcast's session on first use and absorbs
            // the current inbox offers right away.
            guard var session = SessionManager.shared.findOrCreateSession(forPodcast: podcast) else { return }
            session.autoAdd = true
            SessionStore.shared.upsert(session)
            DispatchQueue.global(qos: .userInitiated).async {
                SessionManager.shared.ingestAutoAdd(session: session)
            }
        } else if var session = SessionStore.shared.session(forPodcast: podcast.uuid) {
            session.autoAdd = false
            SessionStore.shared.upsert(session)
        }

        settingsTable.reloadData()
    }

    @objc private func notificationChanged(_ sender: UISwitch) {
        Analytics.track(.podcastSettingsNotificationsToggled, properties: ["enabled": sender.isOn])
        NotificationsHelper.shared.registerForPushNotifications() { [weak self] granted in
            guard let self, granted || !sender.isOn else {
                Toast.show(L10n.notificationsPermissionsNeedsAction, actions: [.init(title: L10n.notificationsPermissionsOpenSettings, action: {
                    Analytics.track(.notificationsPermissionsOpenSystemSettings)
                    UIApplication.shared.openNotificationSettings()
                })])
                sender.isOn = false
                return
            }
            PodcastManager.shared.setNotificationsEnabled(podcast: self.podcast, enabled: sender.isOn)
            NotificationCenter.postOnMainThread(notification: Constants.Notifications.podcastUpdated, object: podcast.uuid)
        }
    }

    private func tableData() -> [[TableRow]] {
        // The fork's new-episode pipeline reads top to bottom: Inbox → Up Next → Session →
        // Session Linking, each block headed, switch-first (matching the Up Next block's shape).
        var data: [[TableRow]] = [[.autoDownload, .notifications], [.globalInbox], [.upNext], [.sessionAutoAdd, .sessionPosition, .sessionEpisodeLimit], [.sessionLinking, .autoArchive], [.playbackEffects, .skipFirst, .skipLast]]

        if podcast.refreshAvailable {
            data.insert([.feedError], at: 0)
        }

        // Sections are found by their anchor row — the feedError insert above shifts
        // every index.
        if podcast.autoAddToUpNextOn(), let upNextSection = data.firstIndex(where: { $0.first == .upNext }) {
            data[upNextSection].append(.upNextPosition)
            data[upNextSection].append(.globalUpNext)
        }

        if sessionAutoAddOn, let sessionSection = data.firstIndex(where: { $0.first == .sessionAutoAdd }) {
            // Right under the switch, like Up Next's position.
            data[sessionSection].insert(.sessionAutoAddPosition, at: 1)
            data[sessionSection].append(.sessionGlobalSettings)
        }

        if canAppearInFilters {
            data.append([.inFilters])
        }
        data.append([.siriShortcut])
        data.append([.unsubscribe])

        return data
    }

    /// Cached (see `cachedCanAppearInFilters`): the underlying query hits the DB and `tableData()`
    /// runs many times per reload.
    private var canAppearInFilters: Bool {
        if let cachedCanAppearInFilters { return cachedCanAppearInFilters }
        let value = !playlistsPodcastCanAppearIn().isEmpty
        cachedCanAppearInFilters = value
        return value
    }

    private func playlistUuidsPodcastAppearsIn() -> [String] {
        DataManager.shared.allSmartPlaylists(includeDeleted: false)
            .filter { !SessionStore.shared.feederPlaylistUuids.contains($0.uuid) }
            .compactMap { playlist -> String? in
            playlist.podcastUuids.contains(podcast.uuid) ? playlist.uuid : nil
        }
    }

    private func playlistsPodcastCanAppearIn() -> [EpisodeFilter] {
        DataManager.shared.allSmartPlaylists(includeDeleted: false)
            .filter { !SessionStore.shared.feederPlaylistUuids.contains($0.uuid) }
            .filter { playlist -> Bool in
            playlist.filterAllPodcasts == false
        }
    }

    // MARK: - Siri shortcuts helper function

    private func showINAddVoiceShortcutVC() {
        let viewController = INUIAddVoiceShortcutViewController(shortcut: SiriShortcutsManager.shared.playPodcastShortcut(podcast: podcast))
        viewController.modalPresentationStyle = .formSheet
        viewController.delegate = self
        present(viewController, animated: true, completion: nil)
    }
}
