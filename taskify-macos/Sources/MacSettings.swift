import AppKit
import LocalAuthentication
import SwiftUI
import TaskifyCore
import UniformTypeIdentifiers

private enum MacSettingsSection: String, CaseIterable, Identifiable {
    case general, account, profile, sync

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: "General"
        case .account: "Account"
        case .profile: "Profile"
        case .sync: "Sync"
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .account: "person.crop.circle"
        case .profile: "person.text.rectangle"
        case .sync: "network"
        }
    }

    var accessibilityIdentifier: String {
        switch self {
        case .general: "general-settings-tab"
        case .account: "account-settings-tab"
        case .profile: "profile-settings-tab"
        case .sync: "sync-settings-tab"
        }
    }
}

struct MacSettingsView: View {
    @Environment(AppModel.self) private var model
    @EnvironmentObject private var runtime: MacRuntime
    @State private var relay = ""
    @State private var identity = ""
    @State private var accountLabel = ""
    @State private var accountToRemove: MacAccountSummary?
    @State private var message: String?
    @State private var importConfirmation = false
    @State private var confirmLocalReset = false
    @State private var restoreCandidate: TaskifySnapshot?
    @State private var profile = NostrProfileDraft()
    @State private var profileLoaded = false
    @SceneStorage("mac.settings.section") private var selectedSectionRaw = MacSettingsSection.general.rawValue

    private var selectedSection: MacSettingsSection {
        get { MacSettingsSection(rawValue: selectedSectionRaw) ?? .general }
        nonmutating set { selectedSectionRaw = newValue.rawValue }
    }
    var body: some View {
        VStack(spacing: 0) {
            settingsSectionPicker
            Divider()
            Group {
            if selectedSection == .general {
            Form {
                Section("Incoming Shares") { InboundShareSettings(model: model).id(model.identityPublicKey) }
                Section("Tasks") {
                    Picker("Start Week On", selection: Binding(get: { model.weekStart }, set: { model.setWeekStart($0) })) {
                        ForEach(WeekdayColumn.allCases) { Text($0.fullName).tag($0) }
                    }
                    Picker("New Task Position", selection: Binding(get: { model.newTaskPosition }, set: { model.setNewTaskPosition($0) })) {
                        Text("Top").tag(NewTaskPosition.top); Text("Bottom").tag(NewTaskPosition.bottom)
                    }
                    Toggle("Show Full Week Recurrences", isOn: Binding(get: { model.showFullWeekRecurring }, set: { model.setShowFullWeekRecurring($0) }))
                    Toggle("Show Completed Tasks Tab", isOn: Binding(
                        get: { runtime.completedTabEnabled },
                        set: { runtime.setCompletedTabEnabled($0) }
                    ))
                    Toggle("Hide Completed Subtasks", isOn: Binding(
                        get: { runtime.hideCompletedSubtasks },
                        set: { runtime.setHideCompletedSubtasks($0) }
                    ))
                    Toggle("Track Streaks", isOn: Binding(get: { model.streaksEnabled }, set: { model.setStreaksEnabled($0) }))
                    Toggle("Bible Tracker", isOn: Binding(get: { model.visibleBoards.contains { $0.kind == .bible } }, set: { _ = model.setBibleTrackerEnabled($0) }))
                }
                Section("Chat") {
                    Picker("Message Retention", selection: Binding(get: { model.chatMessageRetention }, set: { model.setChatMessageRetention($0) })) {
                        ForEach(ChatMessageRetention.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Text("Older messages are removed from this device's local history. This does not affect what other clients or relays retain.")
                        .font(.caption).foregroundStyle(.secondary)
                    Picker("Keep message attachments", selection: Binding(
                        get: { model.chatAttachmentRetention },
                        set: { model.setChatAttachmentRetention($0) }
                    )) {
                        ForEach(ChatAttachmentRetention.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    Text("For new Blossom uploads, Temporary uses the server’s standard retention. Forever requires protected storage.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Devotional") {
                    Toggle("Scripture Memory", isOn: Binding(get: { model.scriptureMemoryEnabled },
                        set: { model.updateScriptureMemorySettings(enabled: $0, boardID: model.scriptureMemoryBoardID, frequency: model.scriptureMemoryFrequency) }))
                    if model.scriptureMemoryEnabled {
                        Picker("Board", selection: Binding(get: { model.scriptureMemoryBoardID ?? "" },
                            set: { model.updateScriptureMemorySettings(enabled: true, boardID: $0.isEmpty ? nil : $0, frequency: model.scriptureMemoryFrequency) })) {
                            Text("None").tag("")
                            ForEach(model.scriptureMemoryEligibleBoards) { Text($0.name).tag($0.id) }
                        }
                        Picker("Review Frequency", selection: Binding(get: { model.scriptureMemoryFrequency },
                            set: { model.updateScriptureMemorySettings(enabled: true, boardID: model.scriptureMemoryBoardID, frequency: $0) })) {
                            ForEach(ScriptureMemoryFrequency.allCases, id: \.self) { Text($0.label).tag($0) }
                        }
                    }
                    Toggle("Fasting Reminders", isOn: Binding(get: { model.fastingRemindersEnabled },
                        set: { model.updateFastingReminders(enabled: $0, mode: model.fastingRemindersMode, perMonth: model.fastingRemindersPerMonth, weekday: model.fastingRemindersWeekday) }))
                    if model.fastingRemindersEnabled {
                        Picker("Pattern", selection: Binding(get: { model.fastingRemindersMode },
                            set: { model.updateFastingReminders(enabled: true, mode: $0, perMonth: model.fastingRemindersPerMonth, weekday: model.fastingRemindersWeekday) })) {
                            Text("Weekly").tag(FastingRemindersMode.weekday)
                            Text("Random").tag(FastingRemindersMode.random)
                        }
                        if model.fastingRemindersMode == .weekday {
                            Picker("Weekday", selection: Binding(get: { model.fastingRemindersWeekday },
                                set: { model.updateFastingReminders(enabled: true, mode: .weekday, perMonth: model.fastingRemindersPerMonth, weekday: $0) })) {
                                ForEach(Array(WeekdayColumn.allCases.enumerated()), id: \.offset) { index, day in Text(day.fullName).tag(index) }
                            }
                        } else {
                            Stepper("About \(model.fastingRemindersPerMonth) per month",
                                value: Binding(get: { model.fastingRemindersPerMonth },
                                    set: { model.updateFastingReminders(enabled: true, mode: .random, perMonth: $0, weekday: model.fastingRemindersWeekday) }),
                                in: 1...31)
                        }
                    }
                }
                Section("Notifications") {
                    LabeledContent("Reminders", value: model.notificationStatus)
                    Button("Enable Task Notifications") { model.requestNotificationPermission() }
                    Text("Messages sync while Taskify is running. Closed-app message notifications need a separately provisioned Mac push service.").font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            }
            if selectedSection == .account {
            Form {
                Section("Accounts") {
                    if runtime.isSwitchingAccount {
                        ProgressView("Updating saved accounts…").controlSize(.small)
                    }
                    ForEach(runtime.savedAccounts) { account in
                        accountRow(account)
                    }
                    if runtime.savedAccounts.isEmpty {
                        Text("Your current account will appear here after startup finishes.")
                            .foregroundStyle(.secondary)
                    }
                    Text("Saved account keys are stored in this Mac's Keychain. Each account keeps its own local boards, chats, and pending sync queue.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Add Account for Easy Switching") {
                    TextField("Account label (optional)", text: $accountLabel)
                    SecureField("Import nsec or secret key", text: $identity)
                        .accessibilityIdentifier("account-private-key-field")
                    Button("Add and Switch Account…") { importConfirmation = true }
                        .disabled(identity.isEmpty || runtime.isSwitchingAccount)
                        .accessibilityIdentifier("switch-account-button")
                    if let error = runtime.accountError { Text(error).font(.caption).foregroundStyle(.red) }
                }
                Section("Backup") {
                    Button("Export Task Backup…") { exportBackup() }
                    Button("Restore Task Backup…") { importBackup() }
                    Button("Check Encrypted Account Backup") { model.checkAccountSyncNow() }
                    if let message = model.accountBackupMessage { Text(message).font(.caption) }
                    Button("Copy Private Key…") {
                        Task {
                            do { try await authenticate("Copy your Taskify private key"); macCopySecret(try model.exportIdentityNsec()); message = "Private key copied." }
                            catch { message = error.localizedDescription }
                        }
                    }
                }
                if runtime.configuration.uiTest == nil {
                    Section("Reset Local Data") {
                        Text("Save your account keys and export any local data you need before resetting.")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Reset Local Data…", role: .destructive) { confirmLocalReset = true }
                    }
                }
                if let message {
                    Text(message).font(.caption).textSelection(.enabled)
                        .accessibilityIdentifier("account-import-message")
                }
            }
            .formStyle(.grouped)
            }
            if selectedSection == .profile {
            Form {
                Section("Public Profile") {
                    HStack {
                        Spacer()
                        MacAccountAvatar(
                            pictureURL: profile.picture,
                            fallbackText: profile.displayName ?? profile.username ?? model.identityNpub,
                            size: 84
                        )
                        Spacer()
                    }
                    .listRowBackground(Color.clear)
                    TextField("Display Name", text: profileBinding(\.displayName))
                    TextField("Username", text: profileBinding(\.username))
                    TextField("About", text: profileBinding(\.about), axis: .vertical).lineLimit(2...6)
                    TextField("Picture URL", text: profileBinding(\.picture))
                    TextField("Lightning Address", text: profileBinding(\.lud16))
                    TextField("NIP-05 Address", text: profileBinding(\.nip05))
                    Text("These profile details are public on Nostr.").font(.caption).foregroundStyle(.secondary)
                    Button("Publish Profile") { Task { do { try await model.publishOwnProfile(profile) } catch { message = error.localizedDescription } } }
                }
                if let message { Text(message).font(.caption) }
                if let message = model.profilePublishMessage { Text(message).font(.caption) }
            }.formStyle(.grouped).disabled(!profileLoaded || model.isPublishingProfile)
                .task(id: model.identityPublicKey) {
                    profileLoaded = false
                    profile = NostrProfileDraft()
                    let accountID = model.identityPublicKey
                    await model.loadOwnProfile()
                    guard !Task.isCancelled, model.identityPublicKey == accountID else { return }
                    profile = NostrProfileDraft(profile: model.ownProfile)
                    profileLoaded = true
                }
            }
            if selectedSection == .sync {
            Form {
                Section("Relay Connections") {
                    ForEach(model.appRelays, id: \.self) { url in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(url)
                                if let status = model.relayStatuses.first(where: { $0.relayURL == url }) { Text(String(describing: status.phase)).font(.caption).foregroundStyle(.secondary) }
                            }
                            Spacer()
                            Button("Remove") { _ = model.removeAppRelay(url) }
                        }
                    }
                    HStack { TextField("wss://relay.example", text: $relay); Button("Add") { _ = model.addAppRelay(relay); relay = "" }.disabled(relay.isEmpty) }
                    Button("Sync Now") { model.retrySync() }
                    Text(model.syncDetail).font(.caption).foregroundStyle(.secondary)
                }
                Section("Encrypted File Server") {
                    Picker("Server", selection: Binding(get: { model.encryptedMediaServerURL }, set: { model.selectEncryptedFileServer($0) })) {
                        ForEach(model.encryptedFileServers, id: \.url) { Text($0.url).tag($0.url) }
                    }
                }
            }
            .formStyle(.grouped)
            }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
            .confirmationDialog("Replace this Mac's task and chat data with the selected backup?", isPresented: Binding(get: { restoreCandidate != nil }, set: { if !$0 { restoreCandidate = nil } })) {
                Button("Restore Backup", role: .destructive) {
                    guard let candidate = restoreCandidate else { return }
                    restoreCandidate = nil
                    Task { await model.restoreLocalBackup(candidate) }
                }
                Button("Cancel", role: .cancel) { restoreCandidate = nil }
            }
            .confirmationDialog("Erase Taskify data on this Mac?", isPresented: $confirmLocalReset) {
                Button("Reset and Quit", role: .destructive) {
                    do { try MacLocalReset.request() }
                    catch { message = error.localizedDescription }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This erases saved accounts, boards, messages, settings, and pending sync changes from this Mac. Taskify starts with first-run setup when reopened.")
            }
            .confirmationDialog("Switch the account on this Mac?", isPresented: $importConfirmation) {
                Button("Add and Switch Account") {
                    let privateKey = identity
                    let label = accountLabel
                    identity = ""
                    accountLabel = ""
                    Task {
                        if await runtime.addAndSwitchAccount(nsec: privateKey, label: label) {
                            message = "Switched account."
                        }
                    }
                }
                .accessibilityIdentifier("confirm-switch-account-button")
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(
                "Remove this saved account from the Mac?",
                isPresented: Binding(
                    get: { accountToRemove != nil },
                    set: { if !$0 { accountToRemove = nil } }
                )
            ) {
                Button("Remove Account", role: .destructive) {
                    guard let accountToRemove else { return }
                    Task {
                        if await runtime.removeAccount(accountToRemove.id) {
                            message = "Account removed."
                        }
                    }
                    self.accountToRemove = nil
                }
                Button("Cancel", role: .cancel) { accountToRemove = nil }
            } message: {
                if accountToRemove?.isPrimary == true {
                    Text("This removes the saved key from this Mac and promotes another saved account to primary. The removed account's local data remains on disk.")
                } else {
                    Text("This removes the saved key from this Mac. Its local account data remains on disk.")
                }
            }
            .disabled(runtime.isSwitchingAccount)
            .task(id: model.identityPublicKey) {
                guard !model.identityPublicKey.isEmpty else { return }
                await model.loadOwnProfile()
            }
            .onChange(of: model.identityPublicKey) { _, _ in
                identity = ""
                accountLabel = ""
                relay = ""
                message = nil
                restoreCandidate = nil
                profileLoaded = false
                profile = NostrProfileDraft()
            }
    }

    private var settingsSectionPicker: some View {
        HStack(spacing: 8) {
            ForEach(MacSettingsSection.allCases) { section in
                Button {
                    selectedSection = section
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: section.symbol).font(.title3)
                        Text(section.title).font(.caption)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                    .background(
                        selectedSection == section
                            ? Color.accentColor.opacity(0.13)
                            : Color.clear,
                        in: RoundedRectangle(cornerRadius: 9)
                    )
                }
                .buttonStyle(.plain)
                .foregroundStyle(selectedSection == section ? Color.accentColor : Color.secondary)
                .accessibilityIdentifier(section.accessibilityIdentifier)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.bar)
    }

    @ViewBuilder
    private func accountRow(_ account: MacAccountSummary) -> some View {
        HStack(spacing: 12) {
            MacAccountAvatar(
                pictureURL: account.isCurrent ? model.ownProfile?.picture : nil,
                fallbackText: account.label,
                size: 36
            )
            .overlay(alignment: .bottomTrailing) {
                if account.isCurrent {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                        .background(Circle().fill(.background))
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(account.label).font(.headline)
                    if account.isPrimary { Text("PRIMARY").font(.caption2.bold()).foregroundStyle(.secondary) }
                }
                Text(account.npub).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button { macCopy(account.npub) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless)
                .help("Copy Public Key")
            if account.isCurrent {
                Text("Current").font(.caption).foregroundStyle(.secondary)
            } else {
                Button("Switch") {
                    Task { _ = await runtime.switchAccount(to: account.id) }
                }
                .disabled(runtime.isSwitchingAccount)
            }
            if runtime.savedAccounts.count > 1 {
                Button { accountToRemove = account } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .help("Remove Saved Account")
            } else {
                Image(systemName: "trash")
                    .foregroundStyle(.tertiary)
                    .help("Add another account before removing this one")
            }
        }
        .padding(.vertical, 3)
    }
    private func profileBinding(_ key: WritableKeyPath<NostrProfileDraft, String?>) -> Binding<String> {
        Binding(get: { profile[keyPath: key] ?? "" }, set: { profile[keyPath: key] = $0 })
    }
    private func importBackup() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.json]; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                restoreCandidate = try await AttachmentFiles.work {
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let data = try Data(contentsOf: url)
                    return try JSONDecoder().decode(TaskifySnapshot.self, from: data)
                }
            } catch { message = error.localizedDescription }
        }
    }
    private func exportBackup() {
        let panel = NSSavePanel(); panel.allowedContentTypes = [.json]; panel.nameFieldStringValue = "Taskify-backup.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try model.localBackupJSON().write(to: url, atomically: true, encoding: .utf8); message = "Backup exported." }
        catch { message = error.localizedDescription }
    }
}

@MainActor
func authenticate(_ reason: String) async throws {
    let context = LAContext()
    guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) else { throw CocoaError(.userCancelled) }
}

struct MacOnboarding: View {
    @Environment(AppModel.self) private var model
    @EnvironmentObject private var runtime: MacRuntime
    @State private var key = ""
    @State private var importing = false
    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            Image(systemName: "checkmark.square.fill").font(.system(size: 54)).foregroundStyle(Color.accentColor)
            Text("A little more space\nfor what matters.").font(.system(size: 32, weight: .semibold, design: .rounded))
            Text("Welcome to Taskify for Mac. Organize your days, keep conversations close, and sync with your existing Taskify account.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("I already use Taskify", isOn: $importing)
            if importing {
                SecureField("Paste your Taskify nsec", text: $key).textFieldStyle(.roundedBorder)
                Text("Find your private key in the account settings on your other device.").font(.caption).foregroundStyle(.secondary)
            }
            if let error = runtime.accountError ?? model.errorMessage {
                Text(error).foregroundStyle(.red).font(.caption)
            }
            HStack {
                Spacer()
                Button(importing ? "Import Account" : "Get Started") {
                    if importing {
                        let privateKey = key
                        key = ""
                        Task {
                            guard await runtime.addAndSwitchAccount(nsec: privateKey, label: nil) else { return }
                            runtime.model.completeFirstRunOnboarding()
                        }
                    } else {
                        model.completeFirstRunOnboarding()
                    }
                }.buttonStyle(.borderedProminent).controlSize(.large).disabled(importing && key.isEmpty)
            }
        }.padding(38).frame(width: 480).interactiveDismissDisabled()
    }
}
