import Foundation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Actions and execution

struct AutomationActionRequest: Equatable, Sendable {
    let rule: AutomationRule
    let row: Row

    var identity: Identity { row.id }
    var action: AutomationAction { rule.action }
}

protocol RuleExecutor: Sendable {
    func execute(_ request: AutomationActionRequest) throws
}

enum AutomationExecutorError: Error, LocalizedError, Equatable, Sendable {
    case identityNoLongerCurrent
    case permissionDenied(String)
    case unsupported(String)
    case commandFailed(String)
    case systemError(String)

    var errorDescription: String? {
        switch self {
        case .identityNoLongerCurrent:
            return "The process identity changed before the automation action ran"
        case .permissionDenied(let message):
            return "Permission denied: \(message)"
        case .unsupported(let message):
            return "Unsupported automation action: \(message)"
        case .commandFailed(let message), .systemError(let message):
            return message
        }
    }
}

/// The production executor has no shell boundary. Commands receive argument arrays,
/// and termination uses the direct POSIX kill call so EPERM can be surfaced precisely.
struct SystemRuleExecutor: RuleExecutor {
    private let commandRunner: any GovernorCommandRunning
    private let currentUID: UInt32
    private let currentChecker: @Sendable (Identity) -> Bool
    private let terminate: @Sendable (Int32) -> Int32

    init(commandRunner: any GovernorCommandRunning = SystemGovernorCommandRunner(),
         currentUID: UInt32? = nil,
         currentChecker: @escaping @Sendable (Identity) -> Bool = { Sampler.isCurrent($0) },
         terminate: @escaping @Sendable (Int32) -> Int32 = { pid in
             #if canImport(Darwin) || canImport(Glibc)
             return kill(pid, SIGTERM)
             #else
             return -1
             #endif
         }) {
        self.commandRunner = commandRunner
        self.currentUID = currentUID ?? SystemRuleExecutor.readCurrentUID()
        self.currentChecker = currentChecker
        self.terminate = terminate
    }

    func execute(_ request: AutomationActionRequest) throws {
        guard currentChecker(request.row.id) else {
            throw AutomationExecutorError.identityNoLongerCurrent
        }
        switch request.rule.action {
        case .deprioritize:
            let result: GovernorCommandResult
            do {
                result = try commandRunner.run("/usr/sbin/taskpolicy", arguments: ["-b", "-p", String(request.row.id.pid)])
            } catch {
                throw AutomationExecutorError.systemError(error.localizedDescription)
            }
            guard result.status == 0 else {
                throw AutomationExecutorError.commandFailed(Self.commandFailure("taskpolicy -b -p \(request.row.id.pid)", result))
            }
        case .terminate:
            let status = terminate(request.row.id.pid)
            guard status == 0 else {
                let code = errno
                if code == EPERM {
                    throw AutomationExecutorError.permissionDenied("Unable to terminate process \(request.row.id.pid)")
                }
                throw AutomationExecutorError.systemError("Unable to terminate process \(request.row.id.pid) (errno \(code))")
            }
        case .restartLaunchd:
            guard let target = request.rule.launchdTarget, Self.validLaunchdTarget(target, uid: currentUID) else {
                throw AutomationExecutorError.unsupported("restartLaunchd requires a validated same-user launchd target")
            }
            let result: GovernorCommandResult
            do {
                result = try commandRunner.run("/bin/launchctl", arguments: ["kickstart", "-k", target])
            } catch {
                throw AutomationExecutorError.systemError(error.localizedDescription)
            }
            guard result.status == 0 else {
                throw AutomationExecutorError.commandFailed(Self.commandFailure("launchctl kickstart -k (target)", result))
            }
        }
    }

    static func validLaunchdTarget(_ target: String, uid: UInt32) -> Bool {
        let parts = target.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, (parts[0] == "gui" || parts[0] == "user"),
              parts[1] == Substring(String(uid)), !parts[2].isEmpty else { return false }
        // Labels are passed as one Process argument. Reject whitespace and shell syntax
        // even though no shell is used, keeping the target unambiguous for callers.
        return parts[2].allSatisfy { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_" }
    }

    private static func commandFailure(_ operation: String, _ result: GovernorCommandResult) -> String {
        let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return detail.isEmpty ? "\(operation) exited with status \(result.status)" : "\(operation) failed: \(detail)"
    }

    private static func readCurrentUID() -> UInt32 {
        #if canImport(Darwin) || canImport(Glibc)
        return UInt32(geteuid())
        #else
        return 0
        #endif
    }
}

// MARK: - Engine

enum AutomationRuleState: Equatable, Sendable {
    case inactive
    case sustaining(elapsed: TimeInterval)
    case coolingDown(remaining: TimeInterval)
    case ready
    case error(String)
}

struct AutomationActionRecord: Equatable, Sendable {
    let ruleID: UUID
    let identity: Identity
    let action: AutomationAction
}

struct AutomationReport: Sendable {
    var actions: [AutomationActionRecord] = []
    var errors: [String] = []
    var states: [UUID: AutomationRuleState] = [:]

    var acted: Bool { !actions.isEmpty }
}

/// Evaluates custom rules over stable process identities. The clock is monotonic by
/// default, while injection makes duration and cooldown tests deterministic.
final class AutomationEngine: @unchecked Sendable {
    private struct Key: Hashable {
        let ruleID: UUID
        let identity: Identity
    }

    private struct Runtime {
        var firstMatchingAt: TimeInterval
        var lastActionAt: TimeInterval?
        var retryAfter: TimeInterval?
        var lastError: String?
    }

    private let executor: any RuleExecutor
    private let currentChecker: @Sendable (Identity) -> Bool
    private let now: @Sendable () -> TimeInterval
    private var runtime: [Key: Runtime] = [:]

    init(executor: any RuleExecutor = SystemRuleExecutor(),
         currentChecker: @escaping @Sendable (Identity) -> Bool = { Sampler.isCurrent($0) },
         now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.executor = executor
        self.currentChecker = currentChecker
        self.now = now
    }

    /// Evaluate one process snapshot. A missing process ends its sustained condition,
    /// preventing a later process with a reused PID from inheriting any timer.
    @discardableResult
    func update(rows: [Row], rules: [AutomationRule]) -> AutomationReport {
        let timestamp = now()
        let activeRules = rules.filter { $0.enabled && !$0.executablePath.isEmpty }
        let activeIDs = Set(activeRules.map(\.id))
        runtime = runtime.filter { activeIDs.contains($0.key.ruleID) }
        var report = AutomationReport()
        var observed: Set<Key> = []

        for rule in activeRules {
            for row in rows where matches(rule, row: row) {
                let key = Key(ruleID: rule.id, identity: row.id)
                observed.insert(key)
                let condition = conditionHolds(rule, row: row)
                guard condition else {
                    runtime.removeValue(forKey: key)
                    report.states[rule.id] = .inactive
                    continue
                }

                var state = runtime[key] ?? Runtime(firstMatchingAt: timestamp, lastActionAt: nil, retryAfter: nil, lastError: nil)
                let elapsed = max(0, timestamp - state.firstMatchingAt)
                let sustained = elapsed >= max(0, rule.sustainedSeconds)
                guard sustained else {
                    runtime[key] = state
                    report.states[rule.id] = .sustaining(elapsed: elapsed)
                    continue
                }
                if let retryAfter = state.retryAfter, timestamp < retryAfter {
                    runtime[key] = state
                    report.states[rule.id] = .coolingDown(remaining: retryAfter - timestamp)
                    continue
                }
                if let lastActionAt = state.lastActionAt {
                    let cooldown = max(0, rule.cooldownSeconds)
                    if timestamp - lastActionAt < cooldown {
                        report.states[rule.id] = .coolingDown(remaining: cooldown - (timestamp - lastActionAt))
                        runtime[key] = state
                        continue
                    }
                }

                // This is deliberately immediately before executor invocation. The
                // executor repeats the check for the production path as defense in depth.
                guard currentChecker(row.id) else {
                    let message = "Automation \(rule.id) skipped because process identity is no longer current"
                    report.errors.append(message)
                    state.retryAfter = timestamp + retryDelay(for: rule)
                    state.lastError = message
                    runtime[key] = state
                    report.states[rule.id] = .error(message)
                    continue
                }
                do {
                    try executor.execute(AutomationActionRequest(rule: rule, row: row))
                    state.lastActionAt = timestamp
                    state.retryAfter = nil
                    state.lastError = nil
                    runtime[key] = state
                    report.actions.append(AutomationActionRecord(ruleID: rule.id, identity: row.id, action: rule.action))
                    report.states[rule.id] = rule.cooldownSeconds > 0 ? .coolingDown(remaining: rule.cooldownSeconds) : .ready
                } catch {
                    let message = "Automation \(rule.id) \(rule.action.rawValue) failed for \(row.id.path): \(error.localizedDescription)"
                    report.errors.append(message)
                    state.retryAfter = timestamp + retryDelay(for: rule)
                    state.lastError = message
                    runtime[key] = state
                    report.states[rule.id] = .error(message)
                }
            }
        }

        // A matching row that disappeared (or became non-matching) cannot carry a
        // duration forward. Keep only current observed conditions.
        runtime = runtime.filter { observed.contains($0.key) }
        return report
    }

    func reset() {
        runtime.removeAll(keepingCapacity: true)
    }

    private func matches(_ rule: AutomationRule, row: Row) -> Bool {
        row.id.path == rule.executablePath && (rule.processName == nil || rule.processName == row.name)
    }

    private func conditionHolds(_ rule: AutomationRule, row: Row) -> Bool {
        let value: Double?
        switch rule.metric {
        case .cpuPercent: value = row.cpu.isFinite ? row.cpu : nil
        case .residentBytes: value = row.residentBytes.map { Double($0) }
        }
        guard let value else { return false }
        switch rule.comparison {
        case .greater: return value > rule.normalizedThreshold
        case .less: return value < rule.normalizedThreshold
        }
    }

    private func retryDelay(for rule: AutomationRule) -> TimeInterval {
        max(1, rule.cooldownSeconds)
    }
}

// MARK: - Portable configuration

enum ConfigurationError: Error, LocalizedError, Equatable, Sendable {
    case unsupportedSchema(Int)
    case invalidConfiguration(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version): return "Unsupported ItsMyCPU configuration schema \(version)"
        case .invalidConfiguration(let message): return message
        }
    }
}

struct ConfigurationExportService: Sendable {
    static func export(settings: Settings, savedExecutablePaths: Set<String>? = nil,
                       automationRules: [AutomationRule]? = nil) throws -> Data {
        let configuration = AutomationConfiguration(
            settings: settings,
            savedExecutablePaths: savedExecutablePaths,
            automationRules: automationRules
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(configuration)
    }

    static func `import`(data: Data) throws -> AutomationConfiguration {
        let configuration: AutomationConfiguration
        do {
            configuration = try JSONDecoder().decode(AutomationConfiguration.self, from: data)
        } catch {
            throw ConfigurationError.invalidConfiguration(error.localizedDescription)
        }
        guard configuration.schemaVersion <= AutomationConfiguration.currentSchemaVersion,
              configuration.schemaVersion > 0 else {
            throw ConfigurationError.unsupportedSchema(configuration.schemaVersion)
        }
        return configuration
    }

    static func export(_ configuration: AutomationConfiguration) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(configuration)
    }

    static func load(_ data: Data) throws -> AutomationConfiguration { try `import`(data: data) }
}

typealias ConfigurationService = ConfigurationExportService

// Small aliases keep the seams discoverable to workers that do not need the concrete
// system executor.
typealias AutomationRuleExecutor = RuleExecutor
typealias ConfigurationImportExportService = ConfigurationExportService

extension AutomationEngine {
    @discardableResult
    func update(_ rows: [Row], rules: [AutomationRule]) -> AutomationReport {
        update(rows: rows, rules: rules)
    }

    @discardableResult
    func update(_ sample: Sample, rules: [AutomationRule]) -> AutomationReport {
        update(rows: sample.rows, rules: rules)
    }

    @discardableResult
    func evaluate(rows: [Row], rules: [AutomationRule]) -> AutomationReport {
        update(rows: rows, rules: rules)
    }
}

extension AutomationReport {
    var executed: [AutomationActionRecord] { actions }
}
