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
        // Previously saved presets use their names as storage values.
        switch rawValue {
        case "system": return nil
        case "blue": return .blue
        case "teal": return .teal
        case "green": return .green
        case "orange": return .orange
        case "pink": return .pink
        case "purple": return .purple
        default:
            guard let resolved = try? JSONDecoder().decode(Color.Resolved.self, from: Data(rawValue.utf8)) else {
                return nil
            }
            return Color(resolved)
        }
    }
}
