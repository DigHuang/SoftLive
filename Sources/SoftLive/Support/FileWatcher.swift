import Foundation

/// Calls `onChange` once a burst of writes to a file (or of entry changes in a directory) settles.
/// Follows the path when the item is replaced.
final class FileWatcher {
    private static let reopenDelays: [Duration] = [
        .milliseconds(50),
        .milliseconds(100),
        .milliseconds(200),
        .milliseconds(400),
        .milliseconds(800),
        .milliseconds(1500),
    ]

    private let url: URL
    private let debounce: TimeInterval
    private let onChange: () -> Void
    private var source: (any DispatchSourceFileSystemObject)?
    private var pendingNotify: Task<Void, Never>?
    private var reopenTask: Task<Void, Never>?

    init(url: URL, debounce: TimeInterval = 0.15, onChange: @escaping () -> Void) {
        self.url = url
        self.debounce = debounce
        self.onChange = onChange
    }

    func start() {
        guard source == nil else { return }
        let descriptor = open(url.path(percentEncoded: false), O_EVTONLY)
        guard descriptor >= 0 else { return }
        reopenTask?.cancel()
        reopenTask = nil
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename], queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.changed() }
        }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        self.source = source
    }

    func stop() {
        source?.cancel()
        source = nil
        pendingNotify?.cancel()
        pendingNotify = nil
        reopenTask?.cancel()
        reopenTask = nil
    }

    isolated deinit {
        stop()
    }

    private func changed() {
        if let events = source?.data, !events.isDisjoint(with: [.delete, .rename]) {
            // Replaced: watch the new item at the same path (retrying briefly for non-atomic delete+create).
            stop()
            start()
            if source == nil {
                scheduleReopen()
            }
        }
        scheduleNotify()
    }

    private func scheduleNotify() {
        pendingNotify?.cancel()
        pendingNotify = Task { [weak self, debounce] in
            try? await Task.sleep(for: .seconds(debounce))
            guard let self, !Task.isCancelled else { return }
            self.pendingNotify = nil
            self.onChange()
        }
    }

    private func scheduleReopen() {
        reopenTask?.cancel()
        reopenTask = Task { [weak self] in
            for delay in Self.reopenDelays {
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled else { return }
                self.start()
                if self.source != nil {
                    self.scheduleNotify()
                    return
                }
            }
            self?.reopenTask = nil
        }
    }
}
