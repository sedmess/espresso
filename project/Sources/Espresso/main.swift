import AppKit
import IOKit.pwr_mgt
import IOKit.ps

// MARK: - Режим работы

private enum ActiveMode: Equatable {
    case indefinite
    case timed(minutes: Int, deadline: Date)
    /// «Не засыпать, пока активен»: не давать маку уснуть, пока пользователь
    /// активен; после N минут бездействия сон разрешается, после пробуждения
    /// защита включается снова.
    case whileActive(minutes: Int)
}

// MARK: - Настройки (UserDefaults)

private enum Settings {
    static let batteryThresholdKey = "batteryThresholdPercent"       // Int, 0 = никогда
    static let lastModeKindKey = "lastModeKind"                      // indefinite | timed | transit (внутренние коды; transit = «пока активен»)
    static let lastModeMinutesKey = "lastModeMinutes"
    static let activeModeKey = "activeMode"                          // восстанавливается после сбоя
    static let legacyLastDurationKey = "lastDurationMinutes"         // старый формат (миграция)
    static let displayIdleKey = "displayIdleSleepEnabled"            // Bool
    static let displayLidKey = "displaySleepOnLidCloseEnabled"       // Bool

    static let defaultBatteryThreshold = 15

    static var batteryThreshold: Int {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: batteryThresholdKey) != nil else { return defaultBatteryThreshold }
        return max(0, min(100, defaults.integer(forKey: batteryThresholdKey)))
    }

    static var lastModeKind: String {
        let defaults = UserDefaults.standard
        if let kind = defaults.string(forKey: lastModeKindKey) { return kind }
        // миграция со старой настройки «длительность для ⌘E»
        return defaults.integer(forKey: legacyLastDurationKey) > 0 ? "timed" : "indefinite"
    }

    static var lastModeMinutes: Int {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: lastModeMinutesKey) != nil {
            return max(0, defaults.integer(forKey: lastModeMinutesKey))
        }
        return max(0, defaults.integer(forKey: legacyLastDurationKey))
    }

    static var displayIdleSleepEnabled: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: displayIdleKey) != nil else { return true }
        return defaults.bool(forKey: displayIdleKey)
    }

    static var displaySleepOnLidCloseEnabled: Bool {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: displayLidKey) != nil else { return true }
        return defaults.bool(forKey: displayLidKey)
    }

    /// Интервал «пока активен» при закрытой крышке:
    /// -1 = как при открытой, 0 = разрешить сон сразу, >0 = минуты.
    static let lidIdleMinutesKey = "whileActiveLidIdleMinutes"

    static var lidIdleMinutes: Int {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: lidIdleMinutesKey) != nil else { return -1 }
        return defaults.integer(forKey: lidIdleMinutesKey)
    }

    static func rememberLastMode(kind: String, minutes: Int) {
        UserDefaults.standard.set(kind, forKey: lastModeKindKey)
        UserDefaults.standard.set(minutes, forKey: lastModeMinutesKey)
    }
}

// MARK: - AppDelegate

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var assertionID: IOPMAssertionID = 0
    private var assertionActive = false
    private var pmsetProtected = false
    private var busy = false
    private var transitioning = false

    private let stateMenuItem = NSMenuItem()
    private let toggleMenuItem = NSMenuItem()
    private let durationMenuItem = NSMenuItem()
    private let whileActiveMenuItem = NSMenuItem()
    private let lidIdleMenuItem = NSMenuItem()
    private let thresholdMenuItem = NSMenuItem()
    private let displayIdleMenuItem = NSMenuItem()
    private let displayLidMenuItem = NSMenuItem()
    private let versionMenuItem = NSMenuItem()
    private let updateMenuItem = NSMenuItem()

    // Обновления
    private static let updateCheckTitle = "Проверить обновления…"
    private var updateMenuTitle = AppDelegate.updateCheckTitle
    private var updateInFlight = false
    /// Выход ради перезапуска после обновления: режим сохраняем, новая версия его восстановит.
    private var relaunchingForUpdate = false
    private var progressPanel: UpdateProgressPanel?
    /// Ожидание конца смены режима, затянувшейся на момент выхода.
    private var terminationTimer: Timer?

    private var cachedActiveIcon: NSImage?
    private var cachedInactiveIcon: NSImage?

    private var mode: ActiveMode?

    // Причина последнего авто-выключения / сообщение
    private enum AutoOffReason {
        case timerExpired
        case lowBattery(Int)

        var text: String {
            switch self {
            case .timerExpired: return "время истекло"
            case .lowBattery(let level): return "заряд батареи \(level)%"
            }
        }
    }
    private var lastAutoOff: AutoOffReason?
    private var notice: String?

    // Батарея
    private final class BatteryBox { var handler: () -> Void = {} }
    private var powerRunLoopSource: CFRunLoopSource?
    private var batteryPercent: Int?
    private var onACPower = false

    // Управление сном дисплея
    private var countdownTimer: Timer?
    private var displayTimer: Timer?
    private var lastClamshellClosed: Bool?
    private var clamshellClosedAt: Date?
    private var forcedDisplaySleep = false
    private var lastForceAttempt: Date?
    /// Крышка закрыта при активном внешнем дисплее — гашение экранов отложено:
    /// пользователь работает за монитором. Перепроверяется каждый тик.
    private var lidDisplaySleepDeferred = false
    private var cachedDisplaySleepMinutes: (battery: Int?, ac: Int?) = (nil, nil)

    private static let displayPollInterval: TimeInterval = 2
    private static let clamshellSettleInterval: TimeInterval = 3
    private static let forceRetryInterval: TimeInterval = 10

    private var workspaceObservers: [NSObjectProtocol] = []

    private static let installedHelperURL = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/dev.serge.espresso.helper")

    /// Протокол помощника, нужный этому приложению. 1 — исходный: `--disablesleep 0|1`.
    /// Поднимать вместе с helperProtocolVersion в Sources/EspressoHelper/main.swift и только
    /// когда меняется сам протокол: пересборка помощника с тем же протоколом не должна
    // требовать у пользователя пароль.
    private static let requiredHelperProtocol = 1

    private static let durationOptions: [(title: String, minutes: Int)] = [
        ("10 минут", 10),
        ("30 минут", 30),
        ("1 час", 60),
        ("2 часа", 120),
        ("5 часов", 300),
        ("Бессрочно", 0),
    ]

    private static let whileActiveOptions: [(title: String, minutes: Int)] = [
        ("15 минут бездействия", 15),
        ("30 минут бездействия", 30),
        ("1 час бездействия", 60),
        ("2 часа бездействия", 120),
    ]

    private static let thresholdOptions: [(title: String, percent: Int)] = [
        ("Никогда", 0),
        ("5%", 5),
        ("10%", 10),
        ("15%", 15),
        ("20%", 20),
        ("30%", 30),
    ]

    private static let lidIdleOptions: [(title: String, minutes: Int)] = [
        ("Как при открытой", -1),
        ("Разрешить сон сразу", 0),
        ("5 минут", 5),
        ("10 минут", 10),
        ("30 минут", 30),
    ]

    // MARK: - Жизненный цикл

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.count >= 3, args[1] == "--dump-icon" {
            dumpIcons(to: args[2])
            exit(0)
        }
        // --feed <url>: лента обновлений для стенда (подпись автора обязательна и на ней).
        if let index = args.firstIndex(of: "--feed"), index + 1 < args.count,
           !Updater.shared.setFeed(args[index + 1]) {
            NSLog("Espresso: --feed — ожидался адрес http(s):// или file://")
        }

        cachedActiveIcon = activeIconImage()
        cachedInactiveIcon = inactiveIconImage()

        let menu = makeMenu()

        // Диагностические запуски заканчиваются здесь: без иконки в меню-баре,
        // до блокировки на второй экземпляр, мониторинга и восстановления режима.
        if args.contains("--dump-menu") {
            refreshMenuStates()
            updateStateText()
            dumpMenu(menu)
            exit(0)
        }
        if args.contains("--check-update") {
            checkUpdateFromCommandLine()
            return
        }

        // Второй экземпляр не запускаем — до всего, что трогает настройки сна.
        guard acquireSingleInstanceLock() else {
            NSLog("Espresso: уже запущен другой экземпляр — этот завершается")
            if args.contains("--self-update") {
                Self.writeToStandardError("Espresso уже запущен — обновление не запущено.")
                exit(2)
            }
            let alert = NSAlert()
            alert.messageText = "Espresso уже запущен"
            alert.informativeText = "Второй экземпляр не запускаю: он конфликтовал бы с первым за настройки сна."
            alert.addButton(withTitle: "OK")
            present(alert) { _ in exit(2) }
            return
        }
        // --self-update: проверить и поставить обновление без иконки, диалогов и
        // восстановления режима, затем завершиться с кодом.
        if args.contains("--self-update") {
            startHeadlessUpdate()
            return
        }

        migrateStatusItemAutosavePosition()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        // Позиция, выставленная ⌘-перетаскиванием, сохраняется по autosaveName
        // и восстанавливается при следующих запусках.
        statusItem.autosaveName = "EspressoItem"
        statusItem.menu = menu

        registerSleepWakeNotifications()
        startBatteryMonitoring()
        ActivityLog.shared.start()
        adoptPersistedState()

        updateUI()
    }

    // MARK: - Диагностика

    /// `--dump-menu`: печатает структуру меню и текущие отметки (проверка без экрана).
    private func dumpMenu(_ menu: NSMenu) {
        func dump(_ menu: NSMenu, indent: String) {
            for item in menu.items {
                var line = item.isSeparatorItem ? "—" : item.title
                if item.state == .on { line += "  ✓" }
                if item.isHidden { line += "  [hidden]" }
                if !item.isEnabled { line += "  [disabled]" }
                print(indent + line)
                if let submenu = item.submenu {
                    dump(submenu, indent: indent + "    ")
                }
            }
        }
        dump(menu, indent: "")
    }

    // MARK: - Один экземпляр

    /// Второй экземпляр стал бы вторым управляющим `disablesleep`: у одного включён режим,
    /// а другой при выходе его откатит. Блокировка на файле атомарна и снимается ядром
    /// при смерти процесса — «залипшего» состояния не бывает.
    private static let instanceLockPath: String = {
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(BuildInfo.bundleIdentifier, isDirectory: true).path
        return directory + "/instance.lock"
    }()
    /// Дескриптор держим до выхода; O_CLOEXEC — чтобы дети (pmset, помощник перезапуска)
    /// не унаследовали блокировку.
    private var instanceLockDescriptor: Int32 = -1

    /// false — уже запущен другой экземпляр. Если проверка сама недоступна — true:
    /// не лишать приложение запуска из-за файла блокировки.
    private func acquireSingleInstanceLock() -> Bool {
        let path = Self.instanceLockPath
        try? FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            NSLog("Espresso: не открыть файл блокировки (%s) — запускаюсь без защиты от повторного запуска",
                  strerror(errno))
            return true
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if errno == EWOULDBLOCK {
                close(descriptor)
                return false
            }
            NSLog("Espresso: flock не удался (%s) — запускаюсь без защиты от повторного запуска",
                  strerror(errno))
            close(descriptor)
            return true
        }
        instanceLockDescriptor = descriptor
        return true
    }

    // MARK: - Диалоги

    /// Модальный алерт. Приложение — accessory, поэтому перед показом выводим его
    /// на передний план. Модалку запускаем из колбэка run loop, а не из блока главной
    /// очереди: пока блок не вернулся, очередь не обслуживается — стояли бы обработчики
    /// сна/пробуждения и завершения смены режима.
    private func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        let timer = Timer(timeInterval: 0, repeats: false) { _ in
            NSApp.comeToFront()
            completion(alert.runModal())
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Смена режима ещё идёт (например, не закрыт запрос пароля на установку
        // помощника): решать «откатывать ли disablesleep» по устаревшему pmsetProtected
        // нельзя — вышли бы, а поздний pmset -a disablesleep 1 остался бы без приложения.
        guard !busy, !transitioning else {
            if terminationTimer == nil {
                let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                    guard let self, !self.busy, !self.transitioning else { return }
                    self.terminationTimer?.invalidate()
                    self.terminationTimer = nil
                    self.finishTermination()
                    NSApp.reply(toApplicationShouldTerminate: true)
                }
                RunLoop.main.add(timer, forMode: .common)
                terminationTimer = timer
            }
            return .terminateLater
        }
        finishTermination()
        return .terminateNow
    }

    private func finishTermination() {
        // Обычный выход — всё выключаем и ничего не восстанавливаем при следующем запуске.
        // Перезапуск после обновления — режим сохраняем: новая версия его восстановит.
        if !relaunchingForUpdate {
            Self.persistActiveMode(nil)
        }
        stopCountdown()
        stopDisplayWatch()
        releaseAssertion()
        if pmsetProtected {
            if Self.isHelperInstalled() {
                _ = Self.runHelperSync("0")
            } else {
                Self.runPrivilegedSync("/usr/bin/pmset -a disablesleep 0")
            }
        }
        if instanceLockDescriptor >= 0 {
            flock(instanceLockDescriptor, LOCK_UN)
            close(instanceLockDescriptor)
            instanceLockDescriptor = -1
        }
        if relaunchingForUpdate {
            Updater.shared.completeRelaunch()
        }
    }

    // MARK: - Позиция иконки в меню-баре

    /// Переносит сохранённую ⌘-перетаскиванием позицию со старого автоматического
    /// имени статус-итема (Item-0) на явный autosaveName, чтобы при переходе
    /// на autosaveName не терять привычную расстановку иконок.
    private func migrateStatusItemAutosavePosition() {
        let defaults = UserDefaults.standard
        let oldKey = "NSStatusItem Preferred Position Item-0"
        let newKey = "NSStatusItem Preferred Position EspressoItem"
        guard defaults.object(forKey: newKey) == nil,
              defaults.object(forKey: oldKey) != nil else { return }
        defaults.set(defaults.object(forKey: oldKey)!, forKey: newKey)
    }

    // MARK: - Меню

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self

        stateMenuItem.isEnabled = false
        menu.addItem(stateMenuItem)
        menu.addItem(.separator())

        toggleMenuItem.action = #selector(toggle(_:))
        toggleMenuItem.target = self
        toggleMenuItem.keyEquivalent = "e"
        menu.addItem(toggleMenuItem)

        durationMenuItem.title = "Включить на…"
        durationMenuItem.submenu = makeDurationSubmenu()
        menu.addItem(durationMenuItem)

        whileActiveMenuItem.title = "Не засыпать, пока активен…"
        whileActiveMenuItem.submenu = makeWhileActiveSubmenu()
        menu.addItem(whileActiveMenuItem)

        lidIdleMenuItem.title = "При закрытой крышке…"
        lidIdleMenuItem.submenu = makeLidIdleSubmenu()
        menu.addItem(lidIdleMenuItem)
        menu.addItem(.separator())

        thresholdMenuItem.title = "Автовыключение при заряде"
        thresholdMenuItem.submenu = makeThresholdSubmenu()
        menu.addItem(thresholdMenuItem)

        displayIdleMenuItem.title = "Гасить экран по таймеру системы"
        displayIdleMenuItem.action = #selector(toggleDisplayIdleSetting(_:))
        displayIdleMenuItem.target = self
        menu.addItem(displayIdleMenuItem)

        displayLidMenuItem.title = "Гасить экран при закрытии крышки"
        displayLidMenuItem.action = #selector(toggleDisplayLidSetting(_:))
        displayLidMenuItem.target = self
        menu.addItem(displayLidMenuItem)
        menu.addItem(.separator())

        let chartItem = NSMenuItem(title: "График активности…", action: #selector(openChart(_:)), keyEquivalent: "")
        chartItem.target = self
        menu.addItem(chartItem)
        menu.addItem(.separator())

        updateMenuItem.title = Self.updateCheckTitle
        updateMenuItem.action = #selector(checkForUpdates(_:))
        updateMenuItem.target = self
        menu.addItem(updateMenuItem)

        // Релизная сборка — «Espresso 1.6», из коммита или с правками — «Espresso 1.6 (a1b2c3d-dirty)».
        versionMenuItem.title = BuildInfo.displayString
        versionMenuItem.isEnabled = false
        menu.addItem(versionMenuItem)
        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Выход", action: #selector(quit(_:)), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        return menu
    }

    private func makeDurationSubmenu() -> NSMenu {
        let submenu = NSMenu()
        for option in Self.durationOptions {
            let item = NSMenuItem(
                title: option.title,
                action: #selector(startWithDuration(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = option.minutes
            submenu.addItem(item)
        }
        return submenu
    }

    private func makeWhileActiveSubmenu() -> NSMenu {
        let submenu = NSMenu()
        for option in Self.whileActiveOptions {
            let item = NSMenuItem(
                title: option.title,
                action: #selector(startWhileActive(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = option.minutes
            submenu.addItem(item)
        }
        return submenu
    }

    private func makeLidIdleSubmenu() -> NSMenu {
        let submenu = NSMenu()
        for option in Self.lidIdleOptions {
            let item = NSMenuItem(
                title: option.title,
                action: #selector(pickLidIdle(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = option.minutes
            submenu.addItem(item)
        }
        return submenu
    }

    private func makeThresholdSubmenu() -> NSMenu {
        let submenu = NSMenu()
        for option in Self.thresholdOptions {
            let item = NSMenuItem(
                title: option.title,
                action: #selector(pickThreshold(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.tag = option.percent
            submenu.addItem(item)
        }
        return submenu
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateUI()
    }

    // MARK: - Actions

    @objc private func toggle(_ sender: Any?) {
        guard !busy, !transitioning else { return }
        if mode != nil {
            disable()
        } else {
            enable(mode: makeLastMode())
        }
    }

    @objc private func startWithDuration(_ sender: NSMenuItem) {
        guard !busy, !transitioning else { return }
        let minutes = sender.tag
        enable(mode: .timed(
            minutes: minutes,
            deadline: Date().addingTimeInterval(TimeInterval(minutes) * 60)
        ))
    }

    @objc private func startWhileActive(_ sender: NSMenuItem) {
        guard !busy, !transitioning else { return }
        enable(mode: .whileActive(minutes: sender.tag))
    }

    @objc private func pickLidIdle(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: Settings.lidIdleMinutesKey)
        refreshMenuStates()
        updateStateText()
    }

    @objc private func pickThreshold(_ sender: NSMenuItem) {
        UserDefaults.standard.set(sender.tag, forKey: Settings.batteryThresholdKey)
        refreshMenuStates()
        updateStateText()
        checkBatteryAutoOff()
    }

    @objc private func toggleDisplayIdleSetting(_ sender: NSMenuItem) {
        let enabled = sender.state != .on
        UserDefaults.standard.set(enabled, forKey: Settings.displayIdleKey)
        refreshMenuStates()
    }

    @objc private func toggleDisplayLidSetting(_ sender: NSMenuItem) {
        let enabled = sender.state != .on
        UserDefaults.standard.set(enabled, forKey: Settings.displayLidKey)
        refreshMenuStates()
    }

    @objc private func openChart(_ sender: Any?) {
        ChartWindowController.shared.open()
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        startUpdateCheck()
    }

    // MARK: - Обновления

    private func startUpdateCheck() {
        guard !updateInFlight else { return }
        updateInFlight = true
        updateMenuTitle = "Проверяю обновления…"
        updateUI()

        Updater.shared.fetchLatestRelease { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                NSLog("Espresso: проверка обновлений не удалась — %@", Self.updateErrorText(error))
                self.finishUpdateFlow()
                self.showUpdateAlert("Не удалось проверить обновления", error, release: nil)
            case .success(let release):
                self.finishUpdateFlow()
                guard BuildInfo.isVersion(release.version, newerThan: BuildInfo.version) else {
                    self.showInfo("Обновлений нет", "У вас последняя версия — \(BuildInfo.displayString).")
                    return
                }
                guard release.signatureURL != nil else {
                    self.showUpdateAlert(
                        "Не удалось установить обновление",
                        Updater.UpdateError.unsignedRelease(release.version),
                        release: release
                    )
                    return
                }
                self.confirmInstall(release)
            }
        }
    }

    private func confirmInstall(_ release: Updater.Release) {
        let alert = NSAlert()
        alert.messageText = "Доступна новая версия — Espresso \(release.version)"
        var text = "Установлена версия \(BuildInfo.version). Обновление скачается с GitHub, "
            + "проверяется подписью автора, приложение перезапустится — режим без сна сохранится."
        let notes = Self.plainText(release.notes)
        if !notes.isEmpty {
            text += "\n\n" + Self.truncated(notes, maxLength: 600)
        }
        text += "\n\n" + release.pageURL.absoluteString
        alert.informativeText = text
        alert.addButton(withTitle: "Обновить")
        alert.addButton(withTitle: "Не сейчас")
        present(alert) { [weak self] response in
            if response == .alertFirstButtonReturn {
                self?.installUpdate(release)
            }
        }
    }

    private func installUpdate(_ release: Updater.Release) {
        updateInFlight = true
        updateMenuTitle = "Устанавливаю обновление…"
        updateUI()

        let panel = UpdateProgressPanel()
        progressPanel = panel
        let downloading = "Загружаю Espresso \(release.version)…"
        panel.present(text: downloading)

        Updater.shared.fetch(release, progress: { [weak self] fraction in
            self?.progressPanel?.update(text: downloading, fraction: fraction)
        }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.updateFailed(error, release: release)
            case .success(let archive):
                self.progressPanel?.update(text: "Устанавливаю Espresso \(release.version)…", fraction: nil)
                Updater.shared.install(release, archive: archive) { [weak self] result in
                    guard let self else { return }
                    switch result {
                    case .failure(let error):
                        self.updateFailed(error, release: release)
                    case .success:
                        self.progressPanel?.update(text: "Перезапускаю…", fraction: nil)
                        self.relaunchingForUpdate = true
                        NSApp.terminate(self)
                    }
                }
            }
        }
    }

    private func updateFailed(_ error: Error, release: Updater.Release) {
        NSLog("Espresso: обновление до %@ не удалось — %@", release.version, Self.updateErrorText(error))
        finishUpdateFlow()
        showUpdateAlert("Не удалось установить обновление", error, release: release)
    }

    private func finishUpdateFlow() {
        progressPanel?.close()
        progressPanel = nil
        updateInFlight = false
        updateMenuTitle = Self.updateCheckTitle
        updateUI()
    }

    private func showInfo(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        present(alert) { _ in }
    }

    private func showUpdateAlert(_ title: String, _ error: Error, release: Updater.Release?) {
        let alert = NSAlert()
        alert.messageText = title
        alert.alertStyle = .warning
        var text = Self.updateErrorText(error)
        if let release {
            text += "\n\nМожно скачать вручную:\n" + release.pageURL.absoluteString
        }
        alert.informativeText = text
        alert.addButton(withTitle: "OK")
        if release != nil {
            alert.addButton(withTitle: "Открыть страницу релиза")
        }
        present(alert) { response in
            if response == .alertSecondButtonReturn, let url = release?.pageURL {
                NSWorkspace.shared.open(url)
            }
        }
    }

    // MARK: - Обновления из командной строки

    /// `--check-update`: последний релиз и вердикт «новее ли», без установки; работает
    /// и при запущенном Espresso. Код выхода: 0 — обновлений нет, 10 — есть, 1 — ошибка.
    private func checkUpdateFromCommandLine() {
        Updater.shared.fetchLatestRelease { result in
            switch result {
            case .success(let release):
                let newer = BuildInfo.isVersion(release.version, newerThan: BuildInfo.version)
                print("установлена: \(BuildInfo.version) метка [\(BuildInfo.build)]")
                print("последний релиз: \(release.version) — «\(Self.plainText(release.name))»")
                print("новее установленной: \(newer)")
                print("подписан автором: \(release.signatureURL != nil)")
                print("страница: \(release.pageURL.absoluteString)")
                print("архив: \(release.zipURL.absoluteString)")
                let notes = Self.truncated(Self.plainText(release.notes), maxLength: 200)
                if !notes.isEmpty { print("примечания: \(notes)") }
                if newer && release.signatureURL == nil {
                    Self.writeToStandardError("Релиз \(release.version) новее, но не подписан автором.")
                    exit(1)
                }
                exit(newer ? 10 : 0)
            case .failure(let error):
                Self.writeToStandardError("Не удалось проверить обновления: \(Self.updateErrorText(error))")
                exit(1)
            }
        }
    }

    /// `--self-update`: проверить и поставить обновление без диалогов, иконки и
    /// восстановления режима, затем завершиться. Код выхода: 0 — готово или обновлений
    /// нет, 1 — ошибка, 2 — Espresso уже запущен. Ход — в stderr.
    private func startHeadlessUpdate() {
        Updater.shared.fetchLatestRelease { [weak self] result in
            guard let self else { return }
            switch result {
            case .failure(let error):
                self.headlessFailure("Не удалось проверить обновления", error)
            case .success(let release):
                guard BuildInfo.isVersion(release.version, newerThan: BuildInfo.version) else {
                    Self.writeToStandardError("Установлена последняя версия — \(BuildInfo.version).")
                    exit(0)
                }
                Self.writeToStandardError("Доступна версия \(release.version) — загружаю.")
                Updater.shared.fetch(release, progress: { _ in }) { result in
                    switch result {
                    case .failure(let error):
                        self.headlessFailure("Не удалось загрузить обновление", error)
                    case .success(let archive):
                        Updater.shared.install(release, archive: archive) { result in
                            switch result {
                            case .failure(let error):
                                self.headlessFailure("Не удалось установить обновление", error)
                            case .success:
                                Self.writeToStandardError("Установлено — перезапускаю.")
                                Updater.shared.completeRelaunch()
                                exit(0)
                            }
                        }
                    }
                }
            }
        }
    }

    private func headlessFailure(_ title: String, _ error: Error) {
        let line = "\(title): \(Self.updateErrorText(error))"
        NSLog("Espresso: %@", line)
        Self.writeToStandardError(line)
        exit(1)
    }

    private static func writeToStandardError(_ line: String) {
        FileHandle.standardError.write(Data((line + "\n").utf8))
    }

    /// Текст ошибки для диалога и командной строки: свои сообщения — как есть,
    /// частые сетевые — по-русски, остальное — системная формулировка.
    static func updateErrorText(_ error: Error) -> String {
        if let text = (error as? Updater.UpdateError)?.errorDescription
            ?? (error as? ReleaseSigning.SignatureError)?.errorDescription
            ?? (error as? Digest.DigestError)?.errorDescription {
            return text
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet:
                return "Нет соединения с интернетом."
            case .timedOut:
                return "GitHub не отвечает — слишком долгое ожидание."
            case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .networkConnectionLost, .secureConnectionFailed:
                return "Не удаётся соединиться с GitHub."
            default:
                break
            }
        }
        if error is DecodingError {
            return "GitHub прислал неожиданный ответ."
        }
        return error.localizedDescription
    }

    @objc private func quit(_ sender: Any?) {
        NSApp.terminate(self)
    }

    // MARK: - Включение/выключение режима

    private func makeLastMode() -> ActiveMode {
        let minutes = Settings.lastModeMinutes
        switch Settings.lastModeKind {
        case "timed" where minutes > 0:
            return .timed(
                minutes: minutes,
                deadline: Date().addingTimeInterval(TimeInterval(minutes) * 60)
            )
        case "transit" where minutes > 0:
            return .whileActive(minutes: minutes)
        default:
            return .indefinite
        }
    }

    private func enable(mode newMode: ActiveMode) {
        refreshBatteryState()

        // Не включаем режим, если уже на батарее ниже порога.
        if Settings.batteryThreshold > 0, !onACPower,
           let level = batteryPercent, level <= Settings.batteryThreshold {
            lastAutoOff = nil
            notice = "заряд \(level)% ≤ порог \(Settings.batteryThreshold)% — не включаю"
            updateUI()
            return
        }

        busy = true
        mode = newMode
        sleepAllowedInActiveMode = false
        lastAutoOff = nil
        notice = nil

        switch newMode {
        case .timed(let minutes, _):
            Settings.rememberLastMode(kind: "timed", minutes: minutes)
        case .whileActive(let minutes):
            Settings.rememberLastMode(kind: "transit", minutes: minutes)
        case .indefinite:
            Settings.rememberLastMode(kind: "indefinite", minutes: 0)
        }
        Self.persistActiveMode(newMode)

        updateUI()
        createAssertion()
        startCountdown()
        startDisplayWatch()
        refreshDisplaySleepSettings()

        setDisablesSleep(true) { [weak self] ok in
            guard let self else { return }
            self.pmsetProtected = ok
            self.busy = false
            self.updateUI()
            ActivityLog.shared.recordState(protected: true)
        }
    }

    private func disable(autoOff: AutoOffReason? = nil) {
        busy = true
        mode = nil
        sleepAllowedInActiveMode = false
        Self.persistActiveMode(nil)
        stopCountdown()
        stopDisplayWatch()

        if let autoOff {
            lastAutoOff = autoOff
            notice = nil
            NSSound.beep()
            ActivityLog.shared.recordAutoOff(reason: {
                if case .timerExpired = autoOff { return "timer" }
                return "battery"
            }())
        } else {
            lastAutoOff = nil
        }

        updateUI()
        releaseAssertion()
        setDisablesSleep(false) { [weak self] ok in
            guard let self else { return }
            if ok {
                self.pmsetProtected = false
            } else {
                self.pmsetProtected = self.readPmsetDisablesSleep()
            }
            self.busy = false
            self.updateUI()
            ActivityLog.shared.recordState(protected: false)
        }
    }

    private func setDisablesSleep(_ disabled: Bool, completion: @escaping (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = Self.setDisablesSleepSync(disabled)
            DispatchQueue.main.async { completion(ok) }
        }
    }

    private static func setDisablesSleepSync(_ disabled: Bool) -> Bool {
        let value = disabled ? "1" : "0"
        // Помощник мог устареть по протоколу после обновления приложения — тогда
        // переустанавливаем его (через обычный запрос прав), а не пользуемся старым.
        if isHelperInstalled() && isHelperCurrent() {
            return runHelperSync(value)
        }
        if installHelperSync() {
            return runHelperSync(value)
        }
        return runPrivilegedSync("/usr/bin/pmset -a disablesleep \(value)")
    }

    // MARK: - IOKit assertion

    private func createAssertion() {
        guard !assertionActive else { return }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            "PreventSystemSleep" as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Espresso: режим без сна" as CFString,
            &id
        )
        if result == kIOReturnSuccess {
            assertionID = id
            assertionActive = true
        }
    }

    private func releaseAssertion() {
        guard assertionActive else { return }
        IOPMAssertionRelease(assertionID)
        assertionActive = false
    }

    // MARK: - Таймеры состояния

    private func startCountdown() {
        stopCountdown()
        switch mode {
        case .timed, .whileActive:
            break
        default:
            return
        }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            self?.countdownTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        countdownTimer = timer
    }

    private func stopCountdown() {
        countdownTimer?.invalidate()
        countdownTimer = nil
    }

    private func countdownTick() {
        switch mode {
        case .timed(_, let deadline):
            guard !busy, !transitioning else { return }
            if Date() >= deadline {
                disable(autoOff: .timerExpired)
            } else {
                updateStateText()
            }
        case .whileActive:
            updateStateText()
        default:
            break
        }
    }

    // MARK: - Режим «Не засыпать, пока активен»

    private func tickWhileActive(clamshellClosed: Bool?) {
        guard case .whileActive(let minutes) = mode else { return }
        let idle = IOKitReader.userIdleSeconds()

        if sleepAllowedInActiveMode {
            // Пользователь вернулся без цикла сна/пробуждения —
            // восстанавливаем защиту сразу.
            if idle < 60 {
                reprotectAfterAllowedSleep()
            }
            return
        }

        if idle >= effectiveIdleThreshold(baseMinutes: minutes, clamshellClosed: clamshellClosed).seconds {
            allowSleepWhenIdle()
        }
    }

    /// Порог простоя с учётом крышки: при закрытой может действовать
    /// отдельный интервал («сразу» обрабатывается событием в tickClamshellEvents).
    private func effectiveIdleThreshold(baseMinutes: Int, clamshellClosed: Bool?) -> (seconds: TimeInterval, lidOverride: Bool) {
        if clamshellClosed == true, Settings.lidIdleMinutes > 0 {
            return (Double(Settings.lidIdleMinutes) * 60, true)
        }
        return (Double(baseMinutes) * 60, false)
    }

    private var sleepAllowedInActiveMode = false

    /// Бездействие превысило интервал — разрешаем системный сон
    /// (откатываем disablesleep и отпускаем assertion).
    private func allowSleepWhenIdle() {
        guard case .whileActive = mode, !sleepAllowedInActiveMode, !busy, !transitioning else { return }
        transitioning = true
        sleepAllowedInActiveMode = true
        forcedDisplaySleep = false

        updateUI()
        releaseAssertion()
        setDisablesSleep(false) { [weak self] ok in
            guard let self else { return }
            if ok {
                self.pmsetProtected = false
            } else {
                self.pmsetProtected = self.readPmsetDisablesSleep()
            }
            self.transitioning = false
            self.updateUI()
            ActivityLog.shared.recordState(protected: false)
        }
        NSLog("Espresso: «пока активен» — сон разрешён после бездействия")
    }

    /// Пробуждение или возвращение пользователя — защита снова активна.
    private func reprotectAfterAllowedSleep() {
        guard case .whileActive = mode, sleepAllowedInActiveMode, !busy, !transitioning else { return }
        transitioning = true
        sleepAllowedInActiveMode = false
        forcedDisplaySleep = false
        clamshellClosedAt = nil

        refreshBatteryState()
        if Settings.batteryThreshold > 0, !onACPower,
           let level = batteryPercent, level <= Settings.batteryThreshold {
            // Разбудили на почти пустой батарее — просто выключаем режим.
            transitioning = false
            disable(autoOff: .lowBattery(level))
            return
        }

        updateUI()
        createAssertion()
        setDisablesSleep(true) { [weak self] ok in
            guard let self else { return }
            self.pmsetProtected = ok
            self.transitioning = false
            self.updateUI()
            ActivityLog.shared.recordState(protected: true)
        }
        NSLog("Espresso: «пока активен» — защита восстановлена после пробуждения")
    }

    private func registerSleepWakeNotifications() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWake()
        })
        workspaceObservers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            ActivityLog.shared.recordSystemSleep()
        })
    }

    private func handleWake() {
        ActivityLog.shared.recordSystemWake()
        refreshBatteryState()
        updateStateText()
        if case .whileActive = mode, sleepAllowedInActiveMode {
            reprotectAfterAllowedSleep()
        }
        checkBatteryAutoOff()
    }

    // MARK: - Сохранение/восстановление активного режима

    private static func persistActiveMode(_ mode: ActiveMode?) {
        let defaults = UserDefaults.standard
        guard let mode else {
            defaults.removeObject(forKey: Settings.activeModeKey)
            return
        }
        switch mode {
        case .indefinite:
            defaults.set("indefinite", forKey: Settings.activeModeKey)
        case .timed(let minutes, let deadline):
            defaults.set("timed:\(minutes):\(deadline.timeIntervalSince1970)", forKey: Settings.activeModeKey)
        case .whileActive(let minutes):
            defaults.set("transit:\(minutes)", forKey: Settings.activeModeKey)
        }
    }

    private static func parsePersistedMode() -> ActiveMode? {
        guard let raw = UserDefaults.standard.string(forKey: Settings.activeModeKey) else { return nil }
        let parts = raw.split(separator: ":").map(String.init)
        if raw == "indefinite" { return .indefinite }
        if parts.first == "timed", parts.count >= 2, let minutes = Int(parts[1]), minutes > 0 {
            var deadline = Date(timeIntervalSinceNow: TimeInterval(minutes) * 60)
            if parts.count >= 3, let epoch = Double(parts[2]) {
                deadline = Date(timeIntervalSince1970: epoch)
            }
            return .timed(minutes: minutes, deadline: deadline)
        }
        if parts.first == "transit", parts.count >= 2, let minutes = Int(parts[1]), minutes > 0 {
            return .whileActive(minutes: minutes)
        }
        return nil
    }

    /// Восстановление после сбоя/принудительного завершения:
    /// pmset мог остаться включённым, а режим — сохранённым в настройках.
    private func adoptPersistedState() {
        let pmsetWasOn = readPmsetDisablesSleep()
        guard let persisted = Self.parsePersistedMode() else {
            if pmsetWasOn {
                adopt(mode: .indefinite, pmsetWasOn: pmsetWasOn)
            }
            return
        }

        if case .timed(_, let deadline) = persisted, Date() >= deadline {
            // Пока приложения не было, таймер истёк.
            lastAutoOff = .timerExpired
            Self.persistActiveMode(nil)
            if pmsetWasOn {
                revertPmsetAsynchronously()
            }
            return
        }

        adopt(mode: persisted, pmsetWasOn: pmsetWasOn)
    }

    private func adopt(mode restored: ActiveMode, pmsetWasOn: Bool) {
        refreshBatteryState()

        if Settings.batteryThreshold > 0, !onACPower,
           let level = batteryPercent, level <= Settings.batteryThreshold {
            notice = "заряд \(level)% ≤ порог \(Settings.batteryThreshold)% — режим не восстановлен"
            lastAutoOff = nil
            Self.persistActiveMode(nil)
            if pmsetWasOn {
                revertPmsetAsynchronously()
            }
            updateUI()
            return
        }

        enable(mode: restored)
    }

    private func revertPmsetAsynchronously() {
        busy = true
        pmsetProtected = true
        updateUI()
        setDisablesSleep(false) { [weak self] ok in
            guard let self else { return }
            if ok {
                self.pmsetProtected = false
            } else {
                self.pmsetProtected = self.readPmsetDisablesSleep()
            }
            self.busy = false
            self.updateUI()
        }
    }

    // MARK: - Батарея

    private func startBatteryMonitoring() {
        refreshBatteryState()

        let box = BatteryBox()
        box.handler = { [weak self] in
            self?.powerSourceChanged()
        }
        let context = Unmanaged.passRetained(box).toOpaque()
        let callback: IOPowerSourceCallbackType = { context in
            guard let context else { return }
            let box = Unmanaged<BatteryBox>.fromOpaque(context).takeUnretainedValue()
            box.handler()
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() {
            // .commonModes, а не .defaultMode: иначе события батареи не доставляются,
            // пока открыто меню статус-итема или модальный диалог.
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
            powerRunLoopSource = source
        }
    }

    private func powerSourceChanged() {
        refreshBatteryState()
        refreshDisplaySleepSettings() // displaysleep различается для батареи и сети
        updateStateText()
        checkBatteryAutoOff()
    }

    private func refreshBatteryState() {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            batteryPercent = nil
            onACPower = false
            return
        }

        var percent: Int?
        var hasBattery = false
        var ac = false

        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any] else {
                continue
            }
            // kIOPSACPowerKey не импортируется в Swift, значение — строка "AC Power"
            if let state = description[kIOPSPowerSourceStateKey] as? String, state == "AC Power" {
                ac = true
            }
            if let type = description[kIOPSTypeKey] as? String, type == kIOPSInternalBatteryType,
               let current = description[kIOPSCurrentCapacityKey] as? Int,
               let max = description[kIOPSMaxCapacityKey] as? Int, max > 0 {
                hasBattery = true
                percent = Int((Double(current) / Double(max) * 100).rounded())
            }
        }

        batteryPercent = hasBattery ? percent : nil
        onACPower = ac
    }

    private func checkBatteryAutoOff() {
        guard mode != nil, Settings.batteryThreshold > 0,
              !busy, !transitioning,
              !onACPower, let level = batteryPercent,
              level <= Settings.batteryThreshold else { return }
        disable(autoOff: .lowBattery(level))
    }

    // MARK: - Сон дисплея

    /// disablesleep 1 подавляет idle-конвейер powerd целиком, включая таймер displaysleep
    /// и засыпание дисплея при закрытии крышки. Поэтому следим сами и усыпляем дисплей
    /// через `pmset displaysleepnow` (работает без прав root даже при disablesleep 1).
    private func startDisplayWatch() {
        stopDisplayWatch()
        forcedDisplaySleep = false
        lastForceAttempt = nil
        refreshDisplaySleepSettings()

        let timer = Timer(timeInterval: Self.displayPollInterval, repeats: true) { [weak self] _ in
            self?.displayTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }

    private func stopDisplayWatch() {
        displayTimer?.invalidate()
        displayTimer = nil
        clamshellClosedAt = nil
        lidDisplaySleepDeferred = false
    }

    private func displayTick() {
        guard mode != nil else {
            stopDisplayWatch()
            return
        }

        let clamshellClosed = IOKitReader.clamshellClosedNow()
        tickWhileActive(clamshellClosed: clamshellClosed)
        tickClamshellEvents(closed: clamshellClosed)
        tickDeferredLidDisplaySleep(closed: clamshellClosed)

        // Страховка к уведомлениям питания: авто-выключение по заряду не должно
        // зависеть от того, в каком режиме работает run loop.
        refreshBatteryState()
        checkBatteryAutoOff()

        // Пока защита снята («пока активен» разрешил сон), системные таймеры работают сами.
        guard assertionActive else { return }

        if Settings.displayIdleSleepEnabled {
            tickIdleDisplay()
        }
    }

    /// События закрытия крышки (по переходу, с задержкой на переконфигурацию экранов):
    /// «разрешить сон сразу» для режима «пока активен» и гашение экранов — но только
    /// если нет активного внешнего дисплея (иначе это clamshell-режим: работают за монитором).
    private func tickClamshellEvents(closed: Bool?) {
        guard let closed else { return }

        if closed, lastClamshellClosed == false, clamshellClosedAt == nil {
            clamshellClosedAt = Date() // зафиксировали переход открыто → закрыто
        }
        if !closed {
            clamshellClosedAt = nil
            lidDisplaySleepDeferred = false
        }
        lastClamshellClosed = closed

        // Даём WindowServer пару секунд переконфигурировать экраны после закрытия.
        guard let closedAt = clamshellClosedAt,
              Date().timeIntervalSince(closedAt) >= Self.clamshellSettleInterval else { return }
        clamshellClosedAt = nil

        if Settings.displaySleepOnLidCloseEnabled {
            if Self.hasActiveExternalDisplay() {
                // Крышку закрыли, чтобы работать за монитором (clamshell-режим):
                // усыпление экранов погасило бы и монитор, и сессию заблокировало.
                lidDisplaySleepDeferred = true
                NSLog("Espresso: крышка закрыта при активном внешнем дисплее — экран не гасится")
            } else {
                forceDisplaySleep(reason: "крышка закрыта")
            }
        }
        if Settings.lidIdleMinutes == 0, case .whileActive = mode,
           !sleepAllowedInActiveMode, assertionActive {
            allowSleepWhenIdle()
        }
    }

    /// Крышка закрыта при активном внешнем дисплее: экраны оставляем работать.
    /// Если монитор отключат, пока крышка закрыта, — усыпляем экраны, чтобы мак
    /// не остался разблокированным без единого дисплея.
    private func tickDeferredLidDisplaySleep(closed: Bool?) {
        guard lidDisplaySleepDeferred else { return }
        guard closed == true, Settings.displaySleepOnLidCloseEnabled else {
            lidDisplaySleepDeferred = false
            return
        }
        guard Self.hasActiveExternalDisplay() else {
            lidDisplaySleepDeferred = false
            forceDisplaySleep(reason: "внешний дисплей отключён при закрытой крышке")
            return
        }
    }

    /// Активен ли внешний (не встроенный) дисплей.
    private static func hasActiveExternalDisplay() -> Bool {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        var written: UInt32 = 0
        guard CGGetActiveDisplayList(count, &displays, &written) == .success else { return false }
        return displays.prefix(Int(written)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    private func tickIdleDisplay() {
        let idle = IOKitReader.userIdleSeconds()

        if forcedDisplaySleep {
            if idle < 60 {
                forcedDisplaySleep = false
            }
            return
        }

        guard let minutes = currentDisplaySleepMinutes, minutes > 0 else { return }
        if idle >= Double(minutes) * 60 {
            if let lastForceAttempt, Date().timeIntervalSince(lastForceAttempt) < Self.forceRetryInterval {
                return
            }
            forceDisplaySleep(reason: "таймер displaysleep (\(minutes) мин)")
        }
    }

    private var currentDisplaySleepMinutes: Int? {
        onACPower ? cachedDisplaySleepMinutes.ac : cachedDisplaySleepMinutes.battery
    }

    private func refreshDisplaySleepSettings() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let parsed = Self.parseDisplaySleepSettings()
            DispatchQueue.main.async {
                self?.cachedDisplaySleepMinutes = parsed
            }
        }
    }

    /// Читает пользовательские значения displaysleep для батареи и сети из `pmset -g custom`.
    private static func parseDisplaySleepSettings() -> (battery: Int?, ac: Int?) {
        guard let output = runProcess("/usr/bin/pmset", ["-g", "custom"]) else { return (nil, nil) }

        var battery: Int?
        var ac: Int?
        var section = -1 // -1 = до первого заголовка, 0 = батарея, 1 = сеть

        for rawLine in output.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasSuffix(":") {
                let name = line.dropLast().trimmingCharacters(in: .whitespaces).lowercased()
                if name.hasPrefix("battery power") {
                    section = 0
                } else if name.hasPrefix("ac power") {
                    section = 1
                } else {
                    section = -1
                }
                continue
            }
            guard section >= 0 else { continue }
            let parts = line.split(separator: " ")
            if parts.count >= 2, parts[0] == "displaysleep", let value = Int(parts[1]) {
                if section == 0 { battery = value } else { ac = value }
            }
        }
        return (battery, ac)
    }

    /// Даёт команде диспллею уснуть. Не выполняется, если какое-то приложение
    /// (видео, презентация) держит assertion PreventUserIdleDisplaySleep.
    private func forceDisplaySleep(reason: String) {
        lastForceAttempt = Date()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let allowed = (Self.systemPreventsDisplayIdleSleep() == false)
            let did = allowed && Self.displaySleepNow()
            DispatchQueue.main.async {
                guard let self, did else { return }
                self.forcedDisplaySleep = true
                ActivityLog.shared.recordDisplaySleep()
                NSLog("Espresso: дисплей усыплён — %@", reason)
            }
        }
    }

    private static func displaySleepNow() -> Bool {
        runProcess("/usr/bin/pmset", ["displaysleepnow"]) != nil
    }

    /// nil = не удалось прочитать (тогда дисплей не трогаем).
    private static func systemPreventsDisplayIdleSleep() -> Bool? {
        guard let output = runProcess("/usr/bin/pmset", ["-g", "assertions"]) else { return nil }
        return output.range(
            of: #"(?m)^\s*PreventUserIdleDisplaySleep\s+1\b"#,
            options: .regularExpression
        ) != nil
    }

    // MARK: - Privileged helper

    /// Помощник установлен и им можно пользоваться — в том числе старой версией,
    /// чтобы откатить disablesleep при выходе.
    private static func isHelperInstalled() -> Bool {
        FileManager.default.isExecutableFile(atPath: installedHelperURL.path)
    }

    /// Установленный помощник не старее нужного этому приложению протокола: устаревший
    /// переустанавливается при включении режима (через обычный запрос прав).
    private static func isHelperCurrent() -> Bool {
        let reported = runProcess(installedHelperURL.path, ["--protocol"])?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // Первые выпуски помощника не знают команды --protocol — это и есть протокол 1.
        return (reported.flatMap { Int($0) } ?? 1) >= requiredHelperProtocol
    }

    private static var bundledHelperURL: URL {
        let executable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        return executable.deletingLastPathComponent().appendingPathComponent("EspressoHelper")
    }

    private static func runHelperSync(_ value: String) -> Bool {
        let process = Process()
        process.executableURL = installedHelperURL
        process.arguments = ["--disablesleep", value]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private static func shQuote(_ string: String) -> String {
        "'" + string.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func installHelperSync() -> Bool {
        let source = shQuote(bundledHelperURL.path)
        let destination = shQuote(installedHelperURL.path)
        let command = "mkdir -p /Library/PrivilegedHelperTools && cp -f \(source) \(destination) && chown root:wheel \(destination) && chmod 4755 \(destination)"
        return runPrivilegedSync(command)
    }

    // MARK: - Process helpers

    @discardableResult
    private static func runPrivilegedSync(_ command: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "do shell script \"\(command)\" with administrator privileges"]
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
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

    private func readPmsetDisablesSleep() -> Bool {
        guard let output = Self.runProcess("/usr/bin/pmset", ["-g"]) else { return false }
        // macOS 26 печатает «SleepDisabled 1», старые версии — «disablesleep 1»
        return output.range(
            of: #"(?i)\b(disablesleep|sleepdisabled)\s+1\b"#,
            options: .regularExpression
        ) != nil
    }

    // MARK: - Icons

    private func inactiveIconImage() -> NSImage? {
        let image = NSImage(systemSymbolName: "cup.and.saucer", accessibilityDescription: "Спит")
        image?.isTemplate = true
        return image
    }

    private func activeIconImage() -> NSImage {
        let side: CGFloat = 18
        let pixels = Int(side * 2)
        let image = NSImage(size: NSSize(width: side, height: side))

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixels,
            pixelsHigh: pixels,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .calibratedRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            let fallback = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "Не спит")
            fallback?.isTemplate = true
            return fallback ?? NSImage()
        }
        rep.size = NSSize(width: side, height: side)

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.black.set()

        drawCup(in: NSRect(x: 0, y: 0, width: side, height: 10))
        drawSteam(centerX: side / 2, y0: 10.5, y1: 16.9, amplitude: 1.5, lineWidth: 1.25)
        drawSteam(centerX: side / 2 - 3.1, y0: 11, y1: 15, amplitude: 1.15, lineWidth: 1.25)
        drawSteam(centerX: side / 2 + 3.1, y0: 11, y1: 15, amplitude: 1.15, lineWidth: 1.25)

        NSGraphicsContext.restoreGraphicsState()

        image.addRepresentation(rep)
        image.isTemplate = true
        return image
    }

    private func drawCup(in rect: NSRect) {
        if let cup = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 18, weight: .medium)) {
            let scale = min(rect.width / cup.size.width, rect.height / cup.size.height)
            let width = cup.size.width * scale
            let height = cup.size.height * scale
            cup.draw(in: NSRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: height))
        } else {
            let cup = NSBezierPath(roundedRect: NSRect(x: 5, y: 3, width: 8, height: 6), xRadius: 1, yRadius: 1)
            cup.fill()
            let saucer = NSBezierPath(roundedRect: NSRect(x: 3.5, y: 1, width: 11, height: 1.2), xRadius: 0.6, yRadius: 0.6)
            saucer.fill()
        }
    }

    private func drawSteam(centerX x: CGFloat, y0: CGFloat, y1: CGFloat, amplitude: CGFloat, lineWidth: CGFloat) {
        let path = NSBezierPath()
        path.lineWidth = lineWidth
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        let mid = (y0 + y1) / 2

        path.move(to: NSPoint(x: x, y: y0))
        path.curve(
            to: NSPoint(x: x + amplitude, y: mid),
            controlPoint1: NSPoint(x: x - amplitude, y: y0 + (mid - y0) * 0.4),
            controlPoint2: NSPoint(x: x + amplitude, y: mid - (mid - y0) * 0.4)
        )
        path.curve(
            to: NSPoint(x: x, y: y1),
            controlPoint1: NSPoint(x: x - amplitude, y: mid + (y1 - mid) * 0.4),
            controlPoint2: NSPoint(x: x + amplitude, y: y1 - (y1 - mid) * 0.4)
        )
        path.stroke()
    }

    private func dumpIcons(to path: String) {
        let icons: [String: NSImage] = [
            "on": activeIconImage(),
            "off": inactiveIconImage() ?? NSImage()
        ]
        for (name, image) in icons {
            if let tiff = image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: "\(path)-\(name).png"))
            }
        }
    }

    // MARK: - UI

    private func updateUI() {
        let on = mode != nil

        if on {
            statusItem.button?.image = cachedActiveIcon
            statusItem.button?.title = ""
        } else if let image = cachedInactiveIcon {
            statusItem.button?.image = image
            statusItem.button?.title = ""
        } else {
            statusItem.button?.image = nil
            statusItem.button?.title = "☕"
        }

        updateStateText()

        toggleMenuItem.isEnabled = !busy && !transitioning
        durationMenuItem.isEnabled = !busy && !transitioning
        whileActiveMenuItem.isEnabled = !busy && !transitioning
        thresholdMenuItem.isEnabled = !busy && !transitioning
        updateMenuItem.title = updateMenuTitle
        updateMenuItem.isEnabled = BuildInfo.isAppBundle && !updateInFlight
        durationMenuItem.title = on ? "Переключить на…" : "Включить на…"

        var isWhileActive = false
        if case .whileActive = mode { isWhileActive = true }
        lidIdleMenuItem.isHidden = !isWhileActive
        lidIdleMenuItem.isEnabled = !busy && !transitioning
        refreshMenuStates()
    }

    private func updateStateText() {
        let statusText: String
        if busy || transitioning {
            statusText = "Применение настроек…"
        } else if let mode {
            var parts = ["Не спать: ВКЛ"]
            if !pmsetProtected {
                parts.append("крышка не защищена — нет прав администратора")
            }
            switch mode {
            case .indefinite:
                parts.append("бессрочно")
            case .timed(_, let deadline):
                parts.append("осталось " + remainingString(from: deadline.timeIntervalSinceNow))
            case .whileActive(let minutes):
                if sleepAllowedInActiveMode {
                    parts.append("пока активен · сон разрешён (возобновлю после пробуждения)")
                } else {
                    let threshold = effectiveIdleThreshold(baseMinutes: minutes, clamshellClosed: lastClamshellClosed)
                    let remain = threshold.seconds - IOKitReader.userIdleSeconds()
                    let lidNote = threshold.lidOverride ? " (крышка закрыта)" : ""
                    parts.append("пока активен · сон через \(remainingString(from: remain)) простоя\(lidNote)")
                }
            }
            appendBatteryPart(&parts)
            statusText = parts.joined(separator: " · ")
        } else if let notice {
            statusText = "Не спать: ВЫКЛ · \(notice)"
        } else if let lastAutoOff {
            statusText = "Не спать: ВЫКЛ · авто: \(lastAutoOff.text)"
        } else {
            statusText = "Не спать: ВЫКЛ"
        }

        stateMenuItem.title = statusText
        // До создания иконки (диагностика `--dump-menu`) statusItem ещё nil.
        statusItem?.button?.toolTip = statusText

        if mode != nil {
            toggleMenuItem.title = "Выключить режим без сна"
        } else {
            toggleMenuItem.title = "Включить режим без сна" + lastModeTitleSuffix()
        }
    }

    private func lastModeTitleSuffix() -> String {
        let minutes = Settings.lastModeMinutes
        switch Settings.lastModeKind {
        case "timed" where minutes > 0:
            return " (на \(Self.formatDuration(minutes)))"
        case "transit" where minutes > 0:
            return " (пока активен: \(Self.formatDuration(minutes)))"
        default:
            return " (бессрочно)"
        }
    }

    private func appendBatteryPart(_ parts: inout [String]) {
        guard let level = batteryPercent else { return }
        parts.append(onACPower ? "питание от сети · \(level)%" : "батарея \(level)%")
    }

    private func refreshMenuStates() {
        let threshold = Settings.batteryThreshold
        if let submenu = thresholdMenuItem.submenu {
            for item in submenu.items {
                item.state = item.tag == threshold ? .on : .off
            }
        }
        let lidMinutes = Settings.lidIdleMinutes
        if let submenu = lidIdleMenuItem.submenu {
            for item in submenu.items {
                item.state = item.tag == lidMinutes ? .on : .off
            }
        }
        displayIdleMenuItem.state = Settings.displayIdleSleepEnabled ? .on : .off
        displayLidMenuItem.state = Settings.displaySleepOnLidCloseEnabled ? .on : .off
    }

    // MARK: - Форматирование

    private static func formatDuration(_ minutes: Int) -> String {
        if minutes <= 0 { return "бессрочно" }
        if minutes < 60 {
            return "\(minutes) " + russianPlural(minutes, ["минуту", "минуты", "минут"])
        }
        let hours = minutes / 60
        let rest = minutes % 60
        var text = "\(hours) " + russianPlural(hours, ["час", "часа", "часов"])
        if rest > 0 {
            text += " \(rest) " + russianPlural(rest, ["минуту", "минуты", "минут"])
        }
        return text
    }

    private static func russianPlural(_ number: Int, _ forms: [String]) -> String {
        let lastDigit = number % 10
        let lastTwo = number % 100
        if lastDigit == 1, lastTwo != 11 { return forms[0] }
        if (2...4).contains(lastDigit), !(12...14).contains(lastTwo) { return forms[1] }
        return forms[2]
    }

    private func remainingString(from interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval.rounded()))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let secs = seconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%02d:%02d", minutes, secs)
    }

    /// Из примечаний релиза — простой текст для диалога и терминала: без разметки
    /// Markdown и управляющих символов.
    static func plainText(_ markdown: String) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in markdown.unicodeScalars {
            if scalar.value == 0x0A || scalar.properties.generalCategory != .control {
                scalars.append(scalar)
            }
        }
        return String(scalars)
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .components(separatedBy: "\n")
            .map { $0.replacingOccurrences(of: #"^\s*#+\s*"#, with: "", options: .regularExpression) }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func truncated(_ text: String, maxLength: Int) -> String {
        text.count <= maxLength ? text : String(text.prefix(maxLength)) + "…"
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
