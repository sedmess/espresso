import CryptoKit
import Foundation
import Security

// MARK: - Дайджесты

enum Digest {
    enum DigestError: LocalizedError {
        case readFailed(String)
        case notACodeObject

        var errorDescription: String? {
            switch self {
            case .readFailed(let reason):
                return "Не удалось прочитать файл для хеша: \(reason)"
            case .notACodeObject:
                return "Не получается прочитать кодовую подпись файла."
            }
        }
    }

    /// SHA-256 (hex) содержимого дескриптора — от текущей позиции до конца.
    static func sha256Hex(fileDescriptor fd: Int32) throws -> String {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 { throw DigestError.readFailed(String(cString: strerror(errno))) }
            if count == 0 { break }
            hasher.update(data: Data(buffer[0..<count]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// cdhash кодового каталога исполняемого файла — то, что `codesign -dvvv` печатает
    /// в `CDHash=`. Кодовый каталог содержит хеши Info.plist и описи ресурсов, поэтому
    /// вместе с прошедшим `codesign --verify --deep --strict` равенство cdhash
    /// подписанному значению означает подлинность всего бандла.
    static func codeHash(of executable: URL) throws -> String {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(executable as CFURL, SecCSFlags(), &code) == errSecSuccess,
              let code else {
            throw DigestError.notACodeObject
        }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let details = information as? [String: Any],
              let unique = details[kSecCodeInfoUnique as String] as? Data else {
            throw DigestError.notACodeObject
        }
        return unique.map { String(format: "%02x", $0) }.joined()
    }
}
