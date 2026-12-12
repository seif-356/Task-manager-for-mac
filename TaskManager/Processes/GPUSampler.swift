import Foundation
import IOKit

/// Per-process GPU time from the IORegistry. Needs no admin rights.
///
/// Each GPU client (one per process that uses Metal) is a child of the
/// `IOAccelerator` service. Its `IOUserClientCreator` property reads
/// "pid 409, WindowServer" and its `AppUsage` array holds
/// `accumulatedGPUTime` in nanoseconds. The accelerator's own
/// `PerformanceStatistics` holds the overall "Device Utilization %".
enum GPUSampler {
    struct Snapshot {
        /// Total GPU time per process so far, in nanoseconds. Nil when the GPU
        /// driver doesn't record per-process time (e.g. some Intel Macs).
        let gpuNanosByPID: [pid_t: UInt64]?
        /// Whole-GPU busy percentage (what Activity Monitor's GPU History shows).
        let deviceUtilization: Double?
    }

    /// Nil when the GPU can't be read at all (unknown, not zero).
    static func sample() -> Snapshot? {
        var services: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &services) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(services) }

        var gpuNanosByPID: [pid_t: UInt64] = [:]
        var utilization: Double?
        var foundAccelerator = false
        var foundCounters = false

        while case let service = IOIteratorNext(services), service != 0 {
            defer { IOObjectRelease(service) }
            foundAccelerator = true

            if let stats = property(service, "PerformanceStatistics") as? [String: Any],
               let value = stats["Device Utilization %"] as? NSNumber {
                utilization = max(utilization ?? 0, value.doubleValue)
            }

            var clients: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(service, kIOServicePlane, &clients) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(clients) }

            while case let client = IOIteratorNext(clients), client != 0 {
                defer { IOObjectRelease(client) }
                guard let creator = property(client, "IOUserClientCreator") as? String,
                      let pid = pidFromCreator(creator),
                      let usage = property(client, "AppUsage") as? [[String: Any]] else { continue }
                foundCounters = true
                let nanos = usage.reduce(UInt64(0)) { total, entry in
                    total &+ ((entry["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0)
                }
                gpuNanosByPID[pid, default: 0] &+= nanos
            }
        }

        guard foundAccelerator else { return nil }
        return Snapshot(gpuNanosByPID: foundCounters ? gpuNanosByPID : nil, deviceUtilization: utilization)
    }

    /// Just the whole-GPU busy percentage (cheaper than `sample()`).
    static func deviceUtilization() -> Double? {
        var services: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &services) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(services) }
        var utilization: Double?
        while case let service = IOIteratorNext(services), service != 0 {
            defer { IOObjectRelease(service) }
            if let stats = property(service, "PerformanceStatistics") as? [String: Any],
               let value = stats["Device Utilization %"] as? NSNumber {
                utilization = max(utilization ?? 0, value.doubleValue)
            }
        }
        return utilization
    }

    /// Number of GPU cores (e.g. 10 on an M5), if the GPU reports it.
    static func coreCount() -> Int? {
        var services: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &services) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(services) }
        while case let service = IOIteratorNext(services), service != 0 {
            defer { IOObjectRelease(service) }
            if let cores = property(service, "gpu-core-count") as? NSNumber {
                return cores.intValue
            }
        }
        return nil
    }

    /// "pid 409, WindowServer" -> 409
    static func pidFromCreator(_ creator: String) -> pid_t? {
        guard creator.hasPrefix("pid ") else { return nil }
        return pid_t(creator.dropFirst(4).prefix(while: { $0.isNumber }))
    }

    private static func property(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }
}
