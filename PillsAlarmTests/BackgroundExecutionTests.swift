import AlarmKit
import CloudKit
import Combine
import PillCore
import UIKit
import XCTest
@testable import PillsAlarm

@MainActor
final class BackgroundExecutionTests: XCTestCase {
    func testAssertionStartsSynchronouslyAndEndsOnSuccessOrFailure() async throws {
        let manager = FakeBackgroundTasks()
        let execution = BackgroundExecution(manager: manager)
        let task = execution.start(name: "Test") { 42 }
        XCTAssertEqual(manager.active.count, 1, "Must not wait for scenePhase or first async call")
        let value = try await task.value
        XCTAssertEqual(value, 42)
        XCTAssertTrue(manager.active.isEmpty)
        let failing = execution.start(name: "Failure") { throw CKError(.networkUnavailable) }
        if case .success = await failing.result { XCTFail("Must propagate the cloud error") }
        XCTAssertTrue(manager.active.isEmpty)
        XCTAssertEqual(manager.ends.count, 2)
    }

    func testExpirationCancelsWorkAndEndsExactlyOnce() async {
        let manager = FakeBackgroundTasks()
        let task = BackgroundExecution(manager: manager).start(name: "Slow request") {
            try await Task.sleep(for: .seconds(60))
        }
        let id = manager.active.first!
        manager.expire(id)
        manager.expire(id)
        if case .failure(let error) = await task.result {
            XCTAssertTrue(error is CancellationError)
        } else { XCTFail("Expired work must not report success") }
        XCTAssertEqual(manager.ends, [id])
    }

    func testCallerCancellationReleasesAssertion() async {
        let manager = FakeBackgroundTasks()
        let task = Task {
            try await BackgroundExecution(manager: manager).run(name: "Cancelled") {
                try await Task.sleep(for: .seconds(60))
            }
        }
        await waitUntil { !manager.active.isEmpty }
        task.cancel()
        _ = await task.result
        XCTAssertTrue(manager.active.isEmpty)
        XCTAssertEqual(manager.ends.count, 1)
    }

    func testDeniedBackgroundTimeStillAllowsForegroundWork() async throws {
        let manager = FakeBackgroundTasks()
        manager.deny = true
        let value = try await BackgroundExecution(manager: manager).run(name: "Foreground") { 7 }
        XCTAssertEqual(value, 7)
        XCTAssertTrue(manager.ends.isEmpty, "Never end an invalid identifier")
    }

    func testOneExpiredRequestDoesNotEndAnotherRequestsAssertion() async throws {
        let manager = FakeBackgroundTasks()
        let execution = BackgroundExecution(manager: manager)
        let first = execution.start(name: "First") { try await Task.sleep(for: .seconds(60)) }
        let firstID = manager.active.first!
        let second = execution.start(name: "Second") { 2 }
        manager.expire(firstID)
        XCTAssertEqual(manager.active.count, 1)
        _ = await first.result
        _ = try await second.value
        XCTAssertTrue(manager.active.isEmpty)
        XCTAssertEqual(Set(manager.ends).count, 2)
    }

    func testConfirmationHandsOffToAlarmQueueWithoutUnprotectedGap() async throws {
        let manager = FakeBackgroundTasks()
        let execution = BackgroundExecution(manager: manager)
        let client = FakeAlarmKitClient()
        let scheduler = makeScheduler(client: client, execution: execution)
        let morning = group(at: Date().addingTimeInterval(600))
        let evening = group(at: morning.scheduledDate.addingTimeInterval(3600))
        let added = group(at: evening.scheduledDate.addingTimeInterval(3600))
        try await scheduler.rescheduleAlarmGroups([morning, evening]).value
        let eveningID = client.records.values.first { $0.scheduledDate == evening.scheduledDate }!.id
        manager.ends.removeAll()
        client.suspendNextSchedule = true
        var saved = false
        let confirmation = execution.start(name: "Confirm dose") {
            try await self.persist(morning.alarms[0].dose) {
                XCTAssertFalse(manager.active.isEmpty, "The cloud round trip must be protected")
                saved = true
            }
            scheduler.rescheduleAlarmGroups([evening, added])
            XCTAssertEqual(manager.active.count, 2, "Scheduler owns time before confirmation releases it")
        }
        try await confirmation.value
        await waitUntil { client.waitingSchedule != nil }
        XCTAssertTrue(saved)
        XCTAssertEqual(manager.active.count, 1, "UI confirmation may finish while planning continues")
        XCTAssertNotNil(client.records[eveningID])
        client.resumeSchedule()
        await scheduler.waitForPendingOperations()
        XCTAssertTrue(manager.active.isEmpty)
        XCTAssertEqual(client.records.count, 2)
        XCTAssertNotNil(client.records[eveningID])
        XCTAssertEqual(manager.ends.count, 2)
    }

    func testExpiredReplanningRetainsExistingAlarmAndCanRetry() async throws {
        let manager = FakeBackgroundTasks()
        let execution = BackgroundExecution(manager: manager)
        let client = FakeAlarmKitClient()
        let scheduler = makeScheduler(client: client, execution: execution)
        let original = group(at: Date().addingTimeInterval(600))
        let added = group(at: original.scheduledDate.addingTimeInterval(600))
        try await scheduler.rescheduleAlarmGroups([original]).value
        let id = client.records.keys.first!
        client.suspendNextSchedule = true
        let operation = scheduler.rescheduleAlarmGroups([original, added])
        await waitUntil { client.waitingSchedule != nil }
        manager.expire(manager.active.first!)
        XCTAssertTrue(manager.active.isEmpty)
        client.resumeSchedule()
        _ = await operation.result
        XCTAssertNotNil(client.records[id])
        try await scheduler.rescheduleAlarmGroups([original, added]).value
        XCTAssertEqual(client.records.count, 2)
        XCTAssertNotNil(client.records[id])
    }

    func testExpiredBeforeQueueStartsReleasesBusyStateWithoutChangingAlarms() async throws {
        let manager = FakeBackgroundTasks()
        let client = FakeAlarmKitClient()
        let scheduler = makeScheduler(client: client, execution: BackgroundExecution(manager: manager))
        let original = group(at: Date().addingTimeInterval(600))
        try await scheduler.rescheduleAlarmGroups([original]).value
        let ids = Set(client.records.keys)
        let task = scheduler.rescheduleAlarmGroups([])
        manager.expire(manager.active.first!)
        _ = await task.result
        XCTAssertFalse(scheduler.isScheduling)
        XCTAssertEqual(Set(client.records.keys), ids)
        XCTAssertTrue(manager.active.isEmpty)
    }

    func testConfirmationNetworkFailureDoesNotReplanOrClaimSuccess() async {
        let manager = FakeBackgroundTasks()
        let client = FakeAlarmKitClient()
        let execution = BackgroundExecution(manager: manager)
        let scheduler = makeScheduler(client: client, execution: execution)
        let dose = group(at: Date().addingTimeInterval(600)).alarms[0].dose
        let task = execution.start(name: "Confirm dose") {
            try await self.persist(dose) { throw CKError(.networkUnavailable) }
            scheduler.rescheduleAlarmGroups([])
        }
        if case .success = await task.result { XCTFail("Network failure is not saved confirmation") }
        XCTAssertEqual(manager.ends.count, 1)
        XCTAssertTrue(manager.active.isEmpty)
        XCTAssertEqual(client.scheduleAttempts, 0)
    }

    func testStoreConfirmationAndUndoEntryPointsReleaseTimeOnEarlyError() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = AlarmDiagnosticJournal(directory: directory)
        let store = MedicationStore()
        let dose = group(at: Date().addingTimeInterval(600)).alarms[0].dose
        await AlarmControlDiagnostics.$journalOverride.withValue(journal) {
            do {
                _ = try await store.confirm(dose, status: .confirmed)
                XCTFail("Unloaded workspace must fail")
            } catch {}
            do {
                try await store.undoConfirmation(for: dose)
                XCTFail("Unloaded workspace must fail")
            } catch {}
        }
        let events = journal.snapshot().events
        for name in ["Confirm dose", "Undo dose confirmation"] {
            let starts = events.filter { $0.stage == .backgroundBegin && $0.fields["name"] == name }
            XCTAssertEqual(starts.count, 1, "Actual store entry point must request execution time")
            if starts.first?.fields["granted"] == "true" {
                XCTAssertEqual(events.filter { $0.stage == .backgroundEnd && $0.fields["name"] == name }.count, 1)
            }
        }
        XCTAssertFalse(store.isSyncing)
    }

    func testRealBackgroundTransitionCompletesConfirmationAndAlarmPlan() async throws {
#if targetEnvironment(simulator)
        guard ProcessInfo.processInfo.environment["PILLCARE_BACKGROUND_SMOKE_TEST"] == "1",
              ProcessInfo.processInfo.environment["PILLCARE_ALARM_BENCHMARK"] == "1" else {
            throw XCTSkip("Opt-in simulator UI test; press the test confirmation then Home")
        }
        guard #available(iOS 26.0, *) else { throw XCTSkip("AlarmKit requires iOS 26") }
        await NotificationScheduler.shared.waitForPendingOperations()
        let system = SystemAlarmKitClient()
        guard try system.alarms().isEmpty else { throw XCTSkip("Requires an empty isolated simulator") }
        let scheduler = makeScheduler(client: system, execution: .shared)
        try await scheduler.setAlarmsEnabledAndWait(true) { [] }
        let confirmed = group(at: Date().addingTimeInterval(600))
        let retained = group(at: confirmed.scheduledDate.addingTimeInterval(600))
        let added = group(at: retained.scheduledDate.addingTimeInterval(600))
        try await scheduler.rescheduleAlarmGroups([confirmed, retained]).value
        let retainedID = try XCTUnwrap(system.alarms().first { $0.scheduledDate == retained.scheduledDate }?.id)
        var backgrounded = false
        let observer = NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { _ in backgrounded = true }
        defer { observer.cancel() }
        let window = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow })
        var operation: Task<Void, Error>?
        var savedInBackground = false
        let button = UIButton(type: .system)
        button.setTitle("Potvrdit testovací dávku", for: .normal)
        button.accessibilityIdentifier = "background-confirmation-test"
        button.backgroundColor = .systemBackground
        button.frame = CGRect(x: 20, y: 180, width: window.bounds.width - 40, height: 100)
        button.addAction(UIAction { _ in
            guard operation == nil else { return }
            operation = BackgroundExecution.shared.start(name: "Confirm dose smoke test") {
                // Delay only the transport reply. Production confirmation and record decoding run normally.
                try await self.persist(confirmed.alarms[0].dose) {
                    let deadline = Date().addingTimeInterval(40)
                    while !backgrounded, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
                    XCTAssertTrue(backgrounded)
                    try await Task.sleep(for: .seconds(3))
                    savedInBackground = UIApplication.shared.applicationState == .background
                }
                scheduler.rescheduleAlarmGroups([retained, added])
            }
        }, for: .touchUpInside)
        window.addSubview(button)
        defer { button.removeFromSuperview() }
        print("BACKGROUND_CONFIRMATION_READY: tap test confirmation and immediately press Home")
        var failure: Error?
        do {
            let deadline = Date().addingTimeInterval(120)
            while operation == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
            let started = try XCTUnwrap(operation, "A real UI tap must start the operation")
            try await started.value
            await scheduler.waitForPendingOperations()
            XCTAssertTrue(savedInBackground, "Cloud transport response must be processed after the app leaves foreground")
            XCTAssertEqual(UIApplication.shared.applicationState, .background)
            let alarms = try system.alarms()
            XCTAssertEqual(alarms.count, 2)
            XCTAssertTrue(alarms.contains { $0.id == retainedID })
            XCTAssertTrue(alarms.contains { $0.scheduledDate == added.scheduledDate })
            XCTAssertFalse(alarms.contains { $0.scheduledDate == confirmed.scheduledDate })
            XCTAssertNil(scheduler.lastSchedulingError)
            print("BACKGROUND_CONFIRMATION_RESULT: savedInBackground=\(savedInBackground), realAlarms=\(alarms.count), preservedID=true")
        } catch { failure = error }
        await scheduler.setAlarmsEnabled(false) { [] }
        if let failure { throw failure }
#else
        throw XCTSkip("Simulator-only UI test")
#endif
    }

    private func persist(_ dose: GeneratedDose, reply: @escaping @MainActor () async throws -> Void) async throws {
        let command = ConfirmDoseUseCase.makeCommand(dose: dose, status: .confirmed, memberId: UUID(), timestamp: Date(), note: "")
        let result = try await ConfirmDoseUseCase.execute(command: command, fetchConfirmation: { _ in nil }, createIfAbsent: { confirmation in
            let record = CKRecord(recordType: RecordType.confirmation)
            record[Field.eventId] = confirmation.eventId as NSString
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            record[Field.payload] = try encoder.encode(confirmation) as NSData
            return try await CloudKitRepository.createConfirmationRecord(record, save: { record, policy in
                XCTAssertEqual(policy, .ifServerRecordUnchanged)
                try await reply()
                return [record]
            }, fetch: { XCTFail("Unexpected conflict"); return record })
        })
        XCTAssertEqual(result.confirmation.status, .confirmed)
        XCTAssertFalse(result.hasStatusConflict)
    }

    private func makeScheduler(client: any AlarmKitScheduling, execution: BackgroundExecution) -> NotificationScheduler {
        let suite = "BackgroundExecutionTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: NotificationScheduler.alarmsEnabledKey)
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return NotificationScheduler(defaults: defaults, alarmClient: client, removeLegacyNotifications: {}, backgroundExecution: execution)
    }

    private func group(at date: Date) -> ScheduledDoseAlarmGroup {
        let dose = GeneratedDose(id: UUID().uuidString, baseEventId: UUID().uuidString, workspaceId: "test",
            isShared: false, workspaceName: "", medicationId: UUID(), medicationName: "Test", medicationNote: "",
            medicationColorHex: "#009999", timeId: UUID(), timeLabel: "Morning", scheduledDate: date,
            scheduledTime: TimeOfDay(hour: 8, minute: 0), amount: "1", phaseTitle: "Phase 1")
        return ScheduledDoseAlarmGroup(scheduledDate: date, alarms: [ScheduledDoseAlarm(dose: dose, scheduledDate: date, repeatIndex: 0)])
    }

    private func waitUntil(_ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition(), Date() < deadline { await Task.yield() }
        XCTAssertTrue(condition())
    }
}

@MainActor
private final class FakeBackgroundTasks: BackgroundTaskManaging {
    var active: Set<UIBackgroundTaskIdentifier> = []
    var ends: [UIBackgroundTaskIdentifier] = []
    var deny = false
    private var next = 0
    private var expirations: [UIBackgroundTaskIdentifier: @MainActor () -> Void] = [:]

    func begin(name: String, expiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier {
        guard !deny else { return .invalid }
        next += 1
        let id = UIBackgroundTaskIdentifier(rawValue: next)
        active.insert(id)
        expirations[id] = expiration
        return id
    }

    func end(_ identifier: UIBackgroundTaskIdentifier) {
        XCTAssertTrue(active.remove(identifier) != nil, "Each assertion must end exactly once")
        ends.append(identifier)
    }

    func expire(_ identifier: UIBackgroundTaskIdentifier) { expirations[identifier]?() }
}
