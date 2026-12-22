import Foundation

/// Reports changes to an open design's file and its name, including those
/// iCloud delivers from another Mac and this app's own saves.
final class ProjectFileMonitor {
    private final class Presenter: NSObject, NSFilePresenter {
        let presentedItemURL: URL?
        let presentedItemOperationQueue: OperationQueue
        private let onChange: @Sendable () -> Void

        init(url: URL, onChange: @escaping @Sendable () -> Void) {
            presentedItemURL = url
            presentedItemOperationQueue = OperationQueue()
            presentedItemOperationQueue.maxConcurrentOperationCount = 1
            self.onChange = onChange
        }

        func presentedItemDidChange() { onChange() }
        func presentedItemDidMove(to url: URL) { onChange() }
        func presentedSubitemDidAppear(at url: URL) { onChange() }
        func presentedSubitemDidChange(at url: URL) { onChange() }
    }

    let url: URL
    private let presenter: Presenter

    init(url: URL, onChange: @escaping @Sendable () -> Void) {
        self.url = url
        presenter = Presenter(url: url, onChange: onChange)
        NSFileCoordinator.addFilePresenter(presenter)
    }

    deinit { NSFileCoordinator.removeFilePresenter(presenter) }
}
