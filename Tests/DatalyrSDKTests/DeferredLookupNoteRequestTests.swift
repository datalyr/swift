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
                    } else {
                        self.keepReading(connection)
                    }
                }
            }
            listener.start(queue: queue)
            XCTAssertEqual(ready.wait(timeout: .now() + 10), .success, "the test server did not start")
        }

        private func keepReading(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
                guard let self = self, let data = data else { return }
                self.received.append(data)
                if !isComplete, error == nil { self.keepReading(connection) }
            }
        }

        var bytes: [UInt8] { queue.sync { Array(received) } }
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
            + "Accept-Encoding: identity\r\nUser-Agent: DatalyrSDK-iOS/\(DatalyrVersion.current)\r\n\r\n")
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

    func testTheLimitAfterAnAnswerChangesNothing() async throws {
        let server = try Server(pieces: [Self.answer])
        defer { server.stop() }
        let answers = Answers()
        let request = IPv4NoteRequest(timeLimit: 3) { answers.append($0) }
        request.start(host: "127.0.0.1", port: server.port, parameters: IPv4Note.onlyIPv4(.tcp)!, headers: Self.headers)
        try await Task.sleep(nanoseconds: 3_500_000_000)
        withExtendedLifetime(request) { XCTAssertEqual(answers.all, [Self.json]) }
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

    /// What the real request offers in its first TLS message, which is readable by anyone.
    func testTheRealRequestOffersOnlyTLS12AndNewerAndHTTP11() async throws {
        let server = try Server(pieces: [])
        defer { server.stop() }
        let answers = Answers()
        let request = IPv4NoteRequest(timeLimit: 10) { answers.append($0) }
        request.start(host: "localhost", port: server.port, parameters: try XCTUnwrap(IPv4Note.parameters()), headers: Self.headers)
        let deadline = Date().addingTimeInterval(9)
        while Self.extensions(ofClientHello: server.bytes) == nil && Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let offered = try XCTUnwrap(Self.extensions(ofClientHello: server.bytes), "no TLS greeting: \(server.bytes.count) bytes")
        let versions = try XCTUnwrap(offered[43], "supported_versions").dropFirst()
        let pairs = stride(from: versions.startIndex, to: versions.endIndex, by: 2).map { Int(versions[$0]) << 8 | Int(versions[$0 + 1]) }
        // 0x?A?A are place-holders that stand for no version.
        XCTAssertEqual(Set(pairs.filter { $0 & 0x0F0F != 0x0A0A }), [0x0303, 0x0304], "TLS 1.2 and 1.3")
        XCTAssertEqual(offered[16].map { String(decoding: $0.dropFirst(3), as: UTF8.self) }, "http/1.1")
        XCTAssertEqual(offered[0].map { String(decoding: $0.dropFirst(5), as: UTF8.self) }, "localhost", "asked by name")
        withExtendedLifetime(request) {}
    }

    /// The extensions by number, or nil while not all of the message is here.
    private static func extensions(ofClientHello bytes: [UInt8]) -> [Int: [UInt8]]? {
        var hello: [UInt8] = []
        var record = 0
        while record + 5 <= bytes.count {
            let end = record + 5 + Int(bytes[record + 3]) << 8 + Int(bytes[record + 4])
            guard bytes[record] == 22, end <= bytes.count else { break }
            hello += bytes[(record + 5)..<end]
            record = end
        }
        guard hello.count > 4, hello[0] == 1,
              hello.count >= 4 + Int(hello[1]) << 16 + Int(hello[2]) << 8 + Int(hello[3]) else { return nil }
        let number = { (at: Int) in Int(hello[at]) << 8 + Int(hello[at + 1]) }
        var at = 38                          // type, length, version, random
        at += 1 + Int(hello[at])             // session id
        at += 2 + number(at)                 // cipher suites
        at += 1 + Int(hello[at])             // compression
        let end = at + 2 + number(at)
        at += 2
        var found: [Int: [UInt8]] = [:]
        while at + 4 <= end {
            let size = number(at + 2)
            found[number(at)] = Array(hello[(at + 4)..<(at + 4 + size)])
            at += 4 + size
        }
        return found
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
        for line in ["X-Datalyr-Ticket: \(Self.ticket)", "X-Datalyr-Anonymous-Id: \(Self.anonymousId)", "Accept-Encoding: identity",
                     "User-Agent: DatalyrSDK-iOS/\(DatalyrVersion.current)"] {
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
