import QuickLook
import SwiftUI
import TaskifyCore
import UniformTypeIdentifiers

struct BlossomRenewalReview: View {
    @Environment(AppModel.self) private var model
    @Environment(BlossomStoragePurchases.self) private var purchases
    @Environment(BlossomRenewals.self) private var renewals
    @Environment(\.dismiss) private var dismiss

    let account: String

    @State private var renewing = false
    @State private var showingRetentionInfo = false
    @State private var message: String?
    @State private var previewRequest: BlossomStorageLocalReference?
    @State private var previewURL: URL?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 4) {
                Text("Expiring attachments")
                    .font(.title3.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Button("Blossom retention rules", systemImage: "info.circle") {
                    showingRetentionInfo.toggle()
                }
                .labelStyle(.iconOnly)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(TaskifyTheme.accent)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
                .accessibilityValue(showingRetentionInfo ? "Expanded" : "Collapsed")
                Spacer()
                Button("Close", systemImage: "xmark", action: { dismiss() })
                    .labelStyle(.iconOnly)
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background(TaskifyTheme.panelFill, in: Circle())
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.top, 12)
            .padding(.bottom, 4)

            if showingRetentionInfo {
                Text("Blossom protects each attachment until the date shown. After that, inactive files may be removed under standard retention rules. Renewing extends protection so the attachment stays available in Taskify.")
                    .font(.footnote)
                    .foregroundStyle(TaskifyTheme.secondaryText)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(TaskifyTheme.panelFill, in: .rect(cornerRadius: 12))
                    .padding(.horizontal, 18)
                    .padding(.bottom, 4)
            }

            ScrollView {
                let references = BlossomStorageInventoryMatcher.references(in: model.snapshot)
                LazyVStack(alignment: .leading, spacing: 8) {
                    if let message {
                        Text(message).font(.subheadline)
                    }
                    if renewals.checkFailed {
                        Text("Couldn’t check Blossom for expiring attachments.")
                            .font(.subheadline)
                        Button("Check again") {
                            Task { await renewals.refresh(for: account, model: model, force: true) }
                        }
                            .disabled(renewing || renewals.progress != nil)
                    } else if renewals.eligibleFiles.isEmpty, message == nil {
                        if renewals.hasCheckedInventory {
                            Text("No attachments are ready to renew.").font(.subheadline)
                        } else {
                            ProgressView("Checking attachments…")
                        }
                    }
                    ForEach(renewals.eligibleFiles) { file in
                        fileRow(file, in: references)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
            }

            if !renewals.eligibleFiles.isEmpty || renewing || renewals.progress != nil {
                renewalControls
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
            }
        }
        .foregroundStyle(TaskifyTheme.primaryText)
        .tint(TaskifyTheme.accent)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .presentationBackground { TaskifyAppBackground() }
        .task { await renewals.refresh(for: account, model: model) }
        .task(id: previewRequest?.id) {
            guard let previewRequest else { return }
            await preview(previewRequest)
        }
        .quickLookPreview($previewURL)
        .onChange(of: previewURL) { old, new in
            if let old, old != new {
                try? FileManager.default.removeItem(at: old.deletingLastPathComponent())
            }
            if new == nil { previewRequest = nil }
        }
    }

    @ViewBuilder
    private var renewalControls: some View {
        if let progress = renewals.progress, progress.total > 0 {
            ProgressView(
                "Renewing \(progress.completed) of \(progress.total)",
                value: Double(progress.completed), total: Double(progress.total)
            )
        } else if renewing || renewals.progress != nil {
            ProgressView("Checking attachments…")
        } else {
            Button(action: renewAll) {
                Text("Renew all expiring attachments")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .foregroundStyle(TaskifyTheme.accentOn)
        }
    }

    @ViewBuilder
    private func fileRow(_ file: BlossomStorageBlob, in references: [BlossomStorageLocalReference]) -> some View {
        let matches = purchases.serverURL.map {
            BlossomStorageInventoryMatcher.matches(blob: file, serverURL: $0, references: references)
        } ?? []
        if let reference = matches.first {
            Button {
                previewRequest = reference
            } label: {
                fileDetails(file, matches: matches)
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens a file preview")
        } else {
            fileDetails(file, matches: matches)
        }
    }

    private func fileDetails(_ file: BlossomStorageBlob, matches: [BlossomStorageLocalReference]) -> some View {
        let reference = matches.first
        let labels = Array(Set(matches.map(\.referenceLabel))).sorted()
        let type = file.type.flatMap { UTType(mimeType: $0)?.localizedDescription } ?? "File"
        return HStack(alignment: .center, spacing: 12) {
            BlossomStoredFileThumbnail(
                reference: reference,
                icon: BlossomStoredFileThumbnail.icon(for: file, reference: reference),
                cacheKey: "\(account)::\(file.sha256)"
            )
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(reference?.filename ?? "\(type) · \(file.sha256.prefix(8))")
                    .font(.subheadline.weight(.semibold))
                Text(labels.isEmpty ? "No linked item on this device" : "Used by \(labels.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(TaskifyTheme.secondaryText)
                if let expiry = file.protectedUntil {
                    Text("Expires \(Date(timeIntervalSince1970: TimeInterval(expiry)), format: .dateTime.month(.abbreviated).day().year())")
                        .font(.caption)
                        .foregroundStyle(TaskifyTheme.secondaryText)
                }
            }
            Spacer(minLength: 0)
            if reference != nil {
                Image(systemName: "eye")
                    .font(.caption)
                    .foregroundStyle(TaskifyTheme.accent)
                    .accessibilityHidden(true)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .taskifyGlass(cornerRadius: 14)
        .accessibilityElement(children: .combine)
    }

    private func preview(_ reference: BlossomStorageLocalReference) async {
        message = nil
        do {
            let url = try await BlossomStoredFileThumbnail.preview(reference)
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            } else {
                previewURL = url
            }
        } catch {
            guard !Task.isCancelled else { return }
            previewRequest = nil
            message = "Couldn’t open \(reference.filename). \(error.localizedDescription)"
        }
    }

    private func renewAll() {
        guard !renewing else { return }
        renewing = true
        message = nil
        Task {
            defer { renewing = false }
            do {
                let result = try await renewals.renewAll(for: account, model: model)
                if result.renewed + result.unchanged + result.failed == 0 {
                    message = "No attachments are ready to renew."
                } else {
                    var details = [result.renewed == 1 ? "Renewed 1 attachment." : "Renewed \(result.renewed) attachments."]
                    if result.unchanged > 0 {
                        details.append("Blossom kept the existing protection date for \(result.unchanged).")
                    }
                    if result.failed > 0 {
                        details.append("Couldn’t renew \(result.failed). Try again.")
                    }
                    message = details.joined(separator: " ")
                }
            } catch is CancellationError {
                return
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
