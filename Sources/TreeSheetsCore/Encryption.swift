import Foundation
import Security
import CTreeSheetsCrypto

/// Password-based `.cts` v30/v31 encryption using Argon2id + XChaCha20-Poly1305, porting `encryption.ts`.
public enum TreeSheetsEncryption {
    public static func randomBytes(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw TreeSheetsError.corruptedFile("Failed to generate cryptographically secure random bytes.")
        }
        return Data(bytes)
    }

    public static func randomSalt() -> Data {
        (try? randomBytes(16)) ?? Data((0..<16).map { _ in UInt8.random(in: 0...255) })
    }

    private static func readUInt32LE(_ bytes: [UInt8], offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func writeUInt32LE(_ value: UInt32, into bytes: inout [UInt8], offset: Int) {
        bytes[offset] = UInt8(truncatingIfNeeded: value)
        bytes[offset + 1] = UInt8(truncatingIfNeeded: value >> 8)
        bytes[offset + 2] = UInt8(truncatingIfNeeded: value >> 16)
        bytes[offset + 3] = UInt8(truncatingIfNeeded: value >> 24)
    }

    /// Derives a 32-byte encryption key from `password` and `salt` via Argon2id (RFC 9106).
    public static func deriveProtection(
        password: String,
        salt: Data = randomSalt(),
        memory: UInt32 = 65536,
        passes: UInt32 = 3
    ) throws -> CTSProtection {
        guard salt.count == 16,
              memory >= 8,
              memory <= (1 << 21),
              passes >= 1,
              passes <= 64 else {
            throw TreeSheetsError.invalidEncryptionHeader
        }

        let passwordBytes = Array(password.utf8)
        let saltBytes = [UInt8](salt)
        var keyBytes = [UInt8](repeating: 0, count: 32)

        let rc = passwordBytes.withUnsafeBufferPointer { pwBuf in
            saltBytes.withUnsafeBufferPointer { saltBuf in
                keyBytes.withUnsafeMutableBufferPointer { keyBuf in
                    ts_argon2id(
                        pwBuf.baseAddress,
                        pwBuf.count,
                        saltBuf.baseAddress,
                        saltBuf.count,
                        memory,
                        passes,
                        1,
                        keyBuf.baseAddress,
                        32
                    )
                }
            }
        }

        guard rc == 0 else {
            throw TreeSheetsError.invalidEncryptionHeader
        }

        return CTSProtection(
            key: Data(keyBytes),
            salt: salt,
            memory: memory,
            passes: passes
        )
    }

    /// Encrypts an unencrypted `.cts` buffer into the 70-byte authenticated CTS v30/v31 header + ciphertext format.
    public static func protect(ctsData: Data, protection: CTSProtection) throws -> Data {
        let nonce = try randomBytes(24)
        return try protect(ctsData: ctsData, protection: protection, nonce: nonce)
    }

    /// Encrypts an unencrypted `.cts` buffer with an explicit 24-byte XChaCha20 nonce.
    public static func protect(ctsData: Data, protection: CTSProtection, nonce: Data) throws -> Data {
        let hdr = try TreeSheetsCTS.header(ctsData)
        guard !hdr.encrypted,
              hdr.version >= 30,
              ctsData.count >= 6,
              protection.key.count == 32,
              protection.salt.count == 16,
              protection.memory >= 8,
              protection.memory <= (1 << 21),
              protection.passes >= 1,
              protection.passes <= 64,
              nonce.count == 24 else {
            throw TreeSheetsError.invalidEncryptionHeader
        }

        let inputBytes = [UInt8](ctsData)
        let payloadLen = inputBytes.count - 6
        var result = [UInt8](repeating: 0, count: 70 + payloadLen)

        // Bytes 0..<5: "TSFF" + version
        for i in 0..<5 {
            result[i] = inputBytes[i]
        }
        // Byte 5: encrypted = 1
        result[5] = 1
        // Bytes 6..<10: Argon2id memory_kib (LE32)
        writeUInt32LE(protection.memory, into: &result, offset: 6)
        // Bytes 10..<14: Argon2id passes (LE32)
        writeUInt32LE(protection.passes, into: &result, offset: 10)
        // Bytes 14..<30: 16-byte salt
        let saltBytes = [UInt8](protection.salt)
        for i in 0..<16 {
            result[14 + i] = saltBytes[i]
        }
        // Bytes 30..<54: 24-byte random XChaCha20 nonce
        let nonceBytes = [UInt8](nonce)
        for i in 0..<24 {
            result[30 + i] = nonceBytes[i]
        }

        let keyBytes = [UInt8](protection.key)
        let aad = Array(result[0..<54])
        var ciphertext = [UInt8](repeating: 0, count: payloadLen)
        var tag = [UInt8](repeating: 0, count: 16)

        let rc = keyBytes.withUnsafeBufferPointer { keyBuf in
            nonceBytes.withUnsafeBufferPointer { nonceBuf in
                aad.withUnsafeBufferPointer { aadBuf in
                    inputBytes.withUnsafeBufferPointer { inBuf in
                        ciphertext.withUnsafeMutableBufferPointer { ctBuf in
                            tag.withUnsafeMutableBufferPointer { tagBuf in
                                ts_xchacha20_poly1305_encrypt(
                                    keyBuf.baseAddress,
                                    nonceBuf.baseAddress,
                                    aadBuf.baseAddress,
                                    54,
                                    payloadLen > 0 ? inBuf.baseAddress!.advanced(by: 6) : nil,
                                    payloadLen,
                                    payloadLen > 0 ? ctBuf.baseAddress : nil,
                                    tagBuf.baseAddress
                                )
                            }
                        }
                    }
                }
            }
        }

        guard rc == 0 else {
            throw TreeSheetsError.corruptedFile("Failed to encrypt CTS payload.")
        }

        // Bytes 54..<70: 16-byte Poly1305 authentication tag
        for i in 0..<16 {
            result[54 + i] = tag[i]
        }
        // Bytes 70..<(70 + payloadLen): encrypted payload
        if payloadLen > 0 {
            for i in 0..<payloadLen {
                result[70 + i] = ciphertext[i]
            }
        }

        return Data(result)
    }

    /// Validates the 70-byte encrypted `.cts` header (`TSFF`, version >= 30, method == 1, Argon2id bounds, salt, nonce, MAC)
    /// matching `Encryption::Read` (`upstream/src/encryption.h:78-97`) before prompting for a password (`system.h:351-353`).
    public static func validateEncryptedHeader(_ encryptedData: Data) throws {
        let hdr = try TreeSheetsCTS.header(encryptedData)
        guard hdr.encrypted, encryptedData.count >= 70 else {
            throw TreeSheetsError.invalidEncryptionHeader
        }
        let bytes = [UInt8](encryptedData.prefix(14))
        let memory = readUInt32LE(bytes, offset: 6)
        let passes = readUInt32LE(bytes, offset: 10)
        guard memory >= 8,
              memory <= (1 << 21),
              passes >= 1,
              passes <= 64 else {
            throw TreeSheetsError.invalidEncryptionHeader
        }
    }

    /// Returns whether the file on disk begins with an encrypted `.cts` v30+ header (`upstream/src/encryption.h:47-52`).
    public static func isEncryptedFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 6), head.count >= 6 else { return false }
        return head[0] == 84 && head[1] == 83 && head[2] == 70 && head[3] == 70 // "TSFF"
            && head[4] >= 30 && head[5] == 1
    }

    /// Verifies and decrypts a password-protected `.cts` buffer, returning the plaintext `.cts` data and derived `CTSProtection`.
    public static func unprotect(encryptedData: Data, password: String) throws -> (data: Data, protection: CTSProtection) {
        try validateEncryptedHeader(encryptedData)

        let bytes = [UInt8](encryptedData)
        let memory = readUInt32LE(bytes, offset: 6)
        let passes = readUInt32LE(bytes, offset: 10)
        let salt = Data(bytes[14..<30])

        let prot = try deriveProtection(
            password: password,
            salt: salt,
            memory: memory,
            passes: passes
        )

        let nonceBytes = Array(bytes[30..<54])
        let tagBytes = Array(bytes[54..<70])
        let aadBytes = Array(bytes[0..<54])
        let payloadLen = bytes.count - 70
        var plaintext = [UInt8](repeating: 0, count: payloadLen)
        let keyBytes = [UInt8](prot.key)

        let rc = keyBytes.withUnsafeBufferPointer { keyBuf in
            nonceBytes.withUnsafeBufferPointer { nonceBuf in
                aadBytes.withUnsafeBufferPointer { aadBuf in
                    bytes.withUnsafeBufferPointer { inBuf in
                        tagBytes.withUnsafeBufferPointer { tagBuf in
                            plaintext.withUnsafeMutableBufferPointer { ptBuf in
                                ts_xchacha20_poly1305_decrypt(
                                    keyBuf.baseAddress,
                                    nonceBuf.baseAddress,
                                    aadBuf.baseAddress,
                                    54,
                                    payloadLen > 0 ? inBuf.baseAddress!.advanced(by: 70) : nil,
                                    payloadLen,
                                    tagBuf.baseAddress,
                                    payloadLen > 0 ? ptBuf.baseAddress : nil
                                )
                            }
                        }
                    }
                }
            }
        }

        guard rc == 0 else {
            throw TreeSheetsError.incorrectPasswordOrDamagedFile
        }

        var restored = [UInt8](repeating: 0, count: 6 + payloadLen)
        for i in 0..<5 {
            restored[i] = bytes[i]
        }
        restored[5] = 0 // unencrypted flag
        if payloadLen > 0 {
            for i in 0..<payloadLen {
                restored[6 + i] = plaintext[i]
            }
        }

        return (data: Data(restored), protection: prot)
    }

    /// Verifies and decrypts an encrypted `.cts` buffer directly using an active `CTSProtection` key when `(memory, passes, salt)` match.
    public static func unprotect(encryptedData: Data, protection: CTSProtection) throws -> Data {
        let hdr = try TreeSheetsCTS.header(encryptedData)
        guard hdr.encrypted,
              encryptedData.count >= 70,
              protection.key.count == 32,
              protection.salt.count == 16 else {
            throw TreeSheetsError.invalidEncryptionHeader
        }

        let bytes = [UInt8](encryptedData)
        let memory = readUInt32LE(bytes, offset: 6)
        let passes = readUInt32LE(bytes, offset: 10)
        let salt = Data(bytes[14..<30])
        guard memory == protection.memory,
              passes == protection.passes,
              salt == protection.salt else {
            throw TreeSheetsError.incorrectPasswordOrDamagedFile
        }

        let nonceBytes = Array(bytes[30..<54])
        let tagBytes = Array(bytes[54..<70])
        let aadBytes = Array(bytes[0..<54])
        let payloadLen = bytes.count - 70
        var plaintext = [UInt8](repeating: 0, count: payloadLen)
        let keyBytes = [UInt8](protection.key)

        let rc = keyBytes.withUnsafeBufferPointer { keyBuf in
            nonceBytes.withUnsafeBufferPointer { nonceBuf in
                aadBytes.withUnsafeBufferPointer { aadBuf in
                    bytes.withUnsafeBufferPointer { inBuf in
                        tagBytes.withUnsafeBufferPointer { tagBuf in
                            plaintext.withUnsafeMutableBufferPointer { ptBuf in
                                ts_xchacha20_poly1305_decrypt(
                                    keyBuf.baseAddress,
                                    nonceBuf.baseAddress,
                                    aadBuf.baseAddress,
                                    54,
                                    payloadLen > 0 ? inBuf.baseAddress!.advanced(by: 70) : nil,
                                    payloadLen,
                                    tagBuf.baseAddress,
                                    payloadLen > 0 ? ptBuf.baseAddress : nil
                                )
                            }
                        }
                    }
                }
            }
        }

        guard rc == 0 else {
            throw TreeSheetsError.incorrectPasswordOrDamagedFile
        }

        var restored = [UInt8](repeating: 0, count: 6 + payloadLen)
        for i in 0..<5 {
            restored[i] = bytes[i]
        }
        restored[5] = 0
        if payloadLen > 0 {
            for i in 0..<payloadLen {
                restored[6 + i] = plaintext[i]
            }
        }
        return Data(restored)
    }
}
