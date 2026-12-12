import AppKit
import Darwin
import Foundation
import Observation
import Security

struct StartupItem: Identifiable {
    enum Kind: String {
        case userAgent = "Agent (you)"
        case allUsersAgent = "Agent (all users)"
        case systemDaemon = "System daemon"
    }

    enum KeepAlive {
        case no
        case always
        /// A dictionary of conditions (network up, path exists, ...): runs only when they hold.
        case conditional
    }

    let plistPath: String
    let label: String
    let program: String?
    let kind: Kind
    /// False when the plist couldn't be read or parsed; such rows can't be toggled.
    let isReadable: Bool
    let runAtLoad: Bool
    let keepAlive: KeepAlive
    /// Timer or file triggers, e.g. "Every 15 min", "On schedule", "On file change".
    let otherTrigger: String?
    let disabledInPlist: Bool
    /// launchd's own enable/disable override, which wins over the plist's `Disabled` key.
    let overrideDisabled: Bool?
    /// PID if launchd reports it running in your login session.
    let pid: Int?
    /// The app that installed this item, when it can be worked out.
    let ownerAppName: String?
    let ownerAppPath: String?
    /// Who signed the program, e.g. "Adobe Inc.", "Apple", "Not signed".
    let publisher: String?
    /// The program it launches no longer exists (usually left over from an uninstalled app).
    let isProgramMissing: Bool

    /// Defines no program at all, so launchd can't run it.
    var hasNoProgram: Bool { isReadable && program == nil }
    /// Left over or invalid: launching it can't work.
    var isBroken: Bool { isProgramMissing || hasNoProgram }

    var id: String { plistPath }
    var isEnabled: Bool { !(overrideDisabled ?? disabledInPlist) }
    /// Daemons live in the system domain and need admin rights to change.
    var canToggle: Bool { isReadable && kind != .systemDaemon }

    var statusText: String {
        guard isReadable else { return "Unreadable" }
        if isProgramMissing { return isEnabled ? "Program missing" : "Missing, disabled" }
        if hasNoProgram { return isEnabled ? "No program" : "No program, disabled" }
        return isEnabled ? "Enabled" : "Disabled"
    }
    var ownerAppText: String { ownerAppName ?? "—" }
    var publisherText: String { publisher ?? "—" }
    var programText: String { program ?? "—" }

    var startsText: String {
        guard isReadable else { return "—" }
        if runAtLoad || keepAlive == .always {
            let start = kind == .systemDaemon ? "At boot" : "At login"
            // e.g. "At login, every 1 h"
            guard let otherTrigger else { return start }
            return start + ", " + otherTrigger.prefix(1).lowercased() + otherTrigger.dropFirst()
        }
        if let otherTrigger { return otherTrigger }
        return keepAlive == .conditional ? "On condition" : "On demand"
    }

    var runningText: String {
        if kind == .systemDaemon { return "Unknown" }
        return pid.map { "PID \($0)" } ?? "No"
    }
}

/// Reads launchd job definitions from the standard folders (not /System, which is Apple's).
enum StartupScanner {
    struct Result {
        let items: [StartupItem]
        /// Problems that make the list incomplete or its status unreliable.
        let warnings: [String]
    }

    static func scan() -> Result {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let sources: [(directory: String, kind: StartupItem.Kind)] = [
            ("\(home)/Library/LaunchAgents", .userAgent),
            ("/Library/LaunchAgents", .allUsersAgent),
            ("/Library/LaunchDaemons", .systemDaemon),
        ]

        var warnings: [String] = []
        let userOverrides = disabledOverrides(domain: "gui/\(getuid())")
        let systemOverrides = disabledOverrides(domain: "system")
        let running = runningJobs()
        if userOverrides == nil {
            warnings.append("Couldn't read which agents are disabled, so their Status may be wrong.")
        }
        if systemOverrides == nil {
            warnings.append("Couldn't read which daemons are disabled, so their Status may be wrong.")
        }
        if running == nil {
            warnings.append("Couldn't read which agents are running.")
        }

        var items: [StartupItem] = []
        var unreadable = 0
        var publishers: [String: String] = [:] // Programs are often shared between items.
        for source in sources {
            let files: [String]
            do {
                files = try FileManager.default.contentsOfDirectory(atPath: source.directory)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                continue // Folder doesn't exist on this Mac: nothing to list.
            } catch {
                warnings.append("Couldn't read \(source.directory): \(error.localizedDescription)")
                continue
            }

            for file in files where file.hasSuffix(".plist") {
                let path = (source.directory as NSString).appendingPathComponent(file)
                let plist = readPlist(path)
                if plist == nil { unreadable += 1 }
                let values = plist ?? [:]
                let label = values["Label"] as? String ?? (file as NSString).deletingPathExtension
                // BundleProgram is relative to the owning app bundle, so it isn't checked for existence.
                let program = values["Program"] as? String
                    ?? (values["ProgramArguments"] as? [String])?.first
                    ?? values["BundleProgram"] as? String
                let keepAlive: StartupItem.KeepAlive
                if let flag = values["KeepAlive"] as? Bool {
                    keepAlive = flag ? .always : .no
                } else if values["KeepAlive"] is [String: Any] {
                    keepAlive = .conditional
                } else {
                    keepAlive = .no
                }
                let isDaemon = source.kind == .systemDaemon
                let otherTrigger = Self.otherTrigger(values)
                let isProgramMissing = program.map { $0.hasPrefix("/") && !FileManager.default.fileExists(atPath: $0) } ?? false
                let owner = Self.ownerApp(program: program, values: values)
                var publisher: String?
                if let program, program.hasPrefix("/"), !isProgramMissing {
                    publisher = publishers[program] ?? Self.publisher(of: program)
                    publishers[program] = publisher
                }

                items.append(StartupItem(
                    plistPath: path,
                    label: label,
                    program: program,
                    kind: source.kind,
                    isReadable: plist != nil,
                    runAtLoad: values["RunAtLoad"] as? Bool ?? false,
                    keepAlive: keepAlive,
                    otherTrigger: otherTrigger,
                    disabledInPlist: values["Disabled"] as? Bool ?? false,
                    overrideDisabled: isDaemon ? systemOverrides?[label] : userOverrides?[label],
                    pid: isDaemon ? nil : running?[label],
                    ownerAppName: owner?.name,
                    ownerAppPath: owner?.path,
                    publisher: publisher,
                    isProgramMissing: isProgramMissing
                ))
            }
        }
        let broken = items.filter { $0.isBroken && $0.isEnabled }.count
        if broken > 0 {
            warnings.append("\(broken) item(s) are broken: their program is missing or not defined, usually left over from an uninstalled app. They can be disabled.")
        }
        if unreadable > 0 {
            warnings.append("\(unreadable) startup file(s) couldn't be read and are marked Unreadable.")
        }
        return Result(items: items, warnings: warnings)
    }

    /// Persistently enables/disables an agent for the current user. Takes effect at next login.
    /// Returns an error message, or nil on success.
    static func setEnabled(_ enabled: Bool, label: String) -> String? {
        let target = "gui/\(getuid())/\(label)"
        let result = Shell.run("/bin/launchctl", [enabled ? "enable" : "disable", target])
        if result.status == 0 { return nil }
        let message = result.error.isEmpty ? result.output : result.error
        return message.isEmpty ? "launchctl exited with status \(result.status)." : message
    }

    /// The app an item belongs to: the one it names in AssociatedBundleIdentifiers
    /// (macOS 13+), or the app bundle its program lives in.
    static func ownerApp(program: String?, values: [String: Any]) -> (name: String, path: String)? {
        var bundleIDs: [String] = []
        if let one = values["AssociatedBundleIdentifiers"] as? String {
            bundleIDs = [one]
        } else if let many = values["AssociatedBundleIdentifiers"] as? [String] {
            bundleIDs = many
        }
        for bundleID in bundleIDs {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
                return (url.deletingPathExtension().lastPathComponent, url.path)
            }
        }
        // ".../Foo.app/Contents/..." -> the outermost app bundle.
        if let program, let range = program.range(of: ".app/") {
            let appPath = String(program[..<range.lowerBound]) + ".app"
            if FileManager.default.fileExists(atPath: appPath) {
                return (URL(fileURLWithPath: appPath).deletingPathExtension().lastPathComponent, appPath)
            }
        }
        return nil
    }

    /// The signer of a program, from its code signature, like the Publisher
    /// column on Windows: "Developer ID Application: Adobe Inc. (JQ525L2MZD)"
    /// becomes "Adobe Inc.".
    static func publisher(of path: String) -> String {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return "Unknown" }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)), &info) == errSecSuccess,
              let details = info as? [String: Any] else { return "Unknown" }
        guard let certificates = details[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first,
              let summary = SecCertificateCopySubjectSummary(leaf) as String? else { return "Not signed" }
        return cleanPublisher(summary)
    }

    static func cleanPublisher(_ summary: String) -> String {
        switch summary {
        case "Software Signing": return "Apple"
        case "Apple Mac OS Application Signing": return "Mac App Store"
        default: break
        }
        var name = summary
        for prefix in ["Developer ID Application: ", "Apple Development: ", "Apple Distribution: ", "Mac Developer: "]
        where name.hasPrefix(prefix) {
            name.removeFirst(prefix.count)
        }
        // Drop the team ID: "Adobe Inc. (JQ525L2MZD)" -> "Adobe Inc."
        if name.hasSuffix(")"), let open = name.range(of: " (", options: .backwards) {
            name = String(name[..<open.lowerBound])
        }
        return name
    }

    /// Launches that aren't at login: on a timer, on a calendar schedule, or
    /// when watched files change.
    static func otherTrigger(_ values: [String: Any]) -> String? {
        if let seconds = (values["StartInterval"] as? NSNumber)?.intValue, seconds > 0 {
            if seconds % 3600 == 0 { return "Every \(seconds / 3600) h" }
            if seconds % 60 == 0 { return "Every \(seconds / 60) min" }
            return "Every \(seconds) s"
        }
        if values["StartCalendarInterval"] != nil { return "On schedule" }
        if values["WatchPaths"] != nil || values["QueueDirectories"] != nil { return "On file change" }
        return nil
    }

    private static func readPlist(_ path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }

    /// Parses `launchctl print-disabled <domain>` lines like `"com.example.agent" => disabled`.
    /// Nil if launchctl failed (as opposed to an empty list).
    private static func disabledOverrides(domain: String) -> [String: Bool]? {
        let result = Shell.run("/bin/launchctl", ["print-disabled", domain])
        guard result.status == 0 else { return nil }

        var overrides: [String: Bool] = [:]
        for line in result.output.split(separator: "\n") {
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("\""), let arrow = text.range(of: "\" => ") else { continue }
            let label = String(text[text.index(after: text.startIndex)..<arrow.lowerBound])
            switch String(text[arrow.upperBound...]) {
            case "disabled", "true": overrides[label] = true
            case "enabled", "false": overrides[label] = false
            default: break
            }
        }
        return overrides
    }

    /// Parses `launchctl list` (PID, status, label) for the current user's session.
    /// Nil if launchctl failed (as opposed to nothing running).
    private static func runningJobs() -> [String: Int]? {
        let result = Shell.run("/bin/launchctl", ["list"])
        guard result.status == 0 else { return nil }

        var jobs: [String: Int] = [:]
        for line in result.output.split(separator: "\n").dropFirst() {
            let columns = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard columns.count >= 3, let pid = Int(columns[0]) else { continue }
            jobs[String(columns[2])] = pid
        }
        return jobs
    }
}

@MainActor
@Observable
final class StartupStore {
    private(set) var items: [StartupItem] = []
    private(set) var warnings: [String] = []
    /// Icons of the apps that own items, by app path.
    private(set) var appIcons: [String: NSImage] = [:]
    private(set) var isLoading = false
    var errorMessage: String?

    /// Set when a reload is requested while a scan is already running,
    /// so the in-flight (possibly stale) scan is followed by a fresh one.
    @ObservationIgnored private var reloadRequested = false

    func reload() {
        guard !isLoading else {
            reloadRequested = true
            return
        }
        isLoading = true
        Task {
            repeat {
                self.reloadRequested = false
                let result = await Task.detached(priority: .userInitiated) {
                    StartupScanner.scan()
                }.value
                self.items = result.items
                self.warnings = result.warnings
                for path in Set(result.items.compactMap(\.ownerAppPath)) where self.appIcons[path] == nil {
                    self.appIcons[path] = NSWorkspace.shared.icon(forFile: path)
                }
            } while self.reloadRequested
            self.isLoading = false
        }
    }

    func setEnabled(_ enabled: Bool, for item: StartupItem) {
        guard item.canToggle else { return }
        let label = item.label
        Task {
            let error = await Task.detached(priority: .userInitiated) {
                StartupScanner.setEnabled(enabled, label: label)
            }.value
            if let error {
                self.errorMessage = "Couldn't change \(label): \(error)"
            }
            self.reload()
        }
    }
}
