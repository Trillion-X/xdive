import SwiftUI

/// Font weights by the names rows use ("regular", "medium", "semibold", "bold"). An unknown name is regular.
public extension Font.Weight {
    static func named(_ name: String) -> Font.Weight {
        switch name {
        case "medium": return .medium
        case "semibold": return .semibold
        case "bold": return .bold
        default: return .regular
        }
    }
}

/// The same for letters that are drawn as shapes.
extension NSFont.Weight {
    static func named(_ name: String) -> NSFont.Weight {
        switch name {
        case "medium": .medium
        case "semibold": .semibold
        case "bold": .bold
        default: .regular
        }
    }
}

/// A `#RRGGBB` text (as used in a colour row side) to its sRGB components, for colours computed from one hex value.
public enum SmallHex {
    public static func rgb(_ hex: String) -> (red: Double, green: Double, blue: Double) {
        let digits = hex.hasPrefix("#") ? hex.dropFirst() : Substring(hex)
        let value = UInt64(digits, radix: 16) ?? 0
        return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }
}

/// A font weight by name, so a rows file can say `"medium"`. Any other name is a wrong row, and `MacLook` reports it.
public enum PartTextWeight: String, Codable, Sendable {
    case regular, medium, semibold, bold

    public var value: Font.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        }
    }
}
