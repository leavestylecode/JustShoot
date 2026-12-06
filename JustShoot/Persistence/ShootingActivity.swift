import Foundation

/// Hours are grouped by the local Gregorian date and clock hour at capture time.
struct ShootingActivityHours: Codable, Equatable, Sendable {
    private(set) var counts: [UInt16: UInt32] = [:]

    static func bucket(at date: Date, timeZone: TimeZone) -> (year: Int, hour: UInt16) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let day = calendar.ordinality(of: .day, in: .year, for: date) ?? 1
        return (calendar.component(.year, from: date), UInt16((day - 1) * 24 + calendar.component(.hour, from: date)))
    }

    mutating func record(hour: UInt16) {
        let count = counts[hour, default: 0]
        if count < .max { counts[hour] = count + 1 }
    }

    mutating func add(_ other: Self) {
        for (hour, count) in other.counts {
            let (sum, overflow) = counts[hour, default: 0].addingReportingOverflow(count)
            counts[hour] = overflow ? .max : sum
        }
    }

    /// A single installation's cumulative uploads can be replayed in any order.
    func mergingReplica(_ other: Self) -> Self {
        Self(counts: counts.merging(other.counts, uniquingKeysWith: max))
    }

    init(counts: [UInt16: UInt32] = [:]) {
        self.counts = counts
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let data = try container.decode(Data.self)
        guard data.count.isMultiple(of: 6), data.count <= 366 * 24 * 6 else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid shooting activity size")
        }
        counts = try data.withUnsafeBytes { bytes in
            var decoded: [UInt16: UInt32] = [:]
            for offset in stride(from: 0, to: bytes.count, by: 6) {
                let hour = UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                let count = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 2, as: UInt32.self))
                guard hour < 366 * 24, count > 0, decoded.updateValue(count, forKey: hour) == nil else {
                    throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid shooting activity hour")
                }
            }
            return decoded
        }
    }

    func encode(to encoder: any Encoder) throws {
        var data = Data(capacity: counts.count * 6)
        for (hour, count) in counts {
            withUnsafeBytes(of: hour.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: count.littleEndian) { data.append(contentsOf: $0) }
        }
        var container = encoder.singleValueContainer()
        try container.encode(data)
    }
}

struct ShootingActivityReplica: Codable, Equatable, Sendable {
    let model: String
    var hours: ShootingActivityHours

    static func recordName(accountID: String, installationID: UUID, year: Int) -> String {
        "shooting-activity-v1-\(accountID)-\(installationID)-\(year)"
    }
}
