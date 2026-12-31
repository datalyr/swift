import Foundation
import Network

/// The IPv4 note. If the server asks for it when the install lookup found nothing, the SDK makes
/// one extra request over IPv4. The answer, a signed text the app does not read, goes with the
/// `$attribution_match` event of that lookup and is used to match the install to its ad tap.
/// It follows the workspace's install-matching setting; the server alone decides when to ask.
internal enum IPv4Note {
    /// Event property the note travels in.
    static let field = "ip_v4_token"
    static let defaultHost = "api.datalyr.com"
    static let path = "/attribution/ip-echo"
    /// Longest the event waits for the note. App start never does.
    static let timeLimit: TimeInterval = 3
    static let maxTextLength = 512
    static let maxHostLength = 100

    /// What a lookup answer asks for.
    struct Ask: Equatable {
        let ticket: String
        /// nil: the default way.
        let host: String?
    }

    /// Asks once and calls back once, with the body of the answer or nil.
    typealias Request = (_ ask: Ask, _ anonymousId: String, _ completion: @escaping (String?) -> Void) -> Void

    /// nil where the SDK only builds for tests: no request there.
    static let platformRequest: Request? = {
        #if os(iOS)
        return IPv4Note.send
        #else
        return nil
        #endif
    }()

    // MARK: Rules

    /// What a lookup answer asks for, or nil when it does not ask.
    static func ask(fromLookupAnswer json: [String: Any]) -> Ask? {
        guard isBool(json["found"], false), isBool(json["install_alt_ip_shadow"], true),
              let ticket = json["install_alt_ip_ticket"] as? String, isSignedText(ticket, version: "t1") else { return nil }
        guard let named = json["install_alt_ip_host"] else { return Ask(ticket: ticket, host: nil) }
        // Another host than the one that was named is never asked instead.
        guard let host = named as? String, isAcceptedHost(host) else { return nil }
        return Ask(ticket: ticket, host: host)
    }

    /// The note in the body of the answer, or nil.
    static func note(fromBody body: String) -> String? {
        guard let json = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
              let note = json["token"] as? String, isSignedText(note, version: "v2") else { return nil }
        return note
    }

    static func isAcceptedHost(_ host: String) -> Bool {
        host.utf8.count <= maxHostLength
            && matches(host, #"(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+datalyr\.com"#)
    }

    static func isAcceptedAnonymousId(_ id: String) -> Bool {
        matches(id, "[A-Za-z0-9._:-]{8,128}")
    }

    private static func isSignedText(_ text: String, version: String) -> Bool {
        text.utf8.count <= maxTextLength && matches(text, "\(version)\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+")
    }

    /// The whole text, a line break at its end included.
    private static func matches(_ text: String, _ pattern: String) -> Bool {
        text.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }

    /// A real true or false: a 1 or 0 is not one.
    private static func isBool(_ value: Any?, _ expected: Bool) -> Bool {
        guard let value = value, isBoolean(value) else { return false }
        return (value as? Bool) == expected
    }

    // MARK: Asking

    /// The note, or nil after any failure, after the time limit and after `stop`, whatever
    /// `request` does.
    static func fetch(_ ask: Ask, anonymousId: String, with request: Request, stop: Stop = Stop()) async -> String? {
        let body: String? = await withCheckedContinuation { continuation in
            let answer = FirstAnswer(continuation)
            stop.whenCalled { answer.give(nil) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeLimit) { answer.give(nil) }
            request(ask, anonymousId) { answer.give($0) }
        }
        return body.flatMap(note(fromBody:))
    }

    /// Ends the wait for a note before its time is over.
    final class Stop: @unchecked Sendable {
        private let lock = NSLock()
        private var isCalled = false
        private var action: (() -> Void)?

        /// Runs `action` when call() is called, or now if it was.
        func whenCalled(_ action: @escaping () -> Void) {
            let isLate: Bool = lock.withLock {
                if !isCalled { self.action = action }
                return isCalled
            }
            if isLate { action() }
        }

        func call() {
            let waiting: (() -> Void)? = lock.withLock {
                isCalled = true
                defer { action = nil }
                return action
            }
            waiting?()
        }
    }

    /// The first call counts.
    private final class FirstAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String?, Never>?

        init(_ continuation: CheckedContinuation<String?, Never>) { self.continuation = continuation }

        func give(_ body: String?) {
            let waiting: CheckedContinuation<String?, Never>? = lock.withLock {
                defer { continuation = nil }
                return continuation
            }
            waiting?.resume(returning: body)
        }
    }

    static func send(_ ask: Ask, anonymousId: String, completion: @escaping (String?) -> Void) {
        guard let headers = headers(ticket: ask.ticket, anonymousId: anonymousId) else { return completion(nil) }
        if let host = ask.host {
            guard let url = URL(string: "https://\(host)\(path)") else { return completion(nil) }
            PlainNoteRequest(completion: completion).start(url: url, headers: headers)
        } else {
            guard let parameters = parameters() else { return completion(nil) }
            IPv4NoteRequest(completion: completion)
                .start(host: defaultHost, port: 443, parameters: parameters, headers: headers)
        }
    }

    static func headers(ticket: String, anonymousId: String) -> [(name: String, value: String)]? {
        // Nothing that could start another header line.
        let isPlain = { (text: String) in !text.isEmpty && text.utf8.allSatisfy { $0 > 32 && $0 < 127 } }
        guard isPlain(ticket), isPlain(anonymousId) else { return nil }
        return [
            ("X-Datalyr-Ticket", ticket),
            ("X-Datalyr-Anonymous-Id", anonymousId),
            ("Accept-Encoding", "identity"),
            // The SDK and its version, nothing about the phone.
            ("User-Agent", "DatalyrSDK-iOS/\(DatalyrVersion.current)"),
        ]
    }

    /// TLS with the usual certificate and name check, IPv4 only.
    static func parameters() -> NWParameters? {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(tls.securityProtocolOptions, "http/1.1")
        return onlyIPv4(NWParameters(tls: tls))
    }

    static func onlyIPv4(_ parameters: NWParameters) -> NWParameters? {
        guard let ip = parameters.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options else { return nil }
        ip.version = .v4
        return parameters
    }
}

/// The request over a connection of its own: URLSession cannot be told to use IPv4.
internal final class IPv4NoteRequest {
    private let queue = DispatchQueue(label: "com.datalyr.ipv4-note")
    private let timeLimit: TimeInterval
    // Below: only on `queue`.
    private var completion: ((String?) -> Void)?
    private var connection: NWConnection?
    private var reader = HTTPReader()

    init(timeLimit: TimeInterval = IPv4Note.timeLimit, completion: @escaping (String?) -> Void) {
        self.timeLimit = timeLimit
        self.completion = completion
    }

    func start(host: String, port: NWEndpoint.Port, parameters: NWParameters, headers: [(name: String, value: String)]) {
        let lines = ["GET \(IPv4Note.path) HTTP/1.1", "Host: \(host)", "Connection: close"]
            + headers.map { "\($0.name): \($0.value)" }
        let request = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)

        // The connection holds this object until finish().
        let connection = NWConnection(host: .name(host, nil), port: port, using: parameters)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                self.connection?.send(content: request, completion: .contentProcessed { error in
                    if error != nil { self.finish(nil) }
                })
                self.receive()
            case .waiting, .failed, .cancelled:
                self.finish(nil)
            default:
                break
            }
        }
        queue.async {
            self.connection = connection
            connection.start(queue: self.queue)
        }
        queue.asyncAfter(deadline: .now() + timeLimit) { [weak self] in self?.finish(nil) }
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: HTTPReader.maxBytes) { data, _, isComplete, error in
            guard self.connection != nil else { return }
            switch self.reader.add(data ?? Data(), ended: isComplete || error != nil) {
            case .needsMore: self.receive()
            case .done(200, let body): self.finish(String(data: body, encoding: .utf8))
            case .done, .failed: self.finish(nil)
            }
        }
    }

    /// The first call counts.
    private func finish(_ body: String?) {
        guard let completion = completion else { return }
        self.completion = nil
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        completion(body)
    }
}

/// An ordinary HTTPS request with the same limits: no redirect, cookie or cache.
internal final class PlainNoteRequest: NSObject, URLSessionDataDelegate {
    private let completion: (String?) -> Void
    private var body = Data()

    init(completion: @escaping (String?) -> Void) {
        self.completion = completion
    }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = IPv4Note.timeLimit
        configuration.timeoutIntervalForResource = IPv4Note.timeLimit
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        return configuration
    }

    func start(url: URL, headers: [(name: String, value: String)]) {
        var request = URLRequest(url: url)
        for header in headers { request.setValue(header.value, forHTTPHeaderField: header.name) }
        // The session holds this object until it is invalidated.
        let session = URLSession(configuration: Self.configuration(), delegate: self, delegateQueue: nil)
        session.dataTask(with: request).resume()
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        body.append(data)
        if body.count > HTTPReader.maxBytes { dataTask.cancel() }
    }

    /// Called once per task, after a cancel too.
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let isGood = error == nil && (task.response as? HTTPURLResponse)?.statusCode == 200
        completion(isGood ? String(data: body, encoding: .utf8) : nil)
    }
}
