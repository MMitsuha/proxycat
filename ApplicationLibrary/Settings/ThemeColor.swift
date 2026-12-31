import SwiftUI

struct ThemeColor: RawRepresentable {
    static let storageKey = "io.proxycat.appearance.themeColor"
    static let system = ThemeColor(rawValue: "system")

    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    init?(resolved: Color.Resolved) {
        guard let data = try? JSONEncoder().encode(resolved) else { return nil }
        self.init(rawValue: String(decoding: data, as: UTF8.self))
    }

    var color: Color? {
        guard rawValue != Self.system.rawValue,
              let resolved = try? JSONDecoder().decode(Color.Resolved.self, from: Data(rawValue.utf8))
        else {
            return nil
        }
        return Color(resolved)
    }
}
