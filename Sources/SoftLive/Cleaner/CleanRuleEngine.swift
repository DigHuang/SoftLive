import AppKit
import Darwin
import Foundation
import Synchronization

/// Thread-safe lock-free cancellation token shared with GCD worker closures during directory scans.
nonisolated final class CleanCancellationToken: Sendable {
    private let cancelled = Atomic<Bool>(false)

    init() {}

    var isCancelled: Bool {
        cancelled.load(ordering: .relaxed)
    }

    func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }
}

/// Snapshot of running process bundle identifiers and names captured on `MainActor` before background scanning.
struct RunningAppsSnapshot: Sendable {
    fileprivate let bundleIDs: Set<String>
    fileprivate let processNames: Set<String>

    static func current() -> RunningAppsSnapshot {
        var ids = Set(
            NSWorkspace.shared.runningApplications
                .compactMap { $0.bundleIdentifier?.lowercased() }
        )
        ids.insert("dev.softlive.softlive")
        if let mainID = Bundle.main.bundleIdentifier?.lowercased() {
            ids.insert(mainID)
        }
        var names = Set<String>()
        for app in NSWorkspace.shared.runningApplications {
            if let loc = app.localizedName?.lowercased(), !loc.isEmpty {
                names.insert(loc)
            }
            if let bundleName = app.bundleURL?.deletingPathExtension().lastPathComponent.lowercased(),
               !bundleName.isEmpty {
                names.insert(bundleName)
            }
        }
        return RunningAppsSnapshot(bundleIDs: ids, processNames: names)
    }
}

/// Immutable snapshot of the local environment used by `CleanRuleEngine` during a scan or pre-trash check.
nonisolated struct CleanEnvironment: Sendable {
    fileprivate let homeDirectory: URL
    fileprivate let runningBundleIDs: Set<String>
    fileprivate let runningProcessNames: Set<String>
    fileprivate let runningProductTokens: Set<String>
    fileprivate let installedBundleIDs: Set<String>
    fileprivate let installedProductTokens: Set<String>
    fileprivate let excludedPaths: Set<String>
    fileprivate let resolvedExcludedPaths: Set<String>
    fileprivate let staleDays: Int
    fileprivate let minimumCacheEntryBytes: UInt64
    fileprivate let minimumInstallerBytes: UInt64
    fileprivate let now: Date

    private static let genericBundleSegments: Set<String> = [
        "com", "org", "net", "io", "dev", "me", "co", "app", "apps",
        "mac", "macos", "osx", "darwin", "desktop", "client", "helper",
        "agent", "service", "daemon", "renderer", "notifier", "xpc",
        "extension", "electron", "apple", "github", "google", "microsoft",
        "tencent", "netease", "anthropic", "jetbrains", "adobe"
    ]

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        runningBundleIDs: Set<String>? = nil,
        runningProcessNames: Set<String>? = nil,
        installedBundleIDs: Set<String>? = nil,
        excludedPaths: Set<String>? = nil,
        staleDays: Int = CleanStaleThreshold.sevenDays.rawValue,
        minimumCacheEntryBytes: UInt64 = 64 * 1024,
        minimumInstallerBytes: UInt64 = 20 * 1_048_576,
        now: Date = .now,
        runningSnapshot: RunningAppsSnapshot? = nil
    ) {
        self.homeDirectory = homeDirectory.standardizedFileURL
        let resolvedBundleIDs: Set<String>
        if let runningBundleIDs {
            resolvedBundleIDs = Set(runningBundleIDs.map { $0.lowercased() })
        } else if let runningSnapshot {
            resolvedBundleIDs = runningSnapshot.bundleIDs
        } else {
            var ids = Set<String>(["dev.softlive.softlive"])
            if let mainID = Bundle.main.bundleIdentifier?.lowercased() {
                ids.insert(mainID)
            }
            resolvedBundleIDs = ids
        }
        self.runningBundleIDs = resolvedBundleIDs

        let resolvedProcessNames: Set<String>
        if let runningProcessNames {
            resolvedProcessNames = Set(runningProcessNames.map { $0.lowercased() })
        } else if let runningSnapshot {
            resolvedProcessNames = runningSnapshot.processNames
        } else {
            resolvedProcessNames = []
        }
        self.runningProcessNames = resolvedProcessNames
        self.runningProductTokens = Self.extractProductTokens(
            bundleIDs: resolvedBundleIDs,
            names: resolvedProcessNames
        )

        if let installedBundleIDs {
            let lowerInstalled = Set(installedBundleIDs.map { $0.lowercased() }).union(resolvedBundleIDs)
            self.installedBundleIDs = lowerInstalled
            self.installedProductTokens = Self.extractProductTokens(bundleIDs: lowerInstalled, names: [])
        } else {
            let discovered = Self.discoverInstalledApps(homeDirectory: self.homeDirectory)
            let allInstalledIDs = discovered.bundleIDs.union(resolvedBundleIDs)
            self.installedBundleIDs = allInstalledIDs
            self.installedProductTokens = Self.extractProductTokens(
                bundleIDs: allInstalledIDs,
                names: discovered.appNames.union(resolvedProcessNames)
            )
        }

        let lexicalExcluded: Set<String>
        if let excludedPaths {
            lexicalExcluded = Set(
                excludedPaths.map { PathUtilities.canonicalPath(URL(filePath: $0, directoryHint: .inferFromPath)) }
            )
        } else {
            let cwd = PathUtilities.canonicalPath(URL(filePath: FileManager.default.currentDirectoryPath, directoryHint: .isDirectory))
            lexicalExcluded = cwd == "/" ? [] : [cwd]
        }
        self.excludedPaths = lexicalExcluded
        self.resolvedExcludedPaths = Set(
            lexicalExcluded.map { PathUtilities.canonicalResolvedPath(URL(filePath: $0, directoryHint: .inferFromPath)) }
        )

        self.staleDays = max(staleDays, 1)
        self.minimumCacheEntryBytes = minimumCacheEntryBytes
        self.minimumInstallerBytes = minimumInstallerBytes
        self.now = now
    }

    private static func extractProductTokens(bundleIDs: Set<String>, names: Set<String>) -> Set<String> {
        var tokens = Set<String>()
        for bid in bundleIDs where !bid.hasPrefix("com.apple.") {
            for part in bid.split(separator: ".").map(String.init) {
                let clean = part.split(separator: "-").first.map(String.init) ?? part
                if clean.count >= 4 && !genericBundleSegments.contains(clean) {
                    tokens.insert(clean)
                }
            }
            if bid.hasPrefix("com.google.chrome") {
                tokens.insert("google")
            }
        }
        for name in names {
            if name.count >= 4 && !genericBundleSegments.contains(name) {
                tokens.insert(name)
            }
            if let firstWord = name.split(whereSeparator: { $0.isWhitespace || $0 == "·" || $0 == "-" }).first.map(String.init),
               firstWord.count >= 4,
               !genericBundleSegments.contains(firstWord) {
                tokens.insert(firstWord)
            }
        }
        return tokens
    }

    private static func discoverInstalledApps(homeDirectory: URL) -> (bundleIDs: Set<String>, appNames: Set<String>) {
        var bundleIDs = Set<String>()
        var appNames = Set<String>()
        let appDirs: [URL] = [
            URL(filePath: "/Applications", directoryHint: .isDirectory),
            URL(filePath: "/System/Applications", directoryHint: .isDirectory),
            URL(filePath: "/System/Applications/Utilities", directoryHint: .isDirectory),
            homeDirectory.appending(path: "Applications", directoryHint: .isDirectory)
        ]

        for appURL in CleanRuleEngine.discoverAppBundles(in: appDirs) {
            recordAppBundle(at: appURL, bundleIDs: &bundleIDs, appNames: &appNames)
        }
        return (bundleIDs, appNames)
    }

    private static func recordAppBundle(at appURL: URL, bundleIDs: inout Set<String>, appNames: inout Set<String>) {
        let name = appURL.deletingPathExtension().lastPathComponent.lowercased()
        if !name.isEmpty {
            appNames.insert(name)
        }
        let plistURL = appURL.appending(path: "Contents/Info.plist")
        if let dict = NSDictionary(contentsOf: plistURL),
           let bid = (dict["CFBundleIdentifier"] as? String)?.lowercased(),
           !bid.isEmpty {
            bundleIDs.insert(bid)
        }
    }

    fileprivate var isXcodeRunning: Bool {
        runningBundleIDs.contains("com.apple.dt.xcode")
            || runningProcessNames.contains("xcode")
    }

    fileprivate var isSimulatorRunning: Bool {
        runningBundleIDs.contains("com.apple.iphonesimulator")
            || runningProcessNames.contains("simulator")
    }

    fileprivate func isPathExcluded(lexical: String, resolved: String) -> Bool {
        Self.matchesAnyExcludedPath(lexical, excluded: excludedPaths)
            || Self.matchesAnyExcludedPath(resolved, excluded: resolvedExcludedPaths)
    }

    private static func matchesAnyExcludedPath(_ path: String, excluded: Set<String>) -> Bool {
        excluded.contains { root in
            if root == "/" {
                return path.hasPrefix("/")
            }
            return path == root || path.hasPrefix(root + "/")
        }
    }
}

/// Allowlist-only scan and validation engine.
/// Never touches TCC-protected privacy containers, never follows symlinks outside scan roots,
/// and skips currently running applications.
nonisolated enum CleanRuleEngine {
    /// System and Apple-managed cache directory names under `~/Library/Caches` that must never be offered.
    private static let protectedCacheEntryNames: Set<String> = [
        "cloudkit",
        "com.apple.ap.adprivacyd",
        "com.apple.appleaccountd",
        "com.apple.bird",
        "com.apple.cache_delete",
        "com.apple.cloudd",
        "com.apple.containermanagerd",
        "com.apple.coreservices.iconservices",
        "com.apple.findmy",
        "com.apple.gamed",
        "com.apple.helpd",
        "com.apple.homed",
        "com.apple.icloud.fmfd",
        "com.apple.nsurlsessiond",
        "com.apple.parsecd",
        "com.apple.passkit",
        "com.apple.safari",
        "com.apple.spotlight",
        "com.apple.touristd",
        "familycircle",
        "geoservices",
        "passkit",
        "dev.softlive.softlive",
        "softlive"
    ]

    /// Cache directories under `~/Library/Caches` that are categorized under `.devCaches` so each byte is counted once.
    private static let devCacheNamesInLibraryCaches: Set<String> = [
        "homebrew",
        "pnpm",
        "yarn",
        "bun",
        "mise",
        "org.swift.swiftpm",
        "pip",
        "uv",
        "pypoetry",
        "cocoapods",
        "go-build",
        "typescript",
        "ms-playwright",
        "cypress"
    ]

    private static let installerExtensions: Set<String> = [
        "dmg", "pkg", "mpkg", "xip", "iso", "zip", "tgz", "crdownload", "part"
    ]

    private static let projectArtifactNames: Set<String> = [
        ".build", "node_modules", "target", "dist", ".next", ".turbo"
    ]

    /// Returns `true` only when `url` is not a symlink and both its lexical and symlink-resolved paths sit strictly inside one of `roots`.
    static func isStrictDescendant(_ url: URL, ofAnyRoot roots: [URL]) -> Bool {
        guard !isSymbolicLink(url) else { return false }
        let lexicalTarget = PathUtilities.canonicalPath(url)
        let resolvedTarget = PathUtilities.canonicalResolvedPath(url)
        return roots.contains { root in
            let lexicalRoot = PathUtilities.canonicalPath(root)
            let resolvedRoot = PathUtilities.canonicalResolvedPath(root)
            return lexicalTarget != lexicalRoot
                && lexicalTarget.hasPrefix(lexicalRoot + "/")
                && resolvedTarget != resolvedRoot
                && resolvedTarget.hasPrefix(resolvedRoot + "/")
        }
    }

    /// Discovers non-symlink `.app` bundles directly inside `roots` or one subdirectory level deeper.
    static func discoverAppBundles(
        in roots: [URL],
        cancelToken: CleanCancellationToken? = nil
    ) -> [URL] {
        var urls: [URL] = []
        var seen = Set<String>()
        let fm = FileManager.default
        let options: FileManager.DirectoryEnumerationOptions = [
            .skipsHiddenFiles,
            .skipsPackageDescendants,
            .skipsSubdirectoryDescendants
        ]

        func appendIfNewApp(_ candidate: URL) {
            let path = PathUtilities.canonicalPath(candidate)
            if seen.insert(path).inserted {
                urls.append(candidate.standardizedFileURL)
            }
        }

        for root in roots {
            guard cancelToken?.isCancelled != true else { return [] }
            guard !isSymbolicLink(root),
                  let items = try? fm.contentsOfDirectory(
                      at: root,
                      includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                      options: options
                  )
            else { continue }

            for item in items where !isSymbolicLink(item) {
                guard cancelToken?.isCancelled != true else { return [] }
                if item.pathExtension.lowercased() == "app" {
                    appendIfNewApp(item)
                } else if let subItems = try? fm.contentsOfDirectory(
                    at: item,
                    includingPropertiesForKeys: [.isSymbolicLinkKey],
                    options: options
                ) {
                    for sub in subItems where sub.pathExtension.lowercased() == "app" && !isSymbolicLink(sub) {
                        appendIfNewApp(sub)
                    }
                }
            }
        }
        return urls
    }

    private static let nonProtectedWorkspaceRelPaths = [
        "Developer",
        "Projects",
        "Code",
        "Work"
    ]

    private static let allWorkspaceRelPaths = ["Documents/GitHub"] + nonProtectedWorkspaceRelPaths

    /// Performs a full allowlist scan across all 4 categories in parallel across CPU cores.
    static func scan(
        environment: CleanEnvironment,
        cancelToken: CleanCancellationToken? = nil
    ) -> [CleanCandidate] {
        scan(environment: environment, includeProtected: true, cancelToken: cancelToken)
    }

    /// Scans all zero-TCC allowlist locations (`~/Library/*`, Dev caches, and non-TCC project roots)
    /// without touching TCC-gated `~/Documents` or `~/Downloads`.
    static func scanNonProtected(
        environment: CleanEnvironment,
        cancelToken: CleanCancellationToken? = nil
    ) -> [CleanCandidate] {
        scan(environment: environment, includeProtected: false, cancelToken: cancelToken)
    }

    private static func scan(
        environment: CleanEnvironment,
        includeProtected: Bool,
        cancelToken: CleanCancellationToken?
    ) -> [CleanCandidate] {
        let collected = Mutex<[CleanCandidate]>([])
        let workspaceRelPaths = includeProtected ? allWorkspaceRelPaths : nonProtectedWorkspaceRelPaths

        DispatchQueue.concurrentPerform(iterations: 4) { index in
            guard cancelToken?.isCancelled != true else { return }
            let partial: [CleanCandidate] = switch index {
            case 0:
                scanAppCachesAndLogs(environment: environment, cancelToken: cancelToken)
            case 1:
                scanDevAndPackageCaches(environment: environment, cancelToken: cancelToken)
            case 2:
                scanStaleProjectArtifacts(
                    workspaceRelPaths: workspaceRelPaths,
                    environment: environment,
                    cancelToken: cancelToken
                )
            default:
                if includeProtected {
                    scanLibraryLeftovers(environment: environment, cancelToken: cancelToken)
                        + scanDownloadsInstallersRaw(environment: environment, cancelToken: cancelToken)
                } else {
                    scanLibraryLeftovers(environment: environment, cancelToken: cancelToken)
                }
            }
            guard cancelToken?.isCancelled != true else { return }
            collected.withLock { $0.append(contentsOf: partial) }
        }

        guard cancelToken?.isCancelled != true else { return [] }
        return sortCandidates(collected.withLock { $0 })
    }

    /// Scans TCC-gated `~/Documents/GitHub` independently so a pending folder prompt never stalls Stage 1.
    static func scanDocumentsGitHub(
        environment: CleanEnvironment,
        cancelToken: CleanCancellationToken? = nil
    ) -> [CleanCandidate] {
        guard cancelToken?.isCancelled != true else { return [] }
        let items = scanStaleProjectArtifacts(
            workspaceRelPaths: ["Documents/GitHub"],
            environment: environment,
            cancelToken: cancelToken
        )
        guard cancelToken?.isCancelled != true else { return [] }
        return sortCandidates(items)
    }

    /// Scans TCC-gated `~/Downloads` installers independently so a pending folder prompt never stalls Stage 1.
    static func scanDownloadsInstallers(
        environment: CleanEnvironment,
        cancelToken: CleanCancellationToken? = nil
    ) -> [CleanCandidate] {
        guard cancelToken?.isCancelled != true else { return [] }
        let items = scanDownloadsInstallersRaw(environment: environment, cancelToken: cancelToken)
        guard cancelToken?.isCancelled != true else { return [] }
        return sortCandidates(items)
    }

    static func sortCandidates(_ candidates: [CleanCandidate]) -> [CleanCandidate] {
        candidates.sorted { lhs, rhs in
            if lhs.sizeBytes != rhs.sizeBytes {
                return lhs.sizeBytes > rhs.sizeBytes
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    /// Re-verifies right before trashing that the candidate still exists, is not a symlink or inside a symlinked ancestor
    /// escaping allowlisted roots, is not inside an excluded path, and does not belong to a running application.
    static func canSafelyTrash(_ candidate: CleanCandidate, environment: CleanEnvironment) -> Bool {
        let fm = FileManager.default
        let targetURL = candidate.url.standardizedFileURL
        let targetPath = PathUtilities.canonicalPath(targetURL)
        let resolvedTargetPath = PathUtilities.canonicalResolvedPath(targetURL)

        guard fm.fileExists(atPath: targetPath) else { return false }
        guard !isSymbolicLink(targetURL) else { return false }
        guard !environment.isPathExcluded(lexical: targetPath, resolved: resolvedTargetPath) else {
            return false
        }

        let allowedRoots = allowlistedRootURLs(for: candidate.category, home: environment.homeDirectory)
        guard isStrictDescendant(targetURL, ofAnyRoot: allowedRoots) else {
            return false
        }

        let entryName = targetURL.lastPathComponent.lowercased()
        switch candidate.category {
        case .appCaches:
            if isProtectedOrRunningAppEntry(entryName, environment: environment) {
                return false
            }
        case .devCaches:
            let resolvedCaches = PathUtilities.canonicalResolvedPath(
                environment.homeDirectory.appending(path: "Library/Caches", directoryHint: .isDirectory)
            )
            if resolvedTargetPath.hasPrefix(resolvedCaches + "/") {
                guard devCacheNamesInLibraryCaches.contains(entryName),
                      !isProtectedOrRunningAppEntry(entryName, environment: environment) else {
                    return false
                }
            }
            if targetPath.contains("/DerivedData/") && environment.isXcodeRunning {
                return false
            }
            if targetPath.contains("/CoreSimulator/Caches/") && (environment.isXcodeRunning || environment.isSimulatorRunning) {
                return false
            }
        case .staleArtifacts:
            break
        case .leftoversAndInstallers:
            let resolvedDownloads = PathUtilities.canonicalResolvedPath(
                environment.homeDirectory.appending(path: "Downloads", directoryHint: .isDirectory)
            )
            if !resolvedTargetPath.hasPrefix(resolvedDownloads + "/") {
                let baseName = entryName.hasSuffix(".savedstate")
                    ? String(entryName.dropLast(".savedstate".count))
                    : entryName
                if isProtectedOrRunningAppEntry(baseName, environment: environment) {
                    return false
                }
            }
        }

        return true
    }

    // MARK: - Category 1: App Caches & Logs

    private static func scanAppCachesAndLogs(
        environment: CleanEnvironment,
        cancelToken: CleanCancellationToken? = nil
    ) -> [CleanCandidate] {
        let home = environment.homeDirectory
        let scanRoots: [(url: URL, labelPrefix: String)] = [
            (home.appending(path: "Library/Caches", directoryHint: .isDirectory), "~/Library/Caches"),
            (home.appending(path: "Library/Logs", directoryHint: .isDirectory), "~/Library/Logs"),
            (home.appending(path: "Library/DiagnosticReports", directoryHint: .isDirectory), "~/Library/DiagnosticReports"),
            (home.appending(path: "Library/Application Support/CrashReporter", directoryHint: .isDirectory), "~/Library/Application Support/CrashReporter")
        ]

        var workItems: [(child: URL, rawName: String, labelPrefix: String)] = []
        for root in scanRoots {
            guard cancelToken?.isCancelled != true else { return [] }
            guard isDirectory(root.url) else { continue }
            for child in immediateChildren(of: root.url) where !isSymbolicLink(child) {
                let rawName = child.lastPathComponent
                let normalized = rawName.lowercased()

                if root.labelPrefix == "~/Library/Caches",
                   devCacheNamesInLibraryCaches.contains(normalized) {
                    continue
                }

                if isProtectedOrRunningAppEntry(normalized, environment: environment) {
                    continue
                }
                workItems.append((child, rawName, root.labelPrefix))
            }
        }

        let items = workItems
        let collected = Mutex<[CleanCandidate]>([])
        DispatchQueue.concurrentPerform(iterations: items.count) { idx in
            guard cancelToken?.isCancelled != true else { return }
            let item = items[idx]
            let metrics = directoryMetrics(at: item.child, cancelToken: cancelToken)
            guard cancelToken?.isCancelled != true else { return }
            guard metrics.bytes >= environment.minimumCacheEntryBytes else { return }
            let displayName = readableEntryTitle(from: item.rawName, stripSuffix: nil)
            let candidate = CleanCandidate(
                url: item.child,
                category: .appCaches,
                title: displayName,
                subtitle: "\(item.labelPrefix)/\(item.rawName)",
                sizeBytes: metrics.bytes,
                safetyTier: .safe,
                lastModified: metrics.lastModified
            )
            collected.withLock { $0.append(candidate) }
        }

        return collected.withLock { $0 }
    }

    // MARK: - Category 2: Dev Tools, Xcode & Package Caches

    private static func scanImmediateDevEntries(
        relPath: String,
        safetyTier: CleanSafetyTier,
        environment: CleanEnvironment,
        cancelToken: CleanCancellationToken?,
        makeTitles: (_ childName: String) -> (title: String, localizedTitle: BilingualTitle?)
    ) -> [CleanCandidate]? {
        guard cancelToken?.isCancelled != true else { return nil }
        let rootURL = environment.homeDirectory.appending(path: relPath, directoryHint: .isDirectory)
        guard isDirectory(rootURL) else { return [] }

        var found: [CleanCandidate] = []
        for child in immediateChildren(of: rootURL) where !isSymbolicLink(child) {
            guard cancelToken?.isCancelled != true else { return nil }
            let metrics = directoryMetrics(at: child, cancelToken: cancelToken)
            guard cancelToken?.isCancelled != true else { return nil }
            guard metrics.bytes >= environment.minimumCacheEntryBytes else { continue }
            let name = child.lastPathComponent
            let titles = makeTitles(name)
            found.append(
                CleanCandidate(
                    url: child,
                    category: .devCaches,
                    title: titles.title,
                    localizedTitle: titles.localizedTitle,
                    subtitle: "~/\(relPath)/\(name)",
                    sizeBytes: metrics.bytes,
                    safetyTier: safetyTier,
                    lastModified: metrics.lastModified
                )
            )
        }
        return found
    }

    private static func scanDevAndPackageCaches(
        environment: CleanEnvironment,
        cancelToken: CleanCancellationToken? = nil
    ) -> [CleanCandidate] {
        var candidates: [CleanCandidate] = []
        let home = environment.homeDirectory

        // 2A. Xcode & Simulator
        if !environment.isXcodeRunning {
            guard let derived = scanImmediateDevEntries(
                relPath: "Library/Developer/Xcode/DerivedData",
                safetyTier: .safe,
                environment: environment,
                cancelToken: cancelToken,
                makeTitles: { name in
                    let projectTitle = name.split(separator: "-", maxSplits: 1).first.map(String.init) ?? name
                    return ("DerivedData · \(projectTitle)", nil)
                }
            ) else { return [] }
            candidates.append(contentsOf: derived)
        }

        if !environment.isXcodeRunning && !environment.isSimulatorRunning {
            guard let sim = scanImmediateDevEntries(
                relPath: "Library/Developer/CoreSimulator/Caches",
                safetyTier: .safe,
                environment: environment,
                cancelToken: cancelToken,
                makeTitles: { name in
                    let en = "Simulator Cache · \(name)"
                    return (en, BilingualTitle(zh: "模拟器缓存 · \(name)", en: en))
                }
            ) else { return [] }
            candidates.append(contentsOf: sim)
        }

        let xcodeCheckFirstRoots: [(relPath: String, zhLabel: String, enLabel: String)] = [
            ("Library/Developer/Xcode/iOS DeviceSupport", "iOS 设备支持", "iOS DeviceSupport"),
            ("Library/Developer/Xcode/watchOS DeviceSupport", "watchOS 设备支持", "watchOS DeviceSupport"),
            ("Library/Developer/Xcode/tvOS DeviceSupport", "tvOS 设备支持", "tvOS DeviceSupport"),
            ("Library/Developer/Xcode/Archives", "Xcode 归档", "Xcode Archive")
        ]

        for spec in xcodeCheckFirstRoots {
            guard let items = scanImmediateDevEntries(
                relPath: spec.relPath,
                safetyTier: .checkFirst,
                environment: environment,
                cancelToken: cancelToken,
                makeTitles: { name in
                    let en = "\(spec.enLabel) · \(name)"
                    return (en, BilingualTitle(zh: "\(spec.zhLabel) · \(name)", en: en))
                }
            ) else { return [] }
            candidates.append(contentsOf: items)
        }

        // 2B. Package Managers, Build Toolchains & Local AI Caches
        let pkgSpecs: [(relPath: String, zhTitle: String, enTitle: String, tier: CleanSafetyTier)] = [
            ("Library/Caches/Homebrew", "Homebrew 缓存", "Homebrew Cache", .safe),
            (".npm/_cacache", "npm 缓存 (_cacache)", "npm (_cacache)", .safe),
            ("Library/Caches/pnpm", "pnpm 缓存", "pnpm Cache", .safe),
            (".local/share/pnpm/store", "pnpm 存储", "pnpm Store", .safe),
            ("Library/Caches/Yarn", "Yarn 缓存", "Yarn Cache", .safe),
            ("Library/Caches/bun", "Bun 缓存", "Bun Cache", .safe),
            (".bun/install/cache", "Bun 安装缓存", "Bun Install Cache", .safe),
            ("Library/Caches/mise", "mise 工具链缓存", "mise Toolchain Cache", .safe),
            ("Library/Caches/org.swift.swiftpm", "SwiftPM 包缓存", "SwiftPM Package Cache", .safe),
            (".cargo/registry/cache", "Cargo 注册表缓存", "Cargo Registry Cache", .safe),
            (".cargo/git/db", "Cargo Git 缓存", "Cargo Git Cache", .safe),
            ("Library/Caches/pip", "pip 缓存", "pip Cache", .safe),
            ("Library/Caches/uv", "uv 缓存", "uv Cache", .safe),
            ("Library/Caches/pypoetry", "Poetry 缓存", "Poetry Cache", .safe),
            ("Library/Caches/CocoaPods", "CocoaPods 缓存", "CocoaPods Cache", .safe),
            ("Library/Caches/go-build", "Go 构建缓存", "Go Build Cache", .safe),
            ("Library/Caches/typescript", "TypeScript 缓存", "TypeScript Cache", .safe),
            ("Library/Caches/ms-playwright", "Playwright 浏览器", "Playwright Browsers", .checkFirst),
            ("Library/Caches/Cypress", "Cypress 缓存", "Cypress Cache", .checkFirst),
            (".gradle/caches", "Gradle 构建缓存", "Gradle Build Cache", .safe),
            (".m2/repository", "Maven 本地仓库", "Maven Local Repo", .checkFirst),
            (".cache/huggingface/hub", "Hugging Face 模型", "Hugging Face Models", .checkFirst)
        ]

        let resolvedHome = PathUtilities.canonicalResolvedPath(home)
        for spec in pkgSpecs {
            guard cancelToken?.isCancelled != true else { return [] }
            let targetURL = home.appending(path: spec.relPath, directoryHint: .isDirectory)
            guard FileManager.default.fileExists(atPath: targetURL.path(percentEncoded: false)),
                  !isSymbolicLink(targetURL),
                  PathUtilities.canonicalResolvedPath(targetURL).hasPrefix(resolvedHome + "/") else {
                continue
            }
            let metrics = directoryMetrics(at: targetURL, cancelToken: cancelToken)
            guard cancelToken?.isCancelled != true else { return [] }
            guard metrics.bytes >= environment.minimumCacheEntryBytes else { continue }
            candidates.append(
                CleanCandidate(
                    url: targetURL,
                    category: .devCaches,
                    title: spec.enTitle,
                    localizedTitle: BilingualTitle(zh: spec.zhTitle, en: spec.enTitle),
                    subtitle: "~/\(spec.relPath)",
                    sizeBytes: metrics.bytes,
                    safetyTier: spec.tier,
                    lastModified: metrics.lastModified
                )
            )
        }

        return candidates
    }

    // MARK: - Category 3: Stale Project Build Artifacts

    private static func scanStaleProjectArtifacts(
        workspaceRelPaths: [String],
        environment: CleanEnvironment,
        cancelToken: CleanCancellationToken? = nil
    ) -> [CleanCandidate] {
        var candidates: [CleanCandidate] = []
        let home = environment.homeDirectory
        let staleCutoff = environment.now.addingTimeInterval(-TimeInterval(environment.staleDays) * 86_400)

        for relPath in workspaceRelPaths {
            guard cancelToken?.isCancelled != true else { return [] }
            let rootURL = home.appending(path: relPath, directoryHint: .isDirectory)
            guard isDirectory(rootURL) else {
                continue
            }
            candidates.append(
                contentsOf: scanProjectWorkspace(
                    at: rootURL,
                    displayPrefix: "~/\(relPath)",
                    staleCutoff: staleCutoff,
                    environment: environment,
                    cancelToken: cancelToken
                )
            )
        }

        return candidates
    }

    private static func scanProjectWorkspace(
        at workspaceRoot: URL,
        displayPrefix: String,
        staleCutoff: Date,
        environment: CleanEnvironment,
        cancelToken: CleanCancellationToken? = nil
    ) -> [CleanCandidate] {
        var found: [CleanCandidate] = []

        func walkDirectory(
            _ dir: URL,
            relativeComponents: [String],
            depth: Int,
            inheritedRepoDate: Date?
        ) {
            guard depth <= 3, cancelToken?.isCancelled != true else { return }
            let stdPath = PathUtilities.canonicalPath(dir)
            let resolvedPath = PathUtilities.canonicalResolvedPath(dir)
            guard !environment.isPathExcluded(lexical: stdPath, resolved: resolvedPath) else {
                return
            }

            let children = immediateChildren(of: dir, includeHidden: true)
            let hasGit = children.contains { $0.lastPathComponent == ".git" }
            let effectiveRepoDate: Date?
            if hasGit {
                let repoDate = latestRepositoryActivityDate(in: dir, children: children)
                // If this Git repository has been active within the threshold window, skip the entire repository
                // (including all monorepo subpackages under `projects/` or `packages/`).
                if let repoDate, repoDate > staleCutoff {
                    return
                }
                effectiveRepoDate = repoDate
            } else {
                effectiveRepoDate = inheritedRepoDate
            }

            for child in children where !isSymbolicLink(child) {
                guard cancelToken?.isCancelled != true else { return }
                let name = child.lastPathComponent
                if name == ".git" || name == ".svn" || name == ".hg" || name == ".DS_Store" {
                    continue
                }

                if projectArtifactNames.contains(name) {
                    guard isDirectory(child) else { continue }
                    if name == "target" && !isRustOrMavenProject(dir) {
                        continue
                    }
                    let localActivity = latestProjectActivityDate(in: dir, artifactURL: child)
                    let projectLastActive = latestDate(effectiveRepoDate, localActivity)
                    if let projectLastActive, projectLastActive > staleCutoff {
                        continue
                    }
                    let metrics = directoryMetrics(at: child, cancelToken: cancelToken)
                    guard cancelToken?.isCancelled != true else { return }
                    if let artifactModified = metrics.lastModified, artifactModified > staleCutoff {
                        continue
                    }
                    guard metrics.bytes >= environment.minimumCacheEntryBytes else { continue }
                    let fullRelPath = relativeComponents.isEmpty ? dir.lastPathComponent : relativeComponents.joined(separator: "/")
                    let compactLabel = if relativeComponents.count >= 3,
                       let first = relativeComponents.first,
                       let last = relativeComponents.last {
                        "\(first)/\(last)"
                    } else {
                        fullRelPath
                    }
                    found.append(
                        CleanCandidate(
                            url: child,
                            category: .staleArtifacts,
                            title: "\(compactLabel) · \(name)",
                            subtitle: "\(displayPrefix)/\(fullRelPath)/\(name)",
                            sizeBytes: metrics.bytes,
                            safetyTier: .safe,
                            lastModified: latestDate(projectLastActive, metrics.lastModified)
                        )
                    )
                } else if depth < 3 && !name.hasPrefix(".") && isDirectory(child) {
                    walkDirectory(
                        child,
                        relativeComponents: relativeComponents + [name],
                        depth: depth + 1,
                        inheritedRepoDate: effectiveRepoDate
                    )
                }
            }
        }

        walkDirectory(workspaceRoot, relativeComponents: [], depth: 0, inheritedRepoDate: nil)
        return found
    }

    // MARK: - Category 4: Orphaned App Leftovers & Leftover Installers

    private static func scanLibraryLeftovers(
        environment: CleanEnvironment,
        cancelToken: CleanCancellationToken? = nil
    ) -> [CleanCandidate] {
        var candidates: [CleanCandidate] = []
        let home = environment.homeDirectory

        // 4A. Saved Application State (*.savedState)
        let savedStateRoot = home.appending(path: "Library/Saved Application State", directoryHint: .isDirectory)
        if isDirectory(savedStateRoot) {
            for child in immediateChildren(of: savedStateRoot) where !isSymbolicLink(child) {
                guard cancelToken?.isCancelled != true else { return [] }
                let rawName = child.lastPathComponent
                let lower = rawName.lowercased()
                let baseID = lower.hasSuffix(".savedstate")
                    ? String(lower.dropLast(".savedstate".count))
                    : lower
                guard !isProtectedOrRunningAppEntry(baseID, environment: environment) else { continue }
                let metrics = directoryMetrics(at: child, cancelToken: cancelToken)
                guard cancelToken?.isCancelled != true else { return [] }
                guard metrics.bytes >= environment.minimumCacheEntryBytes else { continue }
                let isOrphan = !isInstalledAppBundleID(baseID, environment: environment)
                let label = readableEntryTitle(from: rawName, stripSuffix: ".savedState")
                let title = isOrphan
                    ? BilingualTitle(zh: "残留状态 · \(label)", en: "Orphaned State · \(label)")
                    : BilingualTitle(zh: "窗口状态 · \(label)", en: "Saved State · \(label)")
                candidates.append(
                    CleanCandidate(
                        url: child,
                        category: .leftoversAndInstallers,
                        title: title.en,
                        localizedTitle: title,
                        subtitle: "~/Library/Saved Application State/\(rawName)",
                        sizeBytes: metrics.bytes,
                        safetyTier: .safe,
                        lastModified: metrics.lastModified
                    )
                )
            }
        }

        // 4B. Orphaned reverse-DNS directories in Application Support & HTTPStorages
        let orphanRoots: [(relPath: String, zhLabel: String, enLabel: String, tier: CleanSafetyTier)] = [
            ("Library/HTTPStorages", "HTTP 残留", "HTTP Leftover", .safe),
            ("Library/Application Support", "卸载残留", "App Leftover", .checkFirst)
        ]

        for rootSpec in orphanRoots {
            guard cancelToken?.isCancelled != true else { return [] }
            let rootURL = home.appending(path: rootSpec.relPath, directoryHint: .isDirectory)
            guard isDirectory(rootURL) else { continue }
            for child in immediateChildren(of: rootURL) where !isSymbolicLink(child) {
                guard cancelToken?.isCancelled != true else { return [] }
                let rawName = child.lastPathComponent
                let lower = rawName.lowercased()
                guard looksLikeReverseDNSBundleID(lower) else { continue }
                guard !isProtectedOrRunningAppEntry(lower, environment: environment) else { continue }
                guard !isInstalledAppBundleID(lower, environment: environment) else { continue }

                let metrics = directoryMetrics(at: child, cancelToken: cancelToken)
                guard cancelToken?.isCancelled != true else { return [] }
                guard metrics.bytes >= environment.minimumCacheEntryBytes else { continue }
                let label = readableEntryTitle(from: rawName, stripSuffix: nil)
                let title = BilingualTitle(
                    zh: "\(rootSpec.zhLabel) · \(label)",
                    en: "\(rootSpec.enLabel) · \(label)"
                )
                candidates.append(
                    CleanCandidate(
                        url: child,
                        category: .leftoversAndInstallers,
                        title: title.en,
                        localizedTitle: title,
                        subtitle: "~/\(rootSpec.relPath)/\(rawName)",
                        sizeBytes: metrics.bytes,
                        safetyTier: rootSpec.tier,
                        lastModified: metrics.lastModified
                    )
                )
            }
        }

        return candidates
    }

    private static func scanDownloadsInstallersRaw(
        environment: CleanEnvironment,
        cancelToken: CleanCancellationToken? = nil
    ) -> [CleanCandidate] {
        var candidates: [CleanCandidate] = []
        let home = environment.homeDirectory
        let staleCutoff = environment.now.addingTimeInterval(-TimeInterval(environment.staleDays) * 86_400)

        // 4C. Leftover Installers & Large Archives in ~/Downloads
        let downloadsURL = home.appending(path: "Downloads", directoryHint: .isDirectory)
        if isDirectory(downloadsURL) {
            for item in immediateChildren(of: downloadsURL) where !isSymbolicLink(item) {
                guard cancelToken?.isCancelled != true else { return [] }
                let fileName = item.lastPathComponent
                let lowerName = fileName.lowercased()
                let ext = item.pathExtension.lowercased()
                let isTarGz = lowerName.hasSuffix(".tar.gz")
                guard installerExtensions.contains(ext) || isTarGz else { continue }
                let metrics = directoryMetrics(at: item, cancelToken: cancelToken)
                guard cancelToken?.isCancelled != true else { return [] }
                guard metrics.bytes >= environment.minimumInstallerBytes else { continue }
                if let modified = metrics.lastModified, modified > staleCutoff {
                    continue
                }
                candidates.append(
                    CleanCandidate(
                        url: item,
                        category: .leftoversAndInstallers,
                        title: fileName,
                        subtitle: "~/Downloads/\(fileName)",
                        sizeBytes: metrics.bytes,
                        safetyTier: .checkFirst,
                        lastModified: metrics.lastModified
                    )
                )
            }
        }

        return candidates
    }

    // MARK: - Helpers

    private static func allowlistedRootURLs(for category: CleanCategory, home: URL) -> [URL] {
        let rels: [String] = switch category {
        case .appCaches:
            [
                "Library/Caches",
                "Library/Logs",
                "Library/DiagnosticReports",
                "Library/Application Support/CrashReporter"
            ]
        case .devCaches:
            [
                "Library/Developer/Xcode/DerivedData",
                "Library/Developer/CoreSimulator/Caches",
                "Library/Developer/Xcode/iOS DeviceSupport",
                "Library/Developer/Xcode/watchOS DeviceSupport",
                "Library/Developer/Xcode/tvOS DeviceSupport",
                "Library/Developer/Xcode/Archives",
                "Library/Caches",
                ".npm",
                ".local/share/pnpm",
                ".bun/install",
                ".cargo/registry",
                ".cargo/git",
                ".gradle",
                ".m2",
                ".cache/huggingface"
            ]
        case .staleArtifacts:
            [
                "Documents/GitHub",
                "Developer",
                "Projects",
                "Code",
                "Work"
            ]
        case .leftoversAndInstallers:
            [
                "Library/Saved Application State",
                "Library/HTTPStorages",
                "Library/Application Support",
                "Downloads"
            ]
        }
        return rels.map {
            home.appending(path: $0, directoryHint: .isDirectory)
        }
    }

    private static func looksLikeReverseDNSBundleID(_ lower: String) -> Bool {
        let parts = lower.split(separator: ".")
        guard parts.count >= 3, let first = parts.first else { return false }
        let validTLDs: Set<Substring> = ["com", "org", "net", "io", "dev", "me", "app", "co", "ai", "cc"]
        return validTLDs.contains(first) && !lower.hasPrefix("com.apple.")
    }

    private static func isInstalledAppBundleID(_ lower: String, environment: CleanEnvironment) -> Bool {
        if environment.installedBundleIDs.contains(lower) {
            return true
        }
        for installedID in environment.installedBundleIDs {
            if lower.hasPrefix(installedID + ".") || installedID.hasPrefix(lower + ".") {
                return true
            }
        }
        for token in environment.installedProductTokens {
            if lower == token || lower.contains("." + token) {
                return true
            }
        }
        return false
    }

    private static func isProtectedOrRunningAppEntry(_ rawName: String, environment: CleanEnvironment) -> Bool {
        let lower = rawName.lowercased()
        if protectedCacheEntryNames.contains(lower) || lower.hasPrefix("com.apple.") {
            return true
        }
        for runningID in environment.runningBundleIDs {
            if lower == runningID
                || lower.hasPrefix(runningID + ".")
                || runningID.hasPrefix(lower + ".") {
                return true
            }
        }
        for procName in environment.runningProcessNames where !procName.isEmpty {
            if lower == procName {
                return true
            }
        }
        for token in environment.runningProductTokens {
            if lower == token || lower.hasPrefix(token) {
                return true
            }
        }
        return false
    }

    private static func readableEntryTitle(from rawName: String, stripSuffix: String?) -> String {
        var cleaned = rawName
        if let suffix = stripSuffix, cleaned.lowercased().hasSuffix(suffix.lowercased()) {
            cleaned = String(cleaned.dropLast(suffix.count))
        }
        let segments = cleaned.split(separator: ".").map(String.init)
        if segments.count >= 3 {
            let genericTail: Set<String> = ["client", "desktop", "app", "mac", "macos", "helper", "shipit"]
            let last = segments[segments.count - 1]
            let prev = segments[segments.count - 2]
            if genericTail.contains(last.lowercased()), prev.count >= 2 {
                return "\(capitalizedProductName(prev)) (\(cleaned))"
            }
            if last.count >= 3 {
                return capitalizedProductName(last)
            }
        }
        return cleaned
    }

    private static func capitalizedProductName(_ raw: String) -> String {
        guard let first = raw.first else { return raw }
        if raw.contains(where: { $0.isUppercase }) {
            return raw
        }
        return String(first).uppercased() + raw.dropFirst()
    }

    private static func isRustOrMavenProject(_ projectDir: URL) -> Bool {
        let fm = FileManager.default
        let cargo = projectDir.appending(path: "Cargo.toml").path(percentEncoded: false)
        let pom = projectDir.appending(path: "pom.xml").path(percentEncoded: false)
        return fm.fileExists(atPath: cargo) || fm.fileExists(atPath: pom)
    }

    private static func latestDate(_ lhs: Date?, _ rhs: Date?) -> Date? {
        switch (lhs, rhs) {
        case let (a?, b?): max(a, b)
        case let (a?, nil): a
        case let (nil, b?): b
        case (nil, nil): nil
        }
    }

    private static func resolvedGitDirectory(in repoRoot: URL) -> URL {
        let dotGit = repoRoot.appending(path: ".git")
        var st = stat()
        if lstat(PathUtilities.canonicalPath(dotGit), &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
           let content = try? String(contentsOf: dotGit, encoding: .utf8) {
            let line = content.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
            if line.lowercased().hasPrefix("gitdir:") {
                let rawPath = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rawPath.isEmpty {
                    if rawPath.hasPrefix("/") {
                        return URL(filePath: rawPath, directoryHint: .isDirectory)
                    }
                    return repoRoot.appending(path: rawPath, directoryHint: .isDirectory).standardizedFileURL
                }
            }
        }
        return dotGit
    }

    private static func latestModificationDate(initial: Date?, urls: some Sequence<URL>) -> Date? {
        var latest = initial
        for url in urls {
            if let date = modificationDate(of: url), date > (latest ?? .distantPast) {
                latest = date
            }
        }
        return latest
    }

    private static func latestRepositoryActivityDate(in repoRoot: URL, children: [URL]) -> Date? {
        let gitDir = resolvedGitDirectory(in: repoRoot)
        let gitProbes = ["index", "HEAD", "FETCH_HEAD", "ORIG_HEAD", "logs/HEAD", "COMMIT_EDITMSG"]
            .map { gitDir.appending(path: $0) }
        let afterGit = latestModificationDate(initial: modificationDate(of: repoRoot), urls: gitProbes)
        let childTargets = children.filter {
            let name = $0.lastPathComponent
            return name != ".git" && !projectArtifactNames.contains(name)
        }
        return latestModificationDate(initial: afterGit, urls: childTargets)
    }

    private static func latestProjectActivityDate(in projectDir: URL, artifactURL: URL) -> Date? {
        let gitDir = resolvedGitDirectory(in: projectDir)
        let gitProbes = ["index", "HEAD", "logs/HEAD"].map { gitDir.appending(path: $0) }
        let stdArtifact = artifactURL.standardizedFileURL
        let siblingChildren = immediateChildren(of: projectDir, includeHidden: false)
            .filter { $0.standardizedFileURL != stdArtifact }
        return latestModificationDate(
            initial: modificationDate(of: projectDir),
            urls: gitProbes + [artifactURL] + siblingChildren
        )
    }

    private static func immediateChildren(of directory: URL, includeHidden: Bool = false) -> [URL] {
        var options: FileManager.DirectoryEnumerationOptions = [.skipsSubdirectoryDescendants, .skipsPackageDescendants]
        if !includeHidden {
            options.insert(.skipsHiddenFiles)
        }
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .contentModificationDateKey]
        return (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: options
        )) ?? []
    }

    static func isSymbolicLink(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]) else {
            return false
        }
        return values.isSymbolicLink == true
    }

    static func isDirectory(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              values.isSymbolicLink != true else {
            return false
        }
        return values.isDirectory == true
    }

    private static func modificationDate(of url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    /// Computes physical allocated bytes (with hard-link inode deduplication) without traversing into symbolic links.
    /// Uses POSIX `fts_open(FTS_PHYSICAL | FTS_NOCHDIR)` rather than `NSDirectoryEnumerator.skipDescendants()`,
    /// because calling `skipDescendants()` on a leaf symlink inside `node_modules/.bin` aborts enumeration of the parent directory.
    static func directoryMetrics(
        at rootURL: URL,
        cancelToken: CleanCancellationToken? = nil
    ) -> (bytes: UInt64, lastModified: Date?) {
        if cancelToken?.isCancelled == true {
            return (0, nil)
        }
        let path = PathUtilities.canonicalPath(rootURL)
        var rootStat = stat()
        guard lstat(path, &rootStat) == 0 else { return (0, nil) }
        let mode = rootStat.st_mode & S_IFMT
        if mode == S_IFLNK {
            return (0, nil)
        }

        let rootMTime = Date(
            timeIntervalSince1970: Double(rootStat.st_mtimespec.tv_sec)
                + Double(rootStat.st_mtimespec.tv_nsec) / 1_000_000_000
        )
        if mode == S_IFREG {
            // Use physical st_blocks directly so sparse holes and evicted dataless files report 0 rather than logical st_size.
            let blocks = UInt64(max(rootStat.st_blocks, 0)) &* 512
            return (blocks, rootMTime)
        }
        guard mode == S_IFDIR else {
            return (0, rootMTime)
        }

        guard let cPath = strdup(path) else {
            return (0, rootMTime)
        }
        defer { free(cPath) }

        var paths: [UnsafeMutablePointer<CChar>?] = [cPath, nil]
        guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else {
            return (0, rootMTime)
        }
        defer { fts_close(fts) }

        var totalBytes: UInt64 = 0
        var maxSec = rootStat.st_mtimespec.tv_sec
        var seenHardlinkInodes = Set<UInt64>()

        while let entry = fts_read(fts) {
            if cancelToken?.isCancelled == true {
                return (0, nil)
            }
            let info = Int32(entry.pointee.fts_info)
            guard info == FTS_F || info == FTS_D else { continue }
            guard let st = entry.pointee.fts_statp else { continue }
            if st.pointee.st_mtimespec.tv_sec > maxSec {
                maxSec = st.pointee.st_mtimespec.tv_sec
            }
            if info == FTS_F {
                if st.pointee.st_nlink > 1 {
                    if !seenHardlinkInodes.insert(st.pointee.st_ino).inserted {
                        continue
                    }
                }
                let blocks = UInt64(max(st.pointee.st_blocks, 0)) &* 512
                totalBytes &+= blocks
            }
        }

        return (totalBytes, Date(timeIntervalSince1970: Double(maxSec)))
    }
}
