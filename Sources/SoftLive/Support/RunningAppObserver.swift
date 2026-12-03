import AppKit

/// Tracks whether an app with a given bundle identifier is running.
final class RunningAppObserver {
    private let bundleID: String
    private var tokens: [any NSObjectProtocol] = []

    init(bundleID: String, onChange: @escaping @MainActor (_ isRunning: Bool) -> Void) {
        self.bundleID = bundleID
        let center = NSWorkspace.shared.notificationCenter
        let events = [
            (NSWorkspace.didLaunchApplicationNotification, true),
            (NSWorkspace.didTerminateApplicationNotification, false),
        ]
        for (name, isRunning) in events {
            tokens.append(center.addObserver(forName: name, object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == bundleID else { return }
                MainActor.assumeIsolated { onChange(isRunning) }
            })
        }
    }

    isolated deinit {
        let center = NSWorkspace.shared.notificationCenter
        for token in tokens {
            center.removeObserver(token)
        }
    }

    var application: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
    }

    var isRunning: Bool { application != nil }
}
