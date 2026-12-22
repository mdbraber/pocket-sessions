import CarPlay
import Foundation
import PocketCastsUtils

final class CarPlayListData {
    typealias SectionDataSource = () -> [CPListSection]?

    private var dataSource: SectionDataSource
    private let emptyTitle: String

    /// Track whether we need to refresh the data source
    /// fileprivate on purpose to allow it to only be used by the template extension below
    fileprivate var needsUpdate = true

    /// Fork: set on episode lists that offer the Play/Archive tap switch.
    fileprivate let tapMode: CarPlayEpisodeTapMode?

    init(emptyTitle: String, tapMode: CarPlayEpisodeTapMode? = nil, _ dataSource: @escaping SectionDataSource) {
        self.emptyTitle = emptyTitle
        self.tapMode = tapMode
        self.dataSource = dataSource
    }

    /// Refresh the given template data from the dataSource
    func reloadData(_ template: CPListTemplate) {
        template.emptyViewSubtitleVariants = [emptyTitle]
        if let tapMode {
            template.trailingNavigationBarButtons = [tapMode.toggleButton(for: template)]
        }

        // If the data returned is missing, don't update
        // Fork: timed — these rebuilds run on the main thread, so a slow one makes all of CarPlay lag.
        let started = Date()
        guard let data = dataSource() else { return }
        template.updateSections(data)
        let elapsed = Date().timeIntervalSince(started)
        if elapsed > 0.1 {
            FileLog.shared.addMessage("CarPlay: rebuilding \(template.title ?? "list") took \(Int(elapsed * 1000))ms")
        }
    }

    /// Creates a new `CPListTemplate` with a data source attached to it
    static func template(title: String, emptyTitle: String, image: UIImage? = nil, tapMode: CarPlayEpisodeTapMode? = nil, _ dataSource: @escaping SectionDataSource) -> CPListTemplate {
        let template = CPListTemplate(title: title, sections: [])
        template.tabTitle = title
        template.tabImage = image
        template.emptyViewSubtitleVariants = [L10n.loading]
        template.userInfo = CarPlayListData(emptyTitle: emptyTitle, tapMode: tapMode, dataSource)
        if let tapMode {
            template.trailingNavigationBarButtons = [tapMode.toggleButton(for: template)]
        }
        return template
    }

    /// Creates a new `CPListTemplate` that doesn't update
    static func staticTemplate(title: String, image: UIImage? = nil, _ dataSource: @escaping SectionDataSource) -> CPListTemplate {
        let template = CPListTemplate(title: title, sections: dataSource() ?? [])
        template.tabTitle = title
        template.tabImage = image
        return template
    }
}

// MARK: - Play/Archive tap switch (fork)

/// What tapping an episode row does on a CarPlay episode list. CarPlay rows can't carry their
/// own buttons, so the list's top-bar button flips every row between playing and archiving.
/// Each list starts in Play and drops back to it whenever the list leaves the screen, so a
/// later tap can never archive by surprise.
final class CarPlayEpisodeTapMode {
    enum Mode {
        case play, archive
    }

    private(set) var mode: Mode = .play

    /// The top-bar button, titled with the current mode; tapping it flips the mode and
    /// rebuilds the rows (which also rebuilds this button with the new title).
    func toggleButton(for template: CPListTemplate) -> CPBarButton {
        CPBarButton(title: mode == .play ? L10n.play : L10n.archive) { [weak self, weak template] _ in
            guard let self else { return }
            self.mode = self.mode == .play ? .archive : .play
            template?.reloadData()
        }
    }

    fileprivate func reset() {
        mode = .play
    }
}

// MARK: - Template Reloading

extension CPTemplate {
    /// Will reloadData if needed
    func didAppear() {
        guard let dataSource = userInfo as? CarPlayListData else { return }

        if dataSource.needsUpdate {
            reloadData()
        }

        dataSource.needsUpdate = false
    }

    /// Tracks whether the data needs to be updated on appear
    func didDisappear() {
        guard let dataSource = userInfo as? CarPlayListData else { return }
        dataSource.needsUpdate = true
        // Fork: leaving the list ends Archive mode; the reload on appear shows Play again.
        dataSource.tapMode?.reset()
    }

    /// Refresh the data for the template if possible
    func reloadData() {
        guard let list = self as? CPListTemplate, let dataSource = userInfo as? CarPlayListData else {
            return
        }

        dataSource.reloadData(list)
    }
}
