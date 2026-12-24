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

/// A `#RRGGBB` text (as used in a colour row side) to its sRGB components, for colours computed from one hex value.
public enum SmallHex {
    public static func rgb(_ hex: String) -> (red: Double, green: Double, blue: Double) {
        let digits = hex.hasPrefix("#") ? hex.dropFirst() : Substring(hex)
        let value = UInt64(digits, radix: 16) ?? 0
        return (Double((value >> 16) & 0xFF) / 255, Double((value >> 8) & 0xFF) / 255, Double(value & 0xFF) / 255)
    }
}
