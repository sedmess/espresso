import Foundation

/// Журнал активности и сна для графика: JSON-lines в Application Support.
/// Записи лёгкие, файл ротируется (хранение ~8 дней).
final class ActivityLog {
    static let shared = ActivityLog()

    struct Entry: Codable {
        var t: TimeInterval            // timeIntervalSince1970
        var kind: String               // idle | state | sleep | wake | display-sleep | autooff
        var idle: Int?                 // для kind == "idle": секунды простоя
        var protected: Bool?           // для kind == "state"
        var reason: String?            // для kind == "autooff"
    }

    private let queue = DispatchQueue(label: "dev.serge.espresso.activitylog")
    private let fileURL: URL
    private var appendCount = 0
    private static let retention: TimeInterval = 8 * 24 * 3600

    private init() {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("dev.serge.espresso", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("activity.jsonl")
    }

    // MARK: - Публичный API

    /// Запуск сэмплирования простоя (каждые 30 секунд, чтение ~мкс)
    /// и одноразовый бэкфилл реальной истории снов из `pmset -g log`.
    func start() {
        recordIdleSample()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            self?.recordIdleSample()
        }
        RunLoop.main.add(timer, forMode: .common)
        backfillSleepHistoryIfNeeded()
    }

    /// Одноразовый импорт реальных Sleep/Wake из системного лога powerd
    /// (DarkWake — обслуживающие пробуждения — пропускаем).
    func backfillSleepHistoryIfNeeded() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: "sleepHistoryBackfilled") else { return }
        defaults.set(true, forKey: "sleepHistoryBackfilled")

        queue.async { [fileURL] in
            guard let output = ActivityLog.runProcess("/usr/bin/pmset", ["-g", "log"]) else { return }
            guard let regex = try? NSRegularExpression(
                pattern: #"^(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) [+-]\d{4} (Sleep|Wake)\b"#
            ) else { return }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .current
            formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            let cutoff = Date().timeIntervalSince1970 - ActivityLog.retention

            var entries: [Entry] = []
            for rawLine in output.split(separator: "\n") {
                let line = String(rawLine)
                guard let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                      let dateRange = Range(match.range(at: 1), in: line),
                      let kindRange = Range(match.range(at: 2), in: line) else { continue }
                guard let date = formatter.date(from: String(line[dateRange])),
                      date.timeIntervalSince1970 >= cutoff else { continue }
                let kind = line[kindRange] == "Sleep" ? "sleep" : "wake"
                entries.append(Entry(t: date.timeIntervalSince1970, kind: kind))
            }
            guard !entries.isEmpty else { return }
            ActivityLog.writeBatch(entries, to: fileURL)
        }
    }

    func clear() {
        queue.sync {
            try? FileManager.default.removeItem(at: fileURL)
        }
        UserDefaults.standard.set(false, forKey: "sleepHistoryBackfilled")
    }

    func recordIdleSample() {
        append(Entry(
            t: Date().timeIntervalSince1970,
            kind: "idle",
            idle: Int(IOKitReader.userIdleSeconds().rounded())
        ))
    }

    func recordState(protected: Bool) {
        append(Entry(t: Date().timeIntervalSince1970, kind: "state", protected: protected))
    }

    func recordSystemSleep() {
        append(Entry(t: Date().timeIntervalSince1970, kind: "sleep"))
    }

    func recordSystemWake() {
        append(Entry(t: Date().timeIntervalSince1970, kind: "wake"))
    }

    func recordDisplaySleep() {
        append(Entry(t: Date().timeIntervalSince1970, kind: "display-sleep"))
    }

    func recordAutoOff(reason: String) {
        append(Entry(t: Date().timeIntervalSince1970, kind: "autooff", reason: reason))
    }

    func load(since: TimeInterval) -> [Entry] {
        let cutoff = Date().timeIntervalSince1970 - since
        return allEntries().filter { $0.t >= cutoff }
    }

    func loadAll() -> [Entry] {
        allEntries()
    }

    // MARK: - Внутреннее

    private func allEntries() -> [Entry] {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return content.split(separator: "\n").compactMap { line in
            try? decoder.decode(Entry.self, from: Data(line.utf8))
        }
        .sorted { $0.t < $1.t }
    }

    private func append(_ entry: Entry) {
        queue.async { [fileURL] in
            ActivityLog.writeBatch([entry], to: fileURL)
        }
        appendCount += 1
        if appendCount % 2000 == 0 {
            rotateIfNeeded()
        }
    }

    /// Дозапись строк в журнал (вызывать на очереди журнала).
    private static func writeBatch(_ entries: [Entry], to fileURL: URL) {
        let encoder = JSONEncoder()
        var data = Data()
        for entry in entries {
            if let encoded = try? encoder.encode(entry) {
                data.append(encoded)
                data.append(0x0A)
            }
        }
        guard !data.isEmpty else { return }
        if let handle = FileHandle(forWritingAtPath: fileURL.path) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        } else {
            try? data.write(to: fileURL)
        }
    }

    @discardableResult
    private static func runProcess(_ executable: String, _ arguments: [String]) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    /// Обрезка журнала до retention-окна (перезапись атомарно).
    private func rotateIfNeeded() {
        queue.async { [fileURL] in
            guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { return }
            let cutoff = Date().timeIntervalSince1970 - ActivityLog.retention
            let decoder = JSONDecoder()
            let kept = content.split(separator: "\n").compactMap { line -> ActivityLog.Entry? in
                guard let entry = try? decoder.decode(ActivityLog.Entry.self, from: Data(line.utf8)) else { return nil }
                return entry.t >= cutoff ? entry : nil
            }
            guard kept.count < content.split(separator: "\n").count else { return }
            let encoder = JSONEncoder()
            var output = Data()
            for entry in kept {
                if let data = try? encoder.encode(entry) {
                    output.append(data)
                    output.append(0x0A)
                }
            }
            try? output.write(to: fileURL, options: .atomic)
        }
    }
}
