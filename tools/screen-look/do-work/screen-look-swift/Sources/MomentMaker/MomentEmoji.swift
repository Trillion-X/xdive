import Foundation

/// Every emoji this system knows, to be picked as a picture. The system brings the names, so new ones come by themselves.
/// Skin tones, flags and families are made of several signs and are not in it.
enum MomentEmoji {
    private static let all: [MomentItem] = (UInt32(0x203C)...0x1FAFF).compactMap { number in
        // Skin tones and the letters that flags are made of are no pictures of their own.
        guard !(0x1F3FB...0x1F3FF).contains(number), !(0x1F1E6...0x1F1FF).contains(number),
              let sign = Unicode.Scalar(number), sign.properties.isEmoji else { return nil }
        // An old sign such as the heart is only drawn as a picture with this mark behind it.
        let emoji = sign.properties.isEmojiPresentation ? String(sign) : String(sign) + "\u{FE0F}"
        return MomentItem(id: emoji, name: sign.properties.name?.lowercased() ?? emoji, value: .words("picture:" + emoji))
    }

    static func items(_ words: String) -> [MomentItem] {
        let words = words.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return all }
        return all.filter { item in words.allSatisfy { item.name.contains($0) || item.id.contains($0) } }
    }
}
