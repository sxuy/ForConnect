import Foundation

/// Desktop pairings are independent. The legacy phone account is still used by
/// the optional tunnel, so migration copies it without overwriting or deleting it.
public struct HostCredentialStore<Value> {
    private let hostID: (Value) -> String
    private let prefix: String
    private let legacyAccount: String
    private let read: (String) throws -> Value?
    private let write: (Value, String) throws -> Void
    public init(prefix: String, legacyAccount: String, hostID: @escaping (Value) -> String,
                read: @escaping (String) throws -> Value?,
                write: @escaping (Value, String) throws -> Void) {
        self.hostID = hostID; self.prefix = prefix; self.legacyAccount = legacyAccount; self.read = read; self.write = write
    }
    public func credentials(for hostID: String) throws -> Value? {
        if let saved = try read(prefix + hostID) {
            guard self.hostID(saved) == hostID else { throw ConnectionFault.invalidMessage }
            return saved
        }
        guard let legacy = try read(legacyAccount), self.hostID(legacy) == hostID else { return nil }
        try save(legacy)
        return legacy
    }
    public func save(_ value: Value) throws { try write(value, prefix + hostID(value)) }
}
