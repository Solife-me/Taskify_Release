import Foundation
import Observation
import StoreKit
import TaskifyCore

@MainActor
@Observable
final class BlossomStoragePurchases {
    typealias CatalogProduct = BlossomStoragePurchaseClient.CatalogProduct

    enum PurchaseOutcome {
        case activated
        case pendingApproval
        case cancelled
    }

    enum PurchaseError: LocalizedError {
        case identityChanged
        case verificationFailed
        case unexpectedResult
        case sandboxUnavailable
        case storeEnvironmentUnavailable

        var errorDescription: String? {
            switch self {
            case .identityChanged:
                "Switch back to the Taskify identity that started this purchase."
            case .verificationFailed:
                "Apple couldn’t verify this purchase. Try restoring it from Blossom Storage."
            case .unexpectedResult:
                "The App Store returned an unexpected purchase result. Please try again."
            case .sandboxUnavailable:
                "Test purchases require a Blossom sandbox server configured for this build."
            case .storeEnvironmentUnavailable:
                "Couldn’t verify the App Store purchase environment. Please try again."
            }
        }
    }

    private struct DeliveryKey: Hashable {
        let account: String
        let transactionID: UInt64
    }

    private let client = BlossomStoragePurchaseClient()
    private let testFlightClient = (Bundle.main.object(forInfoDictionaryKey: "TaskifyBlossomTestFlightOrigin") as? String)
        .flatMap { BlossomStoragePurchaseClient(appleSandboxOrigin: $0) }
    @ObservationIgnored private var deliveries: [DeliveryKey: Task<Void, Error>] = [:]
    var serverHost: String? { client.serverHost }
    var serverURL: URL? { client.serverURL }
    private(set) var revision = 0
    private var pendingActivations: Set<DeliveryKey> = []
    private var pendingApprovals: [String: UUID] = [:]

    func isWaitingForActivation(_ account: String) -> Bool {
        pendingActivations.contains { $0.account == account }
    }

    func isWaitingForApproval(_ account: String) -> Bool {
        pendingApprovals[account] != nil
    }

    static func matchesStoreKit(_ product: Product, catalog: CatalogProduct) -> Bool {
        guard product.id == catalog.productId else { return false }
        guard let billingPeriod = catalog.billingPeriod else { return product.type == .nonRenewable }
        guard product.type == .autoRenewable, let period = product.subscription?.subscriptionPeriod,
              period.value == 1 else { return false }
        return period.unit == (billingPeriod == .month ? .month : .year)
    }

    func summary(for account: String, model: AppModel) async throws -> BlossomStoragePurchaseClient.Summary {
        try await client.summary(privateKey: signingKey(for: account, model: model))
    }

    func storeEnvironment() async throws -> AppStore.Environment {
        guard case .verified(let transaction) = try await AppTransaction.shared else {
            throw PurchaseError.storeEnvironmentUnavailable
        }
        return transaction.environment
    }

    func purchaseClient(for environment: AppStore.Environment) -> BlossomStoragePurchaseClient? {
        switch environment {
        case .production: client.usesAppleSandbox ? nil : client
        case .sandbox: client.usesAppleSandbox ? client : testFlightClient
        default: nil
        }
    }

    func purchaseSummary(
        for account: String,
        model: AppModel,
        environment: AppStore.Environment,
        storageSummary: BlossomStoragePurchaseClient.Summary
    ) async throws -> BlossomStoragePurchaseClient.Summary {
        guard let purchaseClient = purchaseClient(for: environment),
              purchaseClient.serverURL != client.serverURL else { return storageSummary }
        return try await purchaseClient.summary(privateKey: signingKey(for: account, model: model))
    }

    func inventory(
        for account: String,
        model: AppModel,
        cursor: String? = nil
    ) async throws -> BlossomStorageInventoryPage {
        try await client.inventory(
            privateKey: signingKey(for: account, model: model),
            cursor: cursor
        )
    }

    func protectedInventory(for account: String, model: AppModel) async throws -> [BlossomStorageBlob] {
        try await client.protectedInventory(privateKey: signingKey(for: account, model: model))
    }

    func deleteBlob(
        _ blob: BlossomStorageBlob,
        for account: String,
        model: AppModel
    ) async throws {
        try await client.deleteBlob(
            sha256: blob.sha256,
            privateKey: signingKey(for: account, model: model)
        )
    }

    func protectBlob(
        _ blob: BlossomStorageBlob,
        for account: String,
        model: AppModel
    ) async throws -> BlossomStoragePurchaseClient.RetentionResult {
        try await client.protectBlob(
            sha256: blob.sha256,
            privateKey: signingKey(for: account, model: model)
        )
    }

    func buy(_ product: Product, for account: String, model: AppModel) async throws -> PurchaseOutcome {
        guard let catalog = CatalogProduct(productId: product.id), Self.matchesStoreKit(product, catalog: catalog) else {
            throw PurchaseError.unexpectedResult
        }
        let environment = try await storeEnvironment()
        guard let purchaseClient = purchaseClient(for: environment) else {
            throw environment == .sandbox ? PurchaseError.sandboxUnavailable : PurchaseError.storeEnvironmentUnavailable
        }
        let token = try await purchaseClient.prepareCheckout(
            productId: product.id, privateKey: signingKey(for: account, model: model)
        )
        guard model.isAccountActive, model.identityPublicKey == account else { throw PurchaseError.identityChanged }
        try Task.checkCancellation()

        switch try await product.purchase(options: [.appAccountToken(token)]) {
        case .success(let result):
            guard case .verified(let transaction) = result,
                  transaction.environment == environment,
                  transaction.productID == product.id, transaction.appAccountToken == token,
                  transaction.revocationDate == nil, !transaction.isUpgraded else {
                throw PurchaseError.verificationFailed
            }
            try await deliver(result, transaction: transaction, via: purchaseClient, for: account, model: model)
            return .activated
        case .pending:
            pendingApprovals[account] = token
            return .pendingApproval
        case .userCancelled:
            return .cancelled
        @unknown default:
            throw PurchaseError.unexpectedResult
        }
    }

    func observeTransactions(model: AppModel) async {
        for await result in StoreKit.Transaction.updates {
            guard case .verified(let transaction) = result,
                  CatalogProduct(productId: transaction.productID) != nil,
                  transaction.appAccountToken != nil,
                  let purchaseClient = purchaseClient(for: transaction.environment) else { continue }
            let account = model.identityPublicKey
            guard !account.isEmpty, model.isAccountActive, !model.isLoading else { continue }
            if transaction.revocationDate != nil || transaction.isUpgraded {
                pendingActivations.remove(DeliveryKey(account: account, transactionID: transaction.id))
                clearApproval(for: account, token: transaction.appAccountToken)
                revision += 1
                continue
            }
            try? await deliver(result, transaction: transaction, via: purchaseClient, for: account, model: model)
        }
    }

    /// Restores eligible finished purchases as well as unfinished ones when explicitly requested.
    @discardableResult
    func recover(for account: String, model: AppModel, restoreHistory: Bool = false) async throws -> Int {
        guard !account.isEmpty, !model.isLoading, model.isAccountActive,
              model.identityPublicKey == account else { return 0 }
        if restoreHistory {
            try await AppStore.sync()
        }
        let pilot = CatalogProduct.pilot
        let subscriptions = Set(CatalogProduct.allCases.filter { $0 != pilot })
        var sources: [(StoreKit.Transaction.Transactions, Set<CatalogProduct>)] = [
            (StoreKit.Transaction.unfinished, Set(CatalogProduct.allCases)),
        ]
        if restoreHistory {
            // Renewables use current entitlements so restores won't replay past tiers or billing cycles.
            sources.append((StoreKit.Transaction.currentEntitlements, subscriptions))
            // Each fixed-term test purchase can extend the same plan.
            sources.append((StoreKit.Transaction.all, [pilot]))
        }

        var attempted: Set<UInt64> = []
        var delivered = 0
        var rejectedTransaction: BlossomStoragePurchaseClient.RequestError?
        for (transactions, products) in sources {
            for await result in transactions {
                try Task.checkCancellation()
                guard case .verified(let transaction) = result,
                      let catalog = CatalogProduct(productId: transaction.productID), products.contains(catalog),
                      transaction.appAccountToken != nil,
                      let purchaseClient = purchaseClient(for: transaction.environment),
                      transaction.revocationDate == nil, !transaction.isUpgraded,
                      attempted.insert(transaction.id).inserted else { continue }
                do {
                    try await deliver(result, transaction: transaction, via: purchaseClient, for: account, model: model)
                    delivered += 1
                } catch let error as BlossomStoragePurchaseClient.RequestError {
                    guard Self.isRejectedTransaction(error) else { throw error }
                    rejectedTransaction = error
                }
            }
        }
        if restoreHistory, delivered == 0, let rejectedTransaction { throw rejectedTransaction }
        return delivered
    }

    private func deliver(
        _ result: VerificationResult<StoreKit.Transaction>, transaction: StoreKit.Transaction,
        via purchaseClient: BlossomStoragePurchaseClient, for account: String, model: AppModel
    ) async throws {
        let key = DeliveryKey(account: account, transactionID: transaction.id)
        if let delivery = deliveries[key] {
            return try await delivery.value
        }
        let privateKey = try signingKey(for: account, model: model)
        let signedTransaction = result.jwsRepresentation
        // Keep delivery independent of a Settings view disappearing while checkout completes.
        let delivery = Task {
            _ = try await purchaseClient.activate(
                signedTransaction: signedTransaction, transactionId: String(transaction.id), privateKey: privateKey
            )
            await transaction.finish()
        }
        deliveries[key] = delivery
        defer { deliveries[key] = nil }
        do {
            try await delivery.value
            pendingActivations.remove(key)
            clearApproval(for: account, token: transaction.appAccountToken)
            revision += 1
        } catch {
            if Self.isRejectedTransaction(error) {
                pendingActivations.remove(key)
                clearApproval(for: account, token: transaction.appAccountToken)
                throw error
            }
            pendingActivations.insert(key)
            throw error
        }
    }

    private func clearApproval(for account: String, token: UUID?) {
        if let token, pendingApprovals[account] == token {
            pendingApprovals[account] = nil
        }
    }

    private static func isRejectedTransaction(_ error: Error) -> Bool {
        switch error as? BlossomStoragePurchaseClient.RequestError {
        case .rejected(_, "account_mismatch"), .rejected(_, "invalid_transaction"): true
        default: false
        }
    }

    private func signingKey(for account: String, model: AppModel) throws -> Data {
        guard !account.isEmpty, model.isAccountActive, model.identityPublicKey == account else {
            throw PurchaseError.identityChanged
        }
        let identity = try model.outboundIdentity()
        guard identity.publicKeyHex == account else { throw PurchaseError.identityChanged }
        return identity.privateKey
    }
}
