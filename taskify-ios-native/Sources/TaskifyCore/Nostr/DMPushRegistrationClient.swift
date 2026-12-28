import CryptoKit
import Foundation

public enum DMPushRegistrationError: LocalizedError, Equatable {
    case invalidServer
    case invalidResponse
    case requestFailed(status: Int, message: String?)

    public var errorDescription: String? {
        switch self {
        case .invalidServer: "The push server address must be a secure HTTPS URL."
        case .invalidResponse: "The push server returned an invalid response."
        case .requestFailed(_, let message): message ?? "The push server rejected this device."
        }
    }
}

public struct DMPushRegistrationResponse: Decodable, Equatable, Sendable {
    public let enabled: Bool
    public let remainingRegistrations: Int?
}

public enum DMPushRegistrationPlatform: String, Codable, Sendable {
    case iOS = "ios"
    case voip = "voip"
    case macOS = "macos"
}

public enum DMPushRegistrationClient {
    private struct RegistrationPayload: Encodable {
        let deviceToken: String
        let environment: String
        let platform: DMPushRegistrationPlatform
    }

    public static func registrationURL(baseURL: URL, installationID: String) -> URL {
        baseURL
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("registrations", isDirectory: true)
            .appendingPathComponent(installationID, isDirectory: false)
    }

    public static func authHeader(
        privateKey: Data,
        url: URL,
        method: String,
        body: Data,
        now: Date = Date()
    ) throws -> String {
        let event = try NostrEvent.signed(
            privateKey: privateKey,
            createdAt: Int(now.timeIntervalSince1970),
            kind: 27_235,
            tags: [
                ["u", url.absoluteString],
                ["method", method.uppercased()],
                ["payload", Data(SHA256.hash(data: body)).hexString],
                // Nostr event IDs don't include the signature. Without a nonce, two identical
                // registration refreshes created in the same second produce the same event ID and
                // the relay's one-use NIP-98 guard rejects the second request as a replay.
                ["nonce", UUID().uuidString.lowercased()],
            ],
            content: ""
        )
        return "Nostr \(try JSONEncoder().encode(event).base64EncodedString())"
    }

    public static func register(
        deviceToken: String,
        environment: String,
        platform: DMPushRegistrationPlatform = .iOS,
        installationID: String,
        baseURL: URL,
        identity: NostrIdentity,
        session: URLSession = .shared
    ) async throws -> DMPushRegistrationResponse {
        let body = try registrationBody(
            deviceToken: deviceToken,
            environment: environment,
            platform: platform
        )
        return try await request(
            method: "PUT",
            body: body,
            installationID: installationID,
            baseURL: baseURL,
            identity: identity,
            session: session
        )
    }

    static func registrationBody(
        deviceToken: String,
        environment: String,
        platform: DMPushRegistrationPlatform = .iOS
    ) throws -> Data {
        try JSONEncoder().encode(
            RegistrationPayload(
                deviceToken: deviceToken,
                environment: environment,
                platform: platform
            )
        )
    }

    public static func unregister(
        installationID: String,
        baseURL: URL,
        identity: NostrIdentity,
        session: URLSession = .shared
    ) async throws -> DMPushRegistrationResponse {
        try await request(
            method: "DELETE",
            body: Data("{}".utf8),
            installationID: installationID,
            baseURL: baseURL,
            identity: identity,
            session: session
        )
    }

    private static func request(
        method: String,
        body: Data,
        installationID: String,
        baseURL: URL,
        identity: NostrIdentity,
        session: URLSession
    ) async throws -> DMPushRegistrationResponse {
        guard baseURL.scheme?.lowercased() == "https", baseURL.host != nil else {
            throw DMPushRegistrationError.invalidServer
        }
        let url = registrationURL(baseURL: baseURL, installationID: installationID)
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(
            try authHeader(
                privateKey: identity.privateKey,
                url: url,
                method: method,
                body: body
            ),
            forHTTPHeaderField: "Authorization"
        )
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw DMPushRegistrationError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw DMPushRegistrationError.requestFailed(status: http.statusCode, message: message)
        }
        guard let decoded = try? JSONDecoder().decode(DMPushRegistrationResponse.self, from: data) else {
            throw DMPushRegistrationError.invalidResponse
        }
        return decoded
    }
}
