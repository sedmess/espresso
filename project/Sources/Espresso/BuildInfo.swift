import Foundation

// MARK: - Версия и метка сборки

enum BuildInfo {
    static let bundleIdentifier = "dev.serge.espresso"

    /// Запущено ли из установленного .app (а не `swift run` из .build).
    static var isAppBundle: Bool {
        Bundle.main.bundleIdentifier == bundleIdentifier
            && Bundle.main.bundleURL.pathExtension == "app"
    }

    /// Маркетинговая версия (CFBundleShortVersionString).
    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// Метка сборки (CFBundleVersion): хеш коммита [+ «-dirty»], пусто для релизной.
    static var build: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
    }

    static var displayString: String {
        guard isAppBundle, !version.isEmpty else {
            return "Espresso · запуск из исходников (без .app)"
        }
        return build.isEmpty ? "Espresso \(version)" : "Espresso \(version) (\(build))"
    }

    /// Нормализованная версия: « v1.6 » → «1.6». nil — не числовая версия.
    static func normalizedVersion(_ string: String) -> String? {
        var text = string.trimmingCharacters(in: .whitespaces)
        if text.first == "v" || text.first == "V" { text.removeFirst() }
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard !parts.isEmpty,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else { return nil }
        return text
    }

    /// Числовые компоненты версии: « v1.6 » → [1, 6]. nil — не числовая версия.
    static func versionComponents(_ string: String) -> [Int]? {
        guard let normalized = normalizedVersion(string) else { return nil }
        return normalized.split(separator: ".").map { Int($0) ?? 0 }
    }

    /// a строго новее b по числовым компонентам («1.10» > «1.9»).
    static func isVersion(_ a: String, newerThan b: String) -> Bool {
        guard let left = versionComponents(a), let right = versionComponents(b) else { return false }
        return compareVersions(left, right) > 0
    }

    /// Сравнение числовых компонент (недостающие считаются нулями): 1 / 0 / −1.
    static func compareVersions(_ a: [Int], _ b: [Int]) -> Int {
        for index in 0..<max(a.count, b.count) {
            let l = index < a.count ? a[index] : 0
            let r = index < b.count ? b[index] : 0
            if l != r { return l > r ? 1 : -1 }
        }
        return 0
    }
}
