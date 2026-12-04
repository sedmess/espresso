import AppKit

// MARK: - Активация приложения

extension NSApplication {
    /// На macOS 14+ `activate(ignoringOtherApps:)` устарел.
    func comeToFront() {
        if #available(macOS 14.0, *) {
            activate()
        } else {
            activate(ignoringOtherApps: true)
        }
    }
}
