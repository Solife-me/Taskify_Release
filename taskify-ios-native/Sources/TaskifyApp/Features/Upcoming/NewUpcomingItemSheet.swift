import EventKit
import SwiftUI
import TaskifyCore
import UIKit

enum NewUpcomingItemType: String, CaseIterable {
    case task = "Task"
    case event = "Event"
}

struct NewUpcomingItemSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var itemType = NewUpcomingItemType.task
    @State private var title = ""
    @State private var dueDate: Date
    @State private var endDate: Date
    @State private var creationFailed = false
    @State private var allDay = true
    @State private var details = ""
    @State private var location = ""
    @State private var boardID = ""
    @State private var columnID = ""
    @State private var timeZoneID = TimeZone.current.identifier
    @State private var reminders: [TaskReminder] = []
    @State private var reminderTime = Self.reminderClock(from: nil)
    @State private var showingTimeZonePicker = false
    @State private var repeatChoice = TaskifyEventRepeatChoice.never
    @State private var repeatHasEnd = false
    @State private var repeatEndDate: Date
    @State private var selectedAttendeePublicKeys: Set<String> = []
    @State private var showingAttendeePicker = false

    init(selectedDay: Date? = nil) {
        let now = Date()
        let calendar = Calendar.current
        let start = selectedDay.flatMap {
            calendar.date(bySettingHour: calendar.component(.hour, from: now),
                          minute: calendar.component(.minute, from: now), second: 0, of: $0)
        } ?? now
        _dueDate = State(initialValue: start)
        _endDate = State(initialValue: start)
        _repeatEndDate = State(initialValue: calendar.date(byAdding: .month, value: 6, to: start) ?? start)
    }

    private var destinationBoards: [Board] {
        let boards = itemType == .task ? model.tasksSnapshot.boardsForSync : model.visibleBoards
        return boards.filter { $0.kind == .week || ($0.kind == .list && !$0.columns.isEmpty) }
    }

    private var selectedBoard: Board? {
        destinationBoards.first { $0.id == boardID }
    }

    private var selectedBoardColumns: [BoardColumn] {
        guard selectedBoard?.kind == .list else { return [] }
        return selectedBoard?.columns.sorted { $0.order < $1.order } ?? []
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Type", selection: $itemType) {
                        ForEach(NewUpcomingItemType.allCases, id: \.rawValue) { type in
                            Text(type.rawValue).tag(type)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section(itemType.rawValue) {
                    TextField("Title", text: $title)
                    Picker("Board", selection: $boardID) {
                        ForEach(destinationBoards) { board in
                            Text(board.name).tag(board.id)
                        }
                    }
                    if selectedBoard?.kind == .list {
                        Picker("List", selection: $columnID) {
                            ForEach(selectedBoardColumns) { column in
                                Text(column.name).tag(column.id)
                            }
                        }
                    }
                    if !placementIsValid {
                        Text("Choose a week board or a board with an available list. You can create one in Settings → Boards.")
                            .font(.footnote)
                    }
                    if creationFailed {
                        Text("Couldn’t add this item. Check the destination and try again.").foregroundStyle(.red)
                    }
                    if itemType == .task {
                        DatePicker("Due date", selection: $dueDate, displayedComponents: .date)
                    } else {
                        Toggle("All-day", isOn: $allDay)
                        DatePicker(
                            "Starts",
                            selection: $dueDate,
                            displayedComponents: allDay ? [.date] : [.date, .hourAndMinute]
                        )
                        .environment(\.timeZone, selectedTimeZone)
                        DatePicker(
                            "Ends",
                            selection: $endDate,
                            in: dueDate...,
                            displayedComponents: allDay ? [.date] : [.date, .hourAndMinute]
                        )
                        .environment(\.timeZone, selectedTimeZone)
                        if !allDay {
                            Button {
                                showingTimeZonePicker = true
                            } label: {
                                LabeledContent("Time Zone", value: timeZoneID)
                            }
                            .foregroundStyle(TaskifyTheme.primaryText)
                        }
                        TextField("Location (optional)", text: $location)
                    }
                }

                if itemType == .event {
                    TaskifyEventAttendeesSection(
                        selectedPublicKeys: $selectedAttendeePublicKeys,
                        contacts: model.nostrContacts,
                        onAdd: { showingAttendeePicker = true }
                    )
                    TaskifyEventRemindersSection(
                        isAllDay: allDay,
                        reminders: $reminders,
                        reminderTime: $reminderTime
                    )
                    TaskifyEventRepeatSection(
                        choice: $repeatChoice,
                        hasEnd: $repeatHasEnd,
                        endDate: $repeatEndDate,
                        minimumEndDate: dueDate,
                        preservesCustomRule: false
                    )
                    Section("Notes") {
                        TextEditor(text: $details)
                            .frame(minHeight: 100)
                    }
                }
            }
            .navigationTitle("New \(itemType.rawValue)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let created: Bool
                        if itemType == .task {
                            created = model.addUpcomingTask(title: title, dueDate: dueDate, boardID: boardID, listID: columnID)
                        } else {
                            created = model.addTaskifyEvent(
                                title: title,
                                details: details,
                                location: location,
                                startDate: dueDate,
                                endDate: endDate,
                                isAllDay: allDay,
                                boardID: boardID,
                                columnID: columnID.isEmpty ? nil : columnID,
                                startTimeZoneID: timeZoneID,
                                reminders: reminders,
                                reminderTime: formattedReminderTime,
                                recurrence: recurrence,
                                participants: selectedEventParticipants
                            )
                        }
                        if created { dismiss() } else { creationFailed = true }
                    }
                    .disabled(
                        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                            !placementIsValid
                    )
                }
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showingTimeZonePicker) {
            TimeZonePickerSheet(selection: $timeZoneID, referenceDate: dueDate)
                .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showingAttendeePicker) {
            TaskifyEventAttendeePickerSheet(
                contacts: model.nostrContacts.filter { $0.publicKey != model.identityPublicKey },
                selection: $selectedAttendeePublicKeys
            )
            .preferredColorScheme(.dark)
        }
        .onAppear { resolveDestination() }
        .onChange(of: itemType) { _, _ in resolveDestination() }
        .onChange(of: boardID) { _, _ in resolveSelectedColumn() }
        .onChange(of: allDay) { _, isAllDay in
            if !isAllDay && endDate <= dueDate { endDate = dueDate.addingTimeInterval(3600) }
        }
        .onChange(of: dueDate) { _, newStart in
            if endDate < newStart || (!allDay && endDate == newStart) {
                endDate = allDay
                    ? newStart
                    : newStart.addingTimeInterval(60 * 60)
            }
            if repeatEndDate < newStart {
                repeatEndDate = newStart
            }
        }
        .onChange(of: timeZoneID) { oldZoneID, newZoneID in
            guard oldZoneID != newZoneID else { return }
            dueDate = taskifyRebasedWallClock(dueDate, from: oldZoneID, to: newZoneID)
            endDate = taskifyRebasedWallClock(endDate, from: oldZoneID, to: newZoneID)
        }
    }

    private var selectedTimeZone: TimeZone {
        TimeZone(identifier: timeZoneID) ?? .current
    }

    private var placementIsValid: Bool {
        guard let board = selectedBoard else { return false }
        return board.kind == .week || selectedBoardColumns.contains(where: { $0.id == columnID })
    }

    private func resolveDestination() {
        guard selectedBoard == nil else { return }
        let available = destinationBoards
        let preferred = model.selectedBoard.flatMap { board in
            board.kind == .compound
                ? model.compoundChildBoards(for: board.id).first { !$0.columns.isEmpty }
                : board
        }
        boardID = available.first { $0.id == preferred?.id }?.id
            ?? available.first(where: \.isVisible)?.id
            ?? available.first?.id ?? ""
        resolveSelectedColumn()
    }

    private func resolveSelectedColumn() {
        guard selectedBoard?.kind == .list else {
            columnID = ""
            return
        }
        if !selectedBoardColumns.contains(where: { $0.id == columnID }) {
            columnID = selectedBoardColumns.first?.id ?? ""
        }
    }

    private var formattedReminderTime: String {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: reminderTime)
        return String(format: "%02d:%02d", parts.hour ?? 9, parts.minute ?? 0)
    }

    private var recurrence: TaskRecurrence? {
        TaskifyEventRepeatChoice.recurrence(
            for: repeatChoice,
            startDate: dueDate,
            timeZoneID: allDay ? TimeZone.current.identifier : timeZoneID,
            until: repeatHasEnd ? repeatEndDate : nil,
            preserving: nil
        )
    }

    private var selectedEventParticipants: [TaskifyEventParticipant] {
        selectedAttendeePublicKeys.sorted().map { publicKey in
            let contact = model.nostrContact(publicKey: publicKey)
            return TaskifyEventParticipant(
                publicKey: publicKey,
                relayURL: contact?.relayURLs.first,
                role: "attendee"
            )
        }
    }

    private static func reminderClock(from value: String?) -> Date {
        let parts = (value ?? "09:00").split(separator: ":")
        let hour = parts.first.flatMap { Int($0) } ?? 9
        let minute = parts.dropFirst().first.flatMap { Int($0) } ?? 0
        return Calendar.current.date(bySettingHour: hour, minute: minute, second: 0, of: Date()) ?? Date()
    }
}
