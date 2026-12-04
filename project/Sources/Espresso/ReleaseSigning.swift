import CryptoKit
import Foundation

// MARK: - Подпись релиза

/// Подлинность обновления: манифест релиза подписан ключом автора (Ed25519), открытый
/// ключ зашит в приложение. Подпись самого бандла — ad-hoc и доказывает лишь целостность.
/// Подписывает `scripts/release-sign.swift`.
enum ReleaseSigning {
    /// Открытый ключ (32 байта, base64).
    static let publicKeyBase64 = "PZHz07QoRwN4hfAQAhZPjdw6v2f35H68aNbHfTk2Dgc="

    /// Подписанные значения одного релиза.
    struct Manifest: Equatable {
        /// SHA-256 архива `Espresso-<версия>.zip`.
        let archiveSHA256: String
        /// cdhash главного бинарника `Espresso.app/Contents/MacOS/Espresso`.
        let codeHash: String
    }

    enum SignatureError: LocalizedError {
        case malformed
        case badPublicKey
        case invalid

        var errorDescription: String? {
            switch self {
            case .malformed:
                return "Файл подписи релиза повреждён."
            case .badPublicKey:
                return "Не читается открытый ключ подписи в приложении."
            case .invalid:
                return "Подпись автора не подтвердилась — обновление не устанавливаю."
            }
        }
    }

    /// Проверяет `Espresso-<версия>.sig` — две строки: «<sha256 архива> <cdhash>»
    /// и подпись первой строки (base64).
    static func verify(manifestText: String) throws -> Manifest {
        let lines = manifestText.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard lines.count == 2, let line = lines.first, let signatureLine = lines.last,
              let signature = Data(base64Encoded: signatureLine) else {
            throw SignatureError.malformed
        }
        guard let rawKey = Data(base64Encoded: publicKeyBase64),
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: rawKey) else {
            throw SignatureError.badPublicKey
        }
        guard key.isValidSignature(signature, for: Data(line.utf8)) else {
            throw SignatureError.invalid
        }
        let fields = line.split(separator: " ").map(String.init)
        guard fields.count == 2 else { throw SignatureError.malformed }
        return Manifest(archiveSHA256: fields[0], codeHash: fields[1])
    }
}
