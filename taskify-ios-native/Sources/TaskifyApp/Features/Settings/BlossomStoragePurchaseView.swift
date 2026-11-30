import OSLog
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
        }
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
    }

    private func usageLabel(_ allowance: BlossomStoragePurchaseClient.Allowance) -> String {
        "\(sizeLabel(allowance.usedBytes)) of \(sizeLabel(allowance.limitBytes))"
    }

    private func sizeLabel(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }
}
