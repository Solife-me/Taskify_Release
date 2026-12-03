import QuickLook
import SwiftUI
import TaskifyCore
import UIKit

struct BlossomStoredFilesView: View {
    @Environment(AppModel.self) private var model
    @Environment(BlossomStoragePurchases.self) private var purchases

    let account: String
    let storageChanged: () async -> Void

    @State private var inventory: [BlossomStorageBlob] = []
    @State private var nextInventoryCursor: String?
    @State private var inventoryLoading = false
    @State private var inventoryError: String?
    @State private var blobActionSHA: String?
    @State private var pendingDeletion: [BlossomStorageBlob] = []
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var deletionProgress: (completed: Int, total: Int)?
    @State private var message: String?
    @State private var previewURL: URL?
    @State private var standardProtectionProgress: (completed: Int, total: Int)?

    private var isWorkingOnFiles: Bool { blobActionSHA != nil || deletionProgress != nil }

    var body: some View {
        List {
            if let message { Section { Text(message) } }
            storedFilesSection
        }
        .navigationTitle("Stored files")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(selecting ? "Cancel" : "Select") {
                    selecting.toggle()
                    selected.removeAll()
                }
                .disabled(isWorkingOnFiles || (!selecting && inventory.isEmpty))
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selecting || deletionProgress != nil {
                selectionControls
                    .padding()
                    .frame(maxWidth: .infinity)
                    .background(.bar)
            }
        }
        .task { await loadInventory(reset: true) }
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { old, new in
            if let old, old != new {
                try? FileManager.default.removeItem(at: old.deletingLastPathComponent())
            }
        }
        .alert(
            pendingDeletion.count == 1 ? "Delete this stored file?" : "Delete \(pendingDeletion.count) stored files?",
            isPresented: Binding(
                get: { !pendingDeletion.isEmpty },
                set: { if !$0 { pendingDeletion = [] } }
            ),
            presenting: pendingDeletion.isEmpty ? nil : pendingDeletion
        ) { blobs in
            Button("Delete", role: .destructive) {
                pendingDeletion = []
                delete(blobs)
            }
            Button("Cancel", role: .cancel) { pendingDeletion = [] }
        } message: { blobs in
            Text(deletionWarning(for: blobs))
        }
    }

    @ViewBuilder
    private var selectionControls: some View {
        if let deletionProgress {
            ProgressView(
                "Deleting files… \(deletionProgress.completed) of \(deletionProgress.total)",
                value: Double(deletionProgress.completed), total: Double(deletionProgress.total)
            )
        } else {
            Button("Delete selected (\(selected.count))", role: .destructive) {
                pendingDeletion = inventory.filter { selected.contains($0.sha256) }
            }
            .disabled(selected.isEmpty || inventoryLoading)
            .tint(.red)
        }
    }

    @ViewBuilder
    private var storedFilesSection: some View {
        Section("Stored files") {
            Text("Names and file previews are decrypted on this iPhone. Blossom stores encrypted bytes only.")
                .font(.footnote)
                .foregroundStyle(.secondary)

            if inventoryLoading && inventory.isEmpty {
                ProgressView("Loading uploaded files…")
            } else if inventory.isEmpty {
                Text(inventoryError ?? "No uploaded files were found for this account.")
                    .foregroundStyle(.secondary)
            } else {
                let references = BlossomStorageInventoryMatcher.references(in: model.snapshot)
                ForEach(inventory) { blob in
                    inventoryRow(blob, references: matchedReferences(for: blob, in: references))
                }
                if let nextInventoryCursor {
                    Button(inventoryLoading ? "Loading…" : "Load more files") {
                        Task { await loadInventory(cursor: nextInventoryCursor) }
                    }
                    .disabled(inventoryLoading || isWorkingOnFiles)
                }
            }

            if let inventoryError, !inventory.isEmpty {
                Text(inventoryError)
                    .font(.footnote)
                    .foregroundStyle(Color.red)
            }

            let standardBlobs = inventory.filter { $0.tier == .standard }
            if !selecting && !standardBlobs.isEmpty {
                Button {
                    protectStandardFiles(standardBlobs)
                } label: {
                    if let progress = standardProtectionProgress {
                        Text("Protecting files… \(progress.completed) of \(progress.total)")
                    } else {
                        Label("Protect \(standardBlobs.count) standard file\(standardBlobs.count == 1 ? "" : "s")", systemImage: "lock.shield")
                    }
                }
                .disabled(inventoryLoading || isWorkingOnFiles)
            }

            if !inventoryLoading && !selecting {
                Button("Refresh files") {
                    Task { await loadInventory(reset: true) }
                }
                .disabled(isWorkingOnFiles)
            }
        }
    }

    private func inventoryRow(_ blob: BlossomStorageBlob, references: [BlossomStorageLocalReference]) -> some View {
        let labels = Array(Set(references.map(\.referenceLabel))).sorted()
        let isWorking = blobActionSHA == blob.sha256
        let reference = references.first
        let fileSummary = HStack(alignment: .center, spacing: 12) {
            BlossomStoredFileThumbnail(
                reference: reference,
                icon: BlossomStoredFileThumbnail.icon(for: blob, reference: reference),
                cacheKey: "\(account)::\(blob.sha256)"
            )
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(references.first?.filename ?? "Unmatched file")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(TaskifyTheme.primaryText)
                    .lineLimit(2)

                Text("\(sizeLabel(blob.size)) · \(reference?.mimeType ?? blob.type ?? "Unknown type")")
                    .font(.caption)
                    .foregroundStyle(TaskifyTheme.secondaryText)

                if !labels.isEmpty {
                    Text("Used by \(labels.joined(separator: ", "))")
                        .font(.caption)
                        .foregroundStyle(TaskifyTheme.secondaryText)
                        .lineLimit(2)
                } else {
                    Text("No local attachment reference. Another device or app may still use this file.")
                        .font(.caption)
                        .foregroundStyle(Color.orange)
                }
            }

            Spacer(minLength: 4)
            if selecting {
                Image(systemName: selected.contains(blob.sha256) ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(TaskifyTheme.accent)
                    .accessibilityHidden(true)
            } else if !references.isEmpty {
                Image(systemName: "eye")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TaskifyTheme.tertiaryText)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())

        return VStack(alignment: .leading, spacing: 8) {
            if selecting {
                Button {
                    if selected.remove(blob.sha256) == nil { selected.insert(blob.sha256) }
                } label: {
                    fileSummary
                }
                .buttonStyle(.plain)
                .disabled(isWorkingOnFiles)
                .accessibilityAddTraits(selected.contains(blob.sha256) ? .isSelected : [])
            } else if let reference {
                Button {
                    open(blob, reference: reference)
                } label: {
                    fileSummary
                }
                .buttonStyle(.plain)
                .disabled(isWorkingOnFiles)
                .accessibilityLabel("Preview \(references.first?.filename ?? "file")")
                .accessibilityHint("Opens the decrypted file preview.")
            } else {
                fileSummary
            }

            HStack(spacing: 8) {
                Text(blob.tier == .protected ? "Protected" : "Standard")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(blob.tier == .protected ? Color.green : Color.orange)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        (blob.tier == .protected ? Color.green : Color.orange).opacity(0.12),
                        in: Capsule()
                    )

                if let until = blob.protectedUntil, blob.tier == .protected {
                    Text("until \(Date(timeIntervalSince1970: TimeInterval(until)), format: .dateTime.year().month().day())")
                        .font(.caption2)
                        .foregroundStyle(TaskifyTheme.secondaryText)
                }

                Spacer(minLength: 4)

                if !selecting {
                    if blob.tier == .standard {
                        Button("Protect") { protect(blob) }
                            .buttonStyle(.borderless)
                            .disabled(inventoryLoading || isWorkingOnFiles)
                    }
                    Button("Delete", role: .destructive) {
                        pendingDeletion = [blob]
                    }
                    .buttonStyle(.borderless)
                    .disabled(inventoryLoading || isWorkingOnFiles)
                    .accessibilityHint("Asks for confirmation before deleting this Blossom file.")
                }
            }
            .font(.caption.weight(.semibold))

            if isWorking {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }

    private func matchedReferences(
        for blob: BlossomStorageBlob, in references: [BlossomStorageLocalReference]
    ) -> [BlossomStorageLocalReference] {
        guard let serverURL = purchases.serverURL else { return [] }
        return BlossomStorageInventoryMatcher.matches(
            blob: blob,
            serverURL: serverURL,
            references: references
        )
    }

    private func deletionWarning(for blobs: [BlossomStorageBlob]) -> String {
        guard let blob = blobs.first else { return "" }
        if blobs.count > 1 {
            return "Blossom will remove your ownership of these files. Deleting your copies may break attachments in Taskify or other apps."
        }
        let labels = Array(Set(matchedReferences(
            for: blob, in: BlossomStorageInventoryMatcher.references(in: model.snapshot)
        ).map(\.referenceLabel))).sorted()
        if labels.isEmpty {
            return "Blossom will remove your ownership of this file. It may still be used on another device or by another app."
        }
        return "This file is referenced by \(labels.joined(separator: ", ")). Deleting your Blossom copy may break those attachments."
    }

    private func loadInventory(reset: Bool = false, cursor: String? = nil) async {
        guard !inventoryLoading else { return }
        inventoryLoading = true
        inventoryError = nil
        if reset {
            inventory = []
            nextInventoryCursor = nil
        }
        defer { inventoryLoading = false }
        do {
            let page = try await purchases.inventory(for: account, model: model, cursor: cursor)
            try Task.checkCancellation()
            if reset {
                inventory = page.blobs
            } else {
                var seen = Set(inventory.map(\.sha256))
                inventory.append(contentsOf: page.blobs.filter { seen.insert($0.sha256).inserted })
            }
            nextInventoryCursor = page.nextCursor
        } catch {
            guard !Task.isCancelled else { return }
            inventoryError = error.localizedDescription
        }
    }

    private func open(_ blob: BlossomStorageBlob, reference: BlossomStorageLocalReference) {
        blobActionSHA = blob.sha256
        message = nil
        Task {
            defer { blobActionSHA = nil }
            do {
                previewURL = try await BlossomStoredFileThumbnail.preview(reference)
            } catch {
                message = "Couldn’t decrypt this file. \(error.localizedDescription)"
            }
        }
    }

    private func protectStandardFiles(_ blobs: [BlossomStorageBlob]) {
        guard !blobs.isEmpty, standardProtectionProgress == nil else { return }
        blobActionSHA = "__batch_protect__"
        standardProtectionProgress = (0, blobs.count)
        Task {
            defer {
                blobActionSHA = nil
                standardProtectionProgress = nil
            }
            do {
                for (index, blob) in blobs.enumerated() {
                    try Task.checkCancellation()
                    _ = try await purchases.protectBlob(blob, for: account, model: model)
                    standardProtectionProgress = (index + 1, blobs.count)
                }
                message = "Moved \(blobs.count) file\(blobs.count == 1 ? "" : "s") to protected storage."
                await loadInventory(reset: true)
                await storageChanged()
            } catch {
                message = "Some files may not have been protected. \(error.localizedDescription)"
                await loadInventory(reset: true)
                await storageChanged()
            }
        }
    }

    private func protect(_ blob: BlossomStorageBlob) {
        blobActionSHA = blob.sha256
        Task {
            defer { blobActionSHA = nil }
            do {
                let result = try await purchases.protectBlob(blob, for: account, model: model)
                message = "File moved to protected storage."
                if let index = inventory.firstIndex(where: { $0.sha256 == blob.sha256 }) {
                    inventory[index].tier = result.tier
                    inventory[index].protectedUntil = result.protectedUntil
                }
                await storageChanged()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func delete(_ blobs: [BlossomStorageBlob]) {
        guard !blobs.isEmpty, !isWorkingOnFiles, !inventoryLoading else { return }
        deletionProgress = (0, blobs.count)
        message = nil
        Task {
            defer { deletionProgress = nil }
            var deleted = 0
            var firstFailure: String?
            for (index, blob) in blobs.enumerated() {
                do {
                    try await purchases.deleteBlob(blob, for: account, model: model)
                    deleted += 1
                    inventory.removeAll { $0.sha256 == blob.sha256 }
                    selected.remove(blob.sha256)
                } catch {
                    if firstFailure == nil { firstFailure = error.localizedDescription }
                }
                deletionProgress = (index + 1, blobs.count)
            }

            if let firstFailure {
                message = "Deleted \(deleted) of \(blobs.count) files. \(firstFailure)"
            } else {
                message = deleted == 1 ? "File removed from Blossom." : "\(deleted) files removed from Blossom."
            }
            if selected.isEmpty { selecting = false }
            if deleted > 0 { await storageChanged() }
        }
    }

    private func sizeLabel(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }
}

struct BlossomStoredFileThumbnail: View {
    let reference: BlossomStorageLocalReference?
    let icon: String
    let cacheKey: String

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(TaskifyTheme.accent.opacity(0.14))
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: icon)
                    .font(.title3)
                    .foregroundStyle(TaskifyTheme.accent)
            }
        }
        .frame(width: 60, height: 60)
        .clipShape(.rect(cornerRadius: 12))
        .task(id: reference?.url) {
            image = nil
            guard let reference, reference.mimeType.lowercased().hasPrefix("image/") else { return }
            do {
                let file: URL
                if let attachment = reference.chatAttachment {
                    file = try await DirectMessageAttachmentDataLoader.shared.file(for: attachment)
                } else {
                    file = try await Self.loadTaskFile(reference)
                }
                defer {
                    if reference.chatAttachment == nil { try? FileManager.default.removeItem(at: file) }
                }
                let thumbnail = await DirectMessageAttachmentImageLoader.shared.image(
                    fileURL: file, cacheKey: cacheKey, maximumPixelSize: 240
                )
                if !Task.isCancelled { image = thumbnail }
            } catch {
                // Keep the file icon available when inline decoding fails.
            }
        }
    }

    static func icon(for blob: BlossomStorageBlob, reference: BlossomStorageLocalReference?) -> String {
        let mimeType = reference?.mimeType.lowercased() ?? blob.type?.lowercased() ?? ""
        if mimeType.hasPrefix("image/") { return "photo" }
        if mimeType.hasPrefix("video/") { return "video" }
        if mimeType.hasPrefix("audio/") { return "waveform" }
        if mimeType.contains("pdf") { return "doc.richtext" }
        if reference?.source == .chat { return "bubble.left.and.attachment" }
        return "doc"
    }

    static func preview(_ reference: BlossomStorageLocalReference) async throws -> URL {
        if let attachment = reference.chatAttachment {
            let file = try await DirectMessageAttachmentDataLoader.shared.file(for: attachment)
            return try DirectMessageAttachmentDataLoader.previewFile(file: file, attachment: attachment)
        }
        let file = try await loadTaskFile(reference)
        defer { try? FileManager.default.removeItem(at: file) }
        return try TaskAttachmentDataLoader.previewFile(file: file, name: reference.filename)
    }

    private static func loadTaskFile(_ reference: BlossomStorageLocalReference) async throws -> URL {
        try await TaskAttachmentDataLoader.loadFile(
            source: reference.document?.remoteURL ?? reference.url,
            encrypted: reference.document?.encrypted ?? true,
            boardID: reference.boardID
        )
    }
}
