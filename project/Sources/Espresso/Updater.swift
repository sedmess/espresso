import AppKit
import CryptoKit
import Foundation

// MARK: - Обновления из GitHub Releases

/// Проверка, загрузка и установка обновлений.
///
/// Цепочка доверия:
/// 1. Манифест `Espresso-<версия>.sig` подписан ключом автора (ReleaseSigning) и называет
///    SHA-256 архива и cdhash главного бинарника.
/// 2. Архив открывается один раз: по этому дескриптору считается хеш и из него же
///    распаковывается бандл (`ditto` читает архив из `/dev/fd/0`) — подмена файла по пути
///    на результат не влияет.
/// 3. Распакованный — а после замены и установленный — бандл проходит `codesign --verify
///    --deep --strict` (целостность) и сверяется по cdhash с манифестом (подлинность):
///    что бы ни происходило в промежуточном каталоге, ставится только код автора.
///
/// Обновление ставит сам процесс: защита App Management разрешает приложению менять
/// только собственный бандл, поэтому замену нельзя отдавать стороннему процессу.
final class Updater {
    struct Release {
        let version: String          // без «v»
        let name: String
        let notes: String
        let pageURL: URL
        let zipURL: URL
        /// nil — релиз выпущен без подписи автора; обновлением не считается.
        let signatureURL: URL?
    }

    enum UpdateError: LocalizedError {
        case badResponse(status: Int)
        case unsupportedTag(String)
        case unexpectedResponse(String)
        case unsignedRelease(String)
        case archiveNotRegularFile
        case bundleNotFound
        case wrongBundle(String)
        case system(String)
        case toolFailed(tool: String, output: String)

        var errorDescription: String? {
            switch self {
            case .badResponse(let status):
                if status == 403 || status == 429 {
                    return "GitHub ограничил число запросов (HTTP \(status)) — попробуйте через час."
                }
                return "GitHub ответил кодом HTTP \(status)."
            case .unsupportedTag(let tag):
                return "Непонятный тег релиза: \(tag)."
            case .unexpectedResponse(let what):
                return what
            case .unsignedRelease(let version):
                return "В релизе \(version) нет подписи автора — обновление не устанавливаю."
            case .archiveNotRegularFile:
                return "Скачанный архив обновления — не обычный файл."
            case .bundleNotFound:
                return "В архиве нет Espresso.app."
            case .wrongBundle(let what):
                return what
            case .system(let what):
                return what
            case .toolFailed(let tool, let output):
                return output.isEmpty ? "\(tool): ошибка." : "\(tool): \(output)"
            }
        }
    }

    static let shared = Updater()
    private static let repository = "sedmess/espresso"
    /// Лента по умолчанию — GitHub Releases. Для стенда переопределяется флагом --feed.
    private static let defaultFeed = URL(string: "https://api.github.com/repos/\(repository)")!
    private var feed = Updater.defaultFeed

    /// Каталог загрузок и распаковки; на время замены сюда попадает старый бандл.
    /// Задаётся явно только стенду, чтобы не трогать пользовательский каталог.
    private static let defaultStagingDirectory: URL = {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return caches.appendingPathComponent("dev.serge.espresso/Update", isDirectory: true)
    }()
    private let stagingDirectory: URL

    /// Путь установленного приложения (симлинки развёрнуты).
    private var installedBundleURL: URL {
        Bundle.main.bundleURL.resolvingSymlinksInPath()
    }

    /// Старый бандл, оказавшийся в staging после замены; удаляется в completeRelaunch.
    private var displacedBundleURL: URL?

    init(stagingDirectory: URL = Updater.defaultStagingDirectory) {
        self.stagingDirectory = stagingDirectory
    }

    // MARK: - Лента

    /// Лента обновлений для этого запуска (--feed, для стенда): http(s):// или file://.
    func setFeed(_ string: String) -> Bool {
        guard let url = URL(string: string.trimmingCharacters(in: .whitespaces)),
              let scheme = url.scheme?.lowercased(),
              ["https", "http", "file"].contains(scheme), !url.path.isEmpty else {
            return false
        }
        feed = url
        return true
    }

    /// Откуда разрешено брать архив и страницу релиза. Для GitHub — только github.com,
    /// архивы строго из …/releases/download/; для сторонней ленты — тот же источник,
    /// что и сама лента (подпись автора обязательна в любом случае).
    private func hasAllowedOrigin(_ url: URL, isDownload: Bool) -> Bool {
        if feed == Self.defaultFeed {
            guard url.scheme?.lowercased() == "https", url.host?.lowercased() == "github.com" else { return false }
            return !isDownload || url.path.hasPrefix("/\(Self.repository)/releases/download/")
        }
        if feed.isFileURL {
            let prefix = feed.path.hasSuffix("/") ? feed.path : feed.path + "/"
            return url.isFileURL && url.path.hasPrefix(prefix)
        }
        return url.scheme?.lowercased() == feed.scheme?.lowercased()
            && url.host?.lowercased() == feed.host?.lowercased()
            && url.port == feed.port
    }

    // MARK: - Проверка

    /// Последний релиз ленты. completion — на главной очереди.
    func fetchLatestRelease(completion: @escaping (Result<Release, Error>) -> Void) {
        var request = URLRequest(url: feed.appendingPathComponent("releases/latest"))
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Espresso/\(BuildInfo.version)", forHTTPHeaderField: "User-Agent")

        URLSession(configuration: Self.makeConfiguration()).dataTask(with: request) { [weak self] data, response, error in
            let result: Result<Release, Error>
            if let error {
                result = .failure(error)
            } else if let status = (response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
                result = .failure(UpdateError.badResponse(status: status))
            } else if let self {
                result = self.parseRelease(data ?? Data())
            } else {
                result = .failure(UpdateError.unexpectedResponse("Внутренняя ошибка апдейтера."))
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    private struct ReleasePayload: Decodable {
        struct Asset: Decodable {
            let name: String
            let browserDownloadURL: String

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
            }
        }
        let tagName: String
        let name: String?
        let body: String?
        let htmlURL: String
        let assets: [Asset]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name, body
            case htmlURL = "html_url"
            case assets
        }
    }

    private func parseRelease(_ data: Data) -> Result<Release, Error> {
        do {
            let payload = try JSONDecoder().decode(ReleasePayload.self, from: data)
            guard let version = BuildInfo.normalizedVersion(payload.tagName) else {
                throw UpdateError.unsupportedTag(payload.tagName)
            }
            func asset(_ fileExtension: String) -> URL? {
                let name = "Espresso-\(version).\(fileExtension)"
                guard let string = payload.assets.first(where: { $0.name == name })?.browserDownloadURL,
                      let url = URL(string: string), hasAllowedOrigin(url, isDownload: true) else {
                    return nil
                }
                return url
            }
            guard let zipURL = asset("zip") else {
                throw UpdateError.unexpectedResponse("В описании релиза нет архива Espresso-\(version).zip.")
            }
            guard let pageURL = URL(string: payload.htmlURL), hasAllowedOrigin(pageURL, isDownload: false) else {
                throw UpdateError.unexpectedResponse("В описании релиза нет адреса страницы релиза.")
            }
            return .success(Release(
                version: version,
                name: payload.name ?? "Espresso \(version)",
                notes: payload.body ?? "",
                pageURL: pageURL,
                zipURL: zipURL,
                signatureURL: asset("sig")
            ))
        } catch {
            return .failure(error)
        }
    }

    // MARK: - Загрузка

    /// Скачивает манифест с подписью и архив релиза в staging; манифест проверяется
    /// сразу после загрузки. Релиз без подписи не загружается вовсе.
    /// progress и completion — на главной очереди.
    func fetch(_ release: Release, progress: @escaping (Double) -> Void,
               completion: @escaping (Result<URL, Error>) -> Void) {
        guard let signatureURL = release.signatureURL else {
            completion(.failure(UpdateError.unsignedRelease(release.version)))
            return
        }
        let fileManager = FileManager.default
        do {
            try? fileManager.removeItem(at: stagingDirectory)
            try fileManager.createDirectory(
                at: stagingDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch {
            completion(.failure(error))
            return
        }

        let signature = stagingDirectory.appendingPathComponent("Espresso-\(release.version).sig")
        let archive = stagingDirectory.appendingPathComponent("Espresso-\(release.version).zip")
        downloadFile(from: signatureURL, to: signature, progress: { _ in }) { [weak self] signatureResult in
            guard let self else { return }
            switch signatureResult {
            case .failure(let error):
                completion(.failure(error))
            case .success:
                self.downloadFile(from: release.zipURL, to: archive, progress: progress) { archiveResult in
                    switch archiveResult {
                    case .failure(let error):
                        completion(.failure(error))
                    case .success:
                        DispatchQueue.global(qos: .utility).async {
                            do {
                                _ = try Self.readManifest(signature)
                                DispatchQueue.main.async { completion(.success(archive)) }
                            } catch {
                                DispatchQueue.main.async { completion(.failure(error)) }
                            }
                        }
                    }
                }
            }
        }
    }

    private static func readManifest(_ file: URL) throws -> ReleaseSigning.Manifest {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else {
            throw ReleaseSigning.SignatureError.malformed
        }
        return try ReleaseSigning.verify(manifestText: text)
    }

    private func downloadFile(from url: URL, to destination: URL, progress: @escaping (Double) -> Void,
                              completion: @escaping (Result<URL, Error>) -> Void) {
        let delegate = DownloadDelegate(
            destination: destination,
            progress: { fraction in DispatchQueue.main.async { progress(fraction) } }
        ) { result in
            DispatchQueue.main.async { completion(result) }
        }
        let session = URLSession(configuration: Self.makeConfiguration(), delegate: delegate, delegateQueue: nil)
        session.downloadTask(with: url).resume()
    }

    private static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        configuration.httpAdditionalHeaders = ["User-Agent": "Espresso/\(BuildInfo.version)"]
        return configuration
    }

    // MARK: - Установка

    /// Устанавливает скачанный архив: проверяет по манифесту, распаковывает из того же
    /// дескриптора, проверяет бандл и заменяет им приложение. Перезапуском занимается
    /// completeRelaunch. completion — на главной очереди.
    func install(_ release: Release, archive: URL, into destination: URL? = nil,
                 completion: @escaping (Result<Void, Error>) -> Void) {
        let installed = destination ?? installedBundleURL
        let signature = stagingDirectory.appendingPathComponent("Espresso-\(release.version).sig")
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                guard let self else { throw UpdateError.unexpectedResponse("Внутренняя ошибка апдейтера.") }
                try self.installSync(release, archive: archive, signature: signature, into: installed)
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
                return
            }
            DispatchQueue.main.async { completion(.success(())) }
        }
    }

    private func installSync(_ release: Release, archive: URL, signature: URL, into installed: URL) throws {
        let manifest = try Self.readManifest(signature)

        // 1. Архив — тот, что назван в подписи. Один дескриптор на хеш и распаковку.
        let descriptor = try Self.openRegularFile(archive)
        defer { close(descriptor) }
        guard try Digest.sha256Hex(fileDescriptor: descriptor) == manifest.archiveSHA256 else {
            throw UpdateError.wrongBundle("Контрольная сумма архива не совпала с подписанной — загрузка повреждена.")
        }

        // 2. Распаковка из того же дескриптора.
        let extracted = stagingDirectory.appendingPathComponent("extracted", isDirectory: true)
        try? FileManager.default.removeItem(at: extracted)
        let bundle = try Self.extractArchive(fileDescriptor: descriptor, to: extracted)
        try Self.rejectSymlinks(in: bundle)
        try Self.validate(bundle, manifest: manifest, expectedVersion: release.version)

        // 3. Замена и повторная проверка уже на месте: между проверкой и переносом
        //    содержимое пути могло измениться.
        let displaced = try replace(installed, with: bundle)
        do {
            try Self.validate(installed, manifest: manifest, expectedVersion: release.version)
        } catch {
            _ = try? replace(installed, with: displaced) // вернуть старый бандл
            throw error
        }
        displacedBundleURL = displaced
    }

    /// Открывает файл один раз и не следует симлинку: дальнейшие хеш и распаковка читают
    /// один и тот же inode.
    private static func openRegularFile(_ file: URL) throws -> Int32 {
        let descriptor = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else {
            throw UpdateError.system("Не открыть архив обновления: \(String(cString: strerror(errno)))")
        }
        var information = stat()
        guard fstat(descriptor, &information) == 0, (information.st_mode & S_IFMT) == S_IFREG else {
            close(descriptor)
            throw UpdateError.archiveNotRegularFile
        }
        return descriptor
    }

    /// Распаковывает архив из уже открытого дескриптора и возвращает путь к Espresso.app.
    private static func extractArchive(fileDescriptor descriptor: Int32, to directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        lseek(descriptor, 0, SEEK_SET)
        // Архив собран с --keepParent: Espresso-<версия>/Espresso.app.
        _ = try runTool("/usr/bin/ditto", ["-x", "-k", "/dev/fd/0", directory.path], standardInput: descriptor)
        let fileManager = FileManager.default
        let direct = directory.appendingPathComponent("Espresso.app", isDirectory: true)
        let nested = ((try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .map { $0.appendingPathComponent("Espresso.app", isDirectory: true) }
        guard let bundle = ([direct] + nested).first(where: { fileManager.fileExists(atPath: $0.path) }) else {
            throw UpdateError.bundleNotFound
        }
        return bundle
    }

    /// В настоящем Espresso.app симлинков нет; симлинк в распакованном бандле —
    /// способ увести чтение или запись за пределы staging.
    private static func rejectSymlinks(in directory: URL) throws {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey]
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys)) else {
            throw UpdateError.wrongBundle("Не проверить содержимое обновления.")
        }
        for case let url as URL in enumerator {
            if let isLink = try? url.resourceValues(forKeys: keys).isSymbolicLink, isLink {
                throw UpdateError.wrongBundle("В обновлении есть симлинки — не устанавливаю.")
            }
        }
    }

    /// Сведения из Contents/Info.plist, прочитанные прямо из файла. Bundle(url:) для этого
    /// не годится: NSBundle кэширует бандлы по пути, и для собственного бандла приложения
    /// вернул бы plist, загруженный на старте, — то есть уже после замены на новую версию.
    private struct BundleInfo {
        let identifier: String?
        let version: String?
        let minimumSystemVersion: String?
        let executable: URL?

        init(bundle: URL) throws {
            let file = bundle.appendingPathComponent("Contents/Info.plist")
            guard let data = try? Data(contentsOf: file),
                  let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                throw UpdateError.wrongBundle("В бандле нет читаемого Info.plist.")
            }
            identifier = plist["CFBundleIdentifier"] as? String
            version = plist["CFBundleShortVersionString"] as? String
            minimumSystemVersion = plist["LSMinimumSystemVersion"] as? String
            let executableName = (plist["CFBundleExecutable"] as? String) ?? ""
            executable = executableName.isEmpty || executableName.contains("/")
                ? nil
                : bundle.appendingPathComponent("Contents/MacOS/\(executableName)")
        }
    }

    private static func validate(_ bundle: URL, manifest: ReleaseSigning.Manifest, expectedVersion: String) throws {
        let info = try BundleInfo(bundle: bundle)
        guard info.identifier == BuildInfo.bundleIdentifier else {
            throw UpdateError.wrongBundle("Это не Espresso: идентификатор бандла не совпадает.")
        }
        guard let version = info.version, version == expectedVersion else {
            throw UpdateError.wrongBundle("Версия в бандле не совпадает с релизом \(expectedVersion).")
        }
        guard let executable = info.executable,
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw UpdateError.wrongBundle("В бандле нет исполняемого файла.")
        }

        // Обновление должно запускаться на этой системе и на этом Mac.
        let system = ProcessInfo.processInfo.operatingSystemVersion
        if let minimum = info.minimumSystemVersion,
           let required = BuildInfo.versionComponents(minimum),
           BuildInfo.compareVersions([system.majorVersion, system.minorVersion, system.patchVersion], required) < 0 {
            throw UpdateError.wrongBundle("Обновление требует macOS \(minimum) или новее.")
        }
        #if arch(arm64)
        let hostArchitecture = "arm64"
        #elseif arch(x86_64)
        let hostArchitecture = "x86_64"
        #else
        let hostArchitecture = ""
        #endif
        let architectures = (try runTool("/usr/bin/lipo", ["-archs", executable.path]))
            .split(whereSeparator: \.isWhitespace).map { $0.lowercased() }
        guard architectures.contains(hostArchitecture) else {
            throw UpdateError.wrongBundle(
                "В обновлении нет сборки для этого Mac (архитектуры: \(architectures.joined(separator: " "))) — "
                + "соберите Espresso из исходников."
            )
        }

        // Принимается только бандл, запечатанный codesign: подмена любого файла, включая
        // помощника, ломает проверку. А равенство cdhash значению из подписи доказывает
        // подлинность самого кода.
        _ = try runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", bundle.path])
        guard try Digest.codeHash(of: executable) == manifest.codeHash else {
            throw UpdateError.wrongBundle("Код в обновлении не совпадает с подписанным автором.")
        }
    }

    /// Меняет местами установленное приложение и новое: обычно одним атомарным rename(2),
    /// без промежутка, когда приложения нет на месте. Возвращает путь, по которому
    /// оказался старый бандл.
    private func replace(_ installed: URL, with newBundle: URL) throws -> URL {
        if renamex_np(installed.path, newBundle.path, UInt32(RENAME_SWAP)) == 0 {
            return newBundle
        }
        // Не вышло (например, разные тома) — двумя переносами с откатом.
        let fileManager = FileManager.default
        let displaced = stagingDirectory.appendingPathComponent("Espresso-old.app", isDirectory: true)
        try? fileManager.removeItem(at: displaced)
        try fileManager.moveItem(at: installed, to: displaced)
        do {
            try fileManager.moveItem(at: newBundle, to: installed)
        } catch {
            do {
                try fileManager.moveItem(at: displaced, to: installed)
            } catch {
                throw UpdateError.wrongBundle(
                    "Не удалось ни заменить приложение, ни вернуть старое. Старая копия: \(displaced.path)"
                )
            }
            throw error
        }
        return displaced
    }

    /// Вызывается в конце завершения перед выходом: удаляет старый бандл (пока процесс
    /// жив, защита считает его «своим») и оставляет помощника, который после нашего
    /// выхода откроет новую версию и приберёт staging.
    func completeRelaunch() {
        if let displaced = displacedBundleURL {
            try? FileManager.default.removeItem(at: displaced)
        }
        // LaunchServices убирает запись о «работающем» приложении не сразу после смерти
        // процесса. Если открыть приложение в этот промежуток, open найдёт уже
        // завершающееся приложение, попробует его активировать и упадёт с -600 — так
        // после обновления до 1.7 Espresso не перезапустился. Поэтому помощник выжидает,
        // запускает именно новую копию (-n), убеждается по процессу, что она появилась,
        // и только после нескольких неудач уведомляет. Команды — по абсолютным путям:
        // помощник наследует окружение процесса.
        let script = #"""
        while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done
        /bin/sleep 0.5
        n=0
        until /usr/bin/open -n "$2" 2>/dev/null; do n=$((n + 1)); [ "$n" -lt 3 ] || break; /bin/sleep 1; done
        w=0
        while [ "$n" -lt 3 ] && [ "$w" -lt 15 ] && ! /usr/bin/pgrep -x "$4" >/dev/null 2>&1; do /bin/sleep 0.2; w=$((w + 1)); done
        if [ "$n" -ge 3 ] || [ "$w" -ge 15 ]; then /usr/bin/osascript -e 'display notification "Не удалось перезапустить Espresso — откройте его вручную." with title "Espresso"'; fi
        /bin/rm -rf "$3"
        """#
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", script, "sh",
                            String(ProcessInfo.processInfo.processIdentifier),
                            installedBundleURL.path, stagingDirectory.path,
                            ProcessInfo.processInfo.processName]
        helper.standardInput = FileHandle.nullDevice
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        do {
            try helper.run()
        } catch {
            NSLog("Espresso: не удалось запустить помощника перезапуска — %@", error.localizedDescription)
        }
    }

    @discardableResult
    private static func runTool(_ launchPath: String, _ arguments: [String],
                                standardInput descriptor: Int32? = nil) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = arguments
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        // Архив читается из дескриптора: ребёнок получает его как stdin (/dev/fd/0).
        if let descriptor {
            process.standardInput = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        }
        try process.run()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errorOutput = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateError.toolFailed(
                tool: (launchPath as NSString).lastPathComponent,
                output: String(data: errorOutput, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            )
        }
        return String(data: output, encoding: .utf8) ?? ""
    }
}

// MARK: - Загрузка файла с прогрессом

/// URLSession держит делегата до завершения задачи и отпускает после инвалидации сессии —
/// хранить ссылку в приложении не нужно.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let destination: URL
    private let progressHandler: (Double) -> Void
    private let completion: (Result<URL, Error>) -> Void
    private var downloadedURL: URL?
    private var moveError: Error?

    init(destination: URL, progress: @escaping (Double) -> Void,
         completion: @escaping (Result<URL, Error>) -> Void) {
        self.destination = destination
        self.progressHandler = progress
        self.completion = completion
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        progressHandler(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        // Временный файл удаляется после возврата — сразу переносим в staging.
        do {
            let fileManager = FileManager.default
            try? fileManager.removeItem(at: destination)
            try fileManager.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.moveItem(at: location, to: destination)
            downloadedURL = destination
        } catch {
            moveError = error
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        let result: Result<URL, Error>
        if let error {
            result = .failure(error)
        } else if let moveError {
            result = .failure(moveError)
        } else if let status = (task.response as? HTTPURLResponse)?.statusCode, !(200..<300).contains(status) {
            result = .failure(Updater.UpdateError.badResponse(status: status))
        } else if let downloadedURL {
            result = .success(downloadedURL)
        } else {
            result = .failure(URLError(.cannotOpenFile))
        }
        completion(result)
    }
}

// MARK: - Панель прогресса

/// Плавающая панель с индикатором: ход загрузки и установки обновления.
final class UpdateProgressPanel: NSPanel {
    private let label = NSTextField(labelWithString: "")
    private let indicator = NSProgressIndicator()
    private var indeterminate = true

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 320, height: 96),
                   styleMask: [.titled], backing: .buffered, defer: false)
        title = "Обновление Espresso"
        isFloatingPanel = true
        level = .floating
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow

        label.frame = NSRect(x: 20, y: 56, width: 280, height: 18)
        label.alignment = .center
        label.lineBreakMode = .byTruncatingTail
        indicator.frame = NSRect(x: 20, y: 24, width: 280, height: 20)
        indicator.minValue = 0
        indicator.maxValue = 1
        contentView?.addSubview(label)
        contentView?.addSubview(indicator)
        center()
    }

    func present(text: String) {
        label.stringValue = text
        indicator.isIndeterminate = true
        indicator.startAnimation(nil)
        indeterminate = true
        NSApp.comeToFront()
        makeKeyAndOrderFront(nil)
    }

    /// fraction = nil — ход неопределённый (бегущая полоса).
    func update(text: String, fraction: Double?) {
        label.stringValue = text
        if let fraction {
            if indeterminate {
                indicator.stopAnimation(nil)
                indicator.isIndeterminate = false
                indeterminate = false
            }
            indicator.doubleValue = fraction
        } else if !indeterminate {
            indicator.isIndeterminate = true
            indicator.startAnimation(nil)
            indeterminate = true
        }
    }
}
