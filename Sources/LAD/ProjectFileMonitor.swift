import Foundation
import os

/// Reports changes to an open design's file and its name, including those
/// iCloud delivers from another Mac and this app's own saves.
final class ProjectFileMonitor {
    private final class Presenter: NSObject, NSFilePresenter {
        private let location: OSAllocatedUnfairLock<URL>
        let presentedItemOperationQueue: OperationQueue
        private let onChange: @Sendable (URL) -> Void

        init(url: URL, onChange: @escaping @Sendable (URL) -> Void) {
            location = OSAllocatedUnfairLock(initialState: url)
            presentedItemOperationQueue = OperationQueue()
            presentedItemOperationQueue.maxConcurrentOperationCount = 1
            self.onChange = onChange
        }

        var presentedItemURL: URL? { location.withLock { $0 } }

        private func report() { onChange(location.withLock { $0 }) }
        func presentedItemDidChange() { report() }
        func presentedItemDidMove(to url: URL) { location.withLock { $0 = url }; report() }
        func presentedSubitemDidAppear(at url: URL) { report() }
        func presentedSubitemDidChange(at url: URL) { report() }
    }

    private let presenter: Presenter

    /// `onChange` gets the place the file is at, which is another one once
    /// the file has moved.
    init(url: URL, onChange: @escaping @Sendable (URL) -> Void) {
        presenter = Presenter(url: url, onChange: onChange)
        NSFileCoordinator.addFilePresenter(presenter)
    }

    deinit { NSFileCoordinator.removeFilePresenter(presenter) }
}
