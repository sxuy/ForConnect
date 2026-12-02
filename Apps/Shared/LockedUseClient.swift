import Foundation
@preconcurrency import Security
import LocalAuthentication
import ForConnectCore

/// Separate from the exportable connection identity. No password or private key leaves the device.
@MainActor final class LockedUseClient {
    private var context: LAContext?
    private var generation = UUID()
    private var expectedRequest: UUID?
    private var expectedHost: String?
    private var expectedDevice: String?
    private var handledChallenge = false
    func cancel() { generation = UUID(); context?.invalidate(); context = nil; expectedRequest = nil; handledChallenge = false }
    func prepare(requestID: UUID, hostID: String, deviceID: String) {
        cancel(); expectedRequest = requestID; expectedHost = hostID; expectedDevice = deviceID
    }
    func publicKey(hostID: String) throws -> Data {
        let key = try privateKey(hostID: hostID, context: nil)
        guard let publicKey = SecKeyCopyPublicKey(key), let data = SecKeyCopyExternalRepresentation(publicKey, nil) else { throw LockedUseFault.invalidKey }
        return data as Data
    }
    func sign(_ challenge: UnlockChallenge) async throws -> UnlockProof {
        guard challenge.binding.requestID == expectedRequest, challenge.binding.hostID == expectedHost,
              challenge.binding.deviceID == expectedDevice, challenge.nonce.count == 32, !handledChallenge,
              challenge.expiresAt > Date(), challenge.expiresAt.timeIntervalSinceNow <= 65 else { throw LockedUseFault.stale }
        handledChallenge = true
        let generation = self.generation
        let context = LAContext(); self.context = context
        context.touchIDAuthenticationAllowableReuseDuration = 0
        context.localizedReason = "验证你的身份，以解锁并连接远端 Mac"
        let key = try privateKey(hostID: challenge.binding.hostID, context: context)
        let input = try challenge.signingData()
        let signature: Data = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var error: Unmanaged<CFError>?
                if let result = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, input as CFData, &error) {
                    continuation.resume(returning: result as Data)
                } else { continuation.resume(throwing: error.map { $0.takeRetainedValue() as Error } ?? LockedUseFault.denied) }
            }
        }
        guard generation == self.generation, challenge.expiresAt > Date() else { throw LockedUseFault.stale }
        context.invalidate(); self.context = nil
        return UnlockProof(challenge: challenge, signature: signature)
    }
    private func privateKey(hostID: String, context: LAContext?) throws -> SecKey {
        let tag = Data(("org.forconnect.app.unlock.v1." + hostID).utf8)
        var query: [CFString: Any] = [kSecClass: kSecClassKey, kSecAttrApplicationTag: tag, kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
                                     kSecReturnRef: true, kSecUseDataProtectionKeychain: true]
        if let context { query[kSecUseAuthenticationContext] = context }
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess, let result { return result as! SecKey }
        guard status == errSecItemNotFound else { throw ConnectionFault.unavailable("无法读取解锁密钥（\(status)）。") }
        var error: Unmanaged<CFError>?
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], &error) else {
            throw ConnectionFault.unavailable("此设备无法创建受系统身份验证保护的密钥。")
        }
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256,
            kSecAttrTokenID: kSecAttrTokenIDSecureEnclave, kSecUseDataProtectionKeychain: true,
            kSecPrivateKeyAttrs: [kSecAttrIsPermanent: true, kSecAttrApplicationTag: tag, kSecAttrAccessControl: access]]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            throw ConnectionFault.unavailable("此设备不能使用 Secure Enclave 解锁密钥；请使用支持的实体设备。")
        }
        return key
    }
}
