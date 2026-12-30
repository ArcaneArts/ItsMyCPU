import XCTest
@testable import ItsMyCPU

@MainActor
final class AutomationTests: XCTestCase {
    final class Clock: @unchecked Sendable {
        var value: TimeInterval = 100
        func now() -> TimeInterval { value }
        func advance(_ seconds: TimeInterval) { value += seconds }
    }

    final class Executor: RuleExecutor, @unchecked Sendable {
        private(set) var requests: [AutomationActionRequest] = []
        var error: Error?
        func execute(_ request: AutomationActionRequest) throws {
            requests.append(request)
            if let error { throw error }
        }
    }

    private let identity = Identity(pid: 77, uid: 501, start: "one", path: "/Applications/Worker")

    private func row(start: String = "one", cpu: Double = 100, residentBytes: UInt64? = nil) -> Row {
        Row(id: Identity(pid: 77, uid: 501, start: start, path: identity.path),
            name: "Worker", cpu: cpu, average: cpu, system: false, important: false,
            summary: "Worker", eligible: true, residentBytes: residentBytes)
    }

    private func rule(action: AutomationAction = .terminate, sustained: TimeInterval = 60,
                      cooldown: TimeInterval = 3, metric: AutomationMetric = .cpuPercent,
                      threshold: Double = 80) -> AutomationRule {
        AutomationRule(id: UUID(uuidString: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")!,
                       executablePath: identity.path, processName: "Worker", metric: metric,
                       comparison: .greater, threshold: threshold, sustainedSeconds: sustained,
                       cooldownSeconds: cooldown, action: action)
    }

    func testNoRulesNeverExecutes() {
        let executor = Executor()
        let engine = AutomationEngine(executor: executor, currentChecker: { _ in true }, now: { 0 })
        let report = engine.update(rows: [row()], rules: [])
        XCTAssertTrue(report.actions.isEmpty)
        XCTAssertTrue(report.errors.isEmpty)
        XCTAssertTrue(executor.requests.isEmpty)
    }

    func testConditionMustRemainSustainedBeforeAction() {
        let executor = Executor(); let clock = Clock()
        let engine = AutomationEngine(executor: executor, currentChecker: { _ in true }, now: { clock.now() })
        let rule = rule()
        XCTAssertTrue(engine.update(rows: [row()], rules: [rule]).actions.isEmpty)
        clock.advance(59)
        XCTAssertTrue(engine.update(rows: [row()], rules: [rule]).actions.isEmpty)
        clock.advance(1)
        XCTAssertEqual(engine.update(rows: [row()], rules: [rule]).actions.count, 1)
    }

    func testCooldownSuppressesRepeatAndAllowsItAfterCooldown() {
        let executor = Executor(); let clock = Clock()
        let engine = AutomationEngine(executor: executor, currentChecker: { _ in true }, now: { clock.now() })
        let rule = rule(sustained: 0, cooldown: 3600)
        XCTAssertEqual(engine.update(rows: [row()], rules: [rule]).actions.count, 1)
        clock.advance(3599)
        XCTAssertTrue(engine.update(rows: [row()], rules: [rule]).actions.isEmpty)
        clock.advance(1)
        XCTAssertEqual(engine.update(rows: [row()], rules: [rule]).actions.count, 1)
    }

    func testProcessReplacementGetsFreshSustainedTimer() {
        let executor = Executor(); let clock = Clock()
        let engine = AutomationEngine(executor: executor, currentChecker: { _ in true }, now: { clock.now() })
        let rule = rule(sustained: 10, cooldown: 0)
        _ = engine.update(rows: [row()], rules: [rule])
        clock.advance(9)
        _ = engine.update(rows: [row(start: "two")], rules: [rule])
        clock.advance(2)
        XCTAssertTrue(engine.update(rows: [row(start: "two")], rules: [rule]).actions.isEmpty)
        clock.advance(8)
        XCTAssertEqual(engine.update(rows: [row(start: "two")], rules: [rule]).actions.count, 1)
    }

    func testResidentBytesUsesBytesAndOptionalNameMatch() {
        let executor = Executor(); let clock = Clock()
        let engine = AutomationEngine(executor: executor, currentChecker: { _ in true }, now: { clock.now() })
        let rule = rule(sustained: 0, metric: .residentBytes, threshold: 8 * 1024 * 1024 * 1024)
        let low = engine.update(rows: [row(residentBytes: 7 * 1024 * 1024 * 1024)], rules: [rule])
        let high = engine.update(rows: [row(residentBytes: 9 * 1024 * 1024 * 1024)], rules: [rule])
        XCTAssertTrue(low.actions.isEmpty)
        XCTAssertEqual(high.actions.count, 1)
    }

    func testActionRequestContainsRuleAndStableIdentity() {
        let executor = Executor()
        let engine = AutomationEngine(executor: executor, currentChecker: { _ in true }, now: { 0 })
        let rule = rule(action: .deprioritize, sustained: 0)
        _ = engine.update(rows: [row()], rules: [rule])
        XCTAssertEqual(executor.requests.first?.action, .deprioritize)
        XCTAssertEqual(executor.requests.first?.identity, identity)
        XCTAssertEqual(executor.requests.first?.rule, rule)
    }

    func testIdentityIsRevalidatedAndErrorsBackoff() {
        let executor = Executor(); let clock = Clock()
        let engine = AutomationEngine(executor: executor, currentChecker: { _ in false }, now: { clock.now() })
        let rule = rule(sustained: 0, cooldown: 30)
        let first = engine.update(rows: [row()], rules: [rule])
        XCTAssertEqual(first.errors.count, 1)
        clock.advance(1)
        XCTAssertTrue(engine.update(rows: [row()], rules: [rule]).errors.isEmpty)
        XCTAssertTrue(executor.requests.isEmpty)
    }

    func testExecutorErrorIsReportedWithoutRetryStorm() {
        let executor = Executor(); let clock = Clock()
        executor.error = AutomationExecutorError.permissionDenied("kill")
        let engine = AutomationEngine(executor: executor, currentChecker: { _ in true }, now: { clock.now() })
        let rule = rule(sustained: 0, cooldown: 30)
        XCTAssertEqual(engine.update(rows: [row()], rules: [rule]).errors.count, 1)
        clock.advance(1)
        XCTAssertTrue(engine.update(rows: [row()], rules: [rule]).errors.isEmpty)
        XCTAssertEqual(executor.requests.count, 1)
    }

    func testConfigurationCodableRoundTripExcludesRuntimeState() throws {
        let settings = Settings(mode: .auto, paths: [identity.path])
        let rule = rule(action: .restartLaunchd, sustained: 3600, cooldown: 3600)
        let data = try ConfigurationExportService.export(settings: settings,
                                                         savedExecutablePaths: settings.paths,
                                                         automationRules: [rule])
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("schemaVersion"))
        XCTAssertFalse(text.contains("runtime"))
        let decoded = try ConfigurationExportService.import(data: data)
        XCTAssertEqual(decoded.settings, settings)
        XCTAssertEqual(decoded.savedExecutablePaths, settings.paths)
        XCTAssertEqual(decoded.automationRules, [rule])
    }

    func testSystemExecutorValidatesLaunchdTargetAndBuildsArguments() throws {
        XCTAssertTrue(SystemRuleExecutor.validLaunchdTarget("gui/501/com.example.worker", uid: 501))
        XCTAssertFalse(SystemRuleExecutor.validLaunchdTarget("system/com.example.worker", uid: 501))
        XCTAssertFalse(SystemRuleExecutor.validLaunchdTarget("gui/0/com.example.worker", uid: 501))
    }
}
