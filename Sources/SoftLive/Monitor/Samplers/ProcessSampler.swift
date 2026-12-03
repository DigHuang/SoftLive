import Darwin
import Foundation

final class ProcessSampler {
    private struct ProcessMeta {
        let startTime: UInt64
        let name: String
        let bundlePath: String?
    }

    private var previousCPUTicks: [pid_t: UInt64] = [:]
    private var previousInstant: ContinuousClock.Instant?
    private var cachedTopCPU: [ProcessMetric] = []
    private var cachedTopMemory: [ProcessMetric] = []
    private var metaCache: [pid_t: ProcessMeta] = [:]
    private let timebaseNumer: Double
    private let timebaseDenom: Double

    init() {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        timebaseNumer = Double(max(tb.numer, 1))
        timebaseDenom = Double(max(tb.denom, 1))
    }

    func reset() {
        previousCPUTicks.removeAll(keepingCapacity: true)
        previousInstant = nil
        cachedTopCPU.removeAll(keepingCapacity: true)
        cachedTopMemory.removeAll(keepingCapacity: true)
        metaCache.removeAll(keepingCapacity: true)
    }

    /// Snapshots per-process CPU ticks without sorting or resolving metadata.
    /// Called right after popover presentation finishes so one-time window-opening
    /// rendering ticks are not attributed to SoftLive's ongoing CPU percentage.
    func captureBaseline(now: ContinuousClock.Instant = .now) {
        guard let pids = Self.readAllPIDs() else { return }
        var nextCPUTicks: [pid_t: UInt64] = [:]
        nextCPUTicks.reserveCapacity(pids.count)
        for pid in pids {
            guard pid > 0, let usage = Self.readUsage(pid: pid) else { continue }
            nextCPUTicks[pid] = usage.ri_user_time &+ usage.ri_system_time
        }
        previousCPUTicks = nextCPUTicks
        previousInstant = now
    }

    func isCPUBaselineStale(at now: ContinuousClock.Instant = .now) -> Bool {
        guard let previousInstant else { return true }
        return previousInstant.elapsedSeconds(to: now) > 3.5
    }

    func sample(
        now: ContinuousClock.Instant = .now,
        totalMemoryBytes: UInt64,
        limit: Int = 10,
        excludingPIDs: Set<pid_t> = [],
        needCPU: Bool = true,
        needMemory: Bool = true
    ) -> (topCPU: [ProcessMetric], topMemory: [ProcessMetric]) {
        guard needCPU || needMemory else {
            return (cachedTopCPU, cachedTopMemory)
        }
        guard let pids = Self.readAllPIDs() else {
            return (cachedTopCPU, cachedTopMemory)
        }

        let elapsedSeconds = previousInstant?.elapsedSeconds(to: now) ?? 0

        let canComputeCPU = elapsedSeconds > 0.05
        var nextCPUTicks: [pid_t: UInt64] = [:]
        nextCPUTicks.reserveCapacity(pids.count)
        var startTimes: [pid_t: UInt64] = [:]
        startTimes.reserveCapacity(pids.count)
        var cpuCandidates: [(pid: pid_t, percent: Double, totalTicks: UInt64)] = []
        var memCandidates: [(pid: pid_t, bytes: UInt64)] = []

        for pid in pids {
            guard pid > 0, !excludingPIDs.contains(pid),
                  let usage = Self.readUsage(pid: pid)
            else { continue }

            let totalTicks = usage.ri_user_time &+ usage.ri_system_time
            nextCPUTicks[pid] = totalTicks
            startTimes[pid] = usage.ri_proc_start_abstime

            if needCPU, totalTicks > 0 {
                let pct: Double
                if canComputeCPU, let prevTicks = previousCPUTicks[pid], totalTicks >= prevTicks {
                    let deltaNs = Double(totalTicks - prevTicks) * timebaseNumer / timebaseDenom
                    pct = (deltaNs / (elapsedSeconds * 1_000_000_000.0)) * 100.0
                } else {
                    pct = 0
                }
                cpuCandidates.append((pid, pct, totalTicks))
            }

            if needMemory {
                let footprint = usage.ri_phys_footprint
                if footprint > 1_048_576 {
                    memCandidates.append((pid, footprint))
                }
            }
        }

        if !metaCache.isEmpty {
            metaCache = metaCache.filter { pid, meta in
                startTimes[pid] == meta.startTime
            }
        }

        if canComputeCPU || previousInstant == nil {
            previousCPUTicks = nextCPUTicks
            previousInstant = now
        }

        if needCPU {
            if canComputeCPU || cachedTopCPU.isEmpty {
                cpuCandidates.sort {
                    if abs($0.percent - $1.percent) > 0.05 {
                        return $0.percent > $1.percent
                    }
                    return $0.totalTicks > $1.totalTicks
                }
                cachedTopCPU = cpuCandidates.prefix(limit).map { item -> ProcessMetric in
                    let meta = resolveMeta(for: item.pid, startTime: startTimes[item.pid] ?? 0)
                    return ProcessMetric(
                        pid: item.pid,
                        name: meta.name,
                        bundlePath: meta.bundlePath,
                        valueText: String(format: "%.1f%%", item.percent),
                        fraction: min(max(item.percent / 100.0, 0), 1),
                        isTerminable: Self.canSignal(pid: item.pid)
                    )
                }
            } else if !excludingPIDs.isEmpty {
                cachedTopCPU.removeAll { excludingPIDs.contains($0.pid) }
            }
        }

        if needMemory {
            memCandidates.sort { $0.bytes > $1.bytes }
            let safeTotalMem = Double(max(totalMemoryBytes, 1))
            cachedTopMemory = memCandidates.prefix(limit).map { item -> ProcessMetric in
                let meta = resolveMeta(for: item.pid, startTime: startTimes[item.pid] ?? 0)
                return ProcessMetric(
                    pid: item.pid,
                    name: meta.name,
                    bundlePath: meta.bundlePath,
                    valueText: SystemMetrics.formatBytes(item.bytes),
                    fraction: min(max(Double(item.bytes) / (safeTotalMem * 0.4), 0), 1),
                    isTerminable: Self.canSignal(pid: item.pid)
                )
            }
        }

        return (cachedTopCPU, cachedTopMemory)
    }

    static func canSignal(pid: pid_t) -> Bool {
        guard pid > 1, pid != getpid() else { return false }
        if kill(pid, 0) == 0 {
            return true
        }
        return errno != EPERM
    }

    static func terminate(pid: pid_t, force: Bool = false) -> Bool {
        guard pid > 1, pid != getpid() else { return false }
        let signal = force ? SIGKILL : SIGTERM
        return kill(pid, signal) == 0 || errno == ESRCH
    }

    private static func readAllPIDs() -> ArraySlice<pid_t>? {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return nil }
        var pids = [pid_t](repeating: 0, count: Int(count * 2))
        let byteSize = Int32(pids.count * MemoryLayout<pid_t>.stride)
        let actual = Int(proc_listallpids(&pids, byteSize))
        guard actual > 0 else { return nil }
        return pids.prefix(min(actual, pids.count))
    }

    private static func readUsage(pid: pid_t) -> rusage_info_v4? {
        var usage = rusage_info_v4()
        let res = withUnsafeMutablePointer(to: &usage) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rPtr in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rPtr)
            }
        }
        return res == 0 ? usage : nil
    }

    private static let genericCLIBinaries: Set<String> = [
        "node", "bun", "deno", "python", "python3", "ruby", "java", "php", "perl", "sh", "bash", "zsh",
    ]

    private static let ignoredWorkingDirectoryNames: Set<String> = [
        "/", "Users", NSUserName(), "Documents", "Desktop", "Downloads",
    ]

    private func resolveMeta(for pid: pid_t, startTime: UInt64) -> ProcessMeta {
        if let cached = metaCache[pid], cached.startTime == startTime {
            return cached
        }
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        let fullPath = pathLen > 0
            ? String(decoding: pathBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            : ""

        var nameBuf = [CChar](repeating: 0, count: 256)
        proc_name(pid, &nameBuf, UInt32(nameBuf.count))
        var name = String(decoding: nameBuf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        if name.isEmpty, !fullPath.isEmpty {
            name = Self.lastPathComponent(of: fullPath)
        }

        // Enrich CLI / Node / Python / Electron processes using KERN_PROCARGS2 and working directory
        if Self.genericCLIBinaries.contains(name.lowercased()) || name.hasPrefix("language_server") {
            name = Self.enrichCLIName(pid: pid, fallbackName: name)
        } else {
            name = Self.cleanHelperName(name)
        }

        if name.isEmpty {
            name = "PID \(pid)"
        }

        var bundlePath: String?
        if let range = fullPath.range(of: ".app/") {
            bundlePath = String(fullPath[..<range.upperBound].dropLast())
        } else if !fullPath.isEmpty {
            bundlePath = fullPath
        }

        let meta = ProcessMeta(startTime: startTime, name: name, bundlePath: bundlePath)
        if metaCache.count > 256 {
            metaCache.removeAll(keepingCapacity: true)
        }
        metaCache[pid] = meta
        return meta
    }

    private static func enrichCLIName(pid: pid_t, fallbackName: String) -> String {
        if fallbackName.hasPrefix("language_server") {
            return "language_server"
        }
        let args = readProcessArgs(pid: pid)
        let cwdName = readWorkingDirectoryName(pid: pid)

        var baseTitle = fallbackName
        if let arg0 = args.first {
            let trimmed0 = arg0.trimmingCharacters(in: .whitespacesAndNewlines)
            let last0 = lastPathComponent(of: trimmed0)
            // Detect custom process.title (e.g. "next-server (v16.3.6)")
            if !genericCLIBinaries.contains(last0.lowercased()), !trimmed0.hasPrefix("/") {
                if let paren = trimmed0.range(of: " (v") {
                    baseTitle = String(trimmed0[..<paren.lowerBound])
                } else {
                    baseTitle = trimmed0
                }
            } else if let scriptArg = args.dropFirst().first(where: { !$0.hasPrefix("-") }) {
                if let scriptHint = extractScriptHint(from: scriptArg) {
                    baseTitle = "\(fallbackName) · \(scriptHint)"
                }
            }
        }

        if let cwdName, !baseTitle.contains(cwdName) {
            return "\(baseTitle) (\(cwdName))"
        }
        return baseTitle
    }

    private static func extractScriptHint(from arg: String) -> String? {
        if arg.contains("/next/dist/bin/next") || arg.hasSuffix("/.bin/next") {
            return "next"
        }
        if arg.contains("/turbo/") || arg.hasSuffix("/turbo") {
            return "turbo"
        }
        if arg.contains("/vite/") || arg.hasSuffix("/vite.js") {
            return "vite"
        }
        if arg.contains("/webpack/") {
            return "webpack"
        }
        if arg.contains("/ts-node") || arg.contains("/tsx") {
            return "tsx"
        }
        let last = lastPathComponent(of: arg)
        guard !last.isEmpty, last != "index.js", last != "cli.js", last.count <= 24 else {
            return nil
        }
        return deletingPathExtension(of: last)
    }

    private static func cleanHelperName(_ raw: String) -> String {
        var result = raw
        for kind in ["Renderer", "GPU", "Plugin"] {
            result = result.replacing(" Helper (\(kind))", with: " (\(kind))")
        }
        return result
    }

    static func lastPathComponent(of path: String) -> String {
        guard !path.isEmpty else { return "" }
        var end = path.endIndex
        while end > path.startIndex, path[path.index(before: end)] == "/" {
            end = path.index(before: end)
        }
        guard end > path.startIndex else { return "/" }
        let trimmed = path[..<end]
        if let slash = trimmed.lastIndex(of: "/") {
            return String(trimmed[trimmed.index(after: slash)...])
        }
        return String(trimmed)
    }

    static func deletingPathExtension(of component: String) -> String {
        guard let dot = component.lastIndex(of: "."),
              dot > component.startIndex,
              component.index(after: dot) < component.endIndex
        else { return component }
        return String(component[..<dot])
    }

    private static func readProcessArgs(pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4, size <= 65536 else {
            return []
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else {
            return []
        }
        var argc: Int32 = 0
        _ = withUnsafeMutableBytes(of: &argc) { dst in
            buffer.prefix(4).copyBytes(to: dst)
        }
        guard argc > 0 else { return [] }

        let bound = min(size, buffer.count)
        var offset = 4
        while offset < bound && buffer[offset] != 0 { offset += 1 }
        while offset < bound && buffer[offset] == 0 { offset += 1 }

        var args: [String] = []
        let maxArgs = Int(min(argc, 6))
        args.reserveCapacity(maxArgs)
        while offset < bound && args.count < maxArgs {
            let start = offset
            while offset < bound && buffer[offset] != 0 { offset += 1 }
            if offset > start {
                let str = String(decoding: buffer[start..<offset], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !str.isEmpty {
                    args.append(str)
                }
            }
            offset += 1
        }
        return args
    }

    private static func readWorkingDirectoryName(pid: pid_t) -> String? {
        var vnodeInfo = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        let ret = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &vnodeInfo, size)
        guard ret == size else { return nil }
        let path = withUnsafePointer(to: &vnodeInfo.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { cPtr in
                String(cString: cPtr)
            }
        }
        guard !path.isEmpty, path != "/" else { return nil }
        let last = lastPathComponent(of: path)
        guard !last.isEmpty, !ignoredWorkingDirectoryNames.contains(last) else { return nil }
        return last
    }
}
