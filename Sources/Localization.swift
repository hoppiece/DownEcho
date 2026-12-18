import Foundation
import os

// App display language is independent of the ASR prompt and of user text.
// Japanese source strings are also the fallback for standalone CLI tests.
enum AppLanguage: String, CaseIterable {
    case system, ja, en

    static var preference: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: "interfaceLanguage") ?? "") ?? .system
    }

    var title: String {
        switch self {
        case .system: return L("システム設定に従う")
        case .ja: return "日本語"
        case .en: return "English"
        }
    }

    private func bundle(in resources: URL?) -> Bundle {
        guard self != .system, let resources,
              let localized = Bundle(url: resources.appendingPathComponent(rawValue + ".lproj"))
        else { return .main }
        return localized
    }

    // Errors can originate on the loader, capture and inference queues.
    private static let active = OSAllocatedUnfairLock(initialState: preference.bundle(in: Bundle.main.resourceURL))

    func apply(in resources: URL? = Bundle.main.resourceURL) {
        let next = bundle(in: resources)
        Self.active.withLock { $0 = next }
    }

    fileprivate static var bundle: Bundle { active.withLock { $0 } }
}

func L(_ key: String, _ arguments: String...) -> String {
    let format = AppLanguage.bundle.localizedString(forKey: key, value: key, table: nil)
    return arguments.isEmpty ? format : String(format: format, arguments: arguments)
}

enum StatusVisibility: String, CaseIterable {
    case always, active, never

    static var preference: Self {
        Self(rawValue: UserDefaults.standard.string(forKey: "statusVisibility") ?? "") ?? .active
    }

    var title: String {
        switch self {
        case .always: return L("常に表示")
        case .active: return L("動作中のみ")
        case .never: return L("表示しない")
        }
    }

    func showsIcon(busy: Bool) -> Bool { self == .always || (self == .active && busy) }
}
