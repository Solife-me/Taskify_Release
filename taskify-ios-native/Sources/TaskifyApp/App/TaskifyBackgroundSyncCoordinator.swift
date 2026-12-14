import BackgroundTasks
import Foundation
import UIKit

@MainActor
final class TaskifyBackgroundSyncCoordinator {
    static let shared = TaskifyBackgroundSyncCoordinator()
    static let refreshIdentifier = "solife.me.Taskify.Native.refresh"

    private weak var model: AppModel?
    private var isRegistered = false
    private var refreshOperation: Task<Void, Never>?
    private var handoffID: UUID?
    private var handoffDeadline: Task<Void, Never>?
    private var handoffOperation: Task<Void, Never>?
    private var backgroundTaskIdentifier: UIBackgroundTaskIdentifier = .invalid
    private var currentRefresh: BGAppRefreshTask?

    private init() {}

    func register(model: AppModel) {
        self.model = model
        scheduleNextRefresh()
    }

    func installHandler() {
        guard !isRegistered else { return }
        isRegistered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.refreshIdentifier,
            using: nil
        ) { [weak self] task in
            Task { @MainActor in
                guard let self, let refreshTask = task as? BGAppRefreshTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                self.handle(refreshTask)
            }
        }
    }

    func appDidBecomeActive() {
        endHandoff()
        scheduleNextRefresh()
    }

    func appDidEnterBackground() {
        scheduleNextRefresh()
        startSyncHandoff()
    }

    func suspendForLocalReset() {
        model = nil
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshIdentifier)
        refreshOperation?.cancel()
        if let currentRefresh { complete(currentRefresh, success: false) }
        endHandoff()
    }

    /// Holds a background task while queued publishes are flushed. Used when Taskify moves to the
    /// background, and when a notification action queues a message while Taskify is not active.
    func startSyncHandoff() {
        guard let model else { return }
        endHandoff()
        let id = UUID()
        handoffID = id
        backgroundTaskIdentifier = UIApplication.shared.beginBackgroundTask(
            withName: "Taskify sync handoff"
        ) { [weak self] in
            self?.endHandoff(matching: id)
        }

        // A system call may ignore cancellation. Release UIKit's assertion independently
        // of the worker, including when iOS expires it before our own deadline.
        handoffDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            self?.endHandoff(matching: id)
        }
        handoffOperation = Task { [weak self, weak model] in
            await model?.prepareForBackground()
            self?.endHandoff(matching: id)
        }
    }

    private func endHandoff(matching id: UUID? = nil) {
        guard let current = handoffID, id == nil || id == current else { return }
        handoffID = nil
        handoffDeadline?.cancel()
        handoffDeadline = nil
        handoffOperation?.cancel()
        handoffOperation = nil
        let identifier = backgroundTaskIdentifier
        backgroundTaskIdentifier = .invalid
        if identifier != .invalid { UIApplication.shared.endBackgroundTask(identifier) }
    }

    private func scheduleNextRefresh() {
        guard isRegistered, model != nil else { return }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.refreshIdentifier)
        let request = BGAppRefreshTaskRequest(identifier: Self.refreshIdentifier)
        request.earliestBeginDate = Date().addingTimeInterval(15 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            #if DEBUG
            print("Taskify background refresh could not be scheduled: \(error.localizedDescription)")
            #endif
        }
    }

    private func handle(_ task: BGAppRefreshTask) {
        guard model != nil else {
            task.setTaskCompleted(success: false)
            return
        }
        scheduleNextRefresh()
        refreshOperation?.cancel()
        if let currentRefresh { complete(currentRefresh, success: false) }
        currentRefresh = task

        task.expirationHandler = { [weak self, weak task] in
            Task { @MainActor in
                guard let self, let task, self.currentRefresh === task else { return }
                self.refreshOperation?.cancel()
                self.model?.backgroundRefreshExpired()
                self.complete(task, success: false)
            }
        }

        refreshOperation = Task { @MainActor [weak self, weak task] in
            guard let self, let task, let model else { return }
            let success = await model.performBackgroundRefresh()
            guard !Task.isCancelled else { return }
            complete(task, success: success)
        }
    }

    private func complete(_ task: BGAppRefreshTask, success: Bool) {
        guard currentRefresh === task else { return }
        currentRefresh = nil
        task.expirationHandler = nil
        task.setTaskCompleted(success: success)
        refreshOperation = nil
    }
}
