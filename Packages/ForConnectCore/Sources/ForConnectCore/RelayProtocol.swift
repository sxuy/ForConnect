import Foundation
import CryptoKit

public struct RelayDevice: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var hardwareModel: String? = nil
    public var publicKey: Data
    public var hostID: String
    public var role: String
    public init(name: String, publicKey: Data, hostID: String? = nil) {
        id = IdentityCrypto.deviceID(publicKey: publicKey)
        self.name = name; self.publicKey = publicKey
        self.hostID = hostID ?? id; role = hostID == nil ? "host" : "client"
    }
}

public struct RelayICE: Codable, Equatable {
    public var urls: [String]
    public var username: String?
    public var credential: String?
    /// Set only when `urls` use IP literals. WebRTC then uses this name for TLS SNI and certificate checks.
    public var tlsHostname: String?
    public init(urls: [String], username: String? = nil, credential: String? = nil, tlsHostname: String? = nil) {
        self.urls = urls; self.username = username; self.credential = credential; self.tlsHostname = tlsHostname
    }
}

public struct RelayMessage: Codable {
    public var type: String
    public var nonce: String?
    public var pairingCode: String?
    public var device: RelayDevice?
    public var signature: Data?
    public var token: String?
    public var endpoint: String?
    public var to: String?
    public var toEndpoint: String?
    public var from: String?
    public var fromEndpoint: String?
    public var payload: Data?
    public var devices: [RelayDevice]?
    public var ice: [RelayICE]?
    public var error: String?
    public var runID: String?
    public var eventID: String?
    public var logicalSession: String?
    public var engineInstance: String?
    public var stage: String?
    public var detail: String?
    public var network: String?
    public var path: String?
    public var build: String?
    public var errorClass: String?
    public var counts: [String: Int64]?
    public init(_ type: String) { self.type = type }
    public static func transcript(nonce: String, id: String, endpoint: String) -> Data {
        Data("ForConnection/gateway/v2/\(nonce)/\(id)/\(endpoint)".utf8)
    }
}

public struct RelayPairing: Codable {
    public var version = 2
    public var service: URL
    public var host: RelayDevice
    public var token: String
    public var expiresAt: Date
    public init(service: URL, host: RelayDevice, token: String, expiresAt: Date) {
        self.service = service; self.host = host; self.token = token; self.expiresAt = expiresAt
    }
    /// Direct v2 links keep the original invitation secret out of the gateway.
    /// Short-code onboarding additionally resolves a temporary offer through
    /// the trusted HTTPS gateway; existing paired identities remain pinned.
    public static func enrollmentToken(for secret: String) -> String {
        Data(SHA256.hash(data: Data(("ForConnection/enrollment/v2/" + secret).utf8))).base64URLEncoded
    }
    public func validate(now: Date = Date()) throws {
        guard version == 2 else { throw ConnectionFault.unsupportedVersion }
        guard expiresAt > now else { throw ConnectionFault.expiredPairing }
        guard service.scheme == "https", service.host != nil, service.user == nil, service.password == nil,
              service.query == nil, service.fragment == nil, !service.path.contains(".."),
              host.role == "host", host.hostID == host.id,
              host.id == IdentityCrypto.deviceID(publicKey: host.publicKey),
              (32...128).contains(token.utf8.count),
              (try? P256.Signing.PublicKey(x963Representation: host.publicKey)) != nil else { throw ConnectionFault.invalidMessage }
    }
    public func encoded() throws -> String { "forconnect://v2/" + (try JSONEncoder().encode(self)).base64URLEncoded }
    public static func decode(_ text: String) throws -> Self {
        let prefix = text.hasPrefix("forconnect://v2/") ? "forconnect://v2/" : "forconnection://v2/"
        guard text.hasPrefix(prefix), text.utf8.count < 8192,
              let data = Data(base64URLEncoded: String(text.dropFirst(prefix.count))) else { throw ConnectionFault.invalidMessage }
        let result = try JSONDecoder().decode(Self.self, from: data); try result.validate(); return result
    }
}

/// The envelope is outside encryption only while establishing an authenticated channel.
public struct RelayEnvelope: Codable {
    public var type: String
    public var hello: ChannelHello?
    public var sequence: UInt64?
    public var ciphertext: Data?
    public init(_ type: String) { self.type = type }
}

public enum ShortPairing {
    public static var service: URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "FCServiceURL") as? String,
              let url = URL(string: raw), url.scheme == "https", url.host != nil else { return nil }
        return url
    }
    public static var officialServices: [URL] { service.map { [$0] } ?? [] }
    public static func code(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = trimmed.hasPrefix("forconnect://p/") ? "forconnect://p/" : "forconnection://p/"
        let value = trimmed.hasPrefix(prefix) ? String(trimmed.dropFirst(prefix.count)) : trimmed.filter { !$0.isWhitespace && $0 != "-" }
        guard value.utf8.count == 8, value.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return value
    }
    /// QR symbols carry only the eight digits. The long invitation stays on the gateway.
    public static func qrMessage(for text: String) -> String? { code(from: text) }
    public static func isOfficialService(_ url: URL) -> Bool { officialServices.contains { sameService($0, url) } }
    public static func link(_ code: String) -> String? {
        guard self.code(from: code) == code else { return nil }
        return "forconnect://p/" + code
    }
    public static func resolve(_ code: String) async throws -> String {
        guard self.code(from: code) == code else { throw ConnectionFault.invalidMessage }
        var missed = false
        for service in officialServices {
            do { return try await resolve(code, at: service) }
            catch is ShortPairingMiss { missed = true }
            catch is ShortPairingUnreachable { continue }
        }
        throw ConnectionFault.unavailable(missed ? "配对码无效、已使用或已过期，请对方重新生成。" : "无法连接配对服务，请稍后再试。")
    }
    private static func resolve(_ code: String, at service: URL) async throws -> String {
        var request = URLRequest(url: service.appendingPathComponent("v2/pairing/resolve"))
        request.httpMethod = "POST"; request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(["code":code])
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: ShortPairingRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw ShortPairingUnreachable() }
        guard let response = response as? HTTPURLResponse else { throw ConnectionFault.invalidMessage }
        if response.statusCode == 429 { throw ConnectionFault.unavailable("配对尝试过于频繁，请稍后再试。") }
        guard response.statusCode == 200 else { throw response.statusCode >= 500 ? ShortPairingUnreachable() : ShortPairingMiss() }
        guard data.count <= 8192, let result = try? JSONDecoder().decode([String:String].self, from: data), let pairing = result["pairing"] else {
            throw ConnectionFault.invalidMessage
        }
        let offer = try RelayPairing.decode(pairing)
        // The code is only fetched from an official gateway. The invitation may name either official address.
        guard isOfficialService(offer.service) else { throw ConnectionFault.invalidMessage }
        return pairing
    }
    private static func sameService(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme == rhs.scheme && lhs.host?.lowercased() == rhs.host?.lowercased() && lhs.port == rhs.port
            && lhs.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == rhs.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}
private struct ShortPairingMiss: Error {}
private struct ShortPairingUnreachable: Error {}
private final class ShortPairingRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
}
