import Network
import XCTest
@testable import DatalyrSDK

/// The request for the IPv4 note, against a server on this machine. Contacts no other one.
final class DeferredLookupNoteRequestTests: XCTestCase {

    private static let json = #"{"family":"v4","token":"v2.a.b"}"#
    private static let answer = "HTTP/1.1 200 OK\r\nContent-Length: \(json.utf8.count)\r\n\r\n\(json)"
    private static let ticket = "t1.dGlja2V0.c2ln"
    private static let anonymousId = "anon_2b6f0c1e-1111-4222-8333-444455556666"
    private static let headers = IPv4Note.headers(ticket: ticket, anonymousId: anonymousId)!

    /// Answers every connection with `pieces` and, if `closes`, ends it.
    private final class Server {
        private let queue = DispatchQueue(label: "test-server")
        private let listener: NWListener
        private var received = Data()
        private var connections: [NWConnection] = []

        init(address: String = "127.0.0.1", pieces: [String], closes: Bool = false) throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(address), port: .any)
            listener = try NWListener(using: parameters)
            let ready = DispatchSemaphore(value: 0)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
            listener.newConnectionHandler = { [unowned self] connection in
                self.connections.append(connection)
                connection.start(queue: self.queue)
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
                    self.received.append(data ?? Data())
                    for piece in pieces { connection.send(content: Data(piece.utf8), completion: .idempotent) }
                    if closes {
                        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
                    }
                }
            }
            listener.start(queue: queue)
            XCTAssertEqual(ready.wait(timeout: .now() + 10), .success, "the test server did not start")
        }

        var port: NWEndpoint.Port { listener.port! }
        var text: String { queue.sync { String(decoding: received, as: UTF8.self) } }
        var count: Int { queue.sync { connections.count } }
        func stop() {
            queue.sync {
                listener.cancel()
                connections.forEach { $0.cancel() }
            }
        }
    }

    private final class Answers {
        private let lock = NSLock()
        private var _all: [String?] = []
        func append(_ body: String?) { lock.withLock { _all.append(body) } }
        var all: [String?] { lock.withLock { _all } }
    }

    private func waitForFirst(_ answers: Answers) async {
        let deadline = Date().addingTimeInterval(20)
        while answers.all.isEmpty && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        // Long enough for a second one, which must not come.
        try? await Task.sleep(nanoseconds: 200_000_000)
    }

    private func ask(_ server: Server, host: String = "127.0.0.1", timeLimit: TimeInterval = 10) async -> [String?] {
        let answers = Answers()
        IPv4NoteRequest(timeLimit: timeLimit) { answers.append($0) }
            .start(host: host, port: server.port, parameters: IPv4Note.onlyIPv4(.tcp)!, headers: Self.headers)
        await waitForFirst(answers)
        return answers.all
    }

    private func askPlainly(_ server: Server) async -> [String?] {
        let answers = Answers()
        PlainNoteRequest { answers.append($0) }
            .start(url: URL(string: "http://127.0.0.1:\(server.port)\(IPv4Note.path)")!, headers: Self.headers)
        await waitForFirst(answers)
        return answers.all
    }

    // MARK: - Over IPv4

    func testSendsTheseHeadersAndNoOthersAndReadsTheAnswer() async throws {
        let server = try Server(pieces: [String(Self.answer.prefix(30)), String(Self.answer.dropFirst(30))])
        defer { server.stop() }
        let answers = await ask(server)
        XCTAssertEqual(answers, [Self.json], "the connection stays open: done without waiting for its end")
        XCTAssertEqual(server.text, "GET /attribution/ip-echo HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n"
            + "X-Datalyr-Ticket: \(Self.ticket)\r\nX-Datalyr-Anonymous-Id: \(Self.anonymousId)\r\n"
            + "Accept-Encoding: identity\r\n\r\n")
    }

    func testAnythingButAWhole200IsNothing() async throws {
        for (name, pieces) in [
            ("a redirect", ["HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1/\r\nContent-Length: 0\r\n\r\n"]),
            ("400", ["HTTP/1.1 400 Bad Request\r\nContent-Length: \(Self.json.utf8.count)\r\n\r\n\(Self.json)"]),
            ("closed before the last byte", [String(Self.answer.dropLast())]),
            ("closed at once", []),
        ] {
            let server = try Server(pieces: pieces, closes: true)
            let answers = await ask(server)
            XCTAssertEqual(answers, [nil], name)
            XCTAssertEqual(server.count, 1, name)
            server.stop()
        }
    }

    func testGivesUpAtTheLimitOnce() async throws {
        for pieces in [[], [String(Self.answer.dropLast())]] {
            let server = try Server(pieces: pieces)
            let started = Date()
            let answers = await ask(server, timeLimit: 0.5)
            XCTAssertEqual(answers, [nil])
            XCTAssertLessThan(Date().timeIntervalSince(started), 5)
            server.stop()
        }
    }

    func testNoConnectionIsNothingAtOnce() async throws {
        let server = try Server(pieces: [])
        server.stop()
        try await Task.sleep(nanoseconds: 200_000_000)
        let started = Date()
        let answers = await ask(server, timeLimit: 30)
        XCTAssertEqual(answers, [nil])
        XCTAssertLessThan(Date().timeIntervalSince(started), 15, "it does not wait for a connection until the limit")
    }

    func testNeverOverIPv6() async throws {
        let server = try Server(address: "::1", pieces: [Self.answer])
        defer { server.stop() }
        let answers = await ask(server, host: "localhost")
        XCTAssertEqual(answers, [nil])
        XCTAssertEqual(server.count, 0)
        let ip = try XCTUnwrap(IPv4Note.parameters()?.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)
        XCTAssertEqual("\(ip.version)", "\(NWProtocolIP.Options.Version.v4)", "the real request too")
    }

    func testNothingStaysInMemory() async throws {
        let server = try Server(pieces: [])
        defer { server.stop() }
        weak var request: IPv4NoteRequest?
        let answers = Answers()
        do {
            let started = IPv4NoteRequest(timeLimit: 0.3) { answers.append($0) }
            started.start(host: "127.0.0.1", port: server.port, parameters: IPv4Note.onlyIPv4(.tcp)!, headers: Self.headers)
            request = started
        }
        await waitForFirst(answers)
        XCTAssertEqual(answers.all, [nil])
        let deadline = Date().addingTimeInterval(10)
        while request != nil && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(request)
    }

    func testAValueThatCouldStartAnotherHeaderIsNotSent() {
        for bad in ["", "a b", "a\r\nX: y", "é"] {
            XCTAssertNil(IPv4Note.headers(ticket: bad, anonymousId: Self.anonymousId))
            XCTAssertNil(IPv4Note.headers(ticket: Self.ticket, anonymousId: bad))
        }
    }

    // MARK: - The ordinary request

    func testTheOrdinaryRequestSendsTheSameAndReadsTheAnswer() async throws {
        let server = try Server(pieces: [Self.answer])
        defer { server.stop() }
        let answers = await askPlainly(server)
        XCTAssertEqual(answers, [Self.json])
        XCTAssertTrue(server.text.hasPrefix("GET /attribution/ip-echo HTTP/1.1\r\n"), server.text)
        for line in ["X-Datalyr-Ticket: \(Self.ticket)", "X-Datalyr-Anonymous-Id: \(Self.anonymousId)", "Accept-Encoding: identity"] {
            XCTAssertTrue(server.text.contains("\r\n\(line)\r\n"), line)
        }
        XCTAssertFalse(server.text.lowercased().contains("api-key"))
    }

    func testTheOrdinaryRequestFollowsNoRedirectAndReadsNoMoreThan8KB() async throws {
        let target = try Server(pieces: [Self.answer])
        defer { target.stop() }
        for (name, answer) in [
            ("a redirect", "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(target.port)/\r\nContent-Length: 0\r\n\r\n"),
            ("404", "HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\n\r\n{}"),
            ("too large", "HTTP/1.1 200 OK\r\nContent-Length: 9000\r\n\r\n" + String(repeating: "a", count: 9000)),
        ] {
            let server = try Server(pieces: [answer])
            let answers = await askPlainly(server)
            XCTAssertEqual(answers, [nil], name)
            server.stop()
        }
        XCTAssertEqual(target.count, 0, "the redirect was not followed")
    }

    func testTheOrdinaryRequestHasNoCookiesOrCacheAndTheSameLimit() {
        let configuration = PlainNoteRequest.configuration()
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertNil(configuration.urlCache)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 3)
        XCTAssertEqual(configuration.tlsMinimumSupportedProtocolVersion, .TLSv12)
    }
}
