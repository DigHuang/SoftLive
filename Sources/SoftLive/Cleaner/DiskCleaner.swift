import AppKit
import Foundation
import Observation

/// On-demand disk space, cache cleanup, and application uninstaller coordinator.
/// Runs zero background timers or file watchers; scans only when triggered by the user in Control Center.
@Observable
final class DiskCleaner {
    var mode: CleanerMode = .junkClean

    // MARK: - Junk & Cache Clean State

    private(set) var diskSpace: DiskSpaceSummary
    private(set) var isScanning = false
    private(set) var isScanningProtectedFolders = false
    private(set) var isCleaning = false
    private(set) var candidates: [CleanCandidate] = []
    private(set) var selectedIDs: Set<String> = []
    private(set) var lastScanDate: Date?
    private(set) var lastReport: CleanSummaryReport?

    // MARK: - App Uninstaller State

    private(set) var isScanningApps = false
    private(set) var isInspectingDrop = false
    private(set) var installedApps: [InstalledAppTarget] = []
    private var runningBundleIDs: Set<String> = []
    private(set) var selectedAppID: String?
    private(set) var selectedResidualIDs: Set<String> = []
    private(set) var lastAppScanDate: Date?
    private(set) var lastUninstallReport: CleanSummaryReport?
    private(set) var dropErrorMessage: String?

    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var documentsScanTask: Task<Void, Never>?
    @ObservationIgnored private var downloadsScanTask: Task<Void, Never>?
    @ObservationIgnored private var scanCancelToken: CleanCancellationToken?
    @ObservationIgnored private var scanGeneration: UInt64 = 0
    @ObservationIgnored private var appScanTask: Task<Void, Never>?
    @ObservationIgnored private var appScanCancelToken: CleanCancellationToken?
    @ObservationIgnored private var appScanGeneration: UInt64 = 0
    @ObservationIgnored private var dropInspectTask: Task<Void, Never>?
    @ObservationIgnored private var trashTask: Task<Void, Never>?
    @ObservationIgnored private var droppedAppTargets: [String: InstalledAppTarget] = [:]
    @ObservationIgnored private var appIconCache: [String: NSImage] = [:]

    init(preferences: Preferences) {
        self.preferences = preferences
        self.diskSpace = DiskSpaceSummary.current()
        if let rawMode = ProcessInfo.processInfo.environment["SOFTLIVE_INITIAL_CLEANER_MODE"],
           let initialMode = CleanerMode(rawValue: rawMode) {
            self.mode = initialMode
        }
        refreshRunningApps()
    }

    isolated deinit {
        scanCancelToken?.cancel()
        scanTask?.cancel()
        documentsScanTask?.cancel()
        downloadsScanTask?.cancel()
        appScanCancelToken?.cancel()
        appScanTask?.cancel()
        dropInspectTask?.cancel()
        trashTask?.cancel()
    }

    // MARK: - Junk & Cache Derived Metrics

    var totalScanBytes: UInt64 {
        candidates.reduce(0) { $0 &+ $1.sizeBytes }
    }

    var selectedBytes: UInt64 {
        candidates.reduce(0) { sum, item in
            selectedIDs.contains(item.id) ? (sum &+ item.sizeBytes) : sum
        }
    }

    var selectedCount: Int {
        candidates.count { selectedIDs.contains($0.id) }
    }

    func candidates(for category: CleanCategory) -> [CleanCandidate] {
        candidates.filter { $0.category == category }
    }

    func categoryBytes(_ category: CleanCategory) -> UInt64 {
        candidates.reduce(0) { sum, item in
            item.category == category ? (sum &+ item.sizeBytes) : sum
        }
    }

    // MARK: - Junk Selection Controls

    func toggleCandidate(_ id: String) {
        lastReport = nil
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    func selectSafeDefaults() {
        lastReport = nil
        selectedIDs = Set(
            candidates
                .filter { $0.safetyTier.defaultSelected }
                .map(\.id)
        )
    }

    func deselectAll() {
        lastReport = nil
        selectedIDs.removeAll()
    }

    // MARK: - App Uninstaller Derived Metrics & Controls

    var totalInstalledAppsBytes: UInt64 {
        installedApps.reduce(0) { $0 &+ $1.totalSizeBytes }
    }

    var selectedApp: InstalledAppTarget? {
        guard let selectedAppID else { return installedApps.first }
        return installedApps.first { $0.id == selectedAppID } ?? installedApps.first
    }

    var selectedAppBytes: UInt64 {
        guard let app = selectedApp else { return 0 }
        return app.residuals.reduce(0) { sum, item in
            selectedResidualIDs.contains(item.id) ? (sum &+ item.sizeBytes) : sum
        }
    }

    var selectedAppItemCount: Int {
        selectedApp?.residuals.count { selectedResidualIDs.contains($0.id) } ?? 0
    }

    /// Returns `true` when the `.app` bundle itself is checked (full uninstall),
    /// or `false` when only `~/Library` residuals are checked (app data reset).
    var isSelectedAppBundleChecked: Bool {
        guard let app = selectedApp,
              let bundleItem = app.residuals.first(where: { $0.kind == .appBundle }) else {
            return false
        }
        return selectedResidualIDs.contains(bundleItem.id)
    }

    func selectApp(_ id: String) {
        guard let app = installedApps.first(where: { $0.id == id }) else { return }
        selectedAppID = app.id
        selectAppResiduals(in: app, includeBundle: true)
    }

    func toggleResidual(_ id: String) {
        lastUninstallReport = nil
        if selectedResidualIDs.contains(id) {
            selectedResidualIDs.remove(id)
        } else {
            selectedResidualIDs.insert(id)
        }
    }

    func selectAllSafeAppResiduals() {
        guard let app = selectedApp else { return }
        selectAppResiduals(in: app, includeBundle: true)
    }

    /// Unchecks the `.app` bundle itself and selects only `~/Library` safe residuals ("重置应用数据 / Reset App Data").
    func selectAppResidualsOnly() {
        guard let app = selectedApp else { return }
        selectAppResiduals(in: app, includeBundle: false)
    }

    private func selectAppResiduals(in app: InstalledAppTarget, includeBundle: Bool) {
        lastUninstallReport = nil
        selectedResidualIDs = Set(
            app.residuals
                .filter { (includeBundle || $0.kind != .appBundle) && $0.safetyTier.defaultSelected }
                .map(\.id)
        )
    }

    func deselectAllAppResiduals() {
        lastUninstallReport = nil
        selectedResidualIDs.removeAll()
    }

    func refreshRunningApps() {
        let updated = Set(
            NSWorkspace.shared.runningApplications
                .compactMap { $0.bundleIdentifier?.lowercased() }
        )
        if runningBundleIDs != updated {
            runningBundleIDs = updated
        }
    }

    func clearDropError() {
        dropErrorMessage = nil
    }

    func isAppRunning(_ app: InstalledAppTarget) -> Bool {
        runningBundleIDs.contains(app.bundleID.lowercased())
    }

    func icon(for app: InstalledAppTarget) -> NSImage {
        if let cached = appIconCache[app.id] {
            return cached
        }
        let img = NSWorkspace.shared.icon(forFile: app.bundleURL.path(percentEncoded: false))
        appIconCache[app.id] = img
        return img
    }

    // MARK: - Junk Scanning & Trashing

    func refreshDiskSpace() {
        diskSpace = DiskSpaceSummary.current()
    }

    /// Starts a two-stage asynchronous allowlist scan off MainActor:
    /// Stage 1 scans zero-TCC paths and publishes immediately; Stage 2 checks `~/Documents/GitHub`
    /// and `~/Downloads` in independent tasks so pending TCC prompts never stall Stage 1 results.
    func scan() {
        resetJunkScanTasks()
        let currentGen = scanGeneration
        let cancelToken = CleanCancellationToken()
        scanCancelToken = cancelToken

        isScanning = true
        lastReport = nil

        let staleDays = preferences.cleanStaleThreshold.rawValue
        let runningSnapshot = RunningAppsSnapshot.current()
        scanTask = Task(priority: .userInitiated) { [weak self] in
            let result = await Self.runConcurrent { () -> (space: DiskSpaceSummary, environment: CleanEnvironment, items: [CleanCandidate])? in
                let space = DiskSpaceSummary.current()
                guard !cancelToken.isCancelled else { return nil }
                let environment = CleanEnvironment(
                    staleDays: staleDays,
                    runningSnapshot: runningSnapshot
                )
                let nonProtected = CleanRuleEngine.scanNonProtected(
                    environment: environment,
                    cancelToken: cancelToken
                )
                guard !cancelToken.isCancelled else { return nil }
                return (space, environment, nonProtected)
            }
            guard let self, let result, self.scanGeneration == currentGen, !cancelToken.isCancelled else { return }
            self.scanTask = nil
            self.diskSpace = result.space
            self.applyScanResults(result.items)
            self.startProtectedFolderScans(
                environment: result.environment,
                generation: currentGen,
                cancelToken: cancelToken
            )
        }
    }

    private func resetJunkScanTasks() {
        scanCancelToken?.cancel()
        scanCancelToken = nil
        scanTask?.cancel()
        scanTask = nil
        documentsScanTask?.cancel()
        documentsScanTask = nil
        downloadsScanTask?.cancel()
        downloadsScanTask = nil
        isScanningProtectedFolders = false
        scanGeneration &+= 1
    }

    private func startProtectedFolderScans(
        environment: CleanEnvironment,
        generation: UInt64,
        cancelToken: CleanCancellationToken
    ) {
        isScanningProtectedFolders = true
        documentsScanTask = makeProtectedFolderScanTask(
            generation: generation,
            cancelToken: cancelToken,
            clearTask: { $0.documentsScanTask = nil }
        ) {
            CleanRuleEngine.scanDocumentsGitHub(environment: environment, cancelToken: cancelToken)
        }
        downloadsScanTask = makeProtectedFolderScanTask(
            generation: generation,
            cancelToken: cancelToken,
            clearTask: { $0.downloadsScanTask = nil }
        ) {
            CleanRuleEngine.scanDownloadsInstallers(environment: environment, cancelToken: cancelToken)
        }
    }

    private func makeProtectedFolderScanTask(
        generation: UInt64,
        cancelToken: CleanCancellationToken,
        clearTask: @escaping (DiskCleaner) -> Void,
        scanner: @escaping @Sendable () -> [CleanCandidate]
    ) -> Task<Void, Never> {
        Task(priority: .utility) { [weak self] in
            let items = await Self.runConcurrent(scanner)
            guard let self, self.scanGeneration == generation, !cancelToken.isCancelled else { return }
            clearTask(self)
            self.mergeProtectedScanResults(items)
            self.finishProtectedFolderScanIfIdle()
        }
    }

    @concurrent
    private static func runConcurrent<Result: Sendable>(
        _ work: @Sendable () -> Result
    ) async -> Result {
        work()
    }

    private func finishProtectedFolderScanIfIdle() {
        if documentsScanTask == nil && downloadsScanTask == nil {
            isScanningProtectedFolders = false
            scanCancelToken = nil
        }
    }

    /// Merges Stage 2 protected-folder scan additions into `candidates`, deduplicating without overwriting
    /// manual selection toggles made on existing Stage 1 entries.
    func mergeProtectedScanResults(_ additions: [CleanCandidate]) {
        guard !additions.isEmpty else { return }
        var existingIDs = Set(candidates.map(\.id))
        var existingResolvedPaths = Set(candidates.map { PathUtilities.canonicalResolvedPath($0.url) })
        var newlyAdded: [CleanCandidate] = []
        for item in additions {
            let resolved = PathUtilities.canonicalResolvedPath(item.url)
            guard existingIDs.insert(item.id).inserted,
                  existingResolvedPaths.insert(resolved).inserted else {
                continue
            }
            newlyAdded.append(item)
        }
        guard !newlyAdded.isEmpty else { return }
        candidates = CleanRuleEngine.sortCandidates(candidates + newlyAdded)
        for item in newlyAdded where item.safetyTier.defaultSelected {
            selectedIDs.insert(item.id)
        }
    }

    /// Synchronous scan entry point for deterministic unit tests.
    func performSynchronousScan(environment: CleanEnvironment? = nil) {
        resetJunkScanTasks()
        lastReport = nil
        let env = environment ?? CleanEnvironment(
            staleDays: preferences.cleanStaleThreshold.rawValue,
            runningSnapshot: RunningAppsSnapshot.current()
        )
        let discovered = CleanRuleEngine.scan(environment: env)
        applyScanResults(discovered)
    }

    private func applyScanResults(_ discovered: [CleanCandidate]) {
        candidates = discovered
        selectedIDs = Set(
            discovered
                .filter { $0.safetyTier.defaultSelected }
                .map(\.id)
        )
        lastScanDate = .now
        isScanning = false
    }

    /// Moves selected junk candidates to the macOS Trash asynchronously off MainActor.
    func trashSelectedAsync() {
        guard !isCleaning, !isScanning else { return }
        let chosen = candidates.filter { selectedIDs.contains($0.id) }
        guard !chosen.isEmpty else { return }

        isCleaning = true
        lastReport = nil
        let staleDays = preferences.cleanStaleThreshold.rawValue
        let runningSnapshot = RunningAppsSnapshot.current()

        trashTask?.cancel()
        trashTask = Task(priority: .userInitiated) { [weak self] in
            let result = await Self.runConcurrent {
                let env = CleanEnvironment(
                    staleDays: staleDays,
                    runningSnapshot: runningSnapshot
                )
                let outcome = Self.performTrashCandidates(chosen, environment: env, trashHandler: nil)
                let space = DiskSpaceSummary.current()
                return (outcome: outcome, space: space)
            }
            guard let self else { return }
            self.trashTask = nil
            self.applyTrashCandidatesOutcome(result.outcome, diskSpace: result.space)
            self.isCleaning = false
        }
    }

    /// Moves all currently selected candidates to the macOS Trash after re-verifying safety invariants.
    @discardableResult
    func trashSelected(
        environment: CleanEnvironment? = nil,
        trashHandler: ((URL) throws -> Void)? = nil
    ) -> CleanSummaryReport {
        guard !isCleaning else { return .empty }
        isCleaning = true
        defer { isCleaning = false }

        let env = environment ?? CleanEnvironment(
            staleDays: preferences.cleanStaleThreshold.rawValue,
            runningSnapshot: RunningAppsSnapshot.current()
        )
        let chosen = candidates.filter { selectedIDs.contains($0.id) }
        let outcome = Self.performTrashCandidates(chosen, environment: env, trashHandler: trashHandler)
        return applyTrashCandidatesOutcome(outcome, diskSpace: DiskSpaceSummary.current())
    }

    nonisolated private static func trashItems<Item>(
        _ items: [Item],
        id: (Item) -> String,
        url: (Item) -> URL,
        bytes: (Item) -> UInt64,
        canTrash: (Item) -> Bool,
        trashHandler: ((URL) throws -> Void)?
    ) -> (trashedItems: [Item], trashedIDs: Set<String>, freedBytes: UInt64, skippedCount: Int) {
        var trashedItems: [Item] = []
        var trashedIDs: Set<String> = []
        var freedBytes: UInt64 = 0
        var skippedCount = 0

        for item in items {
            guard canTrash(item) else {
                skippedCount += 1
                continue
            }
            do {
                let targetURL = url(item)
                if let trashHandler {
                    try trashHandler(targetURL)
                } else {
                    try FileManager.default.trashItem(at: targetURL, resultingItemURL: nil)
                }
                trashedItems.append(item)
                trashedIDs.insert(id(item))
                freedBytes &+= bytes(item)
            } catch {
                skippedCount += 1
            }
        }

        return (trashedItems, trashedIDs, freedBytes, skippedCount)
    }

    nonisolated private static func performTrashCandidates(
        _ chosen: [CleanCandidate],
        environment: CleanEnvironment,
        trashHandler: ((URL) throws -> Void)?
    ) -> (trashedIDs: Set<String>, freedBytes: UInt64, skippedCount: Int) {
        let result = trashItems(
            chosen,
            id: \.id,
            url: \.url,
            bytes: \.sizeBytes,
            canTrash: { CleanRuleEngine.canSafelyTrash($0, environment: environment) },
            trashHandler: trashHandler
        )
        return (result.trashedIDs, result.freedBytes, result.skippedCount)
    }

    @discardableResult
    private func applyTrashCandidatesOutcome(
        _ outcome: (trashedIDs: Set<String>, freedBytes: UInt64, skippedCount: Int),
        diskSpace newSpace: DiskSpaceSummary
    ) -> CleanSummaryReport {
        if !outcome.trashedIDs.isEmpty {
            candidates.removeAll { outcome.trashedIDs.contains($0.id) }
            selectedIDs.subtract(outcome.trashedIDs)
        }
        diskSpace = newSpace

        let report = CleanSummaryReport(
            trashedCount: outcome.trashedIDs.count,
            freedBytes: outcome.freedBytes,
            skippedCount: outcome.skippedCount
        )
        lastReport = report
        return report
    }

    // MARK: - App Uninstaller Scanning, Drop & Trashing

    func scanApps() {
        resetAppScanTasks()
        let currentGen = appScanGeneration
        let cancelToken = CleanCancellationToken()
        appScanCancelToken = cancelToken

        isScanningApps = true
        lastUninstallReport = nil

        appScanTask = Task(priority: .userInitiated) { [weak self] in
            let result = await Self.runConcurrent { () -> (space: DiskSpaceSummary, apps: [InstalledAppTarget])? in
                let space = DiskSpaceSummary.current()
                guard !cancelToken.isCancelled else { return nil }
                let apps = AppUninstallEngine.scanInstalledApps(cancelToken: cancelToken)
                guard !cancelToken.isCancelled else { return nil }
                return (space, apps)
            }
            guard let self, let result, self.appScanGeneration == currentGen, !cancelToken.isCancelled else { return }
            self.appScanTask = nil
            self.appScanCancelToken = nil
            self.diskSpace = result.space
            self.refreshRunningApps()
            self.applyAppScanResults(result.apps)
        }
    }

    /// Synchronous app scan entry point for deterministic unit tests.
    func performSynchronousAppScan(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        applicationDirectories: [URL]? = nil
    ) {
        resetAppScanTasks()
        lastUninstallReport = nil
        refreshRunningApps()
        let apps = AppUninstallEngine.scanInstalledApps(
            homeDirectory: homeDirectory,
            applicationDirectories: applicationDirectories
        )
        applyAppScanResults(apps)
    }

    private func resetAppScanTasks() {
        appScanCancelToken?.cancel()
        appScanCancelToken = nil
        appScanTask?.cancel()
        appScanTask = nil
        appScanGeneration &+= 1
    }

    private func applyAppScanResults(_ apps: [InstalledAppTarget]) {
        let scannedIDs = Set(apps.map(\.id))
        var merged = apps
        // Preserve valid externally dropped `.app` bundles (e.g. Desktop/Downloads) across scans.
        for (id, dropped) in droppedAppTargets {
            if scannedIDs.contains(id) {
                droppedAppTargets.removeValue(forKey: id)
            } else if FileManager.default.fileExists(atPath: dropped.bundleURL.path(percentEncoded: false)) {
                merged.insert(dropped, at: 0)
            } else {
                droppedAppTargets.removeValue(forKey: id)
            }
        }
        installedApps = merged
        appIconCache = appIconCache.filter { key, _ in merged.contains { $0.id == key } }

        if let currentID = selectedAppID,
           let stillPresent = merged.first(where: { $0.id == currentID }) {
            selectApp(stillPresent.id)
        } else if let first = merged.first {
            selectApp(first.id)
        } else {
            selectedAppID = nil
            selectedResidualIDs.removeAll()
        }
        lastAppScanDate = .now
        isScanningApps = false
    }

    /// Inspects a `.app` bundle dropped from Finder off MainActor and surfaces explicit feedback if rejected.
    func inspectDroppedAppURL(
        _ url: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        dropInspectTask?.cancel()
        dropInspectTask = nil
        isInspectingDrop = false
        dropErrorMessage = nil
        let stdURL = url.standardizedFileURL
        guard stdURL.isFileURL, stdURL.pathExtension.lowercased() == "app" else {
            dropErrorMessage = L10n.tr(
                "仅支持拖入有效的 .app 应用程序包",
                "Only valid .app application bundles can be inspected"
            )
            return
        }

        isInspectingDrop = true
        dropInspectTask = Task(priority: .userInitiated) { [weak self] in
            let target = await Self.runConcurrent {
                AppUninstallEngine.inspectApp(at: stdURL, homeDirectory: homeDirectory)
            }
            guard let self, !Task.isCancelled else { return }
            self.dropInspectTask = nil
            self.isInspectingDrop = false
            guard let target else {
                self.dropErrorMessage = L10n.tr(
                    "无法移除系统应用、SoftLive 本身或无效安装包",
                    "System apps, SoftLive itself, and invalid bundles are protected"
                )
                return
            }
            self.applyDroppedTarget(target)
        }
    }

    /// Synchronous `.app` drop inspection entry point for deterministic unit tests.
    @discardableResult
    func handleDroppedAppURL(
        _ url: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let stdURL = url.standardizedFileURL
        guard stdURL.isFileURL,
              stdURL.pathExtension.lowercased() == "app",
              let target = AppUninstallEngine.inspectApp(at: stdURL, homeDirectory: homeDirectory) else {
            return false
        }
        applyDroppedTarget(target)
        return true
    }

    private func applyDroppedTarget(_ target: InstalledAppTarget) {
        dropErrorMessage = nil
        refreshRunningApps()
        droppedAppTargets[target.id] = target
        mode = .appUninstall
        if let existingIdx = installedApps.firstIndex(where: { $0.id == target.id }) {
            installedApps[existingIdx] = target
        } else {
            installedApps.insert(target, at: 0)
        }
        selectApp(target.id)
    }

    /// Moves the currently selected items of `selectedApp` to the macOS Trash asynchronously off MainActor.
    func trashSelectedAppItemsAsync(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        allowedApplicationDirectories: [URL]? = nil
    ) {
        guard !isCleaning, !isScanningApps, let app = selectedApp else { return }
        let chosen = Self.orderedResidualsToTrash(app: app, selectedResidualIDs: selectedResidualIDs)
        guard !chosen.isEmpty else { return }

        isCleaning = true
        lastUninstallReport = nil
        let shouldTerminate = isAppRunning(app)
        if shouldTerminate {
            requestTermination(bundleID: app.bundleID)
        }

        trashTask?.cancel()
        trashTask = Task(priority: .userInitiated) { [weak self] in
            if shouldTerminate {
                await Self.waitForAppTermination(bundleID: app.bundleID)
            }
            let result = await Self.runConcurrent {
                let outcome = Self.performTrashAppItems(
                    chosen,
                    app: app,
                    homeDirectory: homeDirectory,
                    allowedApplicationDirectories: allowedApplicationDirectories,
                    trashHandler: nil
                )
                let space = DiskSpaceSummary.current()
                return (outcome: outcome, space: space)
            }
            guard let self else { return }
            self.trashTask = nil
            self.refreshRunningApps()
            self.applyTrashAppItemsOutcome(result.outcome, app: app, diskSpace: result.space)
            self.isCleaning = false
        }
    }

    /// Moves the currently selected items of `selectedApp` to the macOS Trash.
    /// If the `.app` bundle is trashed, removes the app from `installedApps`; if only residuals are trashed,
    /// updates the app's remaining residuals in place ("App Data Reset").
    @discardableResult
    func trashSelectedAppItems(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        allowedApplicationDirectories: [URL]? = nil,
        trashHandler: ((URL) throws -> Void)? = nil
    ) -> CleanSummaryReport {
        guard !isCleaning, let app = selectedApp else { return .empty }
        isCleaning = true
        defer { isCleaning = false }

        // If the app is currently running, ask it to terminate gracefully first when trashing via Finder.
        if trashHandler == nil && isAppRunning(app) {
            requestTermination(bundleID: app.bundleID)
            let deadline = Date.now.addingTimeInterval(2.0)
            while !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).isEmpty,
                  Date.now < deadline {
                RunLoop.current.run(mode: .default, before: Date.now.addingTimeInterval(0.05))
            }
        }

        let chosen = Self.orderedResidualsToTrash(app: app, selectedResidualIDs: selectedResidualIDs)
        let outcome = Self.performTrashAppItems(
            chosen,
            app: app,
            homeDirectory: homeDirectory,
            allowedApplicationDirectories: allowedApplicationDirectories,
            trashHandler: trashHandler
        )
        refreshRunningApps()
        return applyTrashAppItemsOutcome(outcome, app: app, diskSpace: DiskSpaceSummary.current())
    }

    private func requestTermination(bundleID: String) {
        for proc in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID) {
            _ = proc.terminate()
        }
    }

    nonisolated private static func orderedResidualsToTrash(
        app: InstalledAppTarget,
        selectedResidualIDs: Set<String>
    ) -> [AppResidualItem] {
        app.residuals
            .filter { selectedResidualIDs.contains($0.id) }
            .sorted { lhs, rhs in
                if lhs.kind == .appBundle { return false }
                if rhs.kind == .appBundle { return true }
                return lhs.sizeBytes > rhs.sizeBytes
            }
    }

    private static func waitForAppTermination(bundleID: String) async {
        for _ in 0..<20 {
            if NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty {
                return
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    nonisolated private static func performTrashAppItems(
        _ chosen: [AppResidualItem],
        app: InstalledAppTarget,
        homeDirectory: URL,
        allowedApplicationDirectories: [URL]?,
        trashHandler: ((URL) throws -> Void)?
    ) -> (trashedIDs: Set<String>, trashedAppBundle: Bool, freedBytes: UInt64, skippedCount: Int) {
        let result = trashItems(
            chosen,
            id: \.id,
            url: \.url,
            bytes: \.sizeBytes,
            canTrash: {
                AppUninstallEngine.canSafelyTrash(
                    $0,
                    app: app,
                    homeDirectory: homeDirectory,
                    allowedApplicationDirectories: allowedApplicationDirectories,
                    allowRunning: trashHandler != nil
                )
            },
            trashHandler: trashHandler
        )
        let trashedAppBundle = result.trashedItems.contains { $0.kind == .appBundle }
        return (result.trashedIDs, trashedAppBundle, result.freedBytes, result.skippedCount)
    }

    @discardableResult
    private func applyTrashAppItemsOutcome(
        _ outcome: (trashedIDs: Set<String>, trashedAppBundle: Bool, freedBytes: UInt64, skippedCount: Int),
        app: InstalledAppTarget,
        diskSpace newSpace: DiskSpaceSummary
    ) -> CleanSummaryReport {
        if outcome.trashedAppBundle {
            droppedAppTargets.removeValue(forKey: app.id)
            appIconCache.removeValue(forKey: app.id)
            installedApps.removeAll { $0.id == app.id }
            if let nextApp = installedApps.first {
                selectApp(nextApp.id)
            } else {
                selectedAppID = nil
                selectedResidualIDs.removeAll()
            }
        } else if !outcome.trashedIDs.isEmpty,
                  let idx = installedApps.firstIndex(where: { $0.id == app.id }) {
            let remaining = app.residuals.filter { !outcome.trashedIDs.contains($0.id) }
            let updated = InstalledAppTarget(
                bundleURL: app.bundleURL,
                bundleID: app.bundleID,
                displayName: app.displayName,
                version: app.version,
                bundleSizeBytes: app.bundleSizeBytes,
                residuals: remaining
            )
            installedApps[idx] = updated
            if droppedAppTargets[app.id] != nil {
                droppedAppTargets[app.id] = updated
            }
            selectedResidualIDs.subtract(outcome.trashedIDs)
        }

        diskSpace = newSpace
        let report = CleanSummaryReport(
            trashedCount: outcome.trashedIDs.count,
            freedBytes: outcome.freedBytes,
            skippedCount: outcome.skippedCount
        )
        lastUninstallReport = report
        return report
    }

    /// Cancels any active scan when the Control Center window closes so background work stops immediately.
    func cancelInFlightScan() {
        if isScanning || isScanningProtectedFolders {
            resetJunkScanTasks()
            isScanning = false
        }
        if isScanningApps {
            resetAppScanTasks()
            isScanningApps = false
        }
        if isInspectingDrop {
            dropInspectTask?.cancel()
            dropInspectTask = nil
            isInspectingDrop = false
        }
    }
}
