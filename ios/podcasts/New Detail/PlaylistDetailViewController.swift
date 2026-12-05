import UIKit
import PocketCastsDataModel
import DifferenceKit
import SwiftUI
import PocketCastsServer
import PocketCastsUtils
import SJUtils

class PlaylistDetailViewController: PCViewController, UIScrollViewDelegate {
    /// Fork: the search row uses the podcast page's exact metrics (56pt row, 36pt pill).
    static let searchRowHeight: CGFloat = 56

    /// Fork: the Inbox tab's Add All / Mark All as Seen footer.

    /// Fork: the counts line inside the section header. Row diffs never rebuild
    /// section headers, so data reloads refresh this label in place.
    weak var triageCountsLabel: UILabel?
    /// Fork: the preset funnel in the triage-tabs header — kept so a preset switch can repaint
    /// its label immediately (row diffs never re-query section header views).
    weak var presetFunnelButton: UIButton?

    private(set) var viewModel: PlaylistDetailViewModel!

    private(set) var searchController: PCSearchBarController! {
        didSet {
            searchController.backgroundColorOverride = AppTheme.colorForStyle(.primaryUi02)
            searchController.searchDebounce = 0.2
            searchController.placeholderText = L10n.search
            searchController.searchDebounce = Settings.podcastSearchDebounceTime()
            searchController.searchDelegate = self
            searchController.view.translatesAutoresizingMaskIntoConstraints = false
            addChild(searchController)
        }
    }

    private(set) lazy var searchHeaderView: UIView = {
        let header = UIView(frame: .zero)
        header.backgroundColor = AppTheme.colorForStyle(.primaryUi02)
        return header
    }()

    private(set) var tableView: ThemeableTable! {
        didSet {
            tableView.themeStyle = .primaryUi02
            tableView.estimatedRowHeight = 80
            tableView.rowHeight = UITableView.automaticDimension
            tableView.translatesAutoresizingMaskIntoConstraints = false
            tableView.sectionHeaderTopPadding = 0
            tableView.delegate = self
            tableView.dataSource = self
            // Inline reorder (long-press drag) for custom-ordered playlists — no separate
            // rearrange screen, same as Up Next.
            tableView.dragDelegate = self
            tableView.dropDelegate = self
            tableView.dragInteractionEnabled = true
            tableView.separatorStyle = .none
            tableView.isHidden = true
            tableView.allowsMultipleSelection = true
            tableView.allowsMultipleSelectionDuringEditing = true
            registerCells()
            registerLongPress()
        }
    }

    private lazy var blurHeaderView: UIView = {
        let headerView = PlaylistBlurHeaderView(viewModel: self.viewModel).themedUIView
        headerView.translatesAutoresizingMaskIntoConstraints = false
        headerView.backgroundColor = .clear
        headerView.layer.zPosition = -1000
        headerView.isUserInteractionEnabled = false
        return headerView
    }()

    private var loadingIndicator: ThemeLoadingIndicator! {
        didSet {
            loadingIndicator.hidesWhenStopped = true
            view.addSubview(loadingIndicator)
            loadingIndicator.center = view.center
        }
    }

    private var refreshControl: CustomRefreshControl?

    /// Fork: "Reorder Episodes" mode — the table shows real reorder grips and everything that
    /// competes for the touch is suspended. See `PlaylistDetailViewController+LineupReorder`.
    @MainActor
    var lineupReorderMode = false

    @MainActor
    var isMultiSelectEnabled = false {
        didSet {
            setHidesEnclosingTabBar(isMultiSelectEnabled, animated: false)
            tableView.beginUpdates()
            tableView.setEditing(isMultiSelectEnabled, animated: true)
            insetAdjuster.isMultiSelectEnabled = isMultiSelectEnabled
            tableView.endUpdates()

            if isMultiSelectEnabled {
                if viewModel.isSearching {
                    searchController.searchTextField.resignFirstResponder()
                }
                track(.filterMultiSelectEntered)
                if selectedEpisodes.isEmpty, longPressMultiSelectIndexPath == nil, !multiSelectGestureInProgress {
                    tableView.scrollToRow(at: IndexPath(row: NSNotFound, section: 1), at: .top, animated: true)
                }
                multiSelectFooter.setSelectedCount(count: selectedEpisodes.count)
                if let selectedIndexPath = longPressMultiSelectIndexPath {
                    tableView.selectIndexPath(selectedIndexPath)
                    longPressMultiSelectIndexPath = nil
                }
                multiSelectFooterBottomConstraint.constant = LiquidGlass.isEnabled ? 17 : Constants.effectiveFooterViewPadding
            } else {
                track(.filterMultiSelectExited)
                multiSelectFooter.isHidden = true
                selectedEpisodes.removeAll()
            }
            updateMultiSelectNavBar()
        }
    }

    var selectedEpisodes = [ListEpisode]() {
        didSet {
            multiSelectFooter.setSelectedCount(count: selectedEpisodes.count)
            updateSelectAllBtn()
        }
    }

    var multiSelectGestureInProgress = false
    var longPressMultiSelectIndexPath: IndexPath?
    var multiSelectActionInProgress = false
    var preSearchContentOffset: CGPoint?

    var multiSelectFooter: MultiSelectFooterView! {
        didSet {
            multiSelectFooter.translatesAutoresizingMaskIntoConstraints = false
            multiSelectFooter.isHidden = true
            multiSelectFooter.delegate = self
        }
    }

    var multiSelectFooterBottomConstraint: NSLayoutConstraint!

    private var defaultRightBarButton: UIBarButtonItem?
    private var defaultBackBarButton: UIBarButtonItem?
    var multiSelectAllBarButton: UIBarButtonItem?
    var multiSelectCancelBarButton: UIBarButtonItem?

    private lazy var navTitleLabel: UILabel = {
        let label = UILabel()
        label.font = UIFont.systemFont(ofSize: 17, weight: .semibold)
        label.textAlignment = .center
        label.alpha = 0
        return label
    }()

    private weak var delegate: FilterCreatedDelegate?

    lazy var reloader = ReloadScheduler<PlaylistReloadScope> { [weak self] in
        self?.reload(with: $0)
    }

    init(playlist: EpisodeFilter, delegate: FilterCreatedDelegate) {
        self.delegate = delegate
        super.init(nibName: nil, bundle: nil)
        self.viewModel = PlaylistDetailViewModel(playlist: playlist) { [weak self] newSet, animated, contentChanged in
            // Switching to the browsed tab (or starting a search) leaves reorder mode — grips
            // there would promise a reorder with nowhere to be saved.
            self?.exitLineupReorderModeIfNeeded()
            self?.reload(data: newSet, animated: animated, contentChanged: contentChanged)
        } onButtonTapped: { [weak self] buttonTag in
            guard let self else { return }
            switch buttonTag {
            case .playAll:
                self.playAll()
            case .queueSession:
                self.queueSession()
            case .smartRules:
                self.editPlaylist()
            case .addEpisodes:
                self.addEpisodes()
            case .playlistFolder:
                self.playlistFolderTapped()
            case .playlistSettings:
                self.playlistOptionsTapped()
            }
        }
    }

    @available(*, unavailable)
    required init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        useTransparentNavigationBarAppearance = true

        super.viewDidLoad()

        view.keyboardLayoutGuide.usesBottomSafeArea = false
        setupContent()
        setupNavigation()
        setupRefreshControl()

        if viewModel.hasCachedHeader {
            tableView.isHidden = false
        } else if viewModel.firstTimeLoading {
            loadingIndicator.startAnimating()
        }

        track(.filterShown)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        addObservers()
        updateColors()
        reloadNavTitle()

        // A play-status feeder mirrors its filter lazily — sync the lineup as the page opens
        // (no-op unless this is a smart-playlist session whose feeder is play-status sensitive).
        if let session = viewModel.session ?? viewModel.lensSession {
            SessionManager.shared.reconcileOnView(session: session)
        }
        viewModel.reloadPlaylistAndEpisodes()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateColors()
        delegate?.presentingPlaylistDetail = false
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        removeAllCustomObservers()
        if let refreshControl, refreshControl.isRefreshing {
            refreshControl.endRefreshing()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()

        let multiSelectFooterOffset: CGFloat = isMultiSelectEnabled ? 80 : 0
        let keyboardHeight = max(0, view.bounds.maxY - view.keyboardLayoutGuide.layoutFrame.minY)
        let keyBoardHeight = viewModel.isSearching ? keyboardHeight : 0
        // Under Liquid Glass effectiveMiniPlayerOffset is 0 (the pill rides the safe area), but it
        // overhangs the table here — top up the measured overlap so the last row clears the pill.
        tableView.contentInset.bottom = Constants.effectiveMiniPlayerOffset + tableView.miniPlayerOverlapClearance() + multiSelectFooterOffset + keyBoardHeight
        tableView.verticalScrollIndicatorInsets.bottom = tableView.contentInset.bottom
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .default
    }

    override func contentScrollView(for edge: NSDirectionalRectEdge) -> UIScrollView? {
        tableView
    }

    override func handleThemeChanged() {
        updateColors()
    }

    override func handleAppDidEnterBackground() {
        // we don't need to keep our UI up to date while backgrounded, so remove all the notification observers we have
        removeAllCustomObservers()
    }

    override func handleAppWillBecomeActive() {
        viewModel.reloadEpisodeList()
        addObservers()
    }

    private func setupNavigation() {
        navigationItem.titleView = {
            // The label has to go inside a container view otherwise navigationBar changes its alpha
            let view = UIView()
            view.addSubview(navTitleLabel)
            navTitleLabel.anchorToAllSidesOf(view: view)
            return view
        }()
        // Fork: the ... options moved next to the search bar (podcast-page style);
        // the nav bar's right slot stays free for multi-select's Cancel.

        if !LiquidGlass.isEnabled {
            defaultBackBarButton = FakeNavBarButton.makeBarButtonItem(
                image: UIImage(systemName: "chevron.backward"),
                accessibilityLabel: L10n.back,
                target: self,
                action: #selector(backButtonTapped)
            )
            navigationItem.leftBarButtonItem = defaultBackBarButton
            navigationItem.setHidesBackButton(true, animated: false)

            if let navController = navigationController as? PCNavigationController {
                navController.enableInteractivePopGestureWorkaround()
            } else {
                assertionFailure("Expected PCNavigationController")
            }
        }
    }

    private func setupContent() {
        view.backgroundColor = AppTheme.viewBackgroundColor

        tableView = ThemeableTable(frame: .zero, style: .grouped)
        view.insertSubview(tableView, at: 0)

        tableView.addSubview(blurHeaderView)

        loadingIndicator = ThemeLoadingIndicator()

        searchController = PCSearchBarController()
        searchHeaderView.addSubview(searchController.view)
        searchController.didMove(toParent: self)

        // Match the podcast page's search field exactly: 15pt subheadline-scaled font,
        // 36pt rounded-rect field (radius 8, not a pill) vertically centered in the 56pt row.
        searchController.searchTextField.font = UIFont.font(ofSize: 15, weight: .regular, scalingWith: .subheadline)
        searchController.roundedBackgroundView.layer.cornerRadius = 8
        var pillHeightAdjusted = false
        for constraint in searchController.roundedBackgroundView.constraints where constraint.firstAttribute == .height && constraint.relation == .equal {
            constraint.constant = 36
            pillHeightAdjusted = true
        }
        if !pillHeightAdjusted {
            searchController.roundedBackgroundView.heightAnchor.constraint(equalToConstant: 36).isActive = true
        }
        for constraint in searchController.view.constraints {
            let involvesPill = (constraint.firstItem as? UIView) == searchController.roundedBackgroundView
                || (constraint.secondItem as? UIView) == searchController.roundedBackgroundView
            if involvesPill, constraint.firstAttribute == .bottom || constraint.secondAttribute == .bottom {
                constraint.constant = 10
            }
        }

        // Fork: the ⋯ options button rides next to the search bar, podcast-page style.
        let overflowButton = ThemeSecondaryButton(type: .custom)
        overflowButton.setImage(UIImage(named: "podcast-more-options")?.withRenderingMode(.alwaysTemplate), for: .normal)
        overflowButton.accessibilityLabel = L10n.accessibilityMoreActions
        overflowButton.addTarget(self, action: #selector(moreTapped), for: .touchUpInside)
        overflowButton.translatesAutoresizingMaskIntoConstraints = false
        searchHeaderView.addSubview(overflowButton)

        let topAnchor = searchController.view.topAnchor.constraint(equalTo: searchHeaderView.topAnchor)

        multiSelectFooter = MultiSelectFooterView(frame: .zero)
        view.addSubview(multiSelectFooter)

        let multiSelectFooterBottomAnchor = LiquidGlass.isEnabled ? view.bottomAnchor : view.safeAreaLayoutGuide.bottomAnchor
        multiSelectFooterBottomConstraint = multiSelectFooterBottomAnchor.constraint(equalTo: multiSelectFooter.bottomAnchor)

        NSLayoutConstraint.activate([
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            blurHeaderView.bottomAnchor.constraint(equalTo: tableView.topAnchor, constant: PodcastHeaderView.Constants.largeImageSize),
            blurHeaderView.heightAnchor.constraint(equalTo: view.widthAnchor, constant: 40),
            blurHeaderView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: -20),
            blurHeaderView.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: 20),

            searchController.view.leadingAnchor.constraint(equalTo: searchHeaderView.leadingAnchor),
            // The search view pads its field by 16 internally — overlap the button's
            // slot so the visual pill-to-dots gap is the podcast page's 12pt.
            searchController.view.trailingAnchor.constraint(equalTo: overflowButton.leadingAnchor, constant: 4),
            searchController.view.heightAnchor.constraint(equalToConstant: Self.searchRowHeight),
            topAnchor,

            overflowButton.trailingAnchor.constraint(equalTo: searchHeaderView.trailingAnchor, constant: -13),
            // Center on the field itself, not the container (its padding is asymmetric).
            overflowButton.centerYAnchor.constraint(equalTo: searchController.searchTextField.centerYAnchor),
            overflowButton.widthAnchor.constraint(equalToConstant: 36),
            overflowButton.heightAnchor.constraint(equalToConstant: 36),

            multiSelectFooter.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 8.0),
            multiSelectFooter.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -8.0),
            multiSelectFooterBottomConstraint,
            multiSelectFooter.heightAnchor.constraint(equalToConstant: 64),
        ])
    }

    private func updateColors() {
        tableView.reloadData()
        navTitleLabel.textColor = ThemeColor.primaryText01()
        searchController.backgroundColorOverride = AppTheme.colorForStyle(.primaryUi02)
        searchHeaderView.backgroundColor = AppTheme.colorForStyle(.primaryUi02)
    }

    private func setupRefreshControl() {
        if viewModel.isManualPlaylist { return }

        refreshControl = CustomRefreshControl()
        refreshControl?.perform = { [weak self] refreshControl in
            refreshControl.set(text: L10n.refreshControlFetchingEpisodes.uppercased())
            self?.reloader.pause()
            RefreshManager.shared.refreshPodcasts { [weak self] _ in
                DispatchQueue.main.async {
                    self?.didFinishRefresh()
                }
            }
        }
        tableView.refreshControl = refreshControl
    }

    private func reload(data: StagedChangeset<PlaylistDetailViewModel.DataSourceValue>, animated: Bool, contentChanged: Bool) {
        loadingIndicator.stopAnimating()

        if animated, contentChanged {
            do {
                try SJCommonUtils.catchException {
                    tableView.reload(using: data, with: .fade) { newData in
                        viewModel.update(data: newData) { [weak self] in
                            self?.reloadRefreshControlColor()
                        }
                    }
                }
            } catch {
                if let data = data.last?.data {
                    viewModel.update(data: data) { [weak self] in
                        self?.reloadRefreshControlColor()
                    }
                }
                tableView.reloadData()
            }
        } else {
            if let data = data.last?.data {
                viewModel.update(data: data) { [weak self] in
                    self?.reloadRefreshControlColor()
                }
            } else {
                // An empty changeset still needs update() — the first fetch can match
                // the init-time sections exactly (lens inbox comes from the engine both
                // times), and artwork/count loading lives inside update().
                viewModel.update(data: viewModel.dataSource) { [weak self] in
                    self?.reloadRefreshControlColor()
                }
            }
            tableView.reloadData()
        }
        // The backdrop reflects the whole playlist — an empty triage tab must not
        // toggle it off.
        blurHeaderView.isHidden = viewModel.usesTriageTabs
            ? viewModel.allOverlayEpisodes.isEmpty
            : viewModel.episodes.isEmpty
        reloadEmptyState()
        refreshTriageCountsLine()
        refreshMultiSelectEpisodes()

        if !viewModel.isSearching, let offset = preSearchContentOffset {
            preSearchContentOffset = nil
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.tableView.layoutIfNeeded()
                let minOffset = -self.tableView.adjustedContentInset.top
                let maxOffset = max(minOffset, self.tableView.contentSize.height - self.tableView.bounds.height + self.tableView.adjustedContentInset.bottom)
                let clampedY = min(max(offset.y, minOffset), maxOffset)
                let clamped = CGPoint(x: offset.x, y: clampedY)
                self.tableView.setContentOffset(clamped, animated: true)
            }
        }
    }

    private func didFinishRefresh() {
        refreshControl?.set(text: L10n.refreshControlRefreshComplete.uppercased())
        refreshControl?.endRefreshing()
        reloader.resume(after: .milliseconds(600))
    }

    private func reloadRefreshControlColor() {
        if let snapshot = blurHeaderView.sj_snapshotImage() {
            refreshControl?.customTintColor = snapshot.isDark ? .white : .black
        } else {
            refreshControl?.customTintColor = nil
        }
    }

    func reloadNavTitle() {
        let name = viewModel.playlist.playlistName
        // Fork: smart playlists carry a white sparkle after the nav-bar title too.
        guard !viewModel.playlist.manual,
              let symbol = UIImage(systemName: "sparkles", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))?
                  .withTintColor(ThemeColor.primaryText01(), renderingMode: .alwaysOriginal) else {
            navTitleLabel.attributedText = nil
            navTitleLabel.text = name
            return
        }
        let attachment = NSTextAttachment()
        attachment.image = symbol
        attachment.bounds = CGRect(x: 0, y: (navTitleLabel.font.capHeight - symbol.size.height) / 2,
                                   width: symbol.size.width, height: symbol.size.height)
        let result = NSMutableAttributedString(string: name + " ")
        result.append(NSAttributedString(attachment: attachment))
        navTitleLabel.attributedText = result
    }

    @objc func refreshFilterFromNotification(notification: Notification) {
        reloader.request(.playlist)
    }

    @objc func refreshEpisodesFromNotification(notification: Notification) {
        reloader.request(.episodes)
    }

    /// Fork: a preset switch repaints the funnel label and counts line immediately — the
    /// data reload goes through the coalescing reloader, whose row diff never re-queries
    /// the section header, so without this the old preset name can stay up ("the preset
    /// doesn't seem to update").
    @objc func presetStoreChanged(notification: Notification) {
        if let button = presetFunnelButton {
            UIView.performWithoutAnimation {
                FilterPresetPicker.style(button, scope: viewModel.filterScope, singlePodcast: viewModel.presetListIsSinglePodcast)
                button.layoutIfNeeded()
            }
        }
        refreshTriageCountsLine()
        reloader.request(.episodes)
    }

    private func reload(with scopes: PlaylistReloadScope) {
        if scopes.contains(.playlist) {
            reloadNavTitle()
            viewModel.reloadPlaylistAndEpisodes() // It also reloads the episode list
        } else if scopes.contains(.episodes) {
            viewModel.reloadEpisodeList()
        }
    }

    func editPlaylist() {
        track(.filterEditRulesTapped)

        let vc = PlaylistPreviewViewController(playlist: self.viewModel.playlist) { [weak self] in
            self?.viewModel.reloadPlaylistAndEpisodes()
        }
        let navVC = SJUIUtils.navController(for: vc)
        present(navVC, animated: true, completion: nil)
    }

    func addEpisodes() {
        let isPlaylistFull = viewModel.isPlaylistFull

        track(.filterAddEpisodesTapped, properties: ["is_playlist_full": isPlaylistFull])

        if isPlaylistFull {
            let theme: any ToastTheme = ToastIconTheme(iconName: "option-alert", iconColor: Theme.shared.primaryIcon01)
            Toast.show(L10n.playlistManualAddEpisodeFullPlaylistToast, theme: theme)
            return
        }

        let searchAnalyticsHelper = SearchAnalyticsHelper(source: .playlistEditor)
        let searchResults = SearchResultsModel(analyticsHelper: searchAnalyticsHelper)
        let vc = PCHostingController(rootView: LocalSearchView(
            playlist: viewModel.playlist,
            dismissAction: { [weak self] in
                self?.dismiss(animated: true) {
                    self?.viewModel.reloadPlaylistAndEpisodes()
                }
            }
        )
            .environmentObject(Theme.shared)
            .environmentObject(searchAnalyticsHelper)
            .environmentObject(searchResults)
        )

        // Disable drag-to-dismiss gesture to ensure viewModel reload is called
        vc.isModalInPresentation = true

        present(vc, animated: true, completion: nil)
    }

    // MARK: - Scroll handling

    private var isScrolledPastHeader = false
    private var isNavBarBlurred = false

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let offset = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        let scrolled = offset > 220
        if scrolled != isScrolledPastHeader {
            isScrolledPastHeader = scrolled
            updateNavTitleVisibility(animated: true)
            updateNavBarBlur()
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // Dismiss the search keyboard when the user starts scrolling the results, matching the
        // Podcast detail page (PodcastViewController.scrollViewWillBeginDragging).
        view.endEditing(true)
    }

    /// Forces the standard (blurred) navigation bar appearance whenever multi-select is on or the
    /// user has scrolled past the header. Multi-select uses plain text bar buttons that can't sit
    /// on the transparent over-artwork chrome (pre-iOS 26), so we lock the bar to its blurred state
    /// while it's active. On iOS 26 `setTransparentNavBarScrolled` is a no-op for the bar visuals,
    /// so this is effectively a pre-26 fix.
    private func updateNavBarBlur() {
        let shouldBlur = isMultiSelectEnabled || isScrolledPastHeader
        guard shouldBlur != isNavBarBlurred else { return }
        isNavBarBlurred = shouldBlur
        setTransparentNavBarScrolled(shouldBlur)
    }

    /// Empty state has no scrolling, so force the title to show regardless of scroll position.
    func updateNavTitleVisibility(animated: Bool) {
        let shouldShow = isScrolledPastHeader || viewModel.shouldShowEmptyPlaceholder
        let targetAlpha: CGFloat = shouldShow ? 1 : 0
        if animated {
            UIView.animate(withDuration: Constants.Animation.defaultAnimationTime) {
                self.navTitleLabel.alpha = targetAlpha
            }
        } else {
            navTitleLabel.alpha = targetAlpha
        }
    }

    // MARK: - Multi-select nav bar

    func updateMultiSelectNavBar() {
        if isMultiSelectEnabled {
            let cancel = UIBarButtonItem(title: L10n.cancel, style: .plain, target: self, action: #selector(cancelTapped))
            cancel.accessibilityLabel = L10n.accessibilityCancelMultiselect
            multiSelectCancelBarButton = cancel
            customRightBtn = cancel

            let selectAll = UIBarButtonItem(title: L10n.selectAll, style: .plain, target: self, action: #selector(selectAllTapped))
            multiSelectAllBarButton = selectAll
            navigationItem.setLeftBarButton(selectAll, animated: true)
            if LiquidGlass.isEnabled {
                navigationItem.setHidesBackButton(true, animated: true)
            }
            updateSelectAllBtn()
        } else {
            multiSelectCancelBarButton = nil
            multiSelectAllBarButton = nil
            customRightBtn = defaultRightBarButton
            if LiquidGlass.isEnabled {
                navigationItem.setLeftBarButton(nil, animated: true)
                navigationItem.setHidesBackButton(false, animated: true)
            } else {
                navigationItem.setLeftBarButton(defaultBackBarButton, animated: false)
            }
            refreshRightButtons()
        }
        updateNavBarBlur()
    }

    @objc private func backButtonTapped() {
        navigationController?.popViewController(animated: true)
    }
}
