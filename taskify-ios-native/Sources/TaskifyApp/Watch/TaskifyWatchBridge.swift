import Combine
import Foundation
import TaskifyCore
import TaskifyWatchShared
import WatchConnectivity

/// Owns the iPhone side of the companion link. Private key material is sent only with
/// `sendMessageData`, which requires the Watch app to be running and reachable; it is never put
/// in application context or a background transfer queue.
final class TaskifyWatchBridge: NSObject, ObservableObject {
    static let shared = TaskifyWatchBridge()
    private static let acknowledgedCommandIDsKey = "taskify.watch.acknowledged-command-ids.v1"
    private static let pendingSetupNavigationRequestKey = "taskify.watch.pending-setup-navigation-request.v1"
    private static let provisionedPublicKeyKey = "taskify.watch.provisioned-public-key.v1"
    private static let acknowledgedCommandLimit = 100

    enum State: Equatable {
        case unavailable(String)
        case activating
        case ready
        case provisioning
        case provisioned
        case failed(String)

        var message: String {
            switch self {
            case .unavailable(let reason): reason
            case .activating: "Checking Apple Watch…"
            case .ready: "Open Taskify on your Watch to finish secure setup."
            case .provisioning: "Sending account securely…"
            case .provisioned: "Watch sync and independent chat are enabled."
            case .failed(let reason): reason
            }
        }
    }

    @Published private(set) var state: State = .activating
    @Published private(set) var pendingSetupNavigationRequestID: UUID?
    private weak var model: AppModel?
    private var processingCommandIDs: Set<String> = []
    private var hasProvisionedCurrentWatch = false
    private var snapshotDeliveryTask: Task<Void, Never>?

    private override init() {
        pendingSetupNavigationRequestID = UserDefaults.standard
            .string(forKey: Self.pendingSetupNavigationRequestKey)
            .flatMap(UUID.init(uuidString:))
        super.init()
    }

    @MainActor
    func activate(model: AppModel) {
        self.model = model
        restoreProvisionedState(for: model)
        guard WCSession.isSupported() else {
            state = .unavailable("Apple Watch connectivity is unavailable on this device.")
            return
        }
        let session = WCSession.default
        session.delegate = self
        state = .activating
        session.activate()
    }

    @MainActor
    func suspendForLocalReset() {
        model = nil
        snapshotDeliveryTask?.cancel()
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        let session = WCSession.default
        for transfer in session.outstandingUserInfoTransfers { transfer.cancel() }
        try? session.updateApplicationContext([:])
    }

    @MainActor
    func provision(using model: AppModel) {
        guard WCSession.isSupported() else {
            state = .unavailable("Apple Watch connectivity is unavailable on this device.")
            return
        }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else {
            state = .unavailable("Install Taskify on the paired Apple Watch first.")
            return
        }
        guard session.isReachable else {
            state = .failed("Open Taskify on the unlocked Watch, then try again.")
            return
        }

        do {
            let payload = try model.watchProvisioningPayload()
            let data = try TaskifyWatchTransfer.encode(payload)
            state = .provisioning
            session.sendMessageData(data) { [weak self] replyData in
                do {
                    let receipt = try TaskifyWatchTransfer.decodeProvisioningReceipt(replyData)
                    if let message = receipt.errorMessage, !message.isEmpty {
                        throw TaskifyWatchBridgeError.watchRejected(message)
                    }
                    guard receipt.publicKeyHex == payload.publicKeyHex else {
                        throw TaskifyWatchBridgeError.receiptMismatch
                    }
                    DispatchQueue.main.async {
                        self?.hasProvisionedCurrentWatch = true
                        UserDefaults.standard.set(
                            receipt.publicKeyHex,
                            forKey: Self.provisionedPublicKeyKey
                        )
                        self?.clearPendingSetupNavigationRequest()
                        self?.state = .provisioned
                        self?.sendSnapshot(payload.snapshot)
                    }
                } catch {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        self.state = self.hasProvisionedCurrentWatch
                            ? .provisioned
                            : .failed(error.localizedDescription)
                    }
                }
            } errorHandler: { [weak self] error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.state = self.hasProvisionedCurrentWatch
                        ? .provisioned
                        : .failed("Secure setup failed: \(error.localizedDescription)")
                }
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func sendSnapshot(_ snapshot: TaskifyWatchSnapshot) {
        guard WCSession.isSupported(), WCSession.default.activationState == .activated else { return }
        do {
            let data = try TaskifyWatchTransfer.encodeConnectivitySnapshot(
                snapshotIncludingAcknowledgements(snapshot)
            )
            // Application context contains task display data only. It never contains an nsec,
            // raw private key, wallet seed, or Cashu proof.
            try WCSession.default.updateApplicationContext([
                TaskifyWatchTransfer.snapshotDataKey: data,
            ])
        } catch {
            // A later model revision will retry. Avoid logging payloads or key-adjacent state.
        }
    }

    /// Pushes a read position the iPhone user set to the paired Watch so both devices' unread
    /// badges converge. This is the phone's entire outbound chat traffic: no message history,
    /// previews, or directory state. When the Watch is unreachable, the update is queued via
    /// userInfo (one per advancement) and applies on the Watch's next activation.
    func pushChatReadUpdate(conversationID: String, through timestamp: Int) {
        guard WCSession.isSupported(),
              let update = TaskifyWatchTransfer.chatReadUpdate(
                conversationID: conversationID,
                through: timestamp
              ) else { return }
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired,
              session.isWatchAppInstalled else { return }
        if session.isReachable {
            session.sendMessage(update, replyHandler: nil)
        } else {
            // Queue at most one pending transfer per conversation; a newer position replaces
            // the need to deliver an older one.
            let alreadyQueued = session.outstandingUserInfoTransfers.contains { transfer in
                guard let queued = TaskifyWatchTransfer.chatReadUpdate(from: transfer.userInfo) else {
                    return false
                }
                return queued.conversationID == conversationID && queued.timestamp >= timestamp
            }
            if !alreadyQueued { session.transferUserInfo(update) }
        }
    }

    /// Coalesces rapid model revisions and builds the tasks-only Watch snapshot away from
    /// MainActor. Initial relay replay can update the local snapshot several times; generating
    /// and JSON-encoding up to 500 Watch tasks for every revision used to steal frames from the
    /// Boards scroller even when WatchConnectivity only needed the final application context.
    @MainActor
    func scheduleSnapshot(from model: AppModel) {
        restoreProvisionedState(for: model)
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated,
              session.isPaired,
              session.isWatchAppInstalled else { return }

        snapshotDeliveryTask?.cancel()
        snapshotDeliveryTask = Task { [weak self, weak model] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self, let model else { return }
            // Capture only after the debounce. Building the task snapshot before the sleep
            // still scans the full board history for revisions whose transfer is cancelled.
            let source = model.snapshot
            let calendar = model.watchDataCalendar
            let accent = TaskifyTheme.watchAccent
            let accountPublicKey = model.identityPublicKey
            let watchSnapshot = await Task.detached(priority: .utility) {
                let taskSnapshot = source.watchData(calendar: calendar)
                return TaskifyWatchSnapshot(
                    schemaVersion: taskSnapshot.schemaVersion,
                    tasks: taskSnapshot.tasks,
                    boards: taskSnapshot.boards,
                    selectedBoardID: taskSnapshot.selectedBoardID,
                    generatedAt: taskSnapshot.generatedAt,
                    acknowledgedCommandIDs: taskSnapshot.acknowledgedCommandIDs,
                    accent: accent,
                    accountPublicKey: accountPublicKey.isEmpty ? nil : accountPublicKey,
                    tasksTruncated: taskSnapshot.tasksTruncated
                )
            }.value
            guard !Task.isCancelled, self.model === model, model.identityPublicKey == accountPublicKey else { return }
            self.sendSnapshot(watchSnapshot)
        }
    }

    @MainActor
    func consumeSetupNavigationRequest(_ requestID: UUID) {
        guard pendingSetupNavigationRequestID == requestID else { return }
        clearPendingSetupNavigationRequest()
    }

    @MainActor
    private func clearPendingSetupNavigationRequest() {
        pendingSetupNavigationRequestID = nil
        UserDefaults.standard.removeObject(forKey: Self.pendingSetupNavigationRequestKey)
    }

    private func recordSetupNavigationRequest() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.hasProvisionedCurrentWatch = false
            UserDefaults.standard.removeObject(forKey: Self.provisionedPublicKeyKey)
            if self.state == .provisioned { self.state = .ready }
            guard self.pendingSetupNavigationRequestID == nil else { return }
            let requestID = UUID()
            self.pendingSetupNavigationRequestID = requestID
            UserDefaults.standard.set(
                requestID.uuidString,
                forKey: Self.pendingSetupNavigationRequestKey
            )
        }
    }

    @MainActor
    private func accept(_ command: TaskifyWatchCommand) async throws -> TaskifyWatchCommandReceipt {
        guard let model else { throw TaskifyWatchBridgeError.modelUnavailable }
        let accountPublicKey = model.identityPublicKey
        guard command.matchesAccount(accountPublicKey) else { throw TaskifyWatchBridgeError.receiptMismatch }

        if acknowledgedCommandIDs().contains(command.id) {
            return TaskifyWatchCommandReceipt(
                commandID: command.id,
                snapshot: snapshotIncludingAcknowledgements(model.watchSnapshot())
            )
        }
        guard processingCommandIDs.insert(command.id).inserted else {
            throw TaskifyWatchBridgeError.commandAlreadyProcessing
        }
        defer { processingCommandIDs.remove(command.id) }

        switch command.kind {
        case .setSubtaskCompletion:
            guard let taskID = command.taskID, let subtaskID = command.subtaskID,
                  let completed = command.subtaskCompleted else {
                throw TaskifyWatchBridgeError.invalidCommand
            }
            // Explicit desired state makes retried deliveries idempotent. Keep the latest
            // timestamp per subtask so a delayed completion cannot undo a newer uncheck.
            let key = "taskify.watch.subtask-state." + model.identityPublicKey + "." + taskID + "." + subtaskID
            let lastApplied = UserDefaults.standard.double(forKey: key)
            if command.createdAt.timeIntervalSince1970 > lastApplied {
                if let task = model.task(withID: taskID), !task.isDeleted, !task.completed,
                   let subtask = task.subtasks?.first(where: { $0.id == subtaskID }),
                   subtask.completed != completed {
                    model.toggleSubtaskCompletion(taskID: taskID, subtaskID: subtaskID)
                }
                UserDefaults.standard.set(command.createdAt.timeIntervalSince1970, forKey: key)
            }

        case .editTask:
            guard let taskID = command.taskID, let edit = command.edit else {
                throw TaskifyWatchBridgeError.invalidCommand
            }
            // Deleted or completed tasks must never be resurrected by a delayed edit.
            if let task = model.task(withID: taskID), !task.isDeleted, !task.completed {
                guard model.updateTask(
                    taskID: taskID, title: edit.title, note: edit.note,
                    dueDate: edit.dueDate, dueDateEnabled: edit.dueDate != nil,
                    dueTimeEnabled: edit.dueTimeEnabled, dueTimeZone: edit.dueTimeZone,
                    priority: edit.priority.flatMap(TaskPriority.init(rawValue:)),
                    columnID: task.columnID, subtasks: task.subtasks ?? [],
                    // An edit from a Watch build that can't set reminders carries none: keep ours.
                    recurrence: task.recurrence,
                    reminders: edit.reminders.map { $0.map(TaskReminder.init(rawValue:)) } ?? task.reminders ?? [],
                    reminderTime: edit.reminders == nil ? task.reminderTime : edit.reminderTime,
                    images: task.images ?? [],
                    documents: task.documents ?? []
                ) else { throw TaskifyWatchBridgeError.invalidCommand }
            }

        case .completeTask:
            // Completion commands are deliberately idempotent. Replayed background deliveries
            // acknowledge an already-completed/deleted task without toggling it back open.
            guard let taskID = command.taskID else { throw TaskifyWatchBridgeError.invalidCommand }
            model.completeTasksFromWatch([taskID])

        case .createTask:
            guard let title = command.title,
                  let boardID = command.boardID,
                  model.addTaskFromWatch(title: title, boardID: boardID, commandID: command.id) else {
                throw TaskifyWatchBridgeError.invalidCommand
            }

        case .createVoiceTasks:
            guard let boardID = command.boardID,
                  let drafts = command.voiceTasks,
                  !drafts.isEmpty else {
                throw TaskifyWatchBridgeError.invalidCommand
            }
            let tasks = drafts.map {
                VoiceFinalTask(
                    title: $0.title,
                    dueISO: $0.dueISO,
                    boardId: $0.boardId,
                    columnId: $0.columnId,
                    notes: $0.notes,
                    subtasks: $0.subtasks,
                    priority: $0.priority,
                    reminderMinutesBeforeDue: $0.reminderMinutesBeforeDue,
                    reminderTime: $0.reminderTime,
                    recurrence: $0.recurrence
                )
            }
            guard model.addTasksFromVoice(
                tasks,
                defaultBoardID: boardID,
                taskIDPrefix: "watch-\(command.id)"
            ) == tasks.count else {
                throw TaskifyWatchBridgeError.invalidCommand
            }

        case .processVoiceTranscript:
            guard let transcript = command.transcript?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !transcript.isEmpty,
                  let boardID = command.boardID,
                  !model.identityNpub.isEmpty else {
                throw TaskifyWatchBridgeError.invalidCommand
            }

            let result = try await finalizedVoiceTasks(
                transcript: transcript,
                boardID: boardID,
                using: model
            )
            let finalTasks = result.tasks
            guard self.model === model, model.identityPublicKey == accountPublicKey else {
                throw TaskifyWatchBridgeError.receiptMismatch
            }
            guard model.addTasksFromVoice(
                finalTasks,
                defaultBoardID: boardID,
                taskIDPrefix: "watch-\(command.id)"
            ) > 0 else {
                throw TaskifyWatchBridgeError.invalidCommand
            }
        }

        recordAcknowledgement(command.id)
        let snapshot = snapshotIncludingAcknowledgements(model.watchSnapshot())
        sendSnapshot(snapshot)
        return TaskifyWatchCommandReceipt(commandID: command.id, snapshot: snapshot)
    }

    @MainActor
    private func voicePreview(
        for request: TaskifyWatchVoicePreviewRequest
    ) async throws -> TaskifyWatchVoicePreview {
        guard let model else { throw TaskifyWatchBridgeError.modelUnavailable }
        let transcript = request.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = try await finalizedVoiceTasks(
            transcript: transcript,
            boardID: request.boardID,
            using: model,
            allowsLocalRecovery: true
        )
        guard !result.tasks.isEmpty else { throw TaskifyWatchBridgeError.invalidCommand }
        return TaskifyWatchVoicePreview(
            requestID: request.id,
            transcript: transcript,
            tasks: result.tasks.enumerated().map { index, task in
                TaskifyWatchVoiceDraft(
                    id: "\(request.id)-\(index)",
                    title: task.title,
                    dueISO: task.dueISO,
                    boardId: task.boardId,
                    notes: task.notes,
                    subtasks: task.subtasks,
                    priority: task.priority,
                    reminderMinutesBeforeDue: task.reminderMinutesBeforeDue,
                    reminderTime: task.reminderTime,
                    columnId: task.columnId,
                    recurrence: task.recurrence
                )
            },
            recoveryNotice: result.recoveryNotice
        )
    }

    private struct BridgeVoiceResult {
        let tasks: [VoiceFinalTask]
        let recoveryNotice: String?
    }

    /// The legacy auto-save command has no approval screen, so it never accepts unverified
    /// local recovery drafts. The review path can show those undated suggestions explicitly.
    @MainActor
    private func finalizedVoiceTasks(
        transcript: String,
        boardID: String,
        using model: AppModel,
        allowsLocalRecovery: Bool = false
    ) async throws -> BridgeVoiceResult {
        guard !transcript.isEmpty,
              let identity = try? KeychainIdentityStore().load() else {
            throw TaskifyWatchBridgeError.invalidCommand
        }
        let client = VoiceDictationClient()
        let extraction = try await client.extract(
            identity: identity,
            transcript: transcript,
            candidates: [],
            sessionDurationSeconds: max(
                1,
                transcript.split(whereSeparator: { $0.isWhitespace }).count / 2
            )
        )
        guard !(extraction.quotaExhausted && extraction.operations.isEmpty) else {
            throw VoiceDictationError.quotaExceeded
        }
        var voiceSession = VoiceSessionState()
        voiceSession.commitTranscript(transcript)
        voiceSession.apply(extraction.operations)
        let candidates = voiceSession.confirmedCandidates
        if candidates.isEmpty {
            guard allowsLocalRecovery else {
                throw TaskifyWatchBridgeError.invalidCommand
            }
            let titles = TaskifyVoiceRecovery.taskTitles(from: transcript)
            guard !titles.isEmpty else { throw VoiceDictationError.invalidResponse }
            return BridgeVoiceResult(
                tasks: titles.map { VoiceFinalTask(title: $0, boardId: boardID) },
                recoveryNotice: "On-device preview only. Dates, reminders and destinations were not interpreted."
            )
        }
        let finalTasks = try await client.finalizeForPreview(
            identity: identity,
            candidates: candidates,
            boardID: boardID,
            boards: model.voiceBoardContexts()
        )
        return BridgeVoiceResult(tasks: finalTasks, recoveryNotice: nil)
    }

    private func recordAcknowledgement(_ commandID: String) {
        var commandIDs = acknowledgedCommandIDs()
        commandIDs.removeAll { $0 == commandID }
        commandIDs.append(commandID)
        if commandIDs.count > Self.acknowledgedCommandLimit {
            commandIDs.removeFirst(commandIDs.count - Self.acknowledgedCommandLimit)
        }
        UserDefaults.standard.set(commandIDs, forKey: Self.acknowledgedCommandIDsKey)
    }

    private func acknowledgedCommandIDs() -> [String] {
        UserDefaults.standard.stringArray(forKey: Self.acknowledgedCommandIDsKey) ?? []
    }

    private func snapshotIncludingAcknowledgements(
        _ snapshot: TaskifyWatchSnapshot
    ) -> TaskifyWatchSnapshot {
        TaskifyWatchSnapshot(
            schemaVersion: snapshot.schemaVersion,
            tasks: snapshot.tasks,
            boards: snapshot.boards,
            selectedBoardID: snapshot.selectedBoardID,
            generatedAt: snapshot.generatedAt,
            acknowledgedCommandIDs: acknowledgedCommandIDs(),
            chatProjection: snapshot.chatProjection,
            accent: snapshot.accent,
            accountPublicKey: snapshot.accountPublicKey,
            tasksTruncated: snapshot.tasksTruncated
        )
    }

    private func refreshState(for session: WCSession, error: Error? = nil) {
        DispatchQueue.main.async { [weak self] in
            if error != nil {
                self?.state = .failed("Apple Watch connectivity could not be activated.")
            } else if !session.isPaired {
                self?.state = .unavailable("No Apple Watch is paired with this iPhone.")
            } else if !session.isWatchAppInstalled {
                self?.hasProvisionedCurrentWatch = false
                UserDefaults.standard.removeObject(forKey: Self.provisionedPublicKeyKey)
                self?.state = .unavailable("Install Taskify on the paired Apple Watch first.")
            } else if self?.hasProvisionedCurrentWatch == true {
                self?.state = .provisioned
            } else {
                self?.state = .ready
            }
            if error == nil, let self, let model = self.model {
                self.scheduleSnapshot(from: model)
                self.requestProvisioningStatus(from: session)
            }
        }
    }

    @MainActor
    private func restoreProvisionedState(for model: AppModel) {
        let identity = model.identityPublicKey.lowercased()
        let stored = UserDefaults.standard.string(forKey: Self.provisionedPublicKeyKey)?.lowercased()
        hasProvisionedCurrentWatch = identity.count == 64 && stored == identity
        if !hasProvisionedCurrentWatch, state == .provisioned { state = .ready }
    }

    private func requestProvisioningStatus(from session: WCSession) {
        guard session.activationState == .activated, session.isReachable else { return }
        session.sendMessage(TaskifyWatchTransfer.provisioningStatusRequest) { [weak self] reply in
            guard let publicKey = TaskifyWatchTransfer.provisioningStatusPublicKey(reply) else { return }
            DispatchQueue.main.async {
                guard let self, let model = self.model,
                      publicKey == model.identityPublicKey.lowercased() else { return }
                self.hasProvisionedCurrentWatch = true
                UserDefaults.standard.set(publicKey, forKey: Self.provisionedPublicKeyKey)
                self.clearPendingSetupNavigationRequest()
                self.state = .provisioned
            }
        } errorHandler: { _ in
            // Cached state remains authoritative until a reachable Watch answers the status ping.
        }
    }
}

extension TaskifyWatchBridge: WCSessionDelegate {
    func session(
        _ session: WCSession,
        activationDidCompleteWith activationState: WCSessionActivationState,
        error: Error?
    ) {
        refreshState(for: session, error: error)
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        session.activate()
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        refreshState(for: session)
    }

    func sessionReachabilityDidChange(_ session: WCSession) {
        guard session.isReachable else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let model = self.model else { return }
            self.scheduleSnapshot(from: model)
            self.requestProvisioningStatus(from: session)
        }
    }

    func session(
        _ session: WCSession,
        didReceiveMessageData messageData: Data,
        replyHandler: @escaping (Data) -> Void
    ) {
        if let request = try? TaskifyWatchTransfer.decodeVoicePreviewRequest(messageData) {
            Task { @MainActor [weak self] in
                guard let self else {
                    replyHandler(Data())
                    return
                }
                do {
                    replyHandler(try TaskifyWatchTransfer.encode(await self.voicePreview(for: request)))
                } catch {
                    replyHandler(Data())
                }
            }
            return
        }
        do {
            let command = try TaskifyWatchTransfer.decodeCommand(messageData)
            Task { @MainActor [weak self] in
                guard let self else {
                    replyHandler(Data())
                    return
                }
                do {
                    replyHandler(try TaskifyWatchTransfer.encode(await self.accept(command)))
                } catch {
                    replyHandler(Data())
                }
            }
        } catch {
            replyHandler(Data())
        }
    }

    func session(
        _ session: WCSession,
        didReceiveMessage message: [String: Any],
        replyHandler: @escaping ([String: Any]) -> Void
    ) {
        if let readUpdate = TaskifyWatchTransfer.chatReadUpdate(from: message) {
            Task { @MainActor [weak self] in
                guard let self, let model = self.model else {
                    replyHandler([:])
                    return
                }
                // Chat display state lives in the Watch cache; a read position that moved the
                // phone's state needs no snapshot reply. Replying with one made every read
                // update rebuild and encode the full snapshot twice (reply + application
                // context), burning CPU and Bluetooth while both chat screens sat idle.
                model.markDirectMessageThreadRead(
                    peerPublicKey: readUpdate.conversationID,
                    through: readUpdate.timestamp
                )
                replyHandler([:])
            }
            return
        }
        if let requestedPeer = message[TaskifyWatchTransfer.botCommandsPeerKey] as? String,
           let peer = NostrPublicKey.parse(requestedPeer)?.hexString {
            Task { @MainActor [weak self] in
                guard let model = self?.model else {
                    replyHandler([:])
                    return
                }
                await model.refreshBotCommands(publicKey: peer, force: true)
                guard let commands = model.botCommands(publicKey: peer),
                      let data = try? JSONEncoder().encode(commands) else {
                    replyHandler([:])
                    return
                }
                replyHandler([
                    TaskifyWatchTransfer.botCommandsPeerKey: peer,
                    TaskifyWatchTransfer.botCommandsDataKey: data,
                ])
            }
            return
        }
        if TaskifyWatchTransfer.isChatDirectoryRequest(message) {
            Task { @MainActor [weak self] in
                guard let self, let model = self.model else {
                    replyHandler([:])
                    return
                }
                // One full chat projection, built only when the Watch asks for it: contacts,
                // thread display metadata, routing, and phone-side tombstones. Tasks are left
                // empty so the transfer budget goes entirely to the chat directory.
                let snapshot = TaskifyWatchSnapshot(
                    generatedAt: Date(),
                    chatProjection: model.watchChatProjection()
                )
                do {
                    let data = try TaskifyWatchTransfer.encodeConnectivitySnapshot(snapshot)
                    replyHandler([TaskifyWatchTransfer.snapshotDataKey: data])
                } catch {
                    replyHandler([:])
                }
            }
            return
        }
        if TaskifyWatchTransfer.isSnapshotRequest(message) {
            Task { @MainActor [weak self] in
                guard let self, let model = self.model else {
                    replyHandler([:])
                    return
                }
                let snapshot = self.snapshotIncludingAcknowledgements(model.watchSnapshot())
                do {
                    let data = try TaskifyWatchTransfer.encodeConnectivitySnapshot(snapshot)
                    // Also replace application context so this same current state remains queued
                    // for the next background delivery if the interactive reply is interrupted.
                    self.sendSnapshot(snapshot)
                    replyHandler([TaskifyWatchTransfer.snapshotDataKey: data])
                } catch {
                    replyHandler([:])
                }
            }
            return
        }
        guard TaskifyWatchTransfer.isSetupNavigationRequest(message) else {
            replyHandler([:])
            return
        }
        recordSetupNavigationRequest()
        replyHandler([TaskifyWatchTransfer.commandAcceptedKey: true])
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        if let readUpdate = TaskifyWatchTransfer.chatReadUpdate(from: userInfo) {
            Task { @MainActor [weak self] in
                guard let self, let model = self.model else { return }
                // Queued (unreachable) read updates still converge the phone's badge; the
                // Watch's durable cache needs no follow-up snapshot.
                model.markDirectMessageThreadRead(
                    peerPublicKey: readUpdate.conversationID,
                    through: readUpdate.timestamp
                )
            }
            return
        }
        if TaskifyWatchTransfer.isSetupNavigationRequest(userInfo) {
            recordSetupNavigationRequest()
            return
        }
        guard let data = userInfo[TaskifyWatchTransfer.commandDataKey] as? Data,
              let command = try? TaskifyWatchTransfer.decodeCommand(data) else { return }
        Task { @MainActor [weak self] in
            _ = try? await self?.accept(command)
        }
    }
}

private enum TaskifyWatchBridgeError: LocalizedError {
    case receiptMismatch
    case modelUnavailable
    case commandAlreadyProcessing
    case invalidCommand
    case watchRejected(String)

    var errorDescription: String? {
        switch self {
        case .receiptMismatch: "The Watch confirmed a different Taskify account."
        case .modelUnavailable: "Taskify is not ready to sync with Apple Watch."
        case .commandAlreadyProcessing: "That Watch request is already being processed."
        case .invalidCommand: "The Watch request is incomplete."
        case .watchRejected(let message): message
        }
    }
}
