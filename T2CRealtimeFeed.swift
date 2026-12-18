import Foundation

/// Reads the GTFS-Realtime fields used for scheduled trips and their stop updates.
nonisolated struct T2CRealtimeFeed: Sendable {
    let timestamp: Date
    let trips: [String: [Trip]]

    enum Relationship: UInt64, Sendable {
        case scheduled = 0
        case cancelled = 3
        case replaced = 5
        case deleted = 7
    }

    struct Trip: Sendable {
        let startDate: String?
        let startTime: String?
        let routeID: String?
        let relationship: Relationship
        let timestamp: Date?
        let stops: [Stop]
    }

    struct Stop: Sendable {
        let sequence: Int?
        let id: String?
        let relationship: UInt64
        let arrival: Event?
        let departure: Event?

        var skipped: Bool { relationship == 1 }
        var hasSchedule: Bool { relationship == 0 }
    }

    struct Event: Sendable {
        let time: Date?
        let delay: Int?

        func predictedTime(scheduled: Date?) -> Date? {
            if let time { return time }
            if let delay, let scheduled { return scheduled.addingTimeInterval(TimeInterval(delay)) }
            return nil
        }
    }

    init(data: Data, now: Date) throws {
        guard data.count <= 4 * 1024 * 1024 else { throw InvalidFeed.data }
        let fields = try Message(Array(data)[...])
        guard let header = try fields.message(1),
              header.number(2) ?? 0 == 0,
              let seconds = header.number(3),
              seconds <= UInt64(Int64.max) else { throw InvalidFeed.data }
        let timestamp = Date(timeIntervalSince1970: TimeInterval(seconds))
        guard Self.isFresh(timestamp, at: now) else { throw InvalidFeed.data }
        self.timestamp = timestamp

        var trips: [String: [Trip]] = [:]
        for entity in try fields.messages(2) where entity.number(2) != 1 {
            guard let update = try entity.message(3), let descriptor = try update.message(1),
                  let id = descriptor.string(1), !id.isEmpty else { continue }
            guard let relationship = Relationship(rawValue: descriptor.number(4) ?? 0) else { continue }
            let updateTime = update.number(4).map { Date(timeIntervalSince1970: TimeInterval($0)) }
            guard updateTime.map({ Self.isFresh($0, at: now) }) ?? true else { continue }
            let stops = try update.messages(2).map { stop in
                Stop(
                    sequence: stop.number(1).flatMap(Int.init(exactly:)),
                    id: stop.string(4), relationship: stop.number(5) ?? 0,
                    arrival: try stop.message(2).map(Self.event),
                    departure: try stop.message(3).map(Self.event)
                )
            }
            trips[id, default: []].append(Trip(
                startDate: descriptor.string(3), startTime: descriptor.string(2), routeID: descriptor.string(5),
                relationship: relationship, timestamp: updateTime, stops: stops
            ))
        }
        self.trips = trips
    }

    static func isFresh(_ timestamp: Date, at now: Date) -> Bool {
        let age = now.timeIntervalSince(timestamp)
        return age >= 0 && age < T2CDeparture.realtimeLifetime
    }

    private static func event(_ fields: Message) -> Event {
        let seconds = fields.number(2).map { Int64(bitPattern: $0) }
        return Event(
            time: seconds.map { Date(timeIntervalSince1970: TimeInterval($0)) },
            delay: fields.number(1).map { Int(Int32(truncatingIfNeeded: $0)) }
        )
    }

    private enum InvalidFeed: Error {
        case data
    }

    /// The official protobuf schema uses varints and embedded messages for these fields.
    private struct Message {
        private var numbers: [UInt64: UInt64] = [:]
        private var payloads: [UInt64: [ArraySlice<UInt8>]] = [:]

        init(_ bytes: ArraySlice<UInt8>) throws {
            var reader = Reader(bytes: bytes)
            while !reader.bytes.isEmpty {
                let key = try reader.varint()
                let field = key >> 3
                guard field != 0 else { throw InvalidFeed.data }
                switch key & 7 {
                case 0:
                    numbers[field] = try reader.varint()
                case 1:
                    _ = try reader.take(8)
                case 2:
                    guard let count = Int(exactly: try reader.varint()) else { throw InvalidFeed.data }
                    payloads[field, default: []].append(try reader.take(count))
                case 5:
                    _ = try reader.take(4)
                default:
                    throw InvalidFeed.data
                }
            }
        }

        func number(_ field: UInt64) -> UInt64? { numbers[field] }

        func string(_ field: UInt64) -> String? {
            payloads[field]?.last.flatMap { String(bytes: $0, encoding: .utf8) }
        }

        func message(_ field: UInt64) throws -> Message? {
            try payloads[field]?.last.map(Message.init)
        }

        func messages(_ field: UInt64) throws -> [Message] {
            try (payloads[field] ?? []).map(Message.init)
        }
    }

    private struct Reader {
        var bytes: ArraySlice<UInt8>

        mutating func varint() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard let byte = bytes.popFirst(), shift != 63 || byte <= 1 else { throw InvalidFeed.data }
                value |= UInt64(byte & 0x7f) << shift
                if byte & 0x80 == 0 { return value }
            }
            throw InvalidFeed.data
        }

        mutating func take(_ count: Int) throws -> ArraySlice<UInt8> {
            guard count <= bytes.count else { throw InvalidFeed.data }
            let payload = bytes.prefix(count)
            bytes = bytes.dropFirst(count)
            return payload
        }
    }
}
