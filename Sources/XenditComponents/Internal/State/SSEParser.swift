//
//  SSEParser.swift
//  XenditComponents
//

import Foundation

/// A single parsed Server-Sent Event frame.
struct SSEEvent: Equatable {
    let event: String
    let data: String
    let id: String?
}

/// Incremental, chunk-safe parser implementing the WHATWG Server-Sent Events
/// wire format (`text/event-stream`).
struct SSEParser {
    private static let cr: UInt8 = 0x0D
    private static let lf: UInt8 = 0x0A
    private static let utf8BOM: [UInt8] = [0xEF, 0xBB, 0xBF]

    private(set) var lastEventId: String?
    private(set) var retryMilliseconds: Int?

    private var lineBuffer = Data()
    private var lastByteWasCR = false
    private var hasProcessedFirstLine = false

    private var eventType: String?
    private var dataLines: [String] = []

    /// Feeds raw bytes from the HTTP response body and returns any complete events
    /// dispatched by blank line delimiters in this chunk.
    mutating func feed(_ chunk: Data) -> [SSEEvent] {
        var events: [SSEEvent] = []

        for byte in chunk {
            if lastByteWasCR {
                lastByteWasCR = false
                if byte == Self.lf {
                    continue
                }
            }

            if byte == Self.cr {
                lastByteWasCR = true
                processLine(lineBuffer, into: &events)
                lineBuffer.removeAll(keepingCapacity: true)
            } else if byte == Self.lf {
                processLine(lineBuffer, into: &events)
                lineBuffer.removeAll(keepingCapacity: true)
            } else {
                lineBuffer.append(byte)
            }
        }

        return events
    }

    /// Resets per-connection buffers when reconnecting, while preserving
    /// `lastEventId` and `retryMilliseconds` per the EventSource specification.
    mutating func resetForReconnect() {
        lineBuffer.removeAll(keepingCapacity: false)
        lastByteWasCR = false
        hasProcessedFirstLine = false
        eventType = nil
        dataLines.removeAll(keepingCapacity: false)
    }

    private mutating func processLine(_ rawLine: Data, into events: inout [SSEEvent]) {
        var bytes = rawLine
        if !hasProcessedFirstLine {
            hasProcessedFirstLine = true
            if bytes.starts(with: Self.utf8BOM) {
                bytes = bytes.dropFirst(Self.utf8BOM.count)
            }
        }

        let line = String(decoding: bytes, as: UTF8.self)

        // Blank line dispatches the accumulated event.
        if line.isEmpty {
            if !dataLines.isEmpty {
                let name = eventType.flatMap { $0.isEmpty ? nil : $0 } ?? "message"
                let data = dataLines.joined(separator: "\n")
                events.append(SSEEvent(event: name, data: data, id: lastEventId))
            }
            eventType = nil
            dataLines.removeAll(keepingCapacity: true)
            return
        }

        // Comment line (starts with ':') is ignored.
        if line.first == ":" {
            return
        }

        let field: String
        var value: String
        if let colonIndex = line.firstIndex(of: ":") {
            field = String(line[..<colonIndex])
            value = String(line[line.index(after: colonIndex)...])
            if value.first == " " {
                value.removeFirst()
            }
        } else {
            field = line
            value = ""
        }

        switch field {
        case "event":
            eventType = value
        case "data":
            dataLines.append(value)
        case "id":
            if !value.contains("\u{0000}") {
                lastEventId = value
            }
        case "retry":
            if !value.isEmpty, value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }), let ms = Int(value) {
                retryMilliseconds = ms
            }
        default:
            break
        }
    }
}
