import CryptoKit
import Foundation
#if DEBUG
import Security
#endif

/// The managed Blossom Storage API used by the App Store purchase flow.
public struct BlossomStoragePurchaseClient: Sendable {
    public struct Allowance: Decodable, Sendable {
        public let usedBytes: Int64
        public let limitBytes: Int64
    }

    public struct PaidPlan: Decodable, Sendable {
        public let planId: String
        public let planName: String
        public let bytes: Int64
        public let paidThrough: Int64
        public let legacyOrderId: String?
    }

    public enum BillingPeriod: String, Decodable, Sendable {
        case month, year
    }

    public enum CatalogProduct: String, CaseIterable, Sendable {
        case pilot = "30days"
        case standardYearly = "standard.yearly"
        case plusYearly = "plus.yearly"
        case proMonthly = "pro.monthly"
        case proYearly = "pro.yearly"
        case storage25GBMonthly = "25gb.monthly"
        case storage25GBYearly = "25gb.yearly"

        private static let prefix = "solife.me.Taskify.Native.blossom.storage."

        public var productId: String { Self.prefix + rawValue }

        public init?(productId: String) {
            guard productId.hasPrefix(Self.prefix) else { return nil }
            self.init(rawValue: String(productId.dropFirst(Self.prefix.count)))
        }

        public var bytes: Int64 {
            switch self {
            case .pilot: 500_000_000
            case .standardYearly: 1_000_000_000
            case .plusYearly: 5_000_000_000
            case .proMonthly, .proYearly: 10_000_000_000
            case .storage25GBMonthly, .storage25GBYearly: 25_000_000_000
            }
        }

        public var billingPeriod: BillingPeriod? {
            switch self {
            case .pilot: nil
            case .proMonthly, .storage25GBMonthly: .month
            case .standardYearly, .plusYearly, .proYearly, .storage25GBYearly: .year
            }
        }
    }

    public struct Offer: Decodable, Sendable {
        public let productId: String
        public let planId: String
        public let planName: String
        public let bytes: Int64
        public let durationSeconds: Int?
        public let billingPeriod: BillingPeriod?

        public var catalogProduct: CatalogProduct? {
            guard let product = CatalogProduct(productId: productId), product.bytes == bytes,
                  product.billingPeriod == billingPeriod else { return nil }
            if product == .pilot, durationSeconds != 30 * 86_400 { return nil }
            return product
        }
    }

    public struct AppleSubscription: Decodable, Sendable {
        public enum State: String, Decodable, Sendable {
            case active
            case gracePeriod = "grace_period"
            case billingRetry = "billing_retry"
            case expired
            case revoked
        }

        public let productId: String
        public let state: State
        /// Effective end of storage access, including any verified billing grace period.
        public let expiresAt: Int64
        public let willAutoRenew: Bool?

        public var grantsAccess: Bool { state == .active || state == .gracePeriod }
    }

    public struct Summary: Decodable, Sendable {
        public let protected: Allowance
        public let total: Allowance
        public let paidPlans: [PaidPlan]?
        public let serverTime: Int64?
        public let renewalWindowSeconds: Int64?
        /// Presence indicates that Apple purchase recovery is available, even with sales paused.
        public let appleOffers: [Offer]?
        public let appleSubscription: AppleSubscription?
    }

    public struct Activation: Decodable, Sendable {
        public let transactionId: String
        public let paidThrough: Int64
    }

    public enum RequestError: LocalizedError, Equatable {
        case invalidSandboxOrigin
        case invalidResponse
        case rejected(status: Int, code: String?)

        public var errorDescription: String? {
            switch self {
            case .invalidSandboxOrigin:
                "The Blossom sandbox address must be an HTTPS origin."
            case .invalidResponse:
                "Blossom returned an unexpected response. Please try again."
            case .rejected(_, "account_mismatch"):
                "Switch to the Taskify identity that originally purchased this storage."
            case .rejected(_, "server_capacity"):
                "Blossom is currently at capacity. Please try again later."
            case .rejected(_, "checkout_unavailable"):
                "This storage plan is currently unavailable."
            case .rejected(_, "invalid_transaction"):
                "Blossom couldn’t verify this App Store transaction."
            case .rejected:
                "Couldn’t connect to Blossom storage. Please try again."
            }
        }
    }

    private struct CheckoutRequest: Encodable { let productId: String }
    private struct CheckoutResponse: Decodable { let appAccountToken: UUID }
    private struct ActivationRequest: Encodable { let signedTransaction: String }
    private struct ErrorResponse: Decodable { let code: String? }

    private static let productionURL = URL(string: "https://blossom.solife.me/api/storage/v1")!
    private let baseURL: URL?
    private let session: URLSession
    private let transport: StorageTransportDelegate

    public var usesAppleSandbox: Bool { baseURL != nil && baseURL != Self.productionURL }
    public var serverHost: String? { baseURL?.host }
    public var serverURL: URL? {
        guard var components = baseURL.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }) else {
            return nil
        }
        components.path = ""
        components.query = nil
        components.fragment = nil
        return components.url
    }

    public init(session: URLSession = .shared) {
#if DEBUG
        let configuredOrigin = Bundle.main.object(forInfoDictionaryKey: "TaskifyBlossomSandboxOrigin") as? String
        let embeddedOrigin = configuredOrigin.flatMap { $0.isEmpty ? nil : $0 }
        let sandboxOrigin = ProcessInfo.processInfo.environment["TASKIFY_BLOSSOM_SANDBOX_ORIGIN"] ?? embeddedOrigin
        let url = Self.storageURL(sandboxOrigin: sandboxOrigin)
        baseURL = url
        if let embeddedOrigin, sandboxOrigin == embeddedOrigin, let url,
           let encodedRoot = Bundle.main.object(forInfoDictionaryKey: "TaskifyBlossomSandboxRootCA") as? String,
           let rootData = Data(base64Encoded: encodedRoot),
           let root = SecCertificateCreateWithData(nil, rootData as CFData) {
            let pinned = StorageTransportDelegate(sandboxURL: url, sandboxRoot: root)
            transport = pinned
            self.session = URLSession(configuration: .ephemeral, delegate: pinned, delegateQueue: nil)
            return
        }
#else
        baseURL = Self.productionURL
#endif
        transport = StorageTransportDelegate()
        self.session = session
    }

    /// A distribution build can direct Apple sandbox purchases to a separate, trusted HTTPS host.
    public init?(appleSandboxOrigin: String, session: URLSession = .shared) {
        guard let url = Self.storageURL(sandboxOrigin: appleSandboxOrigin) else { return nil }
        baseURL = url
        self.session = session
        transport = StorageTransportDelegate()
    }

    static func storageURL(sandboxOrigin: String?) -> URL? {
        guard let sandboxOrigin else { return productionURL }
        guard let components = URLComponents(string: sandboxOrigin),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")),
              !host.isEmpty, host != productionURL.host,
              components.user == nil, components.password == nil, components.query == nil,
              components.fragment == nil, components.path.isEmpty || components.path == "/",
              let origin = components.url else { return nil }
        return origin.appending(path: "api/storage/v1")
    }

    public func summary(privateKey: Data) async throws -> Summary {
        try await send(request(path: nil, body: nil, privateKey: privateKey))
    }

    public func inventory(
        privateKey: Data,
        cursor: String? = nil,
        limit: Int = 50,
        now: Date = Date()
    ) async throws -> BlossomStorageInventoryPage {
        guard let baseURL,
              var components = URLComponents(
                url: baseURL.appending(path: "blobs"),
                resolvingAgainstBaseURL: false
              ) else { throw RequestError.invalidSandboxOrigin }
        components.queryItems = [URLQueryItem(name: "limit", value: String(min(max(1, limit), 100)))]
        if let cursor, !cursor.isEmpty {
            components.queryItems?.append(URLQueryItem(name: "cursor", value: cursor))
        }
        guard let url = components.url else { throw RequestError.invalidSandboxOrigin }
        return try await send(request(url: url, method: "GET", body: nil, privateKey: privateKey, now: now))
    }

    public func protectBlob(
        sha256: String,
        privateKey: Data,
        now: Date = Date()
    ) async throws -> RetentionResult {
        let hash = sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard hash.count == 64, hash.allSatisfy(\.isHexDigit) else { throw RequestError.invalidResponse }
        return try await send(request(
            path: "blobs/\(hash)/protection",
            method: "PUT",
            body: nil,
            privateKey: privateKey,
            now: now
        ))
    }

    public func protectedInventory(privateKey: Data) async throws -> [BlossomStorageBlob] {
        var cursor: String?
        var seenCursors: Set<String> = []
        var files: [String: BlossomStorageBlob] = [:]
        repeat {
            try Task.checkCancellation()
            let page = try await inventory(privateKey: privateKey, cursor: cursor, limit: 100)
            for file in page.blobs where file.tier == .protected && file.protectedUntil != nil {
                files[file.sha256.lowercased()] = file
            }
            cursor = page.nextCursor.flatMap { $0.isEmpty ? nil : $0 }
            if let cursor, !seenCursors.insert(cursor).inserted {
                throw RequestError.invalidResponse
            }
        } while cursor != nil
        return Array(files.values)
    }

    public func deleteBlob(
        sha256: String,
        privateKey: Data,
        now: Date = Date()
    ) async throws {
        let hash = sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard hash.count == 64, hash.allSatisfy(\.isHexDigit),
              let serverURL else { throw RequestError.invalidResponse }
        let url = serverURL.appending(path: hash)
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "DELETE"
        request.setValue(try BlossomClient.authHeader(
            privateKey: privateKey,
            sha256Hex: hash,
            action: .delete,
            serverURL: serverURL,
            now: now
        ), forHTTPHeaderField: "Authorization")
        request.setValue(hash, forHTTPHeaderField: "X-SHA-256")
        let (data, response) = try await session.data(for: request, delegate: transport)
        guard let http = response as? HTTPURLResponse else { throw RequestError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            throw RequestError.rejected(
                status: http.statusCode,
                code: (try? JSONDecoder().decode(ErrorResponse.self, from: data))?.code
            )
        }
    }

    public struct RetentionResult: Decodable, Sendable {
        public let tier: BlossomStorageRetention
        public let protectedUntil: Int64?
    }

    public func prepareCheckout(productId: String, privateKey: Data) async throws -> UUID {
        let body = try JSONEncoder().encode(CheckoutRequest(productId: productId))
        let checkout: CheckoutResponse = try await send(request(path: "apple/checkout", body: body, privateKey: privateKey))
        return checkout.appAccountToken
    }

    public func activate(signedTransaction: String, transactionId: String, privateKey: Data) async throws -> Activation {
        let body = try JSONEncoder().encode(ActivationRequest(signedTransaction: signedTransaction))
        let activation: Activation = try await send(request(path: "apple/transactions", body: body, privateKey: privateKey))
        guard activation.transactionId == transactionId, activation.paidThrough > 0 else {
            throw RequestError.invalidResponse
        }
        return activation
    }

    func request(
        path: String?,
        method: String? = nil,
        body: Data?,
        privateKey: Data,
        now: Date = Date()
    ) throws -> URLRequest {
        guard let baseURL else { throw RequestError.invalidSandboxOrigin }
        let url = path.map { baseURL.appending(path: $0) } ?? baseURL
        return try request(
            url: url,
            method: method ?? (body == nil ? "GET" : "POST"),
            body: body,
            privateKey: privateKey,
            now: now
        )
    }

    func request(
        url: URL,
        method: String,
        body: Data?,
        privateKey: Data,
        now: Date = Date()
    ) throws -> URLRequest {
        let payloadHash = body.map { Data(SHA256.hash(data: $0)).hexString }
        let auth = try Nip96Client.httpAuthHeader(
            privateKey: privateKey, url: url, method: method, sha256Hex: payloadHash, now: now
        )
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = method
        request.httpBody = body
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return request
    }

    private func send<Response: Decodable>(_ request: URLRequest) async throws -> Response {
        let (data, response) = try await session.data(for: request, delegate: transport)
        guard let http = response as? HTTPURLResponse else { throw RequestError.invalidResponse }
        let decoder = JSONDecoder()
        guard http.statusCode == 200 else {
            throw RequestError.rejected(status: http.statusCode, code: (try? decoder.decode(ErrorResponse.self, from: data))?.code)
        }
        guard let value = try? decoder.decode(Response.self, from: data) else { throw RequestError.invalidResponse }
        return value
    }

    private final class StorageTransportDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
#if DEBUG
        private let sandboxURL: URL?
        private let sandboxRoot: SecCertificate?

        init(sandboxURL: URL? = nil, sandboxRoot: SecCertificate? = nil) {
            self.sandboxURL = sandboxURL
            self.sandboxRoot = sandboxRoot
        }

        func urlSession(
            _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            let space = challenge.protectionSpace
            guard let sandboxURL, let sandboxRoot, space.host == sandboxURL.host,
                  space.port == (sandboxURL.port ?? 443),
                  space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
                  let trust = space.serverTrust else {
                completionHandler(.performDefaultHandling, nil)
                return
            }
            guard SecTrustSetAnchorCertificates(trust, [sandboxRoot] as CFArray) == errSecSuccess,
                  SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
                  SecTrustEvaluateWithError(trust, nil) else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
        }
#endif

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
