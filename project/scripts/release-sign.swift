// Подпись релиза ключом Ed25519 (CryptoKit). Один скрипт для CI (джоба release)
// и локальной проверки.
//
//   swift project/scripts/release-sign.swift keygen <файл>
//       новая пара: закрытый ключ (base64 сырых 32 байтов) пишется в файл с правами
//       0600, открытый ключ (base64) — в stdout. Существующий файл не перезаписывается.
//   swift project/scripts/release-sign.swift sign <sha256-архива> <cdhash>
//       манифест с подписью — в stdout (две строки, см. ниже); закрытый ключ — из env
//       RELEASE_SIGNING_KEY (base64). Так подписывает CI.
//   swift project/scripts/release-sign.swift sign <sha256-архива> <cdhash> --key-file <файл>
//       то же локально — ключ из файла, созданного keygen.
//   swift project/scripts/release-sign.swift verify <файл.sig> <открытый-ключ>
//       проверка манифеста; код 0 — подпись верна.
//
// Файл манифеста Espresso-<версия>.sig:
//   <sha256-архива hex> <cdhash-главного-бинарника hex>
//   <подпись первой строки, base64>
// Подписаны сразу два значения: контрольная сумма архива доказывает, что скачан
// тот архив, что выпустил автор; cdhash — что внутри него его код. Проверяет их
// приложение (ReleaseSigning.verify). Подпись бандла — ad-hoc и доказывает только
// целостность; подлинность обновления даёт этот манифест.
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

func decodeBase64(_ text: String) -> Data {
    let cleaned = text.split(whereSeparator: \.isWhitespace).joined()
    guard let data = Data(base64Encoded: cleaned), !data.isEmpty else { fail("ожидается base64") }
    return data
}

func privateKey(fromBase64 text: String) -> Curve25519.Signing.PrivateKey {
    guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: decodeBase64(text)) else {
        fail("это не закрытый ключ Ed25519")
    }
    return key
}

func publicKey(fromBase64 text: String) -> Curve25519.Signing.PublicKey {
    guard let key = try? Curve25519.Signing.PublicKey(rawRepresentation: decodeBase64(text)) else {
        fail("это не открытый ключ Ed25519")
    }
    return key
}

func loadPrivateKey() -> Curve25519.Signing.PrivateKey {
    let arguments = CommandLine.arguments
    if let index = arguments.firstIndex(of: "--key-file"), index + 1 < arguments.count {
        guard let text = try? String(contentsOf: URL(fileURLWithPath: arguments[index + 1]), encoding: .utf8) else {
            fail("не читается файл ключа")
        }
        return privateKey(fromBase64: text)
    }
    guard let text = ProcessInfo.processInfo.environment["RELEASE_SIGNING_KEY"], !text.isEmpty else {
        fail("RELEASE_SIGNING_KEY не задан")
    }
    return privateKey(fromBase64: text)
}

func normalizedHex(_ text: String, name: String, lengths: Set<Int>) -> String {
    let value = text.lowercased()
    guard lengths.contains(value.count), value.allSatisfy(\.isHexDigit) else {
        fail("аргумент «\(name)» — не hex-строка длиной \(lengths.sorted().map(String.init).joined(separator: "/"))")
    }
    return value
}

/// Строка манифеста — то, что подписывается и проверяется.
func manifestLine(archiveSHA256: String, codeHash: String) -> String {
    "\(archiveSHA256) \(codeHash)"
}

umask(0o077)

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    fail("использование: keygen <файл> | sign <sha256> <cdhash> [--key-file <файл>] | verify <файл.sig> <открытый-ключ>")
}
switch arguments[1] {
case "keygen":
    let path = arguments[2]
    guard !FileManager.default.fileExists(atPath: path) else { fail("файл уже существует: \(path)") }
    guard path.hasPrefix("/") else { fail("нужен абсолютный путь файла ключа") }
    let key = Curve25519.Signing.PrivateKey()
    let created = FileManager.default.createFile(
        atPath: path,
        contents: Data(key.rawRepresentation.base64EncodedString().utf8),
        attributes: [.posixPermissions: 0o600]
    )
    guard created else { fail("не удалось записать \(path)") }
    print(key.publicKey.rawRepresentation.base64EncodedString())
case "sign":
    guard arguments.count >= 4 else { fail("sign <sha256-архива> <cdhash> [--key-file <файл>]") }
    let line = manifestLine(
        archiveSHA256: normalizedHex(arguments[2], name: "sha256", lengths: [64]),
        codeHash: normalizedHex(arguments[3], name: "cdhash", lengths: [40, 64])
    )
    guard let signature = try? loadPrivateKey().signature(for: Data(line.utf8)) else {
        fail("не удалось подписать")
    }
    print(line)
    print(signature.base64EncodedString())
case "verify":
    // arguments: [скрипт, verify, <файл.sig>, <открытый-ключ>]
    guard arguments.count >= 4 else { fail("verify <файл.sig> <открытый-ключ>") }
    guard let text = try? String(contentsOf: URL(fileURLWithPath: arguments[2]), encoding: .utf8) else {
        fail("не читается файл манифеста")
    }
    let lines = text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    guard lines.count == 2, let line = lines.first, let signatureLine = lines.last else {
        fail("в файле ожидались две строки: манифест и подпись")
    }
    let valid = publicKey(fromBase64: arguments[3]).isValidSignature(decodeBase64(signatureLine), for: Data(line.utf8))
    print(valid ? "OK \(line)" : "INVALID")
    exit(valid ? 0 : 1)
default:
    fail("неизвестная команда: \(arguments[1])")
}
