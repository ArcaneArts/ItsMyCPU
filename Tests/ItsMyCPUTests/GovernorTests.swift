import XCTest
@testable import ItsMyCPU

@MainActor
final class GovernorTests: XCTestCase {
    final class Runner: GovernorCommandRunning, @unchecked Sendable {
        struct Call: Equatable {
            let executable: String
            let arguments: [String]
        }

        private let lock = NSLock()
        private var recorded: [Call] = []
        var results: [GovernorCommandResult] = []

        func run(_ executable: String, arguments: [String]) throws -> GovernorCommandResult {
            lock.lock()
            recorded.append(Call(executable: executable, arguments: arguments))
            let result = results.isEmpty ? GovernorCommandResult(status: 0) : results.removeFirst()
            lock.unlock()
            return result
        }

        func calls() -> [Call] {
            lock.lock(); defer { lock.unlock() }
            return recorded
        }
    }

    final class Store: GovernorStateStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var value = GovernorPersistedState()
        func load() -> GovernorPersistedState { lock.lock(); defer { lock.unlock() }; return value }
        private var writes = 0
        var saveCount: Int { lock.withLock { writes } }
        func save(_ state: GovernorPersistedState) {
            lock.withLock {
                value = state
                writes += 1
            }
        }
    }

    final class Clock: @unchecked Sendable {
        var value = Date(timeIntervalSince1970: 100)
        func now() -> Date { value }
        func advance(_ seconds: TimeInterval) { value.addTimeInterval(seconds) }
    }

    private func row(
        pid: Int32 = 77, start: String = "start", path: String = "/Applications/Worker",
        uid: UInt32 = 501, system: Bool = false, important: Bool = false, eligible: Bool = true
    ) -> Row {
        Row(
            id: Identity(pid: pid, uid: uid, start: start, path: path),
            name: URL(fileURLWithPath: path).lastPathComponent, cpu: 100, average: 100,
            system: system, important: important,
            summary: path, eligible: eligible
        )
    }

    private func makeGovernor(
        runner: Runner,
        store: Store = Store(),
        clock: Clock = Clock(),
        current: @escaping @Sendable (Identity) -> Bool = { _ in true }
    ) -> Governor {
        Governor(commandRunner: runner, stateStore: store, currentChecker: current, now: { clock.now() }, currentUID: 501)
    }

    func testEmptySelectionNeverActs() async {
        let runner = Runner()
        let governor = makeGovernor(runner: runner)
        var settings = Settings()
        settings.mode = .always
        let report = await governor.update(Sample(busy: 100, rows: [row()]), settings: settings)
        XCTAssertTrue(runner.calls().isEmpty)
        XCTAssertTrue(report.applied.isEmpty)
    }

    func testOffRestoresAppliedIdentity() async {
        let runner = Runner()
        let governor = makeGovernor(runner: runner)
        var settings = Settings(); settings.mode = .always; settings.paths = [row().id.path]
        _ = await governor.update(Sample(busy: nil, rows: [row()]), settings: settings)
        let restored = await governor.restoreAll()
        XCTAssertTrue(restored.applied.isEmpty)
        XCTAssertEqual(runner.calls().map(\.arguments), [["-b", "-p", "77"], ["-B", "-p", "77"]])
    }

    func testPIDReuseDoesNotReplayOrReleaseReplacement() async {
        let runner = Runner()
        let live = LockedBool(true)
        let governor = makeGovernor(runner: runner, current: { _ in live.value })
        var settings = Settings(); settings.mode = .always; settings.paths = [row().id.path]
        _ = await governor.update(Sample(busy: nil, rows: [row()]), settings: settings)
        live.value = false
        let report = await governor.restoreAll()
        XCTAssertTrue(report.applied.isEmpty)
        XCTAssertEqual(runner.calls().count, 1)
    }

    func testRespawnWithNewIdentityIsAppliedSeparately() async {
        let runner = Runner()
        let respawned = LockedBool(false)
        let governor = makeGovernor(runner: runner, current: { id in
            id.start == (respawned.value ? "two" : "one")
        })
        let settings = Settings(mode: .always, paths: [row().id.path])
        _ = await governor.update(Sample(busy: nil, rows: [row(start: "one")]), settings: settings)
        respawned.value = true
        let replacement = row(start: "two")
        let report = await governor.update(Sample(busy: nil, rows: [replacement]), settings: settings)
        XCTAssertEqual(report.applied, [replacement.id])
        XCTAssertEqual(runner.calls().map(\.arguments), [["-b", "-p", "77"], ["-b", "-p", "77"]])
    }

    func testRemovingPathReleasesPreviouslyManagedIdentity() async {
        let runner = Runner()
        let governor = makeGovernor(runner: runner)
        var settings = Settings(); settings.mode = .always; settings.paths = [row().id.path]
        _ = await governor.update(Sample(busy: nil, rows: [row()]), settings: settings)
        settings.paths = []
        let report = await governor.update(Sample(busy: nil, rows: []), settings: settings)
        XCTAssertTrue(report.applied.isEmpty)
        XCTAssertEqual(runner.calls().map(\.arguments), [["-b", "-p", "77"], ["-B", "-p", "77"]])
    }

    func testFailureIsReportedAndRetryIsSuppressedDuringCooldown() async {
        let runner = Runner()
        runner.results = [GovernorCommandResult(status: 7, stderr: "permission denied"), GovernorCommandResult(status: 0)]
        let clock = Clock()
        let governor = makeGovernor(runner: runner, clock: clock)
        var settings = Settings(); settings.mode = .always; settings.cooldown = 30; settings.paths = [row().id.path]
        let first = await governor.update(Sample(busy: nil, rows: [row()]), settings: settings)
        let second = await governor.update(Sample(busy: nil, rows: [row()]), settings: settings)
        XCTAssertTrue(first.errors.joined(separator: " ").contains("permission denied"))
        XCTAssertTrue(second.applied.isEmpty)
        XCTAssertEqual(runner.calls().count, 1)
    }

    func testAutoWaitsForFullWindowThenReleasesBelowLow() async {
        let runner = Runner()
        let clock = Clock()
        let governor = makeGovernor(runner: runner, clock: clock)
        var settings = Settings(); settings.mode = .auto; settings.high = 95; settings.low = 30; settings.window = 10; settings.cooldown = 5; settings.paths = [row().id.path]

        let initial = await governor.update(Sample(busy: 100, rows: [row()]), settings: settings)
        XCTAssertFalse(initial.active)
        clock.advance(10)
        let engaged = await governor.update(Sample(busy: 100, rows: [row()]), settings: settings)
        XCTAssertTrue(engaged.active)
        clock.advance(10)
        _ = await governor.update(Sample(busy: 0, rows: [row()]), settings: settings)
        clock.advance(10)
        let released = await governor.update(Sample(busy: 0, rows: [row()]), settings: settings)
        XCTAssertFalse(released.active)
        XCTAssertEqual(runner.calls().map(\.arguments), [["-b", "-p", "77"], ["-B", "-p", "77"]])
    }

    func testSystemPathAllowedOnlyForEligibleNoncriticalCurrentUser() async {
        let runner = Runner()
        let governor = makeGovernor(runner: runner)
        let contacts = row(path: "/System/Library/PrivateFrameworks/ContactsFoundation.framework/contactsd", system: true)
        let blocked = [row(pid: 1), row(pid: 78, uid: 502), row(pid: 79, important: true), row(pid: 80, eligible: false)]
        let settings = Settings(mode: .always, paths: [contacts.id.path, row().id.path])
        let report = await governor.update(Sample(busy: nil, rows: blocked + [contacts]), settings: settings)
        XCTAssertEqual(report.applied, [contacts.id])
        for item in blocked {
            let service = await governor.service(for: item)
            XCTAssertNil(service)
        }
        XCTAssertEqual(runner.calls().map(\.arguments), [["-b", "-p", "77"]])
    }

    func testContactsFallbackAndPersistentOverrideAcrossOffQuitAndRestart() async throws {
        let runner = Runner()
        let store = Store()
        let governor = makeGovernor(runner: runner, store: store)
        let contacts = row(path: "/System/Library/Frameworks/Contacts.framework/contactsd", system: true)
        let target = "user/501/com.apple.contactsd"
        let path = "/System/Library/LaunchAgents/com.apple.contactsd.plist"
        runner.results = [.init(status: 0, stdout: "22 0 org.unrelated\n"),
                          .init(status: 0, stdout: "\(target) = {\n\tpath = \(path)\n\tpid = 77\n}")]
        let discovered = await governor.service(for: contacts)
        let service = try XCTUnwrap(discovered)
        XCTAssertEqual(service, Service(target: target, path: path))
        try await governor.setDisabled(true, service: service)
        let sample = Sample(busy: 50, rows: [contacts])
        let settings = Settings(mode: .always, paths: [contacts.id.path])
        _ = await governor.update(sample, settings: settings)
        let off = await governor.update(sample, settings: Settings())
        XCTAssertEqual(off.disabled, [service])
        XCTAssertTrue(off.applied.isEmpty)
        _ = await governor.update(sample, settings: settings)
        let quit = await governor.restoreAll()
        XCTAssertTrue(quit.applied.isEmpty)
        XCTAssertEqual(quit.disabled, [service])
        let restarted = makeGovernor(runner: runner, store: store)
        let report = await restarted.update(sample, settings: Settings())
        XCTAssertEqual(report.disabled, [service])
        XCTAssertEqual(store.load().disabled, [service])
        XCTAssertEqual(runner.calls().map(\.arguments), [
            ["list"], ["print", target], ["disable", target],
            ["-b", "-p", "77"], ["-B", "-p", "77"], ["-b", "-p", "77"], ["-B", "-p", "77"]
        ])
        try await restarted.setDisabled(false, service: service)
        XCTAssertTrue(store.load().disabled.isEmpty)
        XCTAssertEqual(runner.calls().last?.arguments, ["enable", target])
    }

    func testOptionalContactsAgentsAndUnapprovedAppleLabel() async {
        for label in ["com.apple.contacts.donation-agent", "com.apple.AddressBook.SourceSync", "com.apple.unknown"] {
            let runner = Runner()
            runner.results = [.init(status: 0, stdout: "77\t0\t\(label)"), .init(status: 0, stdout: "pid = 77")]
            let governor = makeGovernor(runner: runner)
            let service = await governor.service(for: row(system: true))
            XCTAssertEqual(service?.target, label == "com.apple.unknown" ? nil : "gui/501/\(label)")
        }
    }

    func testDiscoveryRequiresExactPrintedPIDAndCurrentIdentity() async {
        for output in ["", "parent pid = 77", "pid = 777", "pid = 77x", "pid = 77\npid = 88"] {
            let runner = Runner()
            runner.results = [.init(status: 0), .init(status: 0, stdout: output), .init(status: 0, stdout: output)]
            let governor = makeGovernor(runner: runner)
            let service = await governor.service(for: row(path: "/usr/libexec/contactsd", system: true))
            XCTAssertNil(service, output)
        }
        let runner = Runner()
        runner.results = [.init(status: 0), .init(status: 0, stdout: "pid = 77")]
        let governor = makeGovernor(runner: runner, current: { _ in runner.calls().count < 2 })
        let service = await governor.service(for: row(path: "/usr/libexec/contactsd", system: true))
        XCTAssertNil(service)
        XCTAssertEqual(runner.calls().count, 2)
    }

    func testReconcileMissingLiveThenExitedIdentityWithoutRedundantWrites() async {
        let runner = Runner()
        let store = Store()
        let live = LockedBool(true)
        let governor = makeGovernor(runner: runner, store: store, current: { _ in live.value })
        let settings = Settings(mode: .always, paths: [row().id.path])
        let sample = Sample(busy: nil, rows: [row()])
        _ = await governor.update(sample, settings: settings)
        _ = await governor.update(sample, settings: settings)
        let missing = await governor.update(Sample(busy: nil, rows: []), settings: settings)
        XCTAssertEqual(missing.applied, [row().id])
        XCTAssertEqual(store.saveCount, 1)
        live.value = false
        let exited = await governor.update(Sample(busy: nil, rows: []), settings: settings)
        XCTAssertTrue(exited.applied.isEmpty)
        XCTAssertTrue(store.load().applied.isEmpty)
        _ = await governor.restoreAll()
        XCTAssertEqual(store.saveCount, 2)
        XCTAssertEqual(runner.calls().count, 1)
    }

    func testRemovingOneRuleThenRevokingEligibilityRestoresOnlyAffectedProcesses() async {
        let runner = Runner()
        let governor = makeGovernor(runner: runner)
        let second = row(pid: 88, path: "/Applications/Other")
        var settings = Settings(mode: .always, paths: [row().id.path, second.id.path])
        _ = await governor.update(Sample(busy: nil, rows: [row(), second]), settings: settings)
        settings.paths.remove(second.id.path)
        let partial = await governor.update(Sample(busy: nil, rows: [row()]), settings: settings)
        XCTAssertEqual(partial.applied, [row().id])
        let final = await governor.update(Sample(busy: nil, rows: [row(important: true)]), settings: settings)
        XCTAssertTrue(final.applied.isEmpty)
        XCTAssertEqual(runner.calls().suffix(2).map(\.arguments), [["-B", "-p", "88"], ["-B", "-p", "77"]])
    }

    func testFailureBackoffDoesNotOutliveRuleOrExitedProcess() async {
        let runner = Runner()
        runner.results = [.init(status: 1), .init(status: 0), .init(status: 1)]
        let live = LockedBool(true)
        let governor = makeGovernor(runner: runner, current: { _ in live.value })
        let settings = Settings(mode: .always, paths: [row().id.path])
        let sample = Sample(busy: nil, rows: [row()])
        _ = await governor.update(sample, settings: settings)
        _ = await governor.update(sample, settings: Settings())
        let reapplied = await governor.update(sample, settings: settings)
        XCTAssertEqual(reapplied.applied, [row().id])
        let failed = await governor.update(sample, settings: Settings())
        XCTAssertEqual(failed.errors.count, 1)
        XCTAssertEqual(failed.applied, [row().id])
        _ = await governor.update(sample, settings: Settings())
        live.value = false
        let exited = await governor.update(sample, settings: Settings())
        XCTAssertTrue(exited.applied.isEmpty)
        XCTAssertEqual(runner.calls().count, 3)
    }

    func testAutoUsesElapsedTimeAcrossNonexactTicksAndDropsExpiredValues() async {
        let runner = Runner()
        let clock = Clock()
        let governor = makeGovernor(runner: runner, clock: clock)
        let settings = Settings(mode: .auto, window: 30, paths: [row().id.path])
        for tick in 0...12 {
            if tick != 0 { clock.advance(2.7) }
            let sample = Sample(busy: tick == 0 ? 0 : 100, rows: [row()])
            let report = await governor.update(sample, settings: settings)
            XCTAssertEqual(report.active, tick == 12, "tick \(tick)")
            if tick == 12 { XCTAssertEqual(report.average, 100) }
        }
        XCTAssertEqual(runner.calls().map(\.arguments), [["-b", "-p", "77"]])
    }

    func testAutoStartsFreshAfterAlwaysAndSleepOrInvalidSample() async {
        let runner = Runner()
        let clock = Clock()
        let governor = makeGovernor(runner: runner, clock: clock)
        var settings = Settings(mode: .always, window: 10, paths: [row().id.path])
        let hot = Sample(busy: 100, rows: [row()])
        _ = await governor.update(hot, settings: settings)
        clock.advance(10)
        settings.mode = .auto
        let switched = await governor.update(hot, settings: settings)
        XCTAssertFalse(switched.active)
        XCTAssertTrue(switched.applied.isEmpty)
        clock.advance(10)
        let active = await governor.update(hot, settings: settings)
        XCTAssertTrue(active.active)
        clock.advance(300)
        let wake = await governor.update(hot, settings: settings)
        XCTAssertFalse(wake.active)
        XCTAssertTrue(wake.applied.isEmpty)
        clock.advance(9)
        _ = await governor.update(Sample(busy: nil, rows: [row()]), settings: settings)
        clock.advance(2)
        let afterGap = await governor.update(hot, settings: settings)
        XCTAssertFalse(afterGap.active)
        clock.advance(10)
        let recovered = await governor.update(hot, settings: settings)
        XCTAssertTrue(recovered.active)
    }

    func testAutoCooldownAfterLowThreshold() async {
        let runner = Runner()
        let clock = Clock()
        let governor = makeGovernor(runner: runner, clock: clock)
        let settings = Settings(mode: .auto, window: 4, cooldown: 10, paths: [row().id.path])
        for (delta, busy, expected) in [(0, 100, false), (4, 100, true), (4, 0, true), (4, 0, false),
                                        (4, 100, false), (4, 100, false), (2, 100, true)] {
            clock.advance(Double(delta))
            let report = await governor.update(Sample(busy: Double(busy), rows: [row()]), settings: settings)
            XCTAssertEqual(report.active, expected, "at \(clock.now())")
        }
        XCTAssertEqual(runner.calls().map(\.arguments), [["-b", "-p", "77"], ["-B", "-p", "77"], ["-b", "-p", "77"]])
    }

    func testMissingExecutableThrowsWithoutWaitingForPipeReaders() {
        let missing = "/nonexistent/\(UUID().uuidString)"
        XCTAssertThrowsError(try SystemGovernorCommandRunner().run(missing, arguments: [])) { error in
            XCTAssertEqual((error as? GovernorCommandLaunchError)?.executable, missing)
        }
    }

    private final class LockedBool: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool
        init(_ value: Bool) { stored = value }
        var value: Bool {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }
}
