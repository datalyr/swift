import XCTest
@testable import DatalyrSDK

/// The reader of one HTTP/1.1 answer. No network.
final class HTTPReaderTests: XCTestCase {

    private typealias Progress = HTTPReader.Progress

    private static let json = #"{"family":"v4","token":"v2.a.b"}"#
    private static let head = "HTTP/1.1 200 OK\r\n"
    private static let withLength = "\(head)Content-Type: application/json\r\nCONTENT-LENGTH:  \(json.utf8.count) \r\n\r\n\(json)"
    private static let inChunks = "\(head)Transfer-Encoding: Chunked\r\n\r\n5\r\n\(json.prefix(5))\r\n"
        + "\(String(json.utf8.count - 5, radix: 16).uppercased());name=value\r\n\(json.dropFirst(5))\r\n0\r\nTrailer: x\r\n\r\n"
    private static let good = Progress.done(status: 200, body: Data(json.utf8))

    private func read(_ text: String, ended: Bool = true) -> Progress {
        var reader = HTTPReader()
        return reader.add(Data(text.utf8), ended: ended)
    }

    func testBothKindsOfBodyInOnePieceAndByteByByte() {
        for answer in [Self.withLength, Self.inChunks] {
            XCTAssertEqual(read(answer), Self.good)
            var reader = HTTPReader()
            let bytes = Array(answer.utf8)
            for (index, byte) in bytes.enumerated() {
                let expected = index == bytes.count - 1 ? Self.good : .needsMore
                XCTAssertEqual(reader.add(Data([byte]), ended: false), expected, "byte \(index)")
            }
        }
    }

    func testAnAnswerThatStopsEarlyWaitsAndFailsAtTheEnd() {
        for answer in [Self.withLength, Self.inChunks] {
            for cut in 0..<answer.utf8.count {
                let start = String(decoding: Array(answer.utf8)[..<cut], as: UTF8.self)
                XCTAssertEqual(read(start, ended: false), .needsMore, "cut at \(cut)")
                XCTAssertEqual(read(start), .failed, "cut at \(cut)")
            }
        }
    }

    func testAnyOtherStatusHasNoBody() {
        XCTAssertEqual(read("HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\n\r\n"), .done(status: 404, body: Data()))
        XCTAssertEqual(read("HTTP/1.1 301 Moved\r\nLocation: https://example.com/\r\n\r\n"), .done(status: 301, body: Data()))
        XCTAssertEqual(read("\(Self.head)Content-Length: 0\r\n\r\n"), .done(status: 200, body: Data()))
    }

    func testEverythingElseFails() {
        let chunked = "\(Self.head)Transfer-Encoding: chunked\r\n\r\n"
        for (name, answer) in [
            ("no length and not chunked", "\(Self.head)\r\n\(Self.json)"),
            ("a length and chunked", "\(Self.head)Content-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"),
            ("two lengths", "\(Self.head)Content-Length: 1\r\nContent-Length: 2\r\n\r\nab"),
            ("a negative length", "\(Self.head)Content-Length: -1\r\n\r\n"),
            ("a length with a sign", "\(Self.head)Content-Length: +1\r\n\r\na"),
            ("a length that is no number", "\(Self.head)Content-Length: ten\r\n\r\n"),
            ("another transfer encoding", "\(Self.head)Transfer-Encoding: gzip, chunked\r\n\r\n0\r\n\r\n"),
            ("a header without a colon", "\(Self.head)Content-Length\r\n\r\n"),
            ("not HTTP", "hello\r\n\r\n"),
            ("HTTP/2", "HTTP/2 200 OK\r\nContent-Length: 0\r\n\r\n"),
            ("a status that is no number", "HTTP/1.1 abc OK\r\nContent-Length: 0\r\n\r\n"),
        ] {
            XCTAssertEqual(read(answer), .failed, name)
        }
        // At once, while the connection is still open.
        for size in ["xyz", "-1", "+1", "", "FFFFFFFF", "2001"] {
            XCTAssertEqual(read("\(chunked)\(size)\r\n", ended: false), .failed, "chunk size \(size)")
        }
        XCTAssertEqual(read("\(chunked)1\r\nabc\r\n0\r\n\r\n", ended: false), .failed, "a chunk longer than its size")
        XCTAssertEqual(read("\(Self.head)Content-Length: 8193\r\n\r\n", ended: false), .failed, "a length over the limit")
    }

    func testNeverMoreThan8KB() {
        var reader = HTTPReader()
        XCTAssertEqual(reader.add(Data(repeating: 97, count: 8192), ended: false), .needsMore)
        XCTAssertEqual(reader.add(Data([97]), ended: false), .failed)
    }
}
