import Foundation

struct Identity: Hashable, Codable, Sendable {
    let pid: Int32
    let uid: UInt32
    let start: String
    let path: String
}

struct Row: Identifiable, Equatable, Sendable {
    let id: Identity
    let name: String
    let cpu: Double
    let average: Double
    let system: Bool
    let important: Bool
    let summary: String
    let eligible: Bool
    /// Resident memory in bytes when the sampler can provide it.
    let residentBytes: UInt64?

    init(id: Identity, name: String, cpu: Double, average: Double, system: Bool,
         important: Bool, summary: String, eligible: Bool, residentBytes: UInt64? = nil) {
        self.id = id
        self.name = name
        self.cpu = cpu
        self.average = average
        self.system = system
        self.important = important
        self.summary = summary
        self.eligible = eligible
        self.residentBytes = residentBytes
    }
}

struct Sample: Sendable {
    let busy: Double?
    let rows: [Row]
}

enum Mode: String, CaseIterable, Codable, Sendable {
    case off = "Off", always = "Always", auto = "Auto"
}

struct Settings: Codable, Equatable, Sendable {
    var mode = Mode.off
    var high = 95
    var low = 30
    var window = 30
    var cooldown = 30
    var paths: Set<String> = []
    /// Custom automation is opt-in. This collection is intentionally empty by default.
    var automationRules: [AutomationRule] = []

    private enum CodingKeys: String, CodingKey { case mode, high, low, window, cooldown, paths, automationRules }

    init(mode: Mode = .off, high: Int = 95, low: Int = 30, window: Int = 30,
         cooldown: Int = 30, paths: Set<String> = [], automationRules: [AutomationRule] = []) {
        self.mode = mode
        self.high = high
        self.low = low
        self.window = window
        self.cooldown = cooldown
        self.paths = paths
        self.automationRules = automationRules
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        mode = try values.decodeIfPresent(Mode.self, forKey: .mode) ?? .off
        high = try values.decodeIfPresent(Int.self, forKey: .high) ?? 95
        low = try values.decodeIfPresent(Int.self, forKey: .low) ?? 30
        window = try values.decodeIfPresent(Int.self, forKey: .window) ?? 30
        cooldown = try values.decodeIfPresent(Int.self, forKey: .cooldown) ?? 30
        paths = try values.decodeIfPresent(Set<String>.self, forKey: .paths) ?? []
        automationRules = try values.decodeIfPresent([AutomationRule].self, forKey: .automationRules) ?? []
    }
}

struct Service: Hashable, Codable, Sendable {
    let target: String
    let path: String
}

struct Report: Sendable {
    var active = false
    var average: Double?
    var applied: Set<Identity> = []
    var disabled: Set<Service> = []
    var errors: [String] = []
}

// MARK: - Custom automation rules

enum AutomationMetric: String, Codable, CaseIterable, Sendable {
    case cpuPercent
    case residentBytes
}

enum AutomationComparison: String, Codable, CaseIterable, Sendable {
    case greater
    case less
}

enum AutomationAction: String, Codable, CaseIterable, Sendable {
    case deprioritize
    case terminate
    case restartLaunchd
}

/// A user-created rule. The schema version is part of each rule so future releases can
/// migrate individual rules without guessing at their meaning.
struct AutomationRule: Identifiable, Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let id: UUID
    var schemaVersion: Int
    var executablePath: String
    var processName: String?
    var metric: AutomationMetric
    var comparison: AutomationComparison
    var threshold: Double
    var sustainedSeconds: TimeInterval
    var cooldownSeconds: TimeInterval
    var action: AutomationAction
    var enabled: Bool
    /// A launchd target is required for restartLaunchd. It is never inferred from a row.
    var launchdTarget: String?

    init(id: UUID = UUID(), schemaVersion: Int = AutomationRule.currentSchemaVersion,
         executablePath: String, processName: String? = nil,
         metric: AutomationMetric, comparison: AutomationComparison, threshold: Double,
         sustainedSeconds: TimeInterval, cooldownSeconds: TimeInterval,
         action: AutomationAction, enabled: Bool = true, launchdTarget: String? = nil) {
        self.id = id
        self.schemaVersion = schemaVersion
        self.executablePath = executablePath
        self.processName = processName
        self.metric = metric
        self.comparison = comparison
        self.threshold = threshold
        self.sustainedSeconds = max(0, sustainedSeconds)
        self.cooldownSeconds = max(0, cooldownSeconds)
        self.action = action
        self.enabled = enabled
        self.launchdTarget = launchdTarget
    }

    init(id: UUID = UUID(), schemaVersion: Int = AutomationRule.currentSchemaVersion,
         path: String, processName: String? = nil,
         metric: AutomationMetric, comparison: AutomationComparison, threshold: Double,
         sustainedSeconds: TimeInterval, cooldownSeconds: TimeInterval,
         action: AutomationAction, enabled: Bool = true, launchdTarget: String? = nil) {
        self.init(id: id, schemaVersion: schemaVersion, executablePath: path, processName: processName,
                  metric: metric, comparison: comparison, threshold: threshold,
                  sustainedSeconds: sustainedSeconds, cooldownSeconds: cooldownSeconds,
                  action: action, enabled: enabled, launchdTarget: launchdTarget)
    }

    /// Convenience label matching the process identity terminology used by the sampler.
    var path: String {
        get { executablePath }
        set { executablePath = newValue }
    }

    var normalizedThreshold: Double {
        max(0, threshold)
    }

    private enum CodingKeys: String, CodingKey {
        case id, schemaVersion, executablePath, processName, metric, comparison, threshold
        case sustainedSeconds, cooldownSeconds, action, enabled, launchdTarget
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        schemaVersion = try values.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        executablePath = try values.decode(String.self, forKey: .executablePath)
        processName = try values.decodeIfPresent(String.self, forKey: .processName)
        metric = try values.decode(AutomationMetric.self, forKey: .metric)
        comparison = try values.decode(AutomationComparison.self, forKey: .comparison)
        threshold = try values.decode(Double.self, forKey: .threshold)
        sustainedSeconds = max(0, try values.decodeIfPresent(TimeInterval.self, forKey: .sustainedSeconds) ?? 0)
        cooldownSeconds = max(0, try values.decodeIfPresent(TimeInterval.self, forKey: .cooldownSeconds) ?? 0)
        action = try values.decode(AutomationAction.self, forKey: .action)
        enabled = try values.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        launchdTarget = try values.decodeIfPresent(String.self, forKey: .launchdTarget)
    }
}

/// The portable configuration format. Runtime condition timers, cooldowns and errors
/// are deliberately absent from this value.
struct AutomationConfiguration: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1
    var schemaVersion: Int
    var settings: Settings
    var savedExecutablePaths: Set<String>
    var automationRules: [AutomationRule]

    init(schemaVersion: Int = AutomationConfiguration.currentSchemaVersion,
         settings: Settings = Settings(), savedExecutablePaths: Set<String>? = nil,
         automationRules: [AutomationRule]? = nil) {
        self.schemaVersion = schemaVersion
        self.settings = settings
        self.savedExecutablePaths = savedExecutablePaths ?? settings.paths
        self.automationRules = automationRules ?? settings.automationRules
    }
}

typealias ConfigurationExport = AutomationConfiguration

extension AutomationConfiguration {
    var rules: [AutomationRule] {
        get { automationRules }
        set { automationRules = newValue }
    }

    var savedPaths: Set<String> {
        get { savedExecutablePaths }
        set { savedExecutablePaths = newValue }
    }
}
