import AppKit
import Darwin
import Observation

struct ProcessRow: Identifiable {
    let pid: pid_t
    let parentPID: pid_t
    let name: String
    let user: String
    let path: String?
    let isMine: Bool
    let icon: NSImage?
    /// PID of the app (with a Dock icon) this process belongs to; the app's own PID for its main process.
    let ownerAppPID: pid_t?
    /// Percent of the whole machine's CPU capacity (Windows-style, max 100%). Nil = unknown.
    let cpu: Double?
    /// Bytes: memory footprint for your processes, resident size for system ones. Nil = unknown.
    let memory: UInt64?
    /// Disk read + write, bytes per second. Nil = unknown (system processes).
    let diskRate: Double?
    /// Network received + sent, bytes per second. Nil = unknown (nettop unavailable).
    let networkRate: Double?
    /// Percent of the GPU's time spent on this process. Nil = unknown.
    let gpu: Double?
    /// Mach start time, when readable. Used to make sure a PID wasn't reused.
    let startTime: UInt64?

    /// PID plus start time, so a reused PID is a different row (and selection).
    var id: String { "\(pid)-\(startTime ?? 0)" }

    /// Only processes whose identity we can re-check before signalling them.
    /// That excludes PID 0 (kill(0, …) would signal our own process group) and
    /// other users' processes, which a normal app can't end anyway.
    var canEnd: Bool { pid > 0 && startTime != nil }
    var isAppMain: Bool { ownerAppPID == pid }
}

@MainActor
@Observable
final class ProcessStore {
    enum EndMode {
        case graceful
        case force
    }

    private struct Counters {
        let cpuNanos: Double
        let diskBytes: UInt64
        let startTime: UInt64
    }

    private(set) var processes: [ProcessRow] = []

    @ObservationIgnored private var previous: [pid_t: Counters] = [:]
    @ObservationIgnored private var previousGPU: [pid_t: UInt64] = [:]
    @ObservationIgnored private var previousTime: UInt64 = 0
    @ObservationIgnored private var userNames: [uid_t: String] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var isRefreshing = false

    private let myUID = getuid()
    private let cpuCount = Double(ProcessInfo.processInfo.activeProcessorCount)
    /// rusage CPU times are in Mach ticks (not nanoseconds) on Apple silicon.
    private let ticksToNanos: Double

    init() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        ticksToNanos = timebase.denom == 0 ? 1 : Double(timebase.numer) / Double(timebase.denom)
    }

    func start() {
        guard task == nil else { return }
        NetworkSampler.shared.start()
        task = Task {
            while !Task.isCancelled {
                // While the window is covered or minimized, skip the expensive
                // refresh (checked every tick rather than via notifications,
                // which can be missed and leave the list frozen).
                if Self.isWindowShowing() {
                    await self.refresh()
                } else {
                    self.resetBaselines()
                }
                try? await Task.sleep(for: .seconds(1.5))
            }
        }
    }

    /// True when the Task Manager window is on screen and at least partly visible.
    static func isWindowShowing() -> Bool {
        NSApp.windows.contains { window in
            window.canBecomeMain && window.isVisible && !window.isMiniaturized
                && window.occlusionState.contains(.visible)
        }
    }

    /// The next refresh starts fresh instead of averaging over a pause.
    private func resetBaselines() {
        previous = [:]
        previousGPU = [:]
        previousTime = 0
    }

    /// Pauses sampling (the window is closed). The next refresh starts fresh
    /// rather than averaging over the pause.
    /// `stopNetwork: false` keeps the cheap network sampler running so the
    /// Network column has data the moment the window is visible again.
    func stop(stopNetwork: Bool = true) {
        task?.cancel()
        task = nil
        if stopNetwork {
            NetworkSampler.shared.stop()
        }
        previous = [:]
        previousGPU = [:]
        previousTime = 0
    }

    /// The ~3 system calls per process run off the main thread;
    /// only the cheap row assembly happens here.
    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        let ratio = ticksToNanos
        let (raw, gpuSample, now) = await Task.detached(priority: .utility) {
            (ProcessSampler.snapshot(ticksToNanos: ratio), GPUSampler.sample(), DispatchTime.now().uptimeNanoseconds)
        }.value
        let network = NetworkSampler.shared.snapshot()

        let elapsedNanos = (previousTime == 0 || now <= previousTime) ? 0 : Double(now - previousTime)

        var apps: [pid_t: NSRunningApplication] = [:]
        var regularAppPIDs = Set<pid_t>()
        for app in NSWorkspace.shared.runningApplications {
            apps[app.processIdentifier] = app
            if app.activationPolicy == .regular {
                regularAppPIDs.insert(app.processIdentifier)
            }
        }
        let parents = Dictionary(raw.map { ($0.pid, $0.parentPID) }, uniquingKeysWith: { first, _ in first })

        /// Which Dock app a process belongs to: itself, the process macOS holds
        /// responsible for it, or the nearest app among its parents.
        func owner(of process: ProcessSampler.RawProcess) -> pid_t? {
            if regularAppPIDs.contains(process.pid) { return process.pid }
            if let responsible = process.responsiblePID, regularAppPIDs.contains(responsible) {
                return responsible
            }
            var ancestor = process.parentPID
            var steps = 0
            while ancestor > 1, steps < 32 {
                if regularAppPIDs.contains(ancestor) { return ancestor }
                ancestor = parents[ancestor] ?? 0
                steps += 1
            }
            return nil
        }

        var counters: [pid_t: Counters] = [:]
        var rows: [ProcessRow] = []
        rows.reserveCapacity(raw.count)

        for process in raw {
            let app = apps[process.pid]
            let name = Self.cleanName(app?.localizedName)
                ?? process.path.map { ($0 as NSString).lastPathComponent }
                ?? process.command

            var cpu: Double?
            var memory: UInt64?
            var diskRate: Double?

            if let usage = process.usage {
                counters[process.pid] = Counters(
                    cpuNanos: usage.cpuNanos,
                    diskBytes: usage.diskBytes,
                    startTime: usage.startTime
                )
                memory = usage.memory
                cpu = 0
                diskRate = 0
                // Only compare against the same process, not a new one that reused the PID.
                if elapsedNanos > 0, let prev = previous[process.pid], prev.startTime == usage.startTime {
                    cpu = max(0, usage.cpuNanos - prev.cpuNanos) / elapsedNanos / cpuCount * 100
                    let diskDelta = usage.diskBytes >= prev.diskBytes ? usage.diskBytes - prev.diskBytes : 0
                    diskRate = Double(diskDelta) / (elapsedNanos / 1_000_000_000)
                }
            } else if let fallback = process.fallback {
                cpu = fallback.cpuPercentOfOneCore / cpuCount
                memory = fallback.residentBytes
            }

            // GPU: share of the GPU's time since the last refresh.
            var gpu: Double?
            if let gpuNanosByPID = gpuSample?.gpuNanosByPID {
                gpu = 0
                if let nanos = gpuNanosByPID[process.pid],
                   let before = previousGPU[process.pid], nanos >= before, elapsedNanos > 0 {
                    gpu = min(Double(nanos - before) / elapsedNanos * 100, 100)
                }
            }

            rows.append(ProcessRow(
                pid: process.pid,
                parentPID: process.parentPID,
                name: name.isEmpty ? "PID \(process.pid)" : name,
                user: userName(process.uid),
                path: process.path,
                isMine: process.uid == myUID,
                icon: app?.icon,
                ownerAppPID: owner(of: process),
                cpu: cpu.map { min($0, 100) },
                memory: memory,
                diskRate: diskRate,
                // Processes nettop doesn't list have no network activity.
                networkRate: network.map { $0[process.pid]?.total ?? 0 },
                gpu: gpu,
                startTime: process.usage?.startTime
            ))
        }

        previous = counters
        previousGPU = gpuSample?.gpuNanosByPID ?? [:]
        previousTime = now
        processes = rows
    }

    /// Some apps report invisible names (MediaRemoteUIService's is a lone
    /// left-to-right mark), which shows as a blank row. Strip invisible
    /// characters; nil means "use the program's file name instead".
    static func cleanName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let visible = raw.unicodeScalars.filter {
            $0.properties.generalCategory != .format && $0.properties.generalCategory != .control
        }
        let cleaned = String(String.UnicodeScalarView(visible)).trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Returns an error message, or nil on success.
    func end(_ row: ProcessRow, mode: EndMode) -> String? {
        guard row.canEnd, let expected = row.startTime else {
            return "\(row.name) belongs to macOS or another user and can't be ended from here."
        }
        // PIDs get reused: make sure this is still the process the user picked.
        guard ProcessSampler.resourceUsage(row.pid)?.ri_proc_start_abstime == expected else {
            return "\(row.name) has already exited."
        }

        if let app = NSRunningApplication(processIdentifier: row.pid) {
            let accepted = mode == .graceful ? app.terminate() : app.forceTerminate()
            return accepted ? nil : "macOS refused to quit \(row.name)."
        }
        let signal = mode == .graceful ? SIGTERM : SIGKILL
        if kill(row.pid, signal) == 0 {
            return nil
        }
        let reason = String(cString: strerror(errno))
        return "Couldn't end \(row.name) (PID \(row.pid)): \(reason)."
    }

    private func userName(_ uid: uid_t) -> String {
        if let cached = userNames[uid] { return cached }
        let name: String
        if let entry = getpwuid(uid), let raw = entry.pointee.pw_name {
            name = String(cString: raw)
        } else {
            name = String(uid)
        }
        userNames[uid] = name
        return name
    }
}
