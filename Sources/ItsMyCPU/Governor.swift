import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Injectable command and state seams

struct GovernorCommandResult: Sendable, Equatable {
    let status: Int32
    let stdout: String
    let stderr: String

    init(status: Int32, stdout: String = "", stderr: String = "") {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

protocol GovernorCommandRunning: Sendable {
    func run(_ executable: String, arguments: [String]) throws -> GovernorCommandResult
}

struct GovernorCommandLaunchError: Error, Sendable, LocalizedError {
    let executable: String
    let message: String

    var errorDescription: String { "Unable to launch \(executable): \(message)" }
}

private final class GovernorDataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Data()

    func append(_ data: Data) {
        lock.lock()
        value.append(data)
        lock.unlock()
    }

    func data() -> Data {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

struct SystemGovernorCommandRunner: GovernorCommandRunning {
    func run(_ executable: String, arguments: [String]) throws -> GovernorCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let outputPipe = Pipe()
        let errorPipe = Pipe()
        process.standardOutput = outputPipe
        process.standardError = errorPipe

        // A failed launch has no child to close the pipe writers.
        do {
            try process.run()
        } catch {
            throw GovernorCommandLaunchError(executable: executable, message: error.localizedDescription)
        }

        let output = GovernorDataBox()
        let error = GovernorDataBox()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            output.append(outputPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            error.append(errorPipe.fileHandleForReading.readDataToEndOfFile())
            group.leave()
        }

        process.waitUntilExit()
        group.wait()
        return GovernorCommandResult(
            status: process.terminationStatus,
            stdout: String(decoding: output.data(), as: UTF8.self),
            stderr: String(decoding: error.data(), as: UTF8.self)
        )
    }
}

struct GovernorPersistedState: Codable, Sendable, Equatable {
    var applied: Set<Identity> = []
    var disabled: Set<Service> = []
}

protocol GovernorStateStoring: Sendable {
    func load() -> GovernorPersistedState
    func save(_ state: GovernorPersistedState)
}

private final class UserDefaultsGovernorStateStore: GovernorStateStoring, @unchecked Sendable {
    private let defaults: UserDefaults
    private let key = "ItsMyCPU.Governor.State.v1"

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func load() -> GovernorPersistedState {
        guard let data = defaults.data(forKey: key) else { return GovernorPersistedState() }
        return (try? PropertyListDecoder().decode(GovernorPersistedState.self, from: data)) ?? GovernorPersistedState()
    }

    func save(_ state: GovernorPersistedState) {
        if let data = try? PropertyListEncoder().encode(state) {
            defaults.set(data, forKey: key)
        }
    }
}

// MARK: - Governor

actor Governor {
    private struct BusyPoint: Sendable {
        let at: Date
        let value: Double
    }

    private let commandRunner: any GovernorCommandRunning
    private let stateStore: any GovernorStateStoring
    private let currentChecker: @Sendable (Identity) -> Bool
    private let now: @Sendable () -> Date
    private let currentUID: UInt32

    private var state: GovernorPersistedState
    private var firstValidAt: Date?
    private var lastWindow: Int?
    private var busyPoints: [BusyPoint] = []
    private var autoActive = false
    private var cooldownUntil: Date?
    private var lastMode: Mode?
    private var failedUntil: [Identity: Date] = [:]
    private var restoreFailedUntil: [Identity: Date] = [:]
    private var pendingErrors: [String] = []

    init() {
        self.init(
            commandRunner: SystemGovernorCommandRunner(),
            stateStore: UserDefaultsGovernorStateStore(),
            currentChecker: { Sampler.isCurrent($0) },
            now: Date.init
        )
    }

    // Internal injection keeps tests hermetic and leaves the application API as init().
    init(
        commandRunner: any GovernorCommandRunning,
        stateStore: any GovernorStateStoring,
        currentChecker: @escaping @Sendable (Identity) -> Bool,
        now: @escaping @Sendable () -> Date = Date.init,
        currentUID: UInt32? = nil
    ) {
        self.commandRunner = commandRunner
        self.stateStore = stateStore
        self.currentChecker = currentChecker
        self.now = now
        self.currentUID = currentUID ?? Governor.readCurrentUID()
        self.state = stateStore.load()
    }

    func update(_ sample: Sample, settings: Settings) -> Report {
        let timestamp = now()
        var errors = pendingErrors
        pendingErrors.removeAll(keepingCapacity: true)

        if lastMode != settings.mode || lastWindow != settings.window {
            resetWindow()
            if lastMode != settings.mode { cooldownUntil = nil }
            lastMode = settings.mode
            lastWindow = settings.window
        }

        let average = updateRollingAverage(sample.busy, at: timestamp, window: settings.window)
        if settings.mode == .auto {
            updateAutoState(average: average, settings: settings, at: timestamp)
        }
        let active = !settings.paths.isEmpty && (settings.mode == .always || autoActive)
        let before = state
        errors += reconcile(rows: sample.rows, paths: active ? settings.paths : [],
                            cooldown: settings.cooldown, at: timestamp)
        if state != before { stateStore.save(state) }
        return Report(active: active, average: average, applied: state.applied,
                      disabled: state.disabled, errors: errors)
    }

    func restoreAll() -> Report {
        resetWindow()
        cooldownUntil = nil
        // Quit gets a final attempt even if a previous release failed recently.
        restoreFailedUntil.removeAll()
        let before = state
        let errors = reconcile(rows: [], paths: [], cooldown: 0, at: now())
        if state != before { stateStore.save(state) }
        return Report(active: false, average: nil, applied: state.applied,
                      disabled: state.disabled, errors: errors)
    }

    private func eligible(_ row: Row) -> Bool {
        row.eligible && !row.important && row.id.pid > 1 && row.id.uid == currentUID
    }

    func service(for row: Row) -> Service? {
        guard eligible(row), currentChecker(row.id) else { return nil }
        do {
            let listed = try commandRunner.run("/bin/launchctl", arguments: ["list"])
            var labels: [String] = []
            if listed.status == 0 {
                if let label = Self.label(for: row.id.pid, in: listed.stdout), Self.validLabel(label) {
                    labels.append(label)
                }
            } else {
                pendingErrors.append(commandFailure("launchctl list", listed))
            }

            // GUI-domain list output can omit jobs in the per-user domain.
            let executable = URL(fileURLWithPath: row.id.path).lastPathComponent
            if let fallback = Self.contactsLabels[executable] ?? Self.contactsLabels[row.name],
               !labels.contains(fallback) {
                labels.append(fallback)
            }
            for label in labels {
                let domains = label == "com.apple.contactsd" ? ["user", "gui"] : ["gui", "user"]
                for domain in domains {
                    let target = "\(domain)/\(currentUID)/\(label)"
                    let printed = try commandRunner.run("/bin/launchctl", arguments: ["print", target])
                    guard printed.status == 0, Self.pid(in: printed.stdout) == row.id.pid else { continue }
                    let path = Self.path(in: printed.stdout) ?? ""
                    guard Self.allowedService(label: label, plistPath: path) else { continue }
                    guard currentChecker(row.id) else { return nil }
                    return Service(target: target, path: path)
                }
            }
        } catch {
            pendingErrors.append(error.localizedDescription)
        }
        return nil
    }

    func setDisabled(_ disabled: Bool, service: Service) throws {
        guard Self.validTarget(service.target, uid: currentUID),
              let label = Self.label(in: service.target),
              Self.allowedService(label: label, plistPath: service.path) else {
            throw GovernorError.invalidService(service.target)
        }
        let operation = disabled ? "disable" : "enable"
        let result: GovernorCommandResult
        do {
            result = try commandRunner.run("/bin/launchctl", arguments: [operation, service.target])
        } catch {
            throw GovernorError.command(error.localizedDescription)
        }
        guard result.status == 0 else {
            throw GovernorError.command(commandFailure("launchctl \(operation) \(service.target)", result))
        }
        // The override belongs to the launch target, even if its plist moves.
        let before = state
        state.disabled = state.disabled.filter { $0.target != service.target }
        if disabled { state.disabled.insert(service) }
        if state != before { stateStore.save(state) }
    }

    // MARK: action internals

    private func reconcile(rows: [Row], paths: Set<String>, cooldown: Int, at timestamp: Date) -> [String] {
        var errors: [String] = []
        var candidates: Set<Identity> = []
        var excluded: Set<Identity> = []
        for row in rows where paths.contains(row.id.path) {
            if eligible(row) {
                candidates.insert(row.id)
            } else {
                excluded.insert(row.id)
            }
        }
        candidates.subtract(excluded)
        failedUntil = failedUntil.filter { candidates.contains($0.key) && $0.value > timestamp }

        for identity in state.applied {
            // A sample may omit a live process. Check its full identity even during backoff.
            guard identity.pid > 1, identity.uid == currentUID, currentChecker(identity) else {
                state.applied.remove(identity)
                restoreFailedUntil.removeValue(forKey: identity)
                candidates.remove(identity)
                continue
            }
            if paths.contains(identity.path), !excluded.contains(identity) {
                restoreFailedUntil.removeValue(forKey: identity)
                continue
            }
            if let until = restoreFailedUntil[identity], until > timestamp { continue }
            if let failure = taskPolicyFailure("-B", identity: identity) {
                errors.append(failure)
                restoreFailedUntil[identity] = timestamp.addingTimeInterval(5)
            } else {
                state.applied.remove(identity)
                restoreFailedUntil.removeValue(forKey: identity)
            }
        }

        for identity in candidates where !state.applied.contains(identity) {
            guard failedUntil[identity] == nil, currentChecker(identity) else { continue }
            if let failure = taskPolicyFailure("-b", identity: identity) {
                errors.append(failure)
                failedUntil[identity] = timestamp.addingTimeInterval(TimeInterval(max(1, cooldown)))
            } else {
                state.applied.insert(identity)
            }
        }
        return errors
    }

    private func taskPolicyFailure(_ flag: String, identity: Identity) -> String? {
        let arguments = [flag, "-p", String(identity.pid)]
        do {
            let result = try commandRunner.run("/usr/sbin/taskpolicy", arguments: arguments)
            return result.status == 0 ? nil : commandFailure("taskpolicy \(flag) -p \(identity.pid)", result)
        } catch {
            return error.localizedDescription
        }
    }

    private func resetWindow() {
        busyPoints.removeAll(keepingCapacity: true)
        firstValidAt = nil
        autoActive = false
    }

    private func updateRollingAverage(_ busy: Double?, at timestamp: Date, window: Int) -> Double? {
        guard let busy, busy.isFinite else {
            resetWindow()
            return nil
        }
        let seconds = TimeInterval(max(1, window))
        if let last = busyPoints.last {
            let gap = timestamp.timeIntervalSince(last.at)
            if gap < 0 || gap > max(5, seconds) { resetWindow() }
        }
        // Keep the start of continuous sampling independent of the rolling cutoff.
        if firstValidAt == nil { firstValidAt = timestamp }
        busyPoints.append(BusyPoint(at: timestamp, value: busy))
        busyPoints.removeAll { timestamp.timeIntervalSince($0.at) > seconds }
        return busyPoints.reduce(0) { $0 + $1.value } / Double(busyPoints.count)
    }

    private func updateAutoState(average: Double?, settings: Settings, at timestamp: Date) {
        guard let average, let firstValidAt,
              timestamp.timeIntervalSince(firstValidAt) >= TimeInterval(max(1, settings.window)) else { return }
        if autoActive {
            if average <= Double(settings.low) {
                autoActive = false
                cooldownUntil = timestamp.addingTimeInterval(TimeInterval(max(0, settings.cooldown)))
            }
        } else if average >= Double(settings.high),
                  cooldownUntil.map({ timestamp >= $0 }) ?? true {
            autoActive = true
            cooldownUntil = nil
        }
    }

    // MARK: launchctl parsing and validation

    private static func label(for pid: Int32, in output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 3, let listedPID = Int32(fields[0]), listedPID == pid else { continue }
            return String(fields[2])
        }
        return nil
    }

    private static func pid(in output: String) -> Int32? {
        var pid: Int32?
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard fields.first == "pid" else { continue }
            guard fields.count == 2, pid == nil, let value = Int32(fields[1]) else { return nil }
            pid = value
        }
        return pid
    }

    private static func path(in output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if fields.count == 2, fields[0] == "path" { return fields[1] }
        }
        return nil
    }

    private static func validLabel(_ label: String) -> Bool {
        !label.isEmpty && label.utf8.allSatisfy {
            ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) ||
            ($0 >= 97 && $0 <= 122) || $0 == 46 || $0 == 45 || $0 == 95
        }
    }

    private static func label(in target: String) -> String? {
        let fields = target.split(separator: "/")
        guard fields.count == 3 else { return nil }
        return String(fields[2])
    }

    private static func validTarget(_ target: String, uid: UInt32) -> Bool {
        let fields = target.split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == "gui" || fields[0] == "user",
              fields[1] == Substring(String(uid)), !fields[2].isEmpty else { return false }
        return validLabel(String(fields[2]))
    }

    private static let contactsLabels = [
        "contactsd": "com.apple.contactsd",
        "ContactsDonationAgent": "com.apple.contacts.donation-agent",
        "AddressBookSourceSync": "com.apple.AddressBook.SourceSync"
    ]

    private static func allowedService(label: String, plistPath: String) -> Bool {
        guard validLabel(label), !label.hasPrefix("system.") else { return false }
        if label.hasPrefix("com.apple.") {
            return contactsLabels.values.contains(label) ||
                ["com.apple.SafariBookmarksSyncAgent", "com.apple.AirPlayUIAgent"].contains(label)
        }
        if plistPath.isEmpty { return false }
        return plistPath.contains("/Library/LaunchAgents/")
    }

    private static func readCurrentUID() -> UInt32 {
        UInt32(getuid())
    }

    private func commandFailure(_ operation: String, _ result: GovernorCommandResult) -> String {
        let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if detail.isEmpty { return "\(operation) failed with exit status \(result.status)" }
        return "\(operation) failed with exit status \(result.status): \(detail)"
    }
}

enum GovernorError: Error, Sendable, LocalizedError, Equatable {
    case invalidService(String)
    case command(String)

    var errorDescription: String {
        switch self {
        case .invalidService(let target): return "Invalid launch service target: \(target)"
        case .command(let message): return message
        }
    }
}
