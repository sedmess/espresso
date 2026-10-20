import AppKit

// MARK: - Окно графика

final class ChartWindowController: NSWindowController, NSWindowDelegate {
    static let shared = ChartWindowController()

    private let chartView = ChartView()
    private let summaryField = NSTextField(labelWithString: "")
    private var rangeSegment: NSSegmentedControl!
    private var refreshTimer: Timer?
    private var rangeSeconds: TimeInterval = 6 * 3600

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1020, height: 520),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Активность и сон — Espresso"
        window.isReleasedWhenClosed = false
        self.init(window: window)
        window.delegate = self
        buildUI()
    }

    override init(window: NSWindow?) {
        super.init(window: window)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) не используется")
    }

    private func buildUI() {
        guard let content = window?.contentView else { return }

        rangeSegment = NSSegmentedControl(
            labels: ["1 час", "6 часов", "24 часа"],
            trackingMode: .selectOne,
            target: self,
            action: #selector(changeRange(_:))
        )
        rangeSegment.selectedSegment = 1

        let refreshButton = NSButton(title: "Обновить", target: self, action: #selector(reloadData(_:)))
        refreshButton.bezelStyle = .rounded

        let clearButton = NSButton(title: "Очистить журнал", target: self, action: #selector(clearLog(_:)))
        clearButton.bezelStyle = .rounded

        summaryField.textColor = .secondaryLabelColor

        let stack = NSStackView(views: [rangeSegment, refreshButton, clearButton, summaryField])
        stack.orientation = .horizontal
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        chartView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(chartView)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 10),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -14),
            chartView.topAnchor.constraint(equalTo: stack.bottomAnchor, constant: 6),
            chartView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            chartView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            chartView.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),
        ])
    }

    func open() {
        reload()
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            self?.reload()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func windowWillClose(_ notification: Notification) {
        refreshTimer?.invalidate()
        refreshTimer = nil
    }

    // MARK: - Actions

    @objc private func changeRange(_ sender: NSSegmentedControl) {
        switch sender.selectedSegment {
        case 0: rangeSeconds = 3600
        case 2: rangeSeconds = 24 * 3600
        default: rangeSeconds = 6 * 3600
        }
        reload()
    }

    @objc private func reloadData(_ sender: Any?) {
        reload()
    }

    @objc private func clearLog(_ sender: Any?) {
        let alert = NSAlert()
        alert.messageText = "Очистить журнал активности?"
        alert.informativeText = "История простоя и снов будет удалена и начнёт собираться заново."
        alert.addButton(withTitle: "Очистить")
        alert.addButton(withTitle: "Отмена")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        ActivityLog.shared.clear()
        reload()
    }

    private func reload() {
        // Берём с запасом 48 ч, чтобы полосы состояний корректно начинались
        // до левой границы видимого диапазона.
        let entries = ActivityLog.shared.load(since: rangeSeconds + 48 * 3600)
        chartView.set(entries: entries, rangeSeconds: rangeSeconds)

        let sleeps = entries.filter { $0.kind == "sleep" }.count
        let samples = entries.filter { $0.kind == "idle" }.count
        summaryField.stringValue = "точек простоя: \(samples) · снов: \(sleeps)"
    }
}

// MARK: - Отрисовка графика

final class ChartView: NSView {
    private var entries: [ActivityLog.Entry] = []
    private var rangeSeconds: TimeInterval = 6 * 3600

    private static let idleCap: Double = 3600 // верх шкалы простоя — 1 час (лог-шкала)
    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    override var isFlipped: Bool { true }

    func set(entries: [ActivityLog.Entry], rangeSeconds: TimeInterval) {
        self.entries = entries
        self.rangeSeconds = rangeSeconds
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()

        let now = Date().timeIntervalSince1970
        let t0 = now - rangeSeconds

        let left: CGFloat = 46
        let right: CGFloat = bounds.maxX - 14
        let top: CGFloat = 10
        let bottom: CGFloat = bounds.maxY - 44 // снизу: подписи времени + легенда

        let bandHeight: CGFloat = 12
        let bandGap: CGFloat = 8
        let plotTop = top + 3 * (bandHeight + bandGap) + 6
        let plotBottom = bottom

        func x(_ t: TimeInterval) -> CGFloat {
            CGFloat((t - t0) / rangeSeconds) * (right - left) + left
        }

        let gridColor = NSColor.separatorColor.withAlphaComponent(0.4)
        let textColor = NSColor.secondaryLabelColor
        let tinyFont = NSFont.systemFont(ofSize: 9)

        func draw(_ text: String, at point: NSPoint, color: NSColor = .secondaryLabelColor, align: NSTextAlignment = .left) {
            let attributes: [NSAttributedString.Key: Any] = [
                .font: tinyFont,
                .foregroundColor: color,
            ]
            let width = (text as NSString).size(withAttributes: attributes).width
            let origin = align == .right ? NSPoint(x: point.x - width, y: point.y) : point
            (text as NSString).draw(at: origin, withAttributes: attributes)
        }

        // Данные
        let idlePoints = entries.compactMap { entry -> (TimeInterval, Double)? in
            guard entry.kind == "idle", let idle = entry.idle else { return nil }
            return (entry.t, Double(idle))
        }
        let stateEvents = entries.filter { $0.kind == "state" }.map { ($0.t, $0.protected ?? false) }
        let sleepTimes = entries.filter { $0.kind == "sleep" }.map { $0.t }
        let wakeTimes = entries.filter { $0.kind == "wake" }.map { $0.t }
        let displaySleeps = entries.filter { $0.kind == "display-sleep" }.map { $0.t }
        let autoOffs = entries.filter { $0.kind == "autooff" }.map { $0.t }

        // 1) Полосы состояний (сверху): сон системы, защита Espresso, дисплей
        let bandTitles = ["сон системы", "защита", "дисплей"]
        for (index, title) in bandTitles.enumerated() {
            let rect = NSRect(x: left, y: top + CGFloat(index) * (bandHeight + bandGap),
                              width: right - left, height: bandHeight)
            NSColor.controlBackgroundColor.withAlphaComponent(0.6).setFill()
            rect.fill()
            draw(title, at: NSPoint(x: 4, y: rect.midY - 5), color: .tertiaryLabelColor)
        }

        // сон системы: интервалы Sleep → ближайший следующий Wake
        NSColor.systemBlue.withAlphaComponent(0.65).setFill()
        var openSleepStart: TimeInterval?
        for event in (sleepTimes.map { (t: $0, isSleep: true) } + wakeTimes.map { (t: $0, isSleep: false) }).sorted(by: { $0.t < $1.t }) {
            if event.isSleep, openSleepStart == nil {
                openSleepStart = event.t
            } else if !event.isSleep, let start = openSleepStart {
                fillBand(start: max(start, t0), end: min(event.t, now),
                         y: top, bandHeight: bandHeight, bandGap: bandGap, row: 0, x: x)
                openSleepStart = nil
            }
        }
        if let start = openSleepStart {
            fillBand(start: max(start, t0), end: now,
                     y: top, bandHeight: bandHeight, bandGap: bandGap, row: 0, x: x)
        }

        // защита Espresso: интервалы из state-событий
        NSColor.systemOrange.withAlphaComponent(0.7).setFill()
        var initialProtected = false
        for event in stateEvents where event.0 <= t0 {
            initialProtected = event.1
        }
        var segmentStart: TimeInterval? = initialProtected ? t0 - rangeSeconds : nil // от самого начала окна
        var current = initialProtected
        for event in stateEvents where event.0 > t0 {
            if event.1 != current {
                if let start = segmentStart, current {
                    fillBand(start: max(start, t0), end: min(event.0, now),
                             y: top, bandHeight: bandHeight, bandGap: bandGap, row: 1, x: x)
                }
                current = event.1
                segmentStart = event.0
            }
        }
        if let start = segmentStart, current {
            fillBand(start: max(start, t0), end: now,
                     y: top, bandHeight: bandHeight, bandGap: bandGap, row: 1, x: x)
        }

        // дисплей усыплён (точечные отметки)
        NSColor.systemGray.withAlphaComponent(0.85).setFill()
        for time in displaySleeps where time >= t0 {
            let tick = NSRect(x: x(time) - 1, y: top + 2 * (bandHeight + bandGap),
                              width: 2, height: bandHeight)
            tick.fill()
        }

        // 2) Сетка Y (лог-шкала простоя)
        let yLevels: [(Double, String)] = [
            (10, "10с"), (60, "1м"), (300, "5м"), (900, "15м"), (3600, "1ч"),
        ]
        func yForIdle(_ idle: Double) -> CGFloat {
            let clamped = min(max(idle, 1), ChartView.idleCap)
            let fraction = log10(clamped) / log10(ChartView.idleCap)
            return plotBottom - CGFloat(fraction) * (plotBottom - plotTop)
        }
        gridColor.setStroke()
        let baseline = NSBezierPath()
        baseline.move(to: NSPoint(x: left, y: plotBottom))
        baseline.line(to: NSPoint(x: right, y: plotBottom))
        baseline.lineWidth = 0.8
        baseline.stroke()
        draw("активен", at: NSPoint(x: 4, y: plotBottom - 5), color: .tertiaryLabelColor)
        for (value, label) in yLevels {
            let y = yForIdle(value)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: left, y: y))
            path.line(to: NSPoint(x: right, y: y))
            path.setLineDash([2, 3], count: 2, phase: 0)
            path.lineWidth = 0.7
            path.stroke()
            path.setLineDash(nil, count: 0, phase: 0)
            draw(label, at: NSPoint(x: 4, y: y - 5), color: textColor, align: .right)
        }

        // 3) Сетка X и подписи времени
        let step: TimeInterval = rangeSeconds <= 3600 ? 600 : (rangeSeconds <= 6 * 3600 ? 3600 : 3 * 3600)
        var tickTime = (t0 / step).rounded(.up) * step
        while tickTime <= now {
            let tickX = x(tickTime)
            let path = NSBezierPath()
            path.move(to: NSPoint(x: tickX, y: plotTop))
            path.line(to: NSPoint(x: tickX, y: plotBottom))
            path.setLineDash([2, 3], count: 2, phase: 0)
            path.lineWidth = 0.7
            path.stroke()
            path.setLineDash(nil, count: 0, phase: 0)
            let label = ChartView.timeFormatter.string(from: Date(timeIntervalSince1970: tickTime))
            draw(label, at: NSPoint(x: tickX, y: plotBottom + 6), color: textColor)
            tickTime += step
        }

        // 4) Кривая простоя (пила: растёт при бездействии, сбрасывается вводом)
        let windowPoints = idlePoints.filter { $0.0 >= t0 }
        if windowPoints.isEmpty {
            let text = "Данных пока нет — журнал собирается каждые 30 секунд"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 13),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
            let size = (text as NSString).size(withAttributes: attributes)
            (text as NSString).draw(
                at: NSPoint(x: bounds.midX - size.width / 2, y: (plotTop + plotBottom) / 2),
                withAttributes: attributes
            )
        } else {
            let path = NSBezierPath()
            var lastIdle: Double = 0
            var lastTime: TimeInterval = 0
            for (index, point) in windowPoints.enumerated() {
                let pointY = yForIdle(point.1)
                let pointX = x(point.0)
                if index == 0 {
                    path.move(to: NSPoint(x: pointX, y: pointY))
                } else {
                    path.line(to: NSPoint(x: pointX, y: pointY))
                }
                lastIdle = point.1
                lastTime = point.0
            }
            // Продлеваем до «сейчас»: idle продолжает расти после последнего сэмпла
            let extrapolated = min(lastIdle + (now - lastTime), ChartView.idleCap)
            path.line(to: NSPoint(x: x(now), y: yForIdle(extrapolated)))

            // заливка под кривой
            let area = path.copy() as! NSBezierPath
            area.line(to: NSPoint(x: x(now), y: plotBottom))
            area.line(to: NSPoint(x: x(windowPoints[0].0), y: plotBottom))
            area.close()
            NSColor.systemBlue.withAlphaComponent(0.22).setFill()
            area.fill()

            NSColor.systemBlue.setStroke()
            path.lineWidth = 1.4
            path.stroke()
        }

        // 5) Маркеры авто-выключений режима
        NSColor.systemRed.setStroke()
        for time in autoOffs where time >= t0 {
            let path = NSBezierPath()
            path.move(to: NSPoint(x: x(time), y: plotTop))
            path.line(to: NSPoint(x: x(time), y: plotBottom))
            path.lineWidth = 1.2
            path.stroke()
            let dot = NSBezierPath(ovalIn: NSRect(x: x(time) - 2.5, y: plotTop - 1, width: 5, height: 5))
            NSColor.systemRed.setFill()
            dot.fill()
        }

        // 6) Легенда
        drawLegend(at: NSPoint(x: left, y: bounds.maxY - 24))
    }

    private func fillBand(start: TimeInterval, end: TimeInterval,
                          y top: CGFloat, bandHeight: CGFloat, bandGap: CGFloat,
                          row: Int, x: (TimeInterval) -> CGFloat) {
        guard end > start else { return }
        let rect = NSRect(x: x(start), y: top + CGFloat(row) * (bandHeight + bandGap),
                          width: max(1, x(end) - x(start)), height: bandHeight)
        rect.fill()
    }

    private func drawLegend(at point: NSPoint) {
        let items: [(NSColor, String)] = [
            (NSColor.systemBlue, "простой ввода"),
            (NSColor.systemBlue.withAlphaComponent(0.65), "сон системы"),
            (NSColor.systemOrange.withAlphaComponent(0.7), "защита Espresso"),
            (NSColor.systemGray, "дисплей усыплён"),
            (NSColor.systemRed, "авто-выключение"),
        ]
        let font = NSFont.systemFont(ofSize: 10)
        var cursor = point.x
        for (color, label) in items {
            color.setFill()
            NSRect(x: cursor, y: point.y - 1, width: 10, height: 8).fill()
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
            (label as NSString).draw(at: NSPoint(x: cursor + 15, y: point.y), withAttributes: attributes)
            cursor += 15 + (label as NSString).size(withAttributes: attributes).width + 18
        }
    }
}
