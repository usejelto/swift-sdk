import XCTest

@_spi(Conformance) @testable import Jelto

private final class PostCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
    func increment() {
        lock.lock()
        defer { lock.unlock() }
        value += 1
    }
}

/// A heartbeat is owed when the UTC day or the device's local calendar day changes.
final class HeartbeatDayTests: XCTestCase {
    private let mondayEveningLA: Int64 = 1_793_671_200_000 // 2026-11-03T02:00Z, Monday 18:00 in Los Angeles
    private let tuesdayMorningLA: Int64 = 1_793_725_200_000 // 17:00Z the same UTC day, Tuesday 09:00
    private var directory = FileManager.default.temporaryDirectory

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        setenv("JELTO_STATE_DIR", directory.path, 1)
        setenv("JELTO_APP_VERSION", "1.0.0", 1)
        setenv("JELTO_ENDPOINT", "http://127.0.0.1:1/v1/e", 1)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        for name in ["JELTO_STATE_DIR", "JELTO_APP_VERSION", "JELTO_ENDPOINT", "JELTO_NOW", "TZ"] { unsetenv(name) }
        super.tearDown()
    }

    /// Every POST fails, so the queue counts each heartbeat that was enqueued.
    private func launch(at ms: Int64, zone: String) -> Engine {
        setenv("TZ", zone, 1)
        setenv("JELTO_NOW", String(ms), 1)
        let engine = Engine(post: { _ in
            Outcome(status: 0, body: Data(), retryAfter: nil, isNetworkError: true, isRetryable: true)
        })
        engine.initialize(key: "prd_conform001", app: nil)
        settle(engine)
        return engine
    }

    private func settle(_ engine: Engine) {
        XCTAssertTrue(engine.awaitBarrier(engine.openBarrier(), timeoutMS: 2_000))
    }

    private func advance(_ engine: Engine, to ms: Int64) {
        engine.clock.pin(to: Instant(ms))
        settle(engine)
    }

    private func heartbeats(_ engine: Engine) throws -> [String] {
        try events(engine).filter { $0["n"] == "heartbeat" }.compactMap { $0["t"] }
    }

    private func events(_ engine: Engine) throws -> [[String: String]] {
        let queue = try XCTUnwrap(try export(engine)["queue"] as? [String: Any])
        return try XCTUnwrap(queue["events"] as? [[String: String]])
    }

    private func export(_ engine: Engine) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: engine.exportState()) as? [String: Any])
    }

    private func assertDays(_ engine: Engine, utc: String, local: String, line: UInt = #line) throws {
        let state = try export(engine)
        XCTAssertEqual(state["last_heartbeat_day"] as? String, utc, line: line)
        XCTAssertEqual(state["last_heartbeat_local_day"] as? String, local, line: line)
    }

    func testLaunchOnNewLocalDayInsideOneUTCDaySendsAHeartbeat() throws {
        let zone = "America/Los_Angeles"
        try assertDays(launch(at: mondayEveningLA, zone: zone), utc: "20760", local: "20759")
        let tuesday = launch(at: tuesdayMorningLA, zone: zone)
        XCTAssertEqual(try heartbeats(tuesday), [String(mondayEveningLA), String(tuesdayMorningLA)])
        try assertDays(tuesday, utc: "20760", local: "20760")
        XCTAssertEqual(try heartbeats(launch(at: tuesdayMorningLA + 7_200_000, zone: zone)).count, 2)
    }

    func testRunningEngineFollowsBothCalendars() throws {
        let engine = launch(at: mondayEveningLA, zone: "America/Los_Angeles")
        let localMidnight: Int64 = 1_793_692_800_000
        let utcMidnight: Int64 = 1_793_750_400_000
        advance(engine, to: localMidnight - 1)
        XCTAssertEqual(try heartbeats(engine).count, 1)
        advance(engine, to: localMidnight)
        XCTAssertEqual(try heartbeats(engine).last, String(localMidnight))
        advance(engine, to: utcMidnight - 1)
        XCTAssertEqual(try heartbeats(engine).count, 2)
        advance(engine, to: utcMidnight)
        XCTAssertEqual(try heartbeats(engine).last, String(utcMidnight))
        try assertDays(engine, utc: "20761", local: "20760")
    }

    func testUTCDeviceKeepsOneHeartbeatPerUTCDay() throws {
        let midnight: Int64 = 1_788_134_400_000
        let engine = launch(at: midnight, zone: "UTC")
        for hour in Int64(1)...47 { advance(engine, to: midnight + hour * 3_600_000) }
        XCTAssertEqual(try heartbeats(engine), [String(midnight), String(midnight + 86_400_000)])
        try assertDays(engine, utc: "20697", local: "20697")
    }

    func testStateWithoutTheLocalKeyAddsNoHeartbeatAndIsFilledIn() throws {
        XCTAssertTrue(
            Store(directory: directory).commit {
                $0.installID = Identifiers.uuidV4()
                $0.lastAppVersion = "1.0.0"
                $0.installClaimed = true
                $0.lastHeartbeatDay = "20760"
            })
        let updated = launch(at: mondayEveningLA, zone: "America/Los_Angeles")
        XCTAssertEqual(try heartbeats(updated), [])
        try assertDays(updated, utc: "20760", local: "20759")
        XCTAssertEqual(Store(directory: directory).load().lastHeartbeatLocalDay, "20759")
        XCTAssertEqual(try heartbeats(launch(at: tuesdayMorningLA, zone: "America/Los_Angeles")).count, 1)
    }

    func testRunningEngineNoticesAChangedTimeZone() throws {
        let engine = launch(at: mondayEveningLA, zone: "America/Los_Angeles")
        setenv("TZ", "Asia/Tokyo", 1)
        settle(engine)
        XCTAssertEqual(try heartbeats(engine).count, 2)
        try assertDays(engine, utc: "20760", local: "20760")
        settle(engine)
        XCTAssertEqual(try heartbeats(engine).count, 2)
    }

    func testIdleEngineWakesAtLocalMidnight() throws {
        // A POSIX zone whose midnight is four seconds away: after the initial flush at two seconds
        // was accepted, nothing but the day timer can cause another request.
        let now = Int64(Date().timeIntervalSince1970)
        let secondOfDay = now % 86_400
        try XCTSkipIf(secondOfDay > 86_380, "the UTC day is about to turn")
        let ahead = 86_396 - secondOfDay
        let west = ahead > 43_200 ? 86_400 - ahead : -ahead
        let zone = String(
            format: "<X>%@%02d:%02d:%02d", west < 0 ? "-" : "+", Int(abs(west) / 3_600), Int(abs(west) / 60 % 60), Int(abs(west) % 60))
        setenv("TZ", zone, 1)
        unsetenv("JELTO_NOW")
        let posts = PostCounter()
        let engine = Engine(post: { _ in
            posts.increment()
            return Outcome(status: 202, body: Data("{}".utf8), retryAfter: nil, isNetworkError: false, isRetryable: false)
        })
        engine.initialize(key: "prd_conform001", app: nil)
        let deadline = Date().addingTimeInterval(12)
        while posts.count < 2, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(posts.count, 2)
        XCTAssertGreaterThanOrEqual(Int64(Date().timeIntervalSince1970), now + 4)
        engine.disable()
    }

    func testNextDayChangeAcrossClockChanges() {
        let clock = Clock()
        setenv("TZ", "America/New_York", 1)
        // 2026-03-08 01:00 EST; the clocks go forward at 02:00, so Monday starts at 04:00Z.
        XCTAssertEqual(clock.nextDayChangeMS(after: 1_772_949_600_000), 1_773_014_400_000)
        XCTAssertEqual(clock.nextDayChangeMS(after: 1_773_014_400_000), 1_773_028_800_000)
        // 2026-11-01 00:30 EDT; the clocks go back at 02:00, so Monday starts at 05:00Z.
        // The UTC day turns first, and the early candidate at 04:00Z only re-arms.
        XCTAssertEqual(clock.nextDayChangeMS(after: 1_793_507_400_000), 1_793_577_600_000)
        XCTAssertEqual(clock.nextDayChangeMS(after: 1_793_577_600_000), 1_793_595_600_000)
        setenv("TZ", "Africa/Cairo", 1)
        // 2026-04-23 23:30 EET; Friday's clocks jump from 00:00 to 01:00 at 22:00Z.
        XCTAssertEqual(clock.nextDayChangeMS(after: 1_776_979_800_000), 1_776_981_600_000)
    }

    func testInstantsWithoutACalendarDateUseTheUTCDay() throws {
        setenv("TZ", "America/Los_Angeles", 1)
        let far = try XCTUnwrap(Instant(decimal: "922337203685477580812345"))
        for instant in [far, Instant(.max), Instant(.min)] {
            let days = Clock().heartbeatDays(at: instant)
            XCTAssertEqual(days.local, days.utc)
        }
        XCTAssertEqual(Clock().heartbeatDays(at: Instant(-1)), HeartbeatDays(utc: "-1", local: "-1"))
    }

    func testSlugChangeKeepsTheInstall() throws {
        var ids = Set<String>()
        for slug in [nil, "mac", "desktop", nil] as [String?] {
            setenv("TZ", "UTC", 1)
            setenv("JELTO_NOW", String(mondayEveningLA), 1)
            let engine = Engine(post: { _ in Outcome(status: 0, body: Data(), retryAfter: nil, isNetworkError: true, isRetryable: true) })
            engine.initialize(key: "prd_conform001", app: slug)
            ids.insert(engine.installID())
        }
        XCTAssertEqual(ids.count, 1)
    }
}
