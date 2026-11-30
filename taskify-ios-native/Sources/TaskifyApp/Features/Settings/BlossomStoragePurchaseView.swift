import OSLog
import QuickLook
import StoreKit
import SwiftUI
import TaskifyCore

struct BlossomStoragePurchaseView: View {
    @Environment(AppModel.self) private var model
    @Environment(BlossomStoragePurchases.self) private var purchases
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let account: String

    @State private var summary: BlossomStoragePurchaseClient.Summary?
    @State private var products: [String: Product] = [:]
    @State private var showingSubscriptionManagement = false
    @State private var loading = true
    @State private var busy = false
    @State private var loadError: String?
    @State private var storeKitProductMissing = false
#if DEBUG
    @State private var storeKitDiagnostic: String?
    private static let catalogLog = Logger(subsystem: "solife.me.Taskify.Native", category: "BlossomStoreKit")
#endif
    @State private var message: String?
    @State private var inventory: [BlossomStorageBlob] = []
    @State private var nextInventoryCursor: String?
    @State private var inventoryLoading = false
    @State private var inventoryError: String?
    @State private var blobActionSHA: String?
    @State private var pendingDeletion: BlossomStorageBlob?
    @State private var previewURL: URL?
    @State private var standardProtectionProgress: (completed: Int, total: Int)?

    private typealias Offer = BlossomStoragePurchaseClient.Offer

    private var catalogOffers: [Offer] {
        var seen: Set<String> = []
        return (summary?.appleOffers ?? []).filter { $0.catalogProduct != nil && seen.insert($0.productId).inserted }
            .sorted {
                if $0.bytes != $1.bytes { return $0.bytes < $1.bytes }
                return $0.billingPeriod == .month && $1.billingPeriod == .year
            }
    }

    private var hasRenewableOffers: Bool { catalogOffers.contains { $0.billingPeriod != nil } }

    private var subscription: BlossomStoragePurchaseClient.AppleSubscription? { summary?.appleSubscription }

    private var shouldManageSubscriptionInAppStore: Bool {
        subscription?.grantsAccess == true || subscription?.state == .billingRetry
    }

    var body: some View {
        NavigationStack {
            Form {
                if let summary {
                    Section("Usage on \(purchases.serverHost ?? "Blossom")") {
                        LabeledContent("Total", value: usageLabel(summary.total))
                        LabeledContent("Protected", value: usageLabel(summary.protected))
                    }

                    storedFilesSection

                    if let plans = summary.paidPlans?.filter({ $0.paidThrough > (summary.serverTime ?? 0) }), !plans.isEmpty {
                        Section("Active storage plans") {
                            ForEach(plans.indices, id: \.self) { index in
                                let plan = plans[index]
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(plan.planName)
                                    Text("\(sizeLabel(plan.bytes)) through \(Date(timeIntervalSince1970: Double(plan.paidThrough)), format: .dateTime.year().month().day())")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                if let message {
                    Section { Text(message) }
                }
                if let loadError {
                    Section {
                        Text(loadError)
                        Button("Try again") { Task { await reload() } }
                            .disabled(loading || busy)
                    }
                }
                if let subscription {
                    Section {
                        subscriptionStatus(subscription)
                        if shouldManageSubscriptionInAppStore {
                            Button("Manage or change plan") { showingSubscriptionManagement = true }
                                .disabled(busy)
                        }
                    }
                }
                if purchases.isWaitingForActivation(account) {
                    Section {
                        Text("Your purchase is waiting for Blossom to activate it.")
                        Button("Retry activation") { recover(restoreHistory: false) }
                            .disabled(busy)
                    }
                } else if purchases.isWaitingForApproval(account) {
                    Section { Text("Your purchase is waiting for App Store approval.") }
                } else if summary?.appleOffers != nil {
                    planSection
                }
                if summary?.appleOffers != nil || subscription != nil || purchases.isWaitingForActivation(account)
                    || purchases.isWaitingForApproval(account) {
                    appStoreControls
                }
                if loading || busy {
                    ProgressView(loading && summary == nil ? "Loading storage…" : "Working…")
                }
            }
            .navigationTitle("Blossom storage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task(id: purchases.revision) { await reload() }
            .refreshable { await reload() }
            .manageSubscriptionsSheet(isPresented: $showingSubscriptionManagement)
            .onChange(of: showingSubscriptionManagement) { _, isPresented in
                if !isPresented { Task { await reload() } }
            }
            .quickLookPreview($previewURL)
            .alert(
                "Delete this stored file?",
                isPresented: Binding(
                    get: { pendingDeletion != nil },
                    set: { if !$0 { pendingDeletion = nil } }
                )
            ) {
                Button("Delete", role: .destructive) {
                    guard let blob = pendingDeletion else { return }
                    pendingDeletion = nil
                    delete(blob)
                }
                Button("Cancel", role: .cancel) { pendingDeletion = nil }
            } message: {
                Text(deletionWarning)
            }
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
                ForEach(inventory) { blob in
                    inventoryRow(blob)
                }
                if let nextInventoryCursor {
                    Button(inventoryLoading ? "Loading…" : "Load more files") {
                        Task { await loadInventory(cursor: nextInventoryCursor) }
                    }
                    .disabled(inventoryLoading || blobActionSHA != nil)
                }
            }

            if let inventoryError, !inventory.isEmpty {
                Text(inventoryError)
                    .font(.footnote)
                    .foregroundStyle(Color.red)
            }

            let standardBlobs = inventory.filter { $0.tier == .standard }
            if !standardBlobs.isEmpty {
                Button {
                    protectStandardFiles(standardBlobs)
                } label: {
                    if let progress = standardProtectionProgress {
                        Text("Protecting files… \(progress.completed) of \(progress.total)")
                    } else {
                        Label("Protect \(standardBlobs.count) standard file\(standardBlobs.count == 1 ? "" : "s")", systemImage: "lock.shield")
                    }
                }
                .disabled(blobActionSHA != nil || standardProtectionProgress != nil)
            }

            if !inventoryLoading {
                Button("Refresh files") {
                    Task { await loadInventory(reset: true) }
                }
                .disabled(blobActionSHA != nil)
            }
        }
    }

    private func inventoryRow(_ blob: BlossomStorageBlob) -> some View {
        let references = matchedReferences(for: blob)
        let labels = Array(Set(references.map(\.referenceLabel))).sorted()
        let isWorking = blobActionSHA == blob.sha256
        let fileSummary = HStack(alignment: .top, spacing: 12) {
            Image(systemName: fileIcon(for: blob, references: references))
                .font(.title2)
                .foregroundStyle(TaskifyTheme.accent)
                .frame(width: 28)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 4) {
                Text(references.first?.filename ?? "Unmatched file")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(TaskifyTheme.primaryText)
                    .lineLimit(2)

                Text("\(sizeLabel(blob.size)) · \(blob.type ?? "Unknown type")")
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
            if !references.isEmpty {
                Image(systemName: "eye")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(TaskifyTheme.tertiaryText)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())

        return VStack(alignment: .leading, spacing: 8) {
            if references.isEmpty {
                fileSummary
            } else {
                Button {
                    open(blob, references: references)
                } label: {
                    fileSummary
                }
                .buttonStyle(.plain)
                .disabled(blobActionSHA != nil)
                .accessibilityLabel("Preview \(references.first?.filename ?? "file")")
                .accessibilityHint("Opens the decrypted file preview.")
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

                if blob.tier == .standard {
                    Button("Protect") { protect(blob) }
                        .buttonStyle(.borderless)
                        .disabled(blobActionSHA != nil)
                }
                Button("Delete", role: .destructive) {
                    pendingDeletion = blob
                }
                .buttonStyle(.borderless)
                .disabled(blobActionSHA != nil)
                .accessibilityHint("Asks for confirmation before deleting this Blossom file.")
            }
            .font(.caption.weight(.semibold))

            if isWorking {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 2)
    }

    private var localReferences: [BlossomStorageLocalReference] {
        BlossomStorageInventoryMatcher.references(in: model.snapshot)
    }

    private func matchedReferences(for blob: BlossomStorageBlob) -> [BlossomStorageLocalReference] {
        guard let serverURL = purchases.serverURL else { return [] }
        return BlossomStorageInventoryMatcher.matches(
            blob: blob,
            serverURL: serverURL,
            references: localReferences
        )
    }

    private var deletionWarning: String {
        guard let blob = pendingDeletion else { return "" }
        let labels = Array(Set(matchedReferences(for: blob).map(\.referenceLabel))).sorted()
        if labels.isEmpty {
            return "Blossom will remove your ownership of this file. It may still be used on another device or by another app."
        }
        return "This file is referenced by \(labels.joined(separator: ", ")). Deleting your Blossom copy may break those attachments."
    }

    private func fileIcon(
        for blob: BlossomStorageBlob,
        references: [BlossomStorageLocalReference]
    ) -> String {
        let mimeType = references.first?.mimeType.lowercased() ?? blob.type?.lowercased() ?? ""
        if mimeType.hasPrefix("image/") { return "photo" }
        if mimeType.hasPrefix("video/") { return "video" }
        if mimeType.hasPrefix("audio/") { return "waveform" }
        if mimeType.contains("pdf") { return "doc.richtext" }
        if references.first?.source == .chat { return "bubble.left.and.attachment" }
        return "doc"
    }

    @ViewBuilder
    private var planSection: some View {
        let offers = catalogOffers.filter { !shouldManageSubscriptionInAppStore || $0.billingPeriod == nil }
        if !offers.isEmpty || (!shouldManageSubscriptionInAppStore && !loading && loadError == nil) {
            Section("Storage plans") {
                ForEach(offers, id: \.productId) { offer in
                    if let product = products[offer.productId] {
                        purchaseRow(offer: offer, product: product)
                    }
                }
                if !loading && storeKitProductMissing && offers.contains(where: { products[$0.productId] == nil }) {
                    if offers.allSatisfy({ products[$0.productId] == nil }) {
                        Text("The App Store couldn’t load storage plans.")
                    } else {
                        Text("Some storage plans are temporarily unavailable.")
                    }
#if DEBUG
                    if let storeKitDiagnostic {
                        Text(storeKitDiagnostic)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
#endif
                    Button("Retry App Store lookup") { Task { await reload() } }
                        .disabled(busy)
                } else if !loading && offers.isEmpty {
                    Text("New storage purchases are currently unavailable.")
                }
            }
        }
    }

    private var appStoreControls: some View {
        Section("App Store") {
            if !shouldManageSubscriptionInAppStore && (hasRenewableOffers || subscription != nil) {
                Button("Manage App Store subscription") { showingSubscriptionManagement = true }
                    .disabled(busy)
            }
            Button("Restore App Store purchases") { recover(restoreHistory: true) }
                .disabled(busy)
            if hasRenewableOffers || subscription != nil {
                Link("Terms of Use", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
                Link("Privacy Policy", destination: URL(string: "https://taskify.solife.me/privacy/")!)
            }
        }
    }

    @ViewBuilder
    private func purchaseRow(offer: Offer, product: Product) -> some View {
        switch offer.billingPeriod {
        case .month, .year:
            let billing = offer.billingPeriod == .month
                ? "\(product.displayPrice) per month · Auto-renews"
                : "\(product.displayPrice) per year · Auto-renews"
            let layout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
                : AnyLayout(HStackLayout(spacing: 12))

            Button { buy(product) } label: {
                layout {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(product.displayName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(TaskifyTheme.primaryText)
                        Text(billing)
                            .font(.footnote)
                            .foregroundStyle(TaskifyTheme.secondaryText)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Text("Subscribe")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(TaskifyTheme.accent)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Subscribe to \(product.displayName)")
            .accessibilityValue(billing)
            .accessibilityHint("Opens the App Store purchase confirmation.")
            .disabled(busy || loading)
        case nil:
            Text("\(sizeLabel(offer.bytes)) of extra storage for 30 days. Unused time carries forward when you buy the same plan again. The purchase ends automatically.")
            Button("Buy 30 days for \(product.displayPrice)") { buy(product) }
                .disabled(busy || loading)
        }
    }

    private func subscriptionStatus(_ subscription: BlossomStoragePurchaseClient.AppleSubscription) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Subscription status").font(.headline)
            if let catalog = BlossomStoragePurchaseClient.CatalogProduct(productId: subscription.productId) {
                switch catalog.billingPeriod {
                case .month:
                    Text("\(sizeLabel(catalog.bytes)) plan, billed monthly")
                case .year:
                    Text("\(sizeLabel(catalog.bytes)) plan, billed yearly")
                case nil:
                    EmptyView()
                }
            }
            switch subscription.state {
            case .active:
                Text("Access through \(Date(timeIntervalSince1970: Double(subscription.expiresAt)), format: .dateTime.year().month().day())")
                if subscription.willAutoRenew == false {
                    Text("Auto-renewal is off.")
                }
            case .gracePeriod:
                Text("Update your App Store payment method to keep your storage.")
                Text("Access through \(Date(timeIntervalSince1970: Double(subscription.expiresAt)), format: .dateTime.year().month().day())")
            case .billingRetry:
                Text("The App Store is retrying your payment.")
            case .expired:
                Text("Your App Store subscription expired.")
            case .revoked:
                Text("Your App Store subscription was revoked.")
            }
        }
    }

    private func buy(_ product: Product) {
        guard !busy, !loading else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                switch try await purchases.buy(product, for: account, model: model) {
                case .activated:
                    message = "Storage activated."
                case .pendingApproval, .cancelled: break
                }
            } catch {
                message = purchases.isWaitingForActivation(account)
                    ? "Blossom couldn’t activate the purchase yet. Try activating it again."
                    : error.localizedDescription
            }
        }
    }

    private func recover(restoreHistory: Bool) {
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let count = try await purchases.recover(for: account, model: model, restoreHistory: restoreHistory)
                message = count > 0 ? "Blossom storage refreshed." : "No App Store purchases found for this identity."
                await reload()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func reload() async {
        loading = true
        loadError = nil
        storeKitProductMissing = false
#if DEBUG
        storeKitDiagnostic = nil
#endif
        defer { if !Task.isCancelled { loading = false } }
        do {
            let refreshedSummary = try await purchases.summary(for: account, model: model)
            try Task.checkCancellation()
            summary = refreshedSummary
            products = [:]
            let offers = catalogOffers
            if !offers.isEmpty {
                let results = try await Product.products(for: offers.map(\.productId))
                try Task.checkCancellation()
                for offer in offers {
                    guard let catalog = offer.catalogProduct else { continue }
                    products[offer.productId] = results.first { BlossomStoragePurchases.matchesStoreKit($0, catalog: catalog) }
                }
                storeKitProductMissing = products.count < offers.count
#if DEBUG
                if storeKitProductMissing {
                    let storefront = await Storefront.current?.countryCode ?? "unknown"
                    try Task.checkCancellation()
                    let diagnostic = "StoreKit returned \(results.count) products for \(offers.count) requested in the \(storefront) storefront."
                    storeKitDiagnostic = diagnostic
                    Self.catalogLog.notice("\(diagnostic, privacy: .public)")
                }
#endif
            }
        } catch {
            guard !Task.isCancelled else { return }
            products = [:]
            loadError = error.localizedDescription
        }
        await loadInventory(reset: true)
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

    private func open(_ blob: BlossomStorageBlob, references: [BlossomStorageLocalReference]) {
        guard let reference = references.first else { return }
        blobActionSHA = blob.sha256
        Task { @MainActor in
            defer { blobActionSHA = nil }
            do {
                let decrypted: URL
                if let document = reference.document {
                    decrypted = try await TaskAttachmentDataLoader.loadFile(
                        source: document.remoteURL ?? reference.url,
                        encrypted: document.encrypted ?? true,
                        boardID: reference.boardID
                    )
                    previewURL = try TaskAttachmentDataLoader.previewFile(
                        file: decrypted,
                        name: document.name
                    )
                } else if let attachment = reference.chatAttachment {
                    let file = try await DirectMessageAttachmentDataLoader.shared.file(for: attachment)
                    previewURL = try DirectMessageAttachmentDataLoader.previewFile(
                        file: file,
                        attachment: attachment
                    )
                } else {
                    decrypted = try await TaskAttachmentDataLoader.loadFile(
                        source: reference.url,
                        encrypted: true,
                        boardID: reference.boardID
                    )
                    previewURL = try TaskAttachmentDataLoader.previewFile(
                        file: decrypted,
                        name: reference.filename
                    )
                }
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
                await reload()
            } catch {
                message = "Some files may not have been protected. \(error.localizedDescription)"
                await loadInventory(reset: true)
            }
        }
    }

    private func protect(_ blob: BlossomStorageBlob) {
        blobActionSHA = blob.sha256
        Task {
            defer { blobActionSHA = nil }
            do {
                _ = try await purchases.protectBlob(blob, for: account, model: model)
                message = "File moved to protected storage."
                await reload()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func delete(_ blob: BlossomStorageBlob) {
        blobActionSHA = blob.sha256
        Task {
            defer { blobActionSHA = nil }
            do {
                try await purchases.deleteBlob(blob, for: account, model: model)
                inventory.removeAll { $0.sha256 == blob.sha256 }
                message = "File removed from Blossom."
                await reload()
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func usageLabel(_ allowance: BlossomStoragePurchaseClient.Allowance) -> String {
        "\(sizeLabel(allowance.usedBytes)) of \(sizeLabel(allowance.limitBytes))"
    }

    private func sizeLabel(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }
}
