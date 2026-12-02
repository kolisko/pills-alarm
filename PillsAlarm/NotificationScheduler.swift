import AlarmKit
import Combine
import Foundation
import SwiftUI
import UserNotifications
import PillCore

@MainActor
final class NotificationScheduler: ObservableObject {
    static let shared = NotificationScheduler(publishControlState: AlarmControlState.publish)

    private let defaults: UserDefaults
    private let alarmClient: any AlarmKitScheduling
    private let alarmSounds: any AlarmSoundProviding
    private let removeLegacyNotifications: @MainActor () -> Void
    private var pendingOperation: Task<Void, Error>?
    private var operationID = UUID()
    private var alarmStateChangeID = UUID()
    private var stateBeforePendingChange: Bool?
    private let publishControlState: @MainActor (Bool) -> Void
    private let backgroundExecution: BackgroundExecution

    @Published private(set) var lastScheduledCount = 0
    @Published private(set) var lastSchedulingDate: Date?
    @Published private(set) var lastSchedulingError: String?
    @Published private(set) var lastSoundWarning: String?
    @Published private(set) var isScheduling = false
    @Published var soundMode: AlarmSoundMode {
        didSet { defaults.set(soundMode.rawValue, forKey: Self.soundModeKey) }
    }
    @Published private(set) var isChangingAlarmState = false
    @Published private(set) var alarmsEnabled: Bool {
        didSet {
            defaults.set(alarmsEnabled, forKey: Self.alarmsEnabledKey)
            if !isChangingAlarmState { publishControlState(alarmsEnabled) }
        }
    }
    @Published var alarmSettings: AlarmSettings {
        didSet {
            guard let data = try? JSONEncoder().encode(alarmSettings.normalized) else { return }
            defaults.set(data, forKey: Self.alarmSettingsKey)
        }
    }

    private static let maxPendingRequests = 60
    static let doseAlarmSoundName = "DoseAlarm.wav"
    static let doseAlarmDurationSeconds = 30
    private static let alarmSettingsKey = "alarmSettings.v1"
    static let alarmsEnabledKey = "alarmKitEnabled.v1"
    static let soundModeKey = "alarmSoundMode.v1"
    private static let legacyDeliveryMethodKey = "alarmDeliveryMethod.v1"
    private static let alarmKitInfoKey = "alarmKitScheduledInfo.v1"
    static let alarmKitTestID = UUID(uuidString: "E45F749D-5B66-4DC5-98C8-71BFCDF677C0")!

    init(
        defaults: UserDefaults = .standard,
        alarmClient: (any AlarmKitScheduling)? = nil,
        alarmSounds: (any AlarmSoundProviding)? = nil,
        removeLegacyNotifications: (@MainActor () -> Void)? = nil,
        backgroundExecution: BackgroundExecution = .shared,
        publishControlState: @escaping @MainActor (Bool) -> Void = { _ in }
    ) {
        self.defaults = defaults
        self.backgroundExecution = backgroundExecution
        self.publishControlState = publishControlState
        let client = alarmClient ?? SystemAlarmKitClient()
        self.alarmClient = client
        self.alarmSounds = alarmSounds ?? AlarmAudioCache()
        soundMode = defaults.string(forKey: Self.soundModeKey).flatMap(AlarmSoundMode.init(rawValue:)) ?? .tone
        self.removeLegacyNotifications = removeLegacyNotifications ?? {
            let center = UNUserNotificationCenter.current()
            center.removeAllPendingNotificationRequests()
            center.removeAllDeliveredNotifications()
            Task { try? await center.setBadgeCount(0) }
        }
        if let data = defaults.data(forKey: Self.alarmSettingsKey),
           let settings = try? JSONDecoder().decode(AlarmSettings.self, from: data) {
            alarmSettings = settings.normalized
        } else {
            alarmSettings = .defaultValue
        }
        let savedEnabled = defaults.object(forKey: Self.alarmsEnabledKey) as? Bool
        alarmsEnabled = client.isAvailable && (savedEnabled
            ?? (defaults.string(forKey: Self.legacyDeliveryMethodKey) == "alarmKit"))
        defaults.set(alarmsEnabled, forKey: Self.alarmsEnabledKey)
        defaults.removeObject(forKey: Self.legacyDeliveryMethodKey)
        publishControlState(alarmsEnabled)
    }

    var isAlarmKitAvailable: Bool { alarmClient.isAvailable }

    func restoreAlarmState() {
        removeLegacyNotifications()
        if !alarmsEnabled {
            rescheduleAlarmGroups([])
        }
    }

    func requestAuthorizationIfNeeded() async {
        guard alarmsEnabled else { return }
        do {
            try await ensureAuthorization()
        } catch {
            lastSchedulingError = error.localizedDescription
        }
    }

    func setAlarmsEnabled(_ enabled: Bool, store: MedicationStore) async {
        try? await setAlarmsEnabledAndWait(enabled) {
            try await store.ensurePlansLoaded()
            return self.makeUpcomingDoseAlarmGroups(store: store)
        }
    }

    func setAlarmsEnabled(
        _ enabled: Bool,
        alarmGroups: @MainActor () -> [ScheduledDoseAlarmGroup]
    ) async {
        // The settings UI displays errors; system controls also need them returned to iOS.
        try? await setAlarmsEnabledAndWait(enabled) { alarmGroups() }
    }

    func setAlarmsEnabledAndWait(
        _ enabled: Bool,
        alarmGroups: @MainActor () async throws -> [ScheduledDoseAlarmGroup]
    ) async throws {
        // Superseding requests share the last settled state, not an in-flight enable's value.
        let wasEnabled = stateBeforePendingChange ?? alarmsEnabled
        stateBeforePendingChange = wasEnabled
        let changeID = UUID()
        alarmStateChangeID = changeID
        isChangingAlarmState = true
        defer {
            if alarmStateChangeID == changeID {
                isChangingAlarmState = false
                stateBeforePendingChange = nil
                publishControlState(alarmsEnabled)
            }
        }

        removeLegacyNotifications()
        do {
            var groups: [ScheduledDoseAlarmGroup] = []
            if enabled {
                AlarmControlDiagnostics.record(.authorizationBegin, fields: ["status": String(describing: alarmClient.authorizationStatus)])
                try await ensureAuthorization()
                AlarmControlDiagnostics.record(.authorizationEnd, fields: ["status": String(describing: alarmClient.authorizationStatus)])
                guard alarmStateChangeID == changeID else { throw CancellationError() }
                groups = try await alarmGroups()
            }
            try Task.checkCancellation()
            guard alarmStateChangeID == changeID else { throw CancellationError() }

            // Persist off before waiting for any in-flight request or cloud refresh.
            alarmsEnabled = enabled
            AlarmControlDiagnostics.record(.stateSaved, fields: ["enabled": "\(alarmsEnabled)", "groups": "\(groups.count)"])
            rescheduleAlarmGroups(groups)
            await waitForPendingOperations()
            try Task.checkCancellation()
            guard alarmStateChangeID == changeID else { throw CancellationError() }
            if let lastSchedulingError {
                throw AlarmStateChangeError(message: lastSchedulingError)
            }
        } catch {
            // A failed off-to-on request must not publish success or leave partial alarms behind.
            var cleanupError: String?
            if alarmStateChangeID == changeID, enabled, !wasEnabled, alarmsEnabled {
                alarmsEnabled = false
                rescheduleAlarmGroups([])
                await waitForPendingOperations()
                cleanupError = lastSchedulingError
            }
            if alarmStateChangeID == changeID, !(error is CancellationError) {
                lastSchedulingError = error.localizedDescription
                if let cleanupError, cleanupError != error.localizedDescription {
                    lastSchedulingError = "\(error.localizedDescription)\n\(cleanupError)"
                }
            }
            throw error
        }
    }

    func rescheduleUpcomingDoses(store: MedicationStore) {
        guard !alarmsEnabled || store.hasLoadedAlarmPlans else {
            lastSchedulingError = AlarmControlError.plansUnavailable.localizedDescription
            AlarmControlDiagnostics.record(.schedulingFailed,
                fields: ["reason": "plansUnavailable", "loadState": store.loadState.diagnosticName], always: true)
            return
        }
        rescheduleAlarmGroups(alarmsEnabled ? makeUpcomingDoseAlarmGroups(store: store) : [])
    }

    @discardableResult
    func rescheduleAlarmGroups(_ alarmGroups: [ScheduledDoseAlarmGroup]) -> Task<Void, Error> {
        removeLegacyNotifications()
        return enqueueOperation {
            AlarmControlDiagnostics.record(.schedulingBegin, fields: ["enabled": "\(self.alarmsEnabled)", "groups": "\(alarmGroups.count)"], always: true)
            guard self.alarmsEnabled else {
                try self.cancelAllAlarmKitAlarms()
                self.lastScheduledCount = 0
                self.lastSoundWarning = nil
                return
            }
            try self.checkSchedulingAllowed()
            self.lastScheduledCount = try await self.scheduleAlarmKitAlarms(alarmGroups)
        }
    }

    func scheduleTestAlarm(store: MedicationStore) async throws -> Date {
        try await scheduleTestAlarm { self.makeUpcomingDoseAlarmGroups(store: store) }
    }

    func scheduleTestAlarm(
        alarmGroups: @escaping @MainActor () -> [ScheduledDoseAlarmGroup]
    ) async throws -> Date {
        guard alarmsEnabled else { throw AlarmSchedulingError.alarmsDisabled }
        var scheduledDate = Date()
        let operation = enqueueOperation(cancelPrevious: false) {
            try self.checkSchedulingAllowed()
            // Read current plans after earlier scheduling work has finished.
            guard let group = alarmGroups().first, !group.alarms.isEmpty else {
                throw AlarmSchedulingError.noUpcomingDosesForTest
            }
            scheduledDate = try await self.scheduleAlarmKitTest(using: group)
        }
        try await operation.value
        return scheduledDate
    }

    func stopOpenedAlarm(id rawID: String?) throws {
        do {
            let alarms = try alarmClient.alarms()
            let target: AlarmKitAlarm
            if let rawID {
                guard let id = UUID(uuidString: rawID) else { throw AlarmSchedulingError.invalidAlarmID }
                guard let alarm = alarms.first(where: { $0.id == id }), alarm.isAlerting else { return }
                target = alarm
            } else {
                // Alarms scheduled by build 71 have no intent parameter. Never guess between multiple alarms.
                let alerting = alarms.filter(\.isAlerting)
                guard !alerting.isEmpty else { return }
                guard alerting.count == 1 else { throw AlarmSchedulingError.invalidAlarmID }
                target = alerting[0]
            }

            // Stop immediately, without waiting for cloud refresh or the scheduling queue.
            do {
                try alarmClient.stop(id: target.id)
            } catch {
                if try alarmClient.alarms().contains(where: { $0.id == target.id && $0.isAlerting }) {
                    // Our alarms are one-shot requests, so cancelling this same ID is a safe fallback.
                    try alarmClient.cancel(id: target.id)
                }
            }
            saveAlarmKitInfo(loadAlarmKitInfo().filter { $0.id != target.id })
        } catch {
            lastSchedulingError = "Alarm se nepodařilo zastavit: \(error.localizedDescription)"
            throw error
        }
    }

    func waitForPendingOperations() async {
        while let operation = pendingOperation {
            let id = operationID
            _ = await operation.result
            if id == operationID { return }
        }
    }

    func pendingDoseAlarms() async -> [ScheduledAlarmInfo] {
        await waitForPendingOperations()
        let storedByID = Dictionary(loadAlarmKitInfo().map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        do {
            return try alarmClient.alarms().compactMap { alarm in
                guard let scheduledDate = alarm.scheduledDate, scheduledDate > Date() else { return nil }
                let stored = storedByID[alarm.id]
                return ScheduledAlarmInfo(
                    id: alarm.id.uuidString,
                    title: stored?.title ?? "AlarmKit alarm",
                    body: stored?.body ?? "",
                    scheduledDate: scheduledDate
                )
            }.sorted { $0.scheduledDate < $1.scheduledDate }
        } catch {
            lastSchedulingError = error.localizedDescription
            return []
        }
    }

    func alarmKitAuthorizationStatus() -> AlarmAuthorizationStatus {
        alarmClient.authorizationStatus
    }

    private func enqueueOperation(
        cancelPrevious: Bool = true,
        _ operation: @escaping @MainActor () async throws -> Void
    ) -> Task<Void, Error> {
        let previous = pendingOperation
        if cancelPrevious { previous?.cancel() }
        let id = UUID()
        operationID = id
        isScheduling = true

        // Cancellation alone cannot stop an AlarmKit call already awaiting its reply.
        // Drain the previous operation before starting replacements or cancelling all alarms.
        let task = backgroundExecution.start(name: "Alarm scheduling", onFinish: {
            if self.operationID == id { self.isScheduling = false }
        }) {
            _ = await previous?.result
            try Task.checkCancellation()
            do {
                try await operation()
                try Task.checkCancellation()
                if self.operationID == id {
                    self.lastSchedulingDate = Date()
                    self.lastSchedulingError = nil
                }
                AlarmControlDiagnostics.record(.schedulingEnd, fields: ["operation": id.uuidString,
                    "isCurrent": "\(self.operationID == id)", "enabled": "\(self.alarmsEnabled)",
                    "scheduledCount": "\(self.lastScheduledCount)",
                    "systemCount": "\((try? self.alarmClient.alarms().count).map(String.init) ?? "unavailable")"], always: true)
            } catch {
                AlarmControlDiagnostics.record(error is CancellationError ? .schedulingCancelled : .schedulingFailed,
                    fields: ["operation": id.uuidString, "error": AlarmControlDiagnostics.errorCode(error),
                        "systemCount": "\((try? self.alarmClient.alarms().count).map(String.init) ?? "unavailable")"], always: true)
                if !(error is CancellationError), self.operationID == id {
                    self.lastScheduledCount = (try? self.alarmClient.alarms().filter { $0.id != Self.alarmKitTestID }.count) ?? 0
                    self.lastSchedulingDate = Date()
                    self.lastSchedulingError = error.localizedDescription
                }
                throw error
            }
        }
        pendingOperation = task
        return task
    }

    private func ensureAuthorization() async throws {
        guard alarmClient.isAvailable else { throw AlarmSchedulingError.alarmKitUnavailable }
        guard try await alarmClient.requestAuthorization() else { throw AlarmSchedulingError.alarmKitNotAuthorized }
    }

    private func checkSchedulingAllowed() throws {
        try Task.checkCancellation()
        guard alarmsEnabled else { throw AlarmSchedulingError.alarmsDisabled }
        guard alarmClient.isAvailable else { throw AlarmSchedulingError.alarmKitUnavailable }
        guard alarmClient.authorizationStatus.isUsable else { throw AlarmSchedulingError.alarmKitNotAuthorized }
    }

    func makeUpcomingDoseAlarmGroups(store: MedicationStore) -> [ScheduledDoseAlarmGroup] {
        let alarms = AlarmSchedulingRules.upcomingAlarms(
            now: Date(),
            settings: alarmSettings,
            dosesForDate: { store.doses(on: $0) },
            confirmationForDose: { store.confirmation(for: $0) },
            calendar: .current
        )
        return Array(AlarmSchedulingRules.groupedByMinute(alarms, calendar: .current).prefix(Self.maxPendingRequests))
    }

    private static func content(for alarmGroup: ScheduledDoseAlarmGroup) -> (title: String, body: String) {
        guard let firstAlarm = alarmGroup.alarms.first else {
            return ("Připomínka léků", "Zkontrolujte naplánované dávky v aplikaci.")
        }
        guard alarmGroup.alarms.count > 1 else {
            let dose = firstAlarm.dose
            return ("\(dose.timeLabel): \(dose.medicationName)", "Dávka \(dose.amount). Potvrďte podání ve skupině.")
        }
        let count = alarmGroup.medicationCount
        let countLabel: String
        switch count {
        case 1: countLabel = "1 lék"
        case 2...4: countLabel = "\(count) léky"
        default: countLabel = "\(count) léků"
        }
        let details = alarmGroup.alarms.map { "\($0.dose.medicationName): \($0.dose.amount)" }.joined(separator: ", ")
        return ("Čas na \(countLabel)", "\(details). Potvrďte podání ve skupině.")
    }

    private func scheduleAlarmKitAlarms(_ alarmGroups: [ScheduledDoseAlarmGroup]) async throws -> Int {
        lastSoundWarning = nil
        let alarms = try alarmClient.alarms()
        var targets: [Date: (title: String, body: String)] = [:]
        for group in alarmGroups {
            guard targets.updateValue(Self.content(for: group), forKey: group.scheduledDate) == nil else {
                throw AlarmSchedulingError.duplicateAlarmDate
            }
        }
        var remaining = Dictionary(alarms.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var stored = Dictionary(loadAlarmKitInfo().filter { remaining[$0.id] != nil }.map { ($0.id, $0) },
                                uniquingKeysWith: { _, last in last })
        saveAlarmKitInfo(Array(stored.values))
        func cancel(_ alarm: AlarmKitAlarm) throws {
            try alarmClient.cancel(id: alarm.id)
            remaining.removeValue(forKey: alarm.id)
            stored.removeValue(forKey: alarm.id)
            saveAlarmKitInfo(Array(stored.values))
        }

        var firstError: Error?
        var blockedDates: Set<Date> = []
        // Confirmed/deleted doses must stop alerting even if an unrelated addition fails.
        // Keep valid future alarms in the daemon throughout every await below.
        for alarm in alarms where alarm.id != Self.alarmKitTestID {
            let target = alarm.scheduledDate.flatMap { targets[$0] }
            let info = stored[alarm.id]
            let obsolete = target == nil || info.map {
                $0.title != target?.title || $0.body != target?.body || $0.scheduledDate != alarm.scheduledDate
            } == true
            guard obsolete else { continue }
            do { try cancel(alarm) }
            catch {
                if firstError == nil { firstError = error }
                if let date = alarm.scheduledDate { blockedDates.insert(date) }
            }
        }

        for group in alarmGroups.sorted(by: { $0.scheduledDate < $1.scheduledDate }) {
            try checkSchedulingAllowed()
            guard !blockedDates.contains(group.scheduledDate) else { continue }
            do {
                let soundName = try await soundName(for: AlarmSpeechContent(group: group))
                try checkSchedulingAllowed()
                let content = Self.content(for: group)
                let atDate = remaining.values.filter { $0.id != Self.alarmKitTestID && $0.scheduledDate == group.scheduledDate }
                let unchanged = atDate.first { alarm in
                    guard let info = stored[alarm.id] else { return false }
                    return info.scheduledDate == group.scheduledDate && info.title == content.title && info.body == content.body
                        && (info.soundName ?? Self.doseAlarmSoundName) == soundName
                }
                if let unchanged {
                    for alarm in atDate where alarm.id != unchanged.id { try cancel(alarm) }
                    continue
                }

                let info = StoredAlarmKitInfo(
                    id: UUID(), title: content.title, body: content.body, scheduledDate: group.scheduledDate,
                    soundName: soundName
                )
                // Persist before the system call: if the process stops after acceptance,
                // the next pass can still recognize this alarm instead of duplicating it.
                stored[info.id] = info
                saveAlarmKitInfo(Array(stored.values))
                try await alarmClient.schedule(info)
                let added = AlarmKitAlarm(id: info.id, scheduledDate: info.scheduledDate)
                remaining[info.id] = added
                // Sound-only changes (or missing local metadata) retain the old alarm
                // until the replacement exists. Never free capacity by deleting valid alarms.
                do {
                    for alarm in atDate { try cancel(alarm) }
                } catch {
                    try? cancel(added)
                    throw error
                }
                try checkSchedulingAllowed()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        if let firstError { throw firstError }
        return remaining.values.filter { $0.id != Self.alarmKitTestID }.count
    }

    private func scheduleAlarmKitTest(using group: ScheduledDoseAlarmGroup) async throws -> Date {
        lastSoundWarning = nil
        let existing = try alarmClient.alarms().filter { $0.id == Self.alarmKitTestID }
        try cancelAlarms(existing)
        var storedInfo = loadAlarmKitInfo().filter { $0.id != Self.alarmKitTestID }
        saveAlarmKitInfo(storedInfo)
        let content = Self.content(for: group)
        let soundName = try await soundName(for: AlarmSpeechContent(group: group))
        try checkSchedulingAllowed()
        let scheduledDate = Date().addingTimeInterval(60)
        let info = StoredAlarmKitInfo(
            id: Self.alarmKitTestID, title: "Test: \(content.title)",
            body: content.body, scheduledDate: scheduledDate,
            soundName: soundName
        )
        try await alarmClient.schedule(info)
        do {
            try checkSchedulingAllowed()
        } catch {
            try? alarmClient.cancel(id: info.id)
            throw error
        }
        storedInfo.append(info)
        saveAlarmKitInfo(storedInfo)
        return scheduledDate
    }

    private func soundName(for content: @autoclosure () -> AlarmSpeechContent) async throws -> String {
        guard soundMode == .spoken else { return Self.doseAlarmSoundName }
        do {
            return try await alarmSounds.soundName(for: content())
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            lastSoundWarning = "Některé alarmy použijí pípání. \(error.localizedDescription)"
            return Self.doseAlarmSoundName
        }
    }

    private func cancelAlarms(_ alarms: [AlarmKitAlarm]) throws {
        var firstError: Error?
        for alarm in alarms {
            do { try alarmClient.cancel(id: alarm.id) }
            catch { if firstError == nil { firstError = error } }
        }
        if let firstError { throw firstError }
    }

    private func cancelAllAlarmKitAlarms() throws {
        try cancelAlarms(alarmClient.alarms())
        defaults.removeObject(forKey: Self.alarmKitInfoKey)
    }

    private func saveAlarmKitInfo(_ info: [StoredAlarmKitInfo]) {
        guard let data = try? JSONEncoder().encode(info) else { return }
        defaults.set(data, forKey: Self.alarmKitInfoKey)
    }

    private func loadAlarmKitInfo() -> [StoredAlarmKitInfo] {
        guard let data = defaults.data(forKey: Self.alarmKitInfoKey),
              let info = try? JSONDecoder().decode([StoredAlarmKitInfo].self, from: data) else { return [] }
        return info
    }
}

private struct AlarmStateChangeError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor
protocol AlarmKitScheduling {
    var isAvailable: Bool { get }
    var authorizationStatus: AlarmAuthorizationStatus { get }
    func requestAuthorization() async throws -> Bool
    func alarms() throws -> [AlarmKitAlarm]
    func schedule(_ info: StoredAlarmKitInfo) async throws
    func stop(id: UUID) throws
    func cancel(id: UUID) throws
}

@MainActor
final class SystemAlarmKitClient: AlarmKitScheduling {
    var isAvailable: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    var authorizationStatus: AlarmAuthorizationStatus {
        guard #available(iOS 26.0, *) else { return .unavailable }
        switch AlarmManager.shared.authorizationState {
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .authorized: return .authorized
        @unknown default: return .unknown
        }
    }

    func requestAuthorization() async throws -> Bool {
        guard #available(iOS 26.0, *) else { throw AlarmSchedulingError.alarmKitUnavailable }
        if AlarmManager.shared.authorizationState == .notDetermined {
            return try await AlarmManager.shared.requestAuthorization() == .authorized
        }
        return AlarmManager.shared.authorizationState == .authorized
    }

    func alarms() throws -> [AlarmKitAlarm] {
        guard #available(iOS 26.0, *) else { return [] }
        return try AlarmManager.shared.alarms.map { alarm in
            let date: Date?
            if case .fixed(let scheduledDate)? = alarm.schedule { date = scheduledDate }
            else { date = nil }
            return AlarmKitAlarm(id: alarm.id, scheduledDate: date, isAlerting: alarm.state == .alerting)
        }
    }

    func cancel(id: UUID) throws {
        guard #available(iOS 26.0, *) else { return }
        try AlarmManager.shared.cancel(id: id)
    }

    func stop(id: UUID) throws {
        guard #available(iOS 26.0, *) else { return }
        try AlarmManager.shared.stop(id: id)
    }

    func schedule(_ info: StoredAlarmKitInfo) async throws {
        guard #available(iOS 26.0, *) else { throw AlarmSchedulingError.alarmKitUnavailable }
        let openButton = AlarmButton(text: "Otevřít", textColor: .white, systemImageName: "arrow.up.forward.app")
        let alert: AlarmPresentation.Alert
        if #available(iOS 26.1, *) {
            alert = AlarmPresentation.Alert(
                title: LocalizedStringResource(stringLiteral: info.title),
                secondaryButton: openButton,
                secondaryButtonBehavior: .custom
            )
        } else {
            alert = AlarmPresentation.Alert(
                title: LocalizedStringResource(stringLiteral: info.title),
                stopButton: AlarmButton(text: "Zastavit", textColor: .white, systemImageName: "stop.fill"),
                secondaryButton: openButton,
                secondaryButtonBehavior: .custom
            )
        }
        let attributes = AlarmAttributes(
            presentation: AlarmPresentation(alert: alert),
            metadata: DoseAlarmMetadata(body: info.body), tintColor: .teal
        )
        let configuration = AlarmManager.AlarmConfiguration.alarm(
            schedule: .fixed(info.scheduledDate), attributes: attributes,
            secondaryIntent: OpenPillsAppIntent(alarmID: info.id),
            sound: .named(info.soundName ?? NotificationScheduler.doseAlarmSoundName)
        )
        _ = try await AlarmManager.shared.schedule(id: info.id, configuration: configuration)
    }
}

private enum AlarmSchedulingError: LocalizedError {
    case alarmsDisabled
    case alarmKitUnavailable
    case alarmKitNotAuthorized
    case invalidAlarmID
    case noUpcomingDosesForTest
    case duplicateAlarmDate

    var errorDescription: String? {
        switch self {
        case .alarmsDisabled: "Alarmy jsou vypnuté."
        case .alarmKitUnavailable: "AlarmKit vyžaduje iOS 26 nebo novější."
        case .alarmKitNotAuthorized: "AlarmKit není povolený v systémovém nastavení."
        case .invalidAlarmID: "Nelze jednoznačně určit zvonící alarm."
        case .noUpcomingDosesForTest: "Pro test nejsou k dispozici žádná nadcházející nepotvrzená podání."
        case .duplicateAlarmDate: "Plán obsahuje více alarmů pro stejný čas. Stávající alarmy zůstaly zachované."
        }
    }
}

@available(iOS 26.0, *)
private struct DoseAlarmMetadata: AlarmMetadata {
    var body: String
}

struct StoredAlarmKitInfo: Codable, Sendable {
    var id: UUID
    var title: String
    var body: String
    var scheduledDate: Date
    var soundName: String? = nil
}

struct AlarmKitAlarm {
    var id: UUID
    var scheduledDate: Date?
    var isAlerting = false
}

enum AlarmAuthorizationStatus {
    case notDetermined, denied, authorized, unavailable, unknown

    var isUsable: Bool { self == .authorized }

    var label: String {
        switch self {
        case .notDetermined: "Nevyžádáno"
        case .denied: "Zakázáno"
        case .authorized: "Povoleno"
        case .unavailable: "Vyžaduje iOS 26"
        case .unknown: "Neznámé"
        }
    }
}

struct ScheduledAlarmInfo: Identifiable, Hashable {
    var id: String
    var title: String
    var body: String
    var scheduledDate: Date
}
