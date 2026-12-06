import Foundation
import XCTest
@testable import JustShoot

private actor ShootingActivityCloudStub: ShootingActivityCloud {
    private var account: String?
    private var reportsFailureAfterSaving = false
    private var records: [String: [Int: [String: ShootingActivityReplica]]] = [:]

    func signIn(_ account: String) { self.account = account }
    func failAfterNextSave() { reportsFailureAfterSaving = true }
    func accountID() async throws -> String? { account }

    func upload(_ replica: ShootingActivityReplica, year: Int, recordName: String, accountID: String) async throws {
        guard account == accountID else { throw CancellationError() }
        var stored = replica
        if let remote = records[accountID]?[year]?[recordName] {
            stored.hours = remote.hours.mergingReplica(replica.hours)
        }
        records[accountID, default: [:]][year, default: [:]][recordName] = stored
        if reportsFailureAfterSaving {
            reportsFailureAfterSaving = false
            throw URLError(.networkConnectionLost)
        }
    }

    func history(forYear year: Int, accountID: String) async throws -> [String: ShootingActivityReplica] {
        records[accountID]?[year] ?? [:]
    }
}

@MainActor
final class ShootingActivityTests: XCTestCase {
    private let model = "iPhone18,3"
    private let utc = TimeZone(secondsFromGMT: 0)!
    private let date = Date(timeIntervalSince1970: 1_788_950_000)

    func testHourBucketsUseTheLocalDateAndYear() throws {
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2024-12-31T23:45:00Z"))
        let utcBucket = ShootingActivityHours.bucket(at: date, timeZone: utc)
        let localBucket = ShootingActivityHours.bucket(at: date, timeZone: TimeZone(secondsFromGMT: 19_800)!)
        XCTAssertEqual(utcBucket.year, 2024)
        XCTAssertEqual(utcBucket.hour, 8_783)
        XCTAssertEqual(localBucket.year, 2025)
        XCTAssertEqual(localBucket.hour, 5)
    }

    func testRepeatedPressesWithinTheHourHaveAConstantPayloadSize() throws {
        var hours = ShootingActivityHours()
        hours.record(hour: 123)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let onePress = try encoder.encode(hours)
        for _ in 0..<10_000 { hours.record(hour: 123) }
        let manyPresses = try encoder.encode(hours)
        XCTAssertEqual(onePress.count, manyPresses.count)
        XCTAssertEqual(try PropertyListDecoder().decode(ShootingActivityHours.self, from: manyPresses).counts, [123: 10_001])
    }

    func testOfflineCountsSurviveRestartAndRetryAfterTheServerAlreadySaved() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = ShootingActivityCloudStub()
        let first = makeStore(in: directory, cloud: cloud)
        await first.recordShutter(at: date, timeZone: utc)
        await first.synchronize()

        let restarted = makeStore(in: directory, cloud: cloud)
        let bucket = ShootingActivityHours.bucket(at: date, timeZone: utc)
        let offline = try await restarted.history(forYear: bucket.year)
        XCTAssertEqual(offline[model]?.counts, [bucket.hour: 1])

        await cloud.signIn("first")
        await cloud.failAfterNextSave()
        await restarted.synchronize()
        await restarted.recordShutter(at: date, timeZone: utc)
        await restarted.synchronize()
        await restarted.synchronize()
        let records = try await cloud.history(forYear: bucket.year, accountID: "first")
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.values.first?.hours.counts, [bucket.hour: 2])
    }

    func testDevicesOfTheSameModelCombineAndAccountsStaySeparate() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let firstDirectory = directory.appending(path: "first")
        let secondDirectory = directory.appending(path: "second")
        let cloud = ShootingActivityCloudStub()
        await cloud.signIn("account-a")
        let first = makeStore(in: firstDirectory, cloud: cloud)
        let second = makeStore(in: secondDirectory, cloud: cloud)
        await first.recordShutter(at: date, timeZone: utc)
        await second.recordShutter(at: date, timeZone: utc)
        await first.synchronize()
        await second.synchronize()
        await first.recordShutter(at: date, timeZone: utc)

        let bucket = ShootingActivityHours.bucket(at: date, timeZone: utc)
        let combined = try await first.history(forYear: bucket.year)
        XCTAssertEqual(combined[model]?.counts, [bucket.hour: 3])

        await cloud.signIn("account-b")
        await first.accountDidChange()
        await first.recordShutter(at: date, timeZone: utc)
        await first.synchronize()
        let other = try await first.history(forYear: bucket.year)
        XCTAssertEqual(other[model]?.counts, [bucket.hour: 1])

        await cloud.signIn("account-a")
        await first.accountDidChange()
        let restored = try await first.history(forYear: bucket.year)
        XCTAssertEqual(restored[model]?.counts, [bucket.hour: 3])
    }

    func testReplayingTheSameLockedStillAfterRestartCountsOnce() async throws {
        let directory = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cloud = ShootingActivityCloudStub()
        let photoID = UUID()
        let first = makeStore(in: directory, cloud: cloud)
        await first.recordLockedShutter(id: photoID, session: "session", at: date, timeZone: utc)

        let restarted = makeStore(in: directory, cloud: cloud)
        await restarted.retainLockedSessions(["session"])
        await restarted.recordLockedShutter(id: photoID, session: "session", at: date, timeZone: utc)
        await restarted.recordLockedShutter(id: UUID(), session: "session", at: date, timeZone: utc)
        await restarted.finishLockedSession("session")
        let bucket = ShootingActivityHours.bucket(at: date, timeZone: utc)
        let history = try await restarted.history(forYear: bucket.year)
        XCTAssertEqual(history[model]?.counts, [bucket.hour: 2])
    }

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    }

    private func makeStore(in directory: URL, cloud: ShootingActivityCloudStub) -> ShootingActivityStore {
        ShootingActivityStore(file: directory.appending(path: "activity.plist"), model: model, cloud: cloud)
    }
}
