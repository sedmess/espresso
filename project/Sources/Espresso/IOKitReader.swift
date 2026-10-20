import Foundation
import IOKit

/// Быстрые чтения из IORegistry с кэшем записей сервисов.
enum IOKitReader {
    /// HIDIdleTime лежит на IOHIDSystem, AppleClamshellState — на IOPMrootDomain.
    /// Обе записи кэшируются: прямое чтение свойства занимает микросекунды,
    /// тогда как рекурсивный поиск от корня — миллисекунды.
    private static var hidSystemEntry: io_registry_entry_t = IO_OBJECT_NULL
    private static var pmRootDomainEntry: io_registry_entry_t = IO_OBJECT_NULL

    /// Секунды с последнего аппаратного события ввода (kernel HID idle — как у powerd).
    /// CGEventSource.secondsSinceLastEventType непригоден: sentinel kCGAnyInputEventType
    /// на новых macOS возвращает ~0, а конкретные типы событий заспамлены синтетикой.
    static func userIdleSeconds() -> CFTimeInterval {
        guard let nanoseconds = hidIdleTimeNanoseconds() else { return 0 }
        return Double(nanoseconds) / 1_000_000_000
    }

    /// `HIDIdleTime` (наносекунды с последнего аппаратного события ввода).
    static func hidIdleTimeNanoseconds() -> UInt64? {
        let entry = cachedService("IOHIDSystem", cached: &hidSystemEntry)
        if let value = directProperty("HIDIdleTime", on: entry) as? NSNumber {
            return value.uint64Value
        }
        // Редкий fallback: прямой сервис не найден — ищем обходом от корня.
        if let value = registryProperty("HIDIdleTime") as? NSNumber {
            return value.uint64Value
        }
        return nil
    }

    /// `AppleClamshellState` из IORegistry. Yes = крышка закрыта.
    /// Значение может быть «залипшим» до первого реального события, поэтому
    /// на него реагируем только по переходу (см. tickClamshellEvents).
    static func clamshellClosedNow() -> Bool? {
        let entry = cachedService("IOPMrootDomain", cached: &pmRootDomainEntry)
        if let value = directProperty("AppleClamshellState", on: entry) {
            return boolFromRegistry(value)
        }
        guard let value = registryProperty("AppleClamshellState") else { return nil }
        return boolFromRegistry(value)
    }

    // MARK: - Внутреннее

    private static func cachedService(_ className: String, cached: inout io_registry_entry_t) -> io_registry_entry_t {
        if cached == IO_OBJECT_NULL, let matching = IOServiceMatching(className) {
            let service = IOServiceGetMatchingService(0, matching)
            if service != IO_OBJECT_NULL {
                cached = service
            }
        }
        return cached
    }

    private static func directProperty(_ key: String, on entry: io_registry_entry_t) -> Any? {
        guard entry != IO_OBJECT_NULL else { return nil }
        // IORegistryEntryCreateCFProperty в Swift возвращает Unmanaged<AnyObject>?
        // (Create-rule: объект принадлежит нам) — забираем владение.
        guard let unmanaged = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return unmanaged.takeRetainedValue()
    }

    /// Поиск свойства в IOService-плоскости реестра от корня.
    private static func registryProperty(_ key: String) -> Any? {
        let root = IORegistryGetRootEntry(0)
        guard root != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(root) }
        return IORegistryEntrySearchCFProperty(
            root,
            kIOServicePlane,
            key as CFString,
            kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively)
        )
    }

    private static func boolFromRegistry(_ value: Any) -> Bool {
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        return false
    }
}
