import UIKit

@MainActor
protocol BackgroundTaskManaging {
    func begin(name: String, expiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier
    func end(_ identifier: UIBackgroundTaskIdentifier)
}

@MainActor
private struct SystemBackgroundTasks: BackgroundTaskManaging {
    func begin(name: String, expiration: @escaping @MainActor () -> Void) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expiration)
    }

    func end(_ identifier: UIBackgroundTaskIdentifier) {
        UIApplication.shared.endBackgroundTask(identifier)
    }
}

// App-target only: UIKit assertions cover work started in the foreground, not force-quit recovery.
@MainActor
final class BackgroundExecution {
    static let shared = BackgroundExecution()
    private let manager: any BackgroundTaskManaging

    init(manager: (any BackgroundTaskManaging)? = nil) {
        self.manager = manager ?? SystemBackgroundTasks()
    }

    func start<Value: Sendable>(
        name: String,
        onFinish: @escaping @MainActor () -> Void = {},
        operation: @escaping @MainActor () async throws -> Value
    ) -> Task<Value, Error> {
        let lease = BackgroundLease(manager: manager, name: name)
        let task = Task { @MainActor in
            defer { onFinish(); lease.end() }
            try Task.checkCancellation()
            let result = try await operation()
            try Task.checkCancellation()
            return result
        }
        // Register synchronously, before the task can reach its first suspension point.
        lease.begin { task.cancel() }
        return task
    }

    func run<Value: Sendable>(
        name: String,
        operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        let task = start(name: name, operation: operation)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

@MainActor
private final class BackgroundLease {
    private let manager: any BackgroundTaskManaging
    private let name: String
    private let id = UUID().uuidString
    private var identifier = UIBackgroundTaskIdentifier.invalid
    private var cancel: (() -> Void)?

    init(manager: any BackgroundTaskManaging, name: String) {
        self.manager = manager
        self.name = name
    }

    func begin(cancel: @escaping () -> Void) {
        self.cancel = cancel
        identifier = manager.begin(name: name) { [weak self] in
            guard let self else { return }
            AlarmControlDiagnostics.record(.backgroundExpired, fields: ["operation": id, "name": name], always: true)
            self.cancel?()
            self.end()
        }
        AlarmControlDiagnostics.record(.backgroundBegin, fields: ["operation": id, "name": name,
            "granted": "\(identifier != .invalid)"], always: true)
    }

    func end() {
        cancel = nil
        guard identifier != .invalid else { return }
        let finished = identifier
        identifier = .invalid
        manager.end(finished)
        AlarmControlDiagnostics.record(.backgroundEnd, fields: ["operation": id, "name": name], always: true)
    }
}
