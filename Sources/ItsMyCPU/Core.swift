import Foundation
import Darwin

private enum SamplerError: Error, LocalizedError {
    case commandStart(String)
    case commandFailed(String)
    case malformedProcessOutput

    var errorDescription: String? {
        switch self {
        case .commandStart(let message): return message
        case .commandFailed(let message): return message
        case .malformedProcessOutput: return "The process table could not be parsed"
        }
    }
}

private struct CommandOutput {
    let status: Int32
    let text: String
}

private struct ParsedProcess {
    let pid: Int32
    let uid: UInt32
    let realUID: UInt32
    let parentPID: Int32
    let state: String
    let cpuTime: Double?
    let psCPU: Double
    let start: String
    let residentBytes: UInt64?
    var path: String

    var identity: Identity {
        Identity(pid: pid, uid: uid, start: start, path: path)
    }
}

private final class HostPort {
    let value: mach_port_t

    init() { value = mach_host_self() }

    deinit { mach_port_deallocate(mach_task_self_, value) }
}

private struct ProcessHistory {
    var lastCPUTime: Double?
    var lastTimestamp: TimeInterval
    var samples: [Double]
}

struct Sampler {
    private let hostPort: HostPort
    private var previousHostTicks: [UInt32]?
    private var previousHostTime: TimeInterval?
    private var processHistory: [Identity: ProcessHistory] = [:]
    // Samples arrive about every 2.5 seconds. Keep roughly a minute of history so
    // the Average column and its default sort do not reorder on every short burst.
    private let rollingWindow = 24

    init() { hostPort = HostPort() }

    mutating func read(includeProcesses: Bool) throws -> Sample {
        let busy = readHostBusy()
        guard includeProcesses else {
            return Sample(busy: busy, rows: [])
        }

        let output = try Self.run(
            "/bin/ps",
            ["-Aww", "-o", "pid=,uid=,ruid=,ppid=,nice=,state=,time=,pcpu=,lstart=,rss=,comm="],
            environment: ["LC_ALL": "C"]
        )
        guard output.status == 0 else {
            throw SamplerError.commandFailed("ps exited with status \(output.status)")
        }

        let parsed = output.text.split(whereSeparator: \.isNewline).compactMap { line -> ParsedProcess? in
            guard var process = Self.parseProcessLine(line) else { return nil }
            process.path = Self.executablePath(for: process.pid, fallback: process.path)
            return process
        }
        let ancestors = Self.ancestorPIDs(in: parsed)
        let now = ProcessInfo.processInfo.systemUptime
        let currentUID = UInt32(geteuid())
        let selfPID = Int32(getpid())
        var rows: [Row] = []
        rows.reserveCapacity(parsed.count)
        var seen: Set<Identity> = []

        for process in parsed {
            let identity = process.identity
            seen.insert(identity)
            let cpu = processCPU(process, now: now)
            let average = processAverage(identity: identity, cpu: cpu, cpuTime: process.cpuTime, now: now)
            let baseName = URL(fileURLWithPath: process.path).lastPathComponent
            let name = baseName.isEmpty ? process.path : baseName
            let system = process.uid != currentUID || Self.isMacOSSystemPath(process.path)
            let important = Self.isImportant(
                name: name,
                path: process.path,
                pid: process.pid,
                selfPID: selfPID,
                ancestors: ancestors,
                uid: process.uid,
                currentUID: currentUID
            )
            let eligible = Self.isEligible(
                process: process,
                name: name,
                important: important,
                currentUID: currentUID,
                selfPID: selfPID,
                ancestors: ancestors
            )
            rows.append(Row(
                id: identity,
                name: name,
                cpu: cpu,
                average: average,
                system: system,
                important: important,
                summary: Self.summary(for: name, path: process.path),
                eligible: eligible,
                residentBytes: process.residentBytes
            ))
        }

        processHistory = processHistory.filter { seen.contains($0.key) }
        rows.sort {
            if $0.cpu != $1.cpu { return $0.cpu > $1.cpu }
            if $0.name != $1.name { return $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            return $0.id.pid < $1.id.pid
        }
        return Sample(busy: busy, rows: rows)
    }

    static func isCurrent(_ identity: Identity) -> Bool {
        guard identity.pid > 1, !identity.path.isEmpty, !identity.start.isEmpty else { return false }
        guard let output = try? run(
            "/bin/ps",
            ["-p", String(identity.pid), "-o", "pid=,uid=,ruid=,lstart=,comm="],
            environment: ["LC_ALL": "C"]
        ), output.status == 0 else { return false }
        guard let line = output.text.split(whereSeparator: \.isNewline).first else { return false }
        let fields = line.split(maxSplits: 8, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard fields.count >= 9,
              let pid = Int32(fields[0]),
              let uid = UInt32(fields[1]),
              let realUID = UInt32(fields[2]) else { return false }
        let start = fields[3...7].joined(separator: " ")
        let path = fields[8...].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard pid == identity.pid, uid == identity.uid, realUID == identity.uid else { return false }
        let resolvedPath = executablePath(for: pid, fallback: path)
        return start == identity.start && resolvedPath == identity.path
    }

    private mutating func readHostBusy() -> Double? {
        let now = ProcessInfo.processInfo.systemUptime
        var info = host_cpu_load_info_data_t()
        let hostTickCount = MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size
        var count = mach_msg_type_number_t(hostTickCount)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                host_statistics(hostPort.value, HOST_CPU_LOAD_INFO, rebound, &count)
            }
        }
        guard result == KERN_SUCCESS, count >= mach_msg_type_number_t(hostTickCount) else {
            previousHostTicks = nil
            previousHostTime = nil
            return nil
        }
        let ticks = withUnsafeBytes(of: info.cpu_ticks) { raw -> [UInt32] in
            raw.bindMemory(to: natural_t.self).map { UInt32(truncatingIfNeeded: $0) }
        }
        guard ticks.count >= 4 else {
            previousHostTicks = nil
            previousHostTime = nil
            return nil
        }
        defer {
            previousHostTicks = Array(ticks.prefix(4))
            previousHostTime = now
        }
        guard let oldTicks = previousHostTicks, let oldTime = previousHostTime else { return nil }
        let elapsed = now - oldTime
        guard elapsed > 0, elapsed <= 10 else { return nil }
        guard let busy = Self.busyPercentage(currentTicks: ticks, previousTicks: oldTicks) else { return nil }
        return busy
    }

    /// Converts the four Mach CPU counters into a busy percentage.
    /// Mach exposes these counters as wrapping UInt32 values on macOS.
    static func busyPercentage(currentTicks: [UInt32], previousTicks: [UInt32]) -> Double? {
        let requiredCount = max(Int(CPU_STATE_NICE), Int(CPU_STATE_IDLE)) + 1
        guard currentTicks.count >= requiredCount, previousTicks.count >= requiredCount else { return nil }

        let deltas = zip(currentTicks, previousTicks).prefix(requiredCount).map { current, previous in
            UInt64(current &- previous)
        }
        let userTicks = deltas[Int(CPU_STATE_USER)]
        let systemTicks = deltas[Int(CPU_STATE_SYSTEM)]
        let idleTicks = deltas[Int(CPU_STATE_IDLE)]
        let niceTicks = deltas[Int(CPU_STATE_NICE)]
        let busyTicks = userTicks &+ systemTicks &+ niceTicks
        let totalTicks = busyTicks &+ idleTicks
        guard totalTicks > 0 else { return nil }
        return min(100.0, max(0.0, 100.0 * Double(busyTicks) / Double(totalTicks)))
    }

    private mutating func processCPU(_ process: ParsedProcess, now: TimeInterval) -> Double {
        let identity = process.identity
        guard let currentTime = process.cpuTime else {
            return max(0, process.psCPU)
        }
        guard let old = processHistory[identity],
              let oldCPUTime = old.lastCPUTime,
              now > old.lastTimestamp,
              currentTime >= oldCPUTime else {
            return max(0, process.psCPU)
        }
        let elapsed = now - old.lastTimestamp
        guard elapsed > 0, elapsed <= 10 else { return max(0, process.psCPU) }
        return max(0, (currentTime - oldCPUTime) / elapsed * 100.0)
    }

    private mutating func processAverage(identity: Identity, cpu: Double, cpuTime: Double?, now: TimeInterval) -> Double {
        var history = processHistory[identity] ?? ProcessHistory(lastCPUTime: nil, lastTimestamp: 0, samples: [])
        history.samples.append(cpu)
        if history.samples.count > rollingWindow {
            history.samples.removeFirst(history.samples.count - rollingWindow)
        }
        history.lastCPUTime = cpuTime
        history.lastTimestamp = now
        processHistory[identity] = history
        return history.samples.reduce(0, +) / Double(history.samples.count)
    }

    private static func executablePath(for pid: Int32, fallback: String) -> String {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return fallback }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return path.hasPrefix("/") ? path : fallback
    }

    private static func parseProcessLine(_ line: Substring) -> ParsedProcess? {
        let fields = line.split(maxSplits: 14, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard fields.count >= 15,
              let pid = Int32(fields[0]),
              let uid = UInt32(fields[1]),
              let realUID = UInt32(fields[2]),
              let parentPID = Int32(fields[3]) else { return nil }
        let start = fields[8...12].joined(separator: " ")
        let residentBytes = UInt64(fields[13]).map { $0 * 1024 }
        let path = fields[14].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return nil }
        return ParsedProcess(
            pid: pid,
            uid: uid,
            realUID: realUID,
            parentPID: parentPID,
            state: String(fields[5]),
            cpuTime: parseCPUTime(String(fields[6])),
            psCPU: Double(fields[7].replacingOccurrences(of: ",", with: ".")) ?? 0,
            start: start,
            residentBytes: residentBytes,
            path: path
        )
    }

    private static func parseCPUTime(_ token: String) -> Double? {
        var value = token
        var days = 0.0
        if let dash = value.firstIndex(of: "-") {
            days = Double(value[..<dash]) ?? 0
            value = String(value[value.index(after: dash)...])
        }
        let parts = value.split(separator: ":")
        guard !parts.isEmpty else { return nil }
        let numbers = parts.map { Double($0) }
        guard numbers.allSatisfy({ $0 != nil }) else { return nil }
        let seconds: Double
        switch numbers.count {
        case 3:
            seconds = numbers[0]! * 3600 + numbers[1]! * 60 + numbers[2]!
        case 2:
            seconds = numbers[0]! * 60 + numbers[1]!
        case 1:
            seconds = numbers[0]!
        default:
            return nil
        }
        return days * 86400 + seconds
    }

    private static func ancestorPIDs(in processes: [ParsedProcess]) -> Set<Int32> {
        let byPID = Dictionary(uniqueKeysWithValues: processes.map { ($0.pid, $0.parentPID) })
        let selfPID = Int32(getpid())
        var result: Set<Int32> = [selfPID]
        var cursor = selfPID
        for _ in 0..<64 {
            guard let parent = byPID[cursor], parent > 0, parent != cursor else { break }
            if !result.insert(parent).inserted { break }
            cursor = parent
        }
        return result
    }

    private static let safeSameUserServiceNames: Set<String> = [
        "contactsd", "contactsdonationagent", "AddressBookSourceSync", "widgetservice", "WidgetKit",
        "WidgetRenderer_Activities", "photolibraryd", "corespotlightd", "mdworker", "mdworker_shared",
        "suggestd", "cloudd", "bird", "accountsd", "sharedfilelistd", "pbs", "lsd", "cfprefsd",
        "distnoted", "notificationd", "usernoted", "nsurlsessiond", "iconservicesagent", "knowledge-agent"
    ]

    private static let protectedNames: Set<String> = [
        "kernel_task", "launchd", "loginwindow", "WindowServer", "fseventsd", "Dock", "Finder",
        "SystemUIServer", "securityd", "trustd", "syspolicyd", "amfid", "taskgated", "installd",
        "runningboardd", "notifyd", "coreaudiod", "airportd", "networkd", "bluetoothd",
        "opendirectoryd", "diskarbitrationd", "mds", "coreservicesd"
    ]

    static func isMacOSSystemPath(_ path: String) -> Bool {
        path.hasPrefix("/System/") || path.hasPrefix("/usr/libexec/")
    }

    static func isImportant(name: String, path: String, pid: Int32, selfPID: Int32, ancestors: Set<Int32>, uid: UInt32, currentUID: UInt32) -> Bool {
        if pid == selfPID || ancestors.contains(pid) { return true }
        if protectedNames.contains(name) { return true }
        if pid == 1 { return true }
        if uid == currentUID && safeSameUserServiceNames.contains(name) { return false }
        return false
    }

    private static func isEligible(process: ParsedProcess, name: String, important: Bool, currentUID: UInt32, selfPID: Int32, ancestors: Set<Int32>) -> Bool {
        guard process.pid > 1, process.pid != selfPID, !ancestors.contains(process.pid), process.uid == currentUID, process.realUID == currentUID else { return false }
        guard !important, !process.state.hasPrefix("Z"), process.path.hasPrefix("/") else { return false }
        return true
    }

    private static let summaries: [String: String] = [
            "contactsd": "Contacts and address book background service",
            "contactsdonationagent": "Contacts data donation and indexing service",
            "AddressBookSourceSync": "Contacts and address book synchronization service",
            "widgetservice": "Widget hosting and refresh service",
            "WidgetKit": "Widget hosting and refresh service",
            "WidgetRenderer_Activities": "Activity widget rendering service",
            "photolibraryd": "Photo library indexing and synchronization service",
            "corespotlightd": "Spotlight indexing coordination service",
            "mdworker_shared": "Spotlight metadata worker",
            "suggestd": "On-device suggestions and prediction service",
            "cloudd": "Cloud document synchronization service",
            "bird": "Cloud document synchronization service",
            "accountsd": "Internet account coordination service",
            "sharedfilelistd": "Recent items and shared file list service",
            "pbs": "Pasteboard service",
            "lsd": "Launch Services database service",
            "NotificationCenter": "Notification and widget presentation service",
            "cfprefsd": "User and system preferences service",
            "distnoted": "Distributed notification service",
            "trustd": "Certificate trust evaluation service",
            "nsurlsessiond": "Background network transfer service",
            "coreservicesd": "Core Services coordination daemon",
            "coreaudiod": "Core Audio device and routing service",
            "WindowServer": "Window and display compositor",
            "fseventsd": "Filesystem events journal service",
            "launchd": "System and user service supervisor",
            "Dock": "Dock, Spaces, and Mission Control service",
            "Finder": "Desktop and file browsing service",
            "SystemUIServer": "System menu bar and status items service",
            "mds": "Spotlight metadata indexing service",
            "mdworker": "Spotlight metadata worker",
            "runningboardd": "Application lifecycle and resource service",
            "bluetoothd": "Bluetooth device and radio service",
            "airportd": "Wi-Fi networking service",
            "networkd": "Network configuration service",
            "opendirectoryd": "Directory services daemon",
            "diskarbitrationd": "Disk discovery and mount service",
            "securityd": "Security and keychain service",
            "syspolicyd": "System policy and code-signing service"
        ]

    static func summary(for name: String, path: String) -> String {
        if let description = summaries[name] { return description }
        if isMacOSSystemPath(path) { return "macOS system process (\(name))" }
        return "Application process (\(name))"
    }

    private static func run(_ executable: String, _ arguments: [String], environment additions: [String: String] = [:]) throws -> CommandOutput {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        var environment = ProcessInfo.processInfo.environment
        for (key, value) in additions { environment[key] = value }
        process.environment = environment
        do {
            try process.run()
        } catch {
            throw SamplerError.commandStart("Unable to start \(executable): \(error.localizedDescription)")
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return CommandOutput(status: process.terminationStatus, text: String(decoding: data, as: UTF8.self))
    }
}
