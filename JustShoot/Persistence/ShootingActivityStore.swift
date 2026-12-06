import Foundation
import OSLog

protocol ShootingActivityCloud: Sendable {
    func accountID() async throws -> String?
    func upload(_ replica: ShootingActivityReplica, year: Int, recordName: String, accountID: String) async throws
    func history(forYear year: Int, accountID: String) async throws -> [String: ShootingActivityReplica]
}

/// Keeps an offline, cumulative copy of this installation's counts. CloudKit stores
/// one copy per installation and year so separate devices never overwrite one another.
actor ShootingActivityStore {
    static let shared = ShootingActivityStore(
        file: URL.applicationSupportDirectory.appending(path: "ShootingActivity/activity-v1.plist"),
        model: CameraDeviceDiagnostics.hardwareModelIdentifier(), cloud: CloudKitShootingActivity())

    private struct Year: Codable {
        var hours = ShootingActivityHours()
        var needsUpload = true
    }

    private struct State: Codable {
        var installationID = UUID()
        var yearsByAccount: [String: [Int: Year]] = [:]
        // Only lock-screen photos whose session files can still be replayed need receipts.
        var lockedReceipts: [String: Set<UUID>] = [:]
    }

    private static let guest = ""
    private let file: URL
    private let model: String
    private let cloud: any ShootingActivityCloud
    private var cached: State?
    private var needsWrite = false
    private var directoryPrepared = false
    private var accountID: String?
    private var hasCheckedAccount = false
    private var syncTask: Task<Void, Never>?

    init(file: URL, model: String, cloud: any ShootingActivityCloud) {
        self.file = file
        self.model = model
        self.cloud = cloud
    }

    func recordShutter(at date: Date, timeZone: TimeZone = .current) {
        record(at: date, timeZone: timeZone, locked: nil)
    }

    func recordLockedShutter(id: UUID, session: String, at date: Date, timeZone: TimeZone) {
        record(at: date, timeZone: timeZone, locked: (session, id))
    }

    func retainLockedSessions(_ sessions: Set<String>) {
        updateReceipts { $0.filter { sessions.contains($0.key) } }
    }

    func finishLockedSession(_ session: String) {
        updateReceipts { $0.filter { $0.key != session } }
    }

    func accountDidChange() async {
        syncTask?.cancel()
        syncTask = nil
        accountID = nil
        hasCheckedAccount = false
        await synchronize()
    }

    func synchronize(checkAccount: Bool = false) async {
        if let syncTask { return await syncTask.value }
        let task = Task(priority: .utility) { await uploadPending(checkAccount: checkAccount) }
        syncTask = task
        await task.value
    }

    /// Returns the account's per-model totals, including counts still waiting to upload here.
    func history(forYear year: Int) async throws -> [String: ShootingActivityHours] {
        let id = try await cloud.accountID()
        var replicas: [String: ShootingActivityReplica] = [:]
        if let id {
            replicas = try await cloud.history(forYear: year, accountID: id)
            guard try await cloud.accountID() == id else { throw CancellationError() }
        }
        let state = try load()
        if let id, let local = state.yearsByAccount[id]?[year] {
            let key = ShootingActivityReplica.recordName(accountID: id, installationID: state.installationID, year: year)
            let hours = replicas[key]?.hours.mergingReplica(local.hours) ?? local.hours
            replicas[key] = ShootingActivityReplica(model: model, hours: hours)
        }
        var totals: [String: ShootingActivityHours] = [:]
        for replica in replicas.values { totals[replica.model, default: .init()].add(replica.hours) }
        if let guest = state.yearsByAccount[Self.guest]?[year] {
            totals[model, default: .init()].add(guest.hours)
        }
        return totals
    }

    private func record(at date: Date, timeZone: TimeZone, locked: (session: String, id: UUID)?) {
        do {
            var state = try load()
            if let locked, !state.lockedReceipts[locked.session, default: []].insert(locked.id).inserted {
                try flush()
                return
            }
            let bucket = ShootingActivityHours.bucket(at: date, timeZone: timeZone)
            let account = accountID ?? Self.guest
            var year = state.yearsByAccount[account]?[bucket.year] ?? Year()
            year.hours.record(hour: bucket.hour)
            year.needsUpload = true
            state.yearsByAccount[account, default: [:]][bucket.year] = year
            try persist(state)
        } catch { log(error) }
    }

    private func updateReceipts(_ update: ([String: Set<UUID>]) -> [String: Set<UUID>]) {
        do {
            var state = try load()
            let updated = update(state.lockedReceipts)
            guard updated != state.lockedReceipts else { return }
            state.lockedReceipts = updated
            try persist(state)
        } catch { log(error) }
    }

    private func uploadPending(checkAccount: Bool) async {
        defer { if !Task.isCancelled { syncTask = nil } }
        do {
            try flush()
            var state = try load()
            if !checkAccount, hasCheckedAccount {
                guard let accountID,
                      state.yearsByAccount[accountID]?.values.contains(where: \.needsUpload) == true else { return }
            }
            let id = try await cloud.accountID()
            try Task.checkCancellation()
            accountID = id
            hasCheckedAccount = true
            guard let id else { return }

            state = try load()
            if let guest = state.yearsByAccount.removeValue(forKey: Self.guest) {
                var years = state.yearsByAccount[id] ?? [:]
                for (year, pending) in guest {
                    years[year, default: Year()].hours.add(pending.hours)
                    years[year]?.needsUpload = true
                }
                state.yearsByAccount[id] = years
                try persist(state)
            }
            let pending = (state.yearsByAccount[id] ?? [:]).filter { $0.value.needsUpload }
            for (year, snapshot) in pending {
                try Task.checkCancellation()
                let name = ShootingActivityReplica.recordName(accountID: id, installationID: state.installationID, year: year)
                try await cloud.upload(.init(model: model, hours: snapshot.hours), year: year, recordName: name, accountID: id)
                try Task.checkCancellation()

                state = try load()
                if state.yearsByAccount[id]?[year]?.hours == snapshot.hours {
                    state.yearsByAccount[id]?[year]?.needsUpload = false
                    try persist(state)
                }
            }
        } catch is CancellationError {
        } catch { log(error) }
    }

    private func load() throws -> State {
        if let cached { return cached }
        let state: State
        do {
            state = try PropertyListDecoder().decode(State.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            state = State()
        }
        cached = state
        return state
    }

    private func persist(_ state: State) throws {
        cached = state
        needsWrite = true
        try flush()
    }

    private func flush() throws {
        guard needsWrite, let cached else { return }
        if !directoryPrepared {
            var directory = file.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directory.setResourceValues(values)
            directoryPrepared = true
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(cached).write(to: file, options: .atomic)
        needsWrite = false
    }

    private func log(_ error: any Error) {
        let error = error as NSError
        Log.capture.debug("shooting_activity_deferred domain=\(error.domain, privacy: .public) code=\(error.code)")
    }
}
