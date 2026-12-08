//
//  SSEParserTests.swift
//  XenditComponentsTests
//

import XCTest
@testable import XenditComponents

final class SSEParserTests: XCTestCase {

    func testBasicNamedEvent() {
        var parser = SSEParser()
        let raw = "event: heartbeat\ndata: {\"timestamp\":\"2026-04-04T00:00:00Z\"}\n\n"
        let events = parser.feed(Data(raw.utf8))

        XCTAssertEqual(events, [
            SSEEvent(event: "heartbeat", data: "{\"timestamp\":\"2026-04-04T00:00:00Z\"}", id: nil)
        ])
    }

    func testUnnamedEventDefaultsToMessage() {
        var parser = SSEParser()
        let events = parser.feed(Data("data: hello\n\n".utf8))

        XCTAssertEqual(events, [
            SSEEvent(event: "message", data: "hello", id: nil)
        ])
    }

    func testEmptyEventNameDefaultsToMessage() {
        var parser = SSEParser()
        let events = parser.feed(Data("event:\ndata: hello\n\n".utf8))

        XCTAssertEqual(events, [
            SSEEvent(event: "message", data: "hello", id: nil)
        ])
    }

    func testMultiLineDataJoinedWithNewline() {
        var parser = SSEParser()
        let raw = "event: update\ndata: line 1\ndata: line 2\ndata: line 3\n\n"
        let events = parser.feed(Data(raw.utf8))

        XCTAssertEqual(events, [
            SSEEvent(event: "update", data: "line 1\nline 2\nline 3", id: nil)
        ])
    }

    func testEmptyDataFieldStillDispatchesEmptyString() {
        var parser = SSEParser()
        let events = parser.feed(Data("event: heartbeat\ndata:\n\n".utf8))

        XCTAssertEqual(events, [
            SSEEvent(event: "heartbeat", data: "", id: nil)
        ])
    }

    func testStripsOnlySingleLeadingSpaceAfterColon() {
        var parser = SSEParser()
        let events = parser.feed(Data("data:  two spaces\n\n".utf8))

        XCTAssertEqual(events, [
            SSEEvent(event: "message", data: " two spaces", id: nil)
        ])
    }

    func testNoSpaceAfterColonAndEmptyChunk() {
        var parser = SSEParser()
        XCTAssertTrue(parser.feed(Data()).isEmpty)

        let events = parser.feed(Data("event:update\ndata:{\"a\":1}\n\n".utf8))
        XCTAssertEqual(events, [
            SSEEvent(event: "update", data: "{\"a\":1}", id: nil)
        ])
    }

    func testFieldWithNoColonTreatedAsEmptyValue() {
        var parser = SSEParser()
        let events = parser.feed(Data("data\n\n".utf8))

        XCTAssertEqual(events, [
            SSEEvent(event: "message", data: "", id: nil)
        ])
    }

    func testCommentsAndBlankLinesWithoutDataAreIgnoredAndResetEventType() {
        var parser = SSEParser()
        let raw = ": keepalive comment\nevent: orphan\n\n\ndata: after\n\n"
        let events = parser.feed(Data(raw.utf8))

        XCTAssertEqual(events, [
            SSEEvent(event: "message", data: "after", id: nil)
        ])
    }

    func testLineEndingsCRLFAndCR() {
        var parser = SSEParser()
        let raw = "event: a\r\ndata: 1\r\n\r\nevent: b\rdata: 2\r\r"
        let events = parser.feed(Data(raw.utf8))

        XCTAssertEqual(events, [
            SSEEvent(event: "a", data: "1", id: nil),
            SSEEvent(event: "b", data: "2", id: nil)
        ])
    }

    func testCRLFSplitAcrossChunks() {
        var parser = SSEParser()
        var all: [SSEEvent] = []
        all += parser.feed(Data("event: update\r".utf8))
        XCTAssertTrue(all.isEmpty)
        all += parser.feed(Data("\ndata: ok\r".utf8))
        XCTAssertTrue(all.isEmpty)
        all += parser.feed(Data("\n\r".utf8))
        XCTAssertEqual(all, [SSEEvent(event: "update", data: "ok", id: nil)])
        all += parser.feed(Data("\n".utf8))
        XCTAssertEqual(all.count, 1)
    }

    func testSingleByteChunkingWithMultiByteUTF8() {
        var parser = SSEParser()
        let payload = "event: update\ndata: Halo 🎉 ชำระเงิน Thành công\n\nevent: final\ndata: {\"ok\":true}\n\n"
        let bytes = Array(payload.utf8)

        var events: [SSEEvent] = []
        for byte in bytes {
            events += parser.feed(Data([byte]))
        }

        XCTAssertEqual(events, [
            SSEEvent(event: "update", data: "Halo 🎉 ชำระเงิน Thành công", id: nil),
            SSEEvent(event: "final", data: "{\"ok\":true}", id: nil)
        ])
    }

    func testStripsLeadingUTF8BOMEvenWhenSplitAcrossChunks() {
        var parser = SSEParser()
        var events: [SSEEvent] = []
        events += parser.feed(Data([0xEF, 0xBB]))
        events += parser.feed(Data([0xBF]) + Data("event: heartbeat\ndata: {}\n\n".utf8))

        XCTAssertEqual(events, [
            SSEEvent(event: "heartbeat", data: "{}", id: nil)
        ])
    }

    func testIncompleteTrailingEventNotDispatched() {
        var parser = SSEParser()
        let events = parser.feed(Data("event: update\ndata: partial\n".utf8))
        XCTAssertTrue(events.isEmpty)
    }

    func testLastEventIdPersistsAndRejectsNull() {
        var parser = SSEParser()
        let raw = "id: evt-1\ndata: first\n\ndata: second\n\nid: bad\u{0000}id\ndata: third\n\nid:\ndata: fourth\n\n"
        let events = parser.feed(Data(raw.utf8))

        XCTAssertEqual(events, [
            SSEEvent(event: "message", data: "first", id: "evt-1"),
            SSEEvent(event: "message", data: "second", id: "evt-1"),
            SSEEvent(event: "message", data: "third", id: "evt-1"),
            SSEEvent(event: "message", data: "fourth", id: "")
        ])
        XCTAssertEqual(parser.lastEventId, "")
    }

    func testRetryFieldParsing() {
        var parser = SSEParser()
        _ = parser.feed(Data("retry: 2500\n\n".utf8))
        XCTAssertEqual(parser.retryMilliseconds, 2500)

        // Invalid retry values must be ignored.
        _ = parser.feed(Data("retry: abc\nretry: -10\nretry: 12ms\nretry: \n\n".utf8))
        XCTAssertEqual(parser.retryMilliseconds, 2500)

        _ = parser.feed(Data("retry: 0\n\n".utf8))
        XCTAssertEqual(parser.retryMilliseconds, 0)
    }

    func testResetForReconnectClearsPartialBuffersButPreservesIdAndRetry() {
        var parser = SSEParser()
        _ = parser.feed(Data("id: 42\nretry: 1500\nevent: partial\ndata: incomplete".utf8))

        parser.resetForReconnect()

        XCTAssertEqual(parser.lastEventId, "42")
        XCTAssertEqual(parser.retryMilliseconds, 1500)

        let events = parser.feed(Data([0xEF, 0xBB, 0xBF]) + Data("data: fresh\n\n".utf8))
        XCTAssertEqual(events, [
            SSEEvent(event: "message", data: "fresh", id: "42")
        ])
    }
}
