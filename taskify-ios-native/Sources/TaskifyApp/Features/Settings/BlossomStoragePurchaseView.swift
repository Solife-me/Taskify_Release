import OSLog
import StoreKit
import SwiftUI
import TaskifyCore
import WebKit

struct BlossomStoragePurchaseView: View {
    @Environment(AppModel.self) private var model
    @Environment(BlossomStoragePurchases.self) private var purchases
    @Environment(BlossomRenewals.self) private var renewals
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let account: String

    @State private var summary: BlossomStoragePurchaseClient.Summary?
    @State private var purchaseSummary: BlossomStoragePurchaseClient.Summary?
    @State private var storeEnvironment: AppStore.Environment?
    @State private var purchaseError: String?
    @State private var reloadID = UUID()
    @State private var showingPrivacyPolicy = false
    @State private var products: [String: Product] = [:]
    @State private var showingSubscriptionManagement = false
    @State private var loading = true
    @State private var busy = false
    @State private var loadError: String?
    @State private var storeKitProductMissing = false
    private static let catalogLog = Logger(subsystem: "solife.me.Taskify.Native", category: "BlossomStoreKit")
    @State private var message: String?

    private typealias Offer = BlossomStoragePurchaseClient.Offer

    private var catalogOffers: [Offer] {
        var seen: Set<String> = []
        return (purchaseSummary?.appleOffers ?? []).filter { $0.catalogProduct != nil && seen.insert($0.productId).inserted }
            .sorted {
                if $0.bytes != $1.bytes { return $0.bytes < $1.bytes }
                return $0.billingPeriod == .month && $1.billingPeriod == .year
            }
    }

    private var hasRenewableOffers: Bool { catalogOffers.contains { $0.billingPeriod != nil } }

    private var subscription: BlossomStoragePurchaseClient.AppleSubscription? {
        hasPurchaseServer ? purchaseSummary?.appleSubscription : nil
    }

    private var hasPurchaseServer: Bool {
        storeEnvironment.flatMap { purchases.purchaseClient(for: $0) } != nil
    }

    private var checkoutDisabled: Bool {
        busy || loading || !hasPurchaseServer || purchases.isWaitingForActivation(account)
            || purchases.isWaitingForApproval(account)
    }

    private var shouldManageSubscriptionInAppStore: Bool {
        subscription?.grantsAccess == true || subscription?.state == .billingRetry
    }

    var body: some View {
        NavigationStack {
            Form {
                if let summary {
                    Section("Usage on \(purchases.serverHost ?? "Blossom")") {
                        NavigationLink {
                            filesManager
                        } label: {
                            LabeledContent("Total", value: usageLabel(summary.total))
                        }
                        .accessibilityHint("Opens stored files")
                        NavigationLink {
                            filesManager
                        } label: {
                            LabeledContent("Protected", value: usageLabel(summary.protected))
                        }
                        .accessibilityHint("Opens stored files")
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
                if summary == nil, !loading {
                    NavigationLink("Stored files") { filesManager }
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
                            .disabled(busy || loading || !hasPurchaseServer)
                    }
                } else if purchases.isWaitingForApproval(account) {
                    Section { Text("Your purchase is waiting for App Store approval.") }
                }
                planSection
                appStoreControls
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
            .task { await renewals.refresh(for: account, model: model) }
            .refreshable {
                await renewals.refresh(for: account, model: model, force: true)
                await reload()
            }
            .sheet(isPresented: $showingPrivacyPolicy) {
                NavigationStack {
                    BlossomPrivacyPolicyView()
                        .navigationTitle("Privacy Policy")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { showingPrivacyPolicy = false }
                            }
                        }
                }
            }
            .manageSubscriptionsSheet(isPresented: $showingSubscriptionManagement)
            .onChange(of: showingSubscriptionManagement) { _, isPresented in
                if !isPresented { Task { await reload() } }
            }
        }
    }

    private var filesManager: some View {
        BlossomStoredFilesView(account: account) {
            await reload()
            await renewals.refresh(for: account, model: model, force: true)
        }
    }

    @ViewBuilder
    private var planSection: some View {
        let offers = catalogOffers.filter { !shouldManageSubscriptionInAppStore || $0.billingPeriod == nil }
        if !offers.isEmpty || (!loading && purchaseError != nil)
            || (!shouldManageSubscriptionInAppStore && !loading && purchaseSummary != nil) {
            Section(storeEnvironment == .sandbox ? "Test storage plans" : "Storage plans") {
                if let purchaseError {
                    Text(purchaseError)
                        .foregroundStyle(.secondary)
                    Button("Retry plan lookup") { Task { await reload() } }
                        .disabled(loading || busy)
                } else if storeEnvironment == .sandbox && hasPurchaseServer {
                    Text("Test purchases apply to the Blossom sandbox.")
                        .foregroundStyle(.secondary)
                }
                ForEach(offers, id: \.productId) { offer in
                    if let product = products[offer.productId] {
                        purchaseRow(offer: offer, product: product)
                    }
                }
                if !loading && storeKitProductMissing && offers.contains(where: { products[$0.productId] == nil }) {
                    if offers.allSatisfy({ products[$0.productId] == nil }) {
                        Text("Blossom has plans available. The App Store didn’t return matching products for this storefront.")
                    } else {
                        Text("Some plans are unavailable from the App Store for this storefront.")
                    }
                    Button("Retry App Store lookup") { Task { await reload() } }
                        .disabled(busy)
                } else if !loading && offers.isEmpty && purchaseError == nil {
                    Text("Blossom isn’t offering new App Store storage plans.")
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
                .disabled(busy || loading || !hasPurchaseServer)
            Link("Terms of Use", destination: URL(string: "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/")!)
            Button("Privacy Policy") { showingPrivacyPolicy = true }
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
            .disabled(checkoutDisabled)
        case nil:
            Text("\(sizeLabel(offer.bytes)) of extra storage for 30 days. Unused time carries forward when you buy the same plan again. The purchase ends automatically.")
            Button("Buy 30 days for \(product.displayPrice)") { buy(product) }
                .disabled(checkoutDisabled)
        }
    }

    private func subscriptionStatus(_ subscription: BlossomStoragePurchaseClient.AppleSubscription) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(storeEnvironment == .sandbox ? "Test subscription status" : "Subscription status").font(.headline)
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
        guard !checkoutDisabled else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                switch try await purchases.buy(product, for: account, model: model) {
                case .activated:
                    message = storeEnvironment == .sandbox ? "Test storage activated on Blossom sandbox." : "Storage activated."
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
        let id = UUID()
        reloadID = id
        loading = true
        loadError = nil
        purchaseError = nil
        storeKitProductMissing = false
        defer { if reloadID == id { loading = false } }
        let refreshedSummary: BlossomStoragePurchaseClient.Summary
        do {
            refreshedSummary = try await purchases.summary(for: account, model: model)
            guard reloadID == id, !Task.isCancelled else { return }
            summary = refreshedSummary
        } catch {
            guard reloadID == id, !Task.isCancelled else { return }
            loadError = error.localizedDescription
            purchaseSummary = nil
            storeEnvironment = nil
            products = [:]
            return
        }

        do {
            let environment = try await purchases.storeEnvironment()
            guard reloadID == id, !Task.isCancelled else { return }
            storeEnvironment = environment
            purchaseError = purchases.purchaseClient(for: environment) == nil
                ? (environment == .sandbox ? BlossomStoragePurchases.PurchaseError.sandboxUnavailable
                    : BlossomStoragePurchases.PurchaseError.storeEnvironmentUnavailable).localizedDescription
                : nil
            let catalog = try await purchases.purchaseSummary(
                for: account, model: model, environment: environment, storageSummary: refreshedSummary
            )
            guard reloadID == id, !Task.isCancelled else { return }
            purchaseSummary = catalog
        } catch {
            guard reloadID == id, !Task.isCancelled else { return }
            purchaseSummary = nil
            storeEnvironment = nil
            products = [:]
            purchaseError = "Couldn’t load the Blossom purchase environment. \(error.localizedDescription)"
            return
        }

        let offers = catalogOffers
        products = [:]
        guard !offers.isEmpty else { return }
        do {
            let results = try await Product.products(for: offers.map(\.productId))
            guard reloadID == id, !Task.isCancelled else { return }
            for offer in offers {
                guard let catalog = offer.catalogProduct else { continue }
                products[offer.productId] = results.first { BlossomStoragePurchases.matchesStoreKit($0, catalog: catalog) }
            }
            let missing = offers.map(\.productId).filter { products[$0] == nil }
            storeKitProductMissing = !missing.isEmpty
            if storeKitProductMissing {
                let storefront = await Storefront.current?.countryCode ?? "unknown"
                Self.catalogLog.notice("StoreKit missing or incompatible products in \(storefront, privacy: .public): \(missing.joined(separator: ", "), privacy: .public)")
            }
        } catch {
            guard reloadID == id, !Task.isCancelled else { return }
            storeKitProductMissing = true
            Self.catalogLog.error("StoreKit catalog request failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func usageLabel(_ allowance: BlossomStoragePurchaseClient.Allowance) -> String {
        "\(sizeLabel(allowance.usedBytes)) of \(sizeLabel(allowance.limitBytes))"
    }

    private func sizeLabel(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .decimal)
    }
}

private struct BlossomPrivacyPolicyView: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.load(URLRequest(url: URL(string: "https://taskify.solife.me/privacy/")!))
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}
}
