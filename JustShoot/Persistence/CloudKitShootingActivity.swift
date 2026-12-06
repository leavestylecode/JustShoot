import CloudKit
import Foundation

actor CloudKitShootingActivity: ShootingActivityCloud {
    private static let recordType = "ShootingActivity"
    private static let payloadKey = "dataV1"
    private lazy var container = CKContainer.default()

    func accountID() async throws -> String? {
        try await container.authenticatedRecordName()
    }

    func upload(_ replica: ShootingActivityReplica, year: Int, recordName: String, accountID: String) async throws {
        let database = container.privateCloudDatabase
        let recordID = CKRecord.ID(recordName: recordName)
        for attempt in 0..<3 {
            try Task.checkCancellation()
            let record: CKRecord
            var merged = replica
            do {
                let fetched = try await database.record(for: recordID)
                let remote = try decode(fetched)
                merged.hours = merged.hours.mergingReplica(remote.hours)
                guard merged != remote else { return }
                record = fetched
            } catch let error as CKError where error.code == .unknownItem {
                record = CKRecord(recordType: Self.recordType, recordID: recordID)
            }

            guard try await self.accountID() == accountID else { throw CancellationError() }
            try Task.checkCancellation()
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            record["year"] = NSNumber(value: year)
            record.encryptedValues[Self.payloadKey] = try encoder.encode(merged) as NSData
            do {
                _ = try await database.save(record)
                return
            } catch let error as CKError where error.code == .serverRecordChanged && attempt < 2 {
                continue
            }
        }
        throw CKError(.serverRecordChanged)
    }

    func history(forYear year: Int, accountID: String) async throws -> [String: ShootingActivityReplica] {
        let database = container.privateCloudDatabase
        let query = CKQuery(recordType: Self.recordType, predicate: NSPredicate(format: "year == %@", NSNumber(value: year)))
        let prefix = "shooting-activity-v1-\(accountID)-"
        var page = try await database.records(matching: query, desiredKeys: [Self.payloadKey])
        var history: [String: ShootingActivityReplica] = [:]
        while true {
            try Task.checkCancellation()
            for (id, result) in page.matchResults where id.recordName.hasPrefix(prefix) {
                history[id.recordName] = try decode(result.get())
            }
            guard let cursor = page.queryCursor else { return history }
            page = try await database.records(continuingMatchFrom: cursor, desiredKeys: [Self.payloadKey])
        }
    }

    private func decode(_ record: CKRecord) throws -> ShootingActivityReplica {
        guard let data = record.encryptedValues[Self.payloadKey] as? Data else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try PropertyListDecoder().decode(ShootingActivityReplica.self, from: data)
    }
}
