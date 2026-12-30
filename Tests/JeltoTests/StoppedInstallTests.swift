import XCTest

@_spi(Conformance) @testable import Jelto

/// An install the server answered `stopped` was not stored: it stays queued and unclaimed, and the
/// same event goes out once the stop ends.
final class StoppedInstallTests: XCTestCase {
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var bodies: [Data] = []
        private var answers: [(Int) -> String]
        init(_ answers: [(Int) -> String]) { self.answers = answers }

        func post(_ body: Data) -> Outcome {
            lock.lock()
            defer { lock.unlock() }
            bodies.append(body)
            let count = Server.events(body).count
            let answer = answers.isEmpty ? "{}" : answers.removeFirst()(count)
            return Outcome(status: 202, body: Data(answer.utf8), retryAfter: nil, isNetworkError: false, isRetryable: false)
        }
        private static func events(_ body: Data) -> [[String: Any]] {
            ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any])?["e"] as? [[String: Any]] ?? []
        }
        func requests() -> [[[String: Any]]] {
            lock.lock()
            defer { lock.unlock() }
            return bodies.map(Server.events)
        }
        func names() -> [[String]] { requests().map { $0.compactMap { $0["n"] as? String } } }
        func installs() -> [String] {
            requests().joined().filter { $0["n"] as? String == "install" }.compactMap { $0["id"] as? String }
        }
    }

    private var directory = FileManager.default.temporaryDirectory

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        setenv("JELTO_STATE_DIR", directory.path, 1)
        setenv("JELTO_APP_VERSION", "1.0.0", 1)
        setenv("JELTO_ENDPOINT", "http://127.0.0.1:1/v1/e", 1)
        setenv("TZ", "UTC", 1)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        for name in ["JELTO_STATE_DIR", "JELTO_APP_VERSION", "JELTO_ENDPOINT", "JELTO_NOW", "TZ"] { unsetenv(name) }
        super.tearDown()
    }

    private func stopped(until: Int? = nil) -> (Int) -> String {
        { count in
            let rejected = (0..<count).map { #"{"i":\#($0),"reason":"stopped"}"# }.joined(separator: ",")
            let stop = until.map { #","stop":{"until":\#($0),"scope":"app"}"# } ?? ""
            return #"{"rejected":[\#(rejected)]\#(stop)}"#
        }
    }

    private func launch(_ server: Server, at ms: Int64) -> Engine {
        setenv("JELTO_NOW", String(ms), 1)
        let engine = Engine(post: server.post)
        engine.initialize(key: "prd_conform001", app: nil)
        settle(engine, at: ms)
        settle(engine, at: ms + 3_000)
        return engine
    }

    private func settle(_ engine: Engine, at ms: Int64) {
        engine.clock.pin(to: Instant(ms))
        XCTAssertTrue(engine.awaitBarrier(engine.openBarrier(), timeoutMS: 2_000))
    }

    private var claimed: Bool { Store(directory: directory).load().installClaimed }

    func testRunningEngineSendsTheSameInstallAfterTheStop() {
        let server = Server([stopped(until: 3_600)])
        let engine = launch(server, at: 0)
        settle(engine, at: 1_800_000)
        XCTAssertEqual(server.names(), [["heartbeat", "install"]])
        XCTAssertFalse(claimed)
        settle(engine, at: 3_600_000)
        XCTAssertEqual(server.names(), [["heartbeat", "install"], ["heartbeat"], ["install"]])
        XCTAssertEqual(Set(server.installs()).count, 1)
        XCTAssertTrue(claimed)
    }

    func testRelaunchAfterTheStopSendsTheProbeAndThenTheInstall() {
        let server = Server([stopped(until: 3_600)])
        _ = launch(server, at: 0)
        _ = launch(server, at: 7_200_000)
        XCTAssertEqual(server.names(), [["heartbeat", "install"], ["heartbeat"], ["install"]])
        XCTAssertEqual(Set(server.installs()).count, 1)
        XCTAssertTrue(claimed)
        _ = launch(server, at: 10_800_000)
        XCTAssertEqual(server.names().count, 3)
    }

    func testRejectionWithoutAStopDoesNotLoop() {
        let server = Server([stopped(), stopped()])
        let engine = launch(server, at: 0)
        settle(engine, at: 3_600_000)
        XCTAssertEqual(server.names().count, 1)
        engine.track(name: "x", props: nil)
        settle(engine, at: 3_605_000)
        settle(engine, at: 7_200_000)
        XCTAssertEqual(server.names(), [["heartbeat", "install"], ["install", "x"]])
        engine.track(name: "y", props: nil)
        settle(engine, at: 7_205_000)
        XCTAssertEqual(server.names().last, ["install", "y"])
        XCTAssertTrue(claimed)
    }

    func testStopAlreadyPastOwesOneProbeOnly() {
        for until in [1, 3] { // seconds; the answers arrive at 3 000 ms
            let server = Server(Array(repeating: stopped(until: until), count: 20))
            let engine = launch(server, at: 0)
            settle(engine, at: 3_600_000)
            XCTAssertEqual(server.names(), [["heartbeat", "install"], ["heartbeat"]], "until \(until)")
            XCTAssertFalse(claimed)
            engine.disable()
        }
    }

    func testPermanentRejectionStillClaims() {
        let server = Server([{ _ in #"{"rejected":[{"i":1,"reason":"invalid_field","field":"props"}]}"# }])
        _ = launch(server, at: 0)
        XCTAssertTrue(claimed)
        _ = launch(server, at: 7_200_000)
        XCTAssertEqual(server.names(), [["heartbeat", "install"]])
    }
}
