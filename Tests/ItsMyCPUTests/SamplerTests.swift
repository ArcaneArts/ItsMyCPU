import XCTest
@testable import ItsMyCPU

final class SamplerTests: XCTestCase {
    func testHostBusyUsesIdleAndNiceStates() throws {
        let previous: [UInt32] = [100, 100, 100, 100]
        let current: [UInt32] = [110, 105, 180, 105]

        let busy = try XCTUnwrap(Sampler.busyPercentage(currentTicks: current, previousTicks: previous))

        XCTAssertEqual(busy, 20.0, accuracy: 0.000_001)
    }

    func testHostBusyUsesUInt32WrappingDeltas() throws {
        let previous: [UInt32] = [UInt32.max - 4, UInt32.max - 9, UInt32.max - 19, UInt32.max - 29]
        let current: [UInt32] = [2, 3, 5, 7]

        let busy = try XCTUnwrap(Sampler.busyPercentage(currentTicks: current, previousTicks: previous))
        let expected = 100.0 * 57.0 / 82.0
        XCTAssertEqual(busy, expected, accuracy: 0.000_001)
    }

    func testSystemPathsAndImportanceAreNarrowlyClassified() {
        let uid = UInt32(geteuid())
        XCTAssertTrue(Sampler.isMacOSSystemPath("/System/Library/CoreServices/WidgetRenderer_Activities.app/Contents/MacOS/WidgetRenderer_Activities"))
        XCTAssertTrue(Sampler.isMacOSSystemPath("/usr/libexec/AddressBookSourceSync"))
        XCTAssertFalse(Sampler.isMacOSSystemPath("/Applications/SomeBackgroundApp.app/Contents/MacOS/someappd"))

        XCTAssertFalse(Sampler.isImportant(
            name: "WidgetRenderer_Activities",
            path: "/System/Library/CoreServices/WidgetRenderer_Activities.app/Contents/MacOS/WidgetRenderer_Activities",
            pid: 500,
            selfPID: 100,
            ancestors: [],
            uid: uid,
            currentUID: uid
        ))
        XCTAssertTrue(Sampler.isImportant(
            name: "securityd",
            path: "/usr/libexec/securityd",
            pid: 501,
            selfPID: 100,
            ancestors: [],
            uid: uid,
            currentUID: uid
        ))
        XCTAssertFalse(Sampler.isImportant(
            name: "noncriticald",
            path: "/usr/libexec/noncriticald",
            pid: 502,
            selfPID: 100,
            ancestors: [],
            uid: 0,
            currentUID: uid
        ))
        XCTAssertEqual(
            Sampler.summary(for: "contactsdonationagent", path: "/System/Library/PrivateFrameworks/ContactsDaemon.framework/contactsdonationagent"),
            "Contacts data donation and indexing service"
        )
        XCTAssertTrue(Sampler.summary(for: "randomappd", path: "/Applications/Random.app/Contents/MacOS/randomappd").hasPrefix("Application process"))
    }

    func testSamplerReturnsRowsWithStableIdentities() throws {
        var sampler = Sampler()
        let first = try sampler.read(includeProcesses: true)
        XCTAssertFalse(first.rows.isEmpty)
        let second = try sampler.read(includeProcesses: true)
        XCTAssertFalse(second.rows.isEmpty)
        XCTAssertNotNil(second.rows.first?.id.path)
        XCTAssertTrue(second.rows.allSatisfy { !$0.id.start.isEmpty && !$0.id.path.isEmpty })
    }

    func testSamplerIncludesAndProtectsCriticalServicesWhenVisible() throws {
        var sampler = Sampler()
        let sample = try sampler.read(includeProcesses: true)
        for name in ["WindowServer", "fseventsd"] {
            if let row = sample.rows.first(where: { $0.name == name }) {
                XCTAssertTrue(row.important, "\(name) must be protected")
                XCTAssertFalse(row.eligible, "\(name) must never be eligible for actions")
            }
        }
    }

    func testCurrentIdentityRechecksLiveProcess() throws {
        var sampler = Sampler()
        let sample = try sampler.read(includeProcesses: true)
        guard let row = sample.rows.first(where: { $0.id.pid == Int32(getpid()) }) else {
            return XCTFail("sampler did not report its own process")
        }
        XCTAssertTrue(Sampler.isCurrent(row.id))
        let changed = Identity(pid: row.id.pid, uid: row.id.uid, start: row.id.start, path: row.id.path + ".changed")
        XCTAssertFalse(Sampler.isCurrent(changed))
    }

    func testHostOnlyReadDoesNotRequireProcessRows() throws {
        var sampler = Sampler()
        let sample = try sampler.read(includeProcesses: false)
        XCTAssertTrue(sample.rows.isEmpty)
    }
}
