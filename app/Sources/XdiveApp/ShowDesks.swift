import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveCore

/// The screens that stand in the show's hall. The person's own is their desktop, put together again from what any app may know: the
/// wallpaper, and where which app has a window. Nothing on it is read. A friend's shows it to them in their browser.
enum ShowDesks {
    struct Window: Equatable {
        var frame: CGRect
        var app: String
        var icon: NSImage?
    }

    /// The pictures of the hall in its own order, the person's own first.
    @MainActor static func pictures(_ show: Show, stage: ShowStage, wallpaper: CGImage?, windows: [Window], isDark: Bool) -> [CGImage] {
        let work = ShowNow(show, at: show.hall.at, on: stage, name: "")
        let own = picture(ZStack {
            ShowOwnDesk(size: stage.size, wallpaper: wallpaper, windows: windows, isDark: isDark)
            ShowWork(show: show, now: work)
        }, scale: min(2, 2880 / stage.size.width))
        guard let own else { return [] }
        let small = CGSize(width: 1120, height: 1120 * stage.size.height / stage.size.width)
        return [own] + show.hall.screens.compactMap { screen in
            show.cast[screen.who].flatMap { picture(ShowFriendsDesk(who: $0, size: small, shared: own), scale: 1) }
        }
    }

    @MainActor private static func picture(_ view: some View, scale: CGFloat) -> CGImage? {
        let painter = ImageRenderer(content: view.environment(\.macLook, .current))
        painter.scale = scale
        painter.isOpaque = true
        return painter.cgImage
    }
}

/// The person's own desktop, from its wallpaper and the places of its windows.
struct ShowOwnDesk: View {
    let size: CGSize
    let wallpaper: CGImage?
    let windows: [ShowDesks.Window]
    let isDark: Bool

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let wallpaper {
                Image(decorative: wallpaper, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: .fill).frame(width: size.width, height: size.height).clipped()
            } else {
                LinearGradient(colors: [Color(hex: "#2B3A67"), Color(hex: "#496A81"), Color(hex: "#E8998D")], startPoint: .topLeading, endPoint: .bottomTrailing)
            }
            Rectangle().fill(isDark ? .black.opacity(0.35) : .white.opacity(0.4)).frame(height: 30)
            ForEach(Array(windows.reversed().enumerated()), id: \.offset) { index, window in
                ShowWindow(window: window, seed: windows.count - index, isDark: isDark).offset(x: window.frame.minX, y: window.frame.minY)
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .clipped()
    }
}

struct ShowWindowFrame: ViewModifier {
    let isDark: Bool
    var corner: CGFloat = 11

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        let ink = isDark ? Color.white : .black
        content
            .background { shape.fill(isDark ? Color(hex: "#1E1E21") : Color(hex: "#FAFAFB")) }
            .overlay(alignment: .topLeading) {
                HStack(spacing: 8) { ForEach(["#FF5F57", "#FEBC2E", "#28C840"], id: \.self) { Circle().fill(Color(hex: $0)).frame(width: 12, height: 12) } }.padding(14)
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(ink.opacity(isDark ? 0.16 : 0.10), lineWidth: 1) }
            .shadow(color: .black.opacity(0.34), radius: 26, y: 14)
    }
}

/// A window as one knows it from the corner of the eye: its app's sign, and lines where words are. What it really shows stays unread.
private struct ShowWindow: View {
    let window: ShowDesks.Window
    let seed: Int
    let isDark: Bool

    var body: some View {
        let wide = window.frame.width, high = window.frame.height, side = wide > 520 ? min(wide * 0.24, 230) : 0
        let ink = isDark ? Color.white : .black
        HStack(spacing: 0) {
            if side > 0 {
                lines(count: Int((high - 70) / 34), widest: side - 36, gap: 21, ink: ink.opacity(0.11), every: 0)
                    .padding(.top, 64).padding(.horizontal, 18).frame(width: side, height: high, alignment: .topLeading).background(ink.opacity(0.045))
            }
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 12) {
                    if let icon = window.icon { Image(nsImage: icon).resizable().interpolation(.high).frame(width: 34, height: 34) }
                    Capsule().fill(ink.opacity(0.16)).frame(width: min((wide - side) * 0.36, 260), height: 13)
                }
                lines(count: max(Int((high - 130) / 25), 1), widest: wide - side - 56, gap: 14, ink: ink.opacity(0.10), every: 5)
            }
            .padding(.top, side > 0 ? 20 : 46).padding(.horizontal, 28).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(width: wide, height: high)
        .modifier(ShowWindowFrame(isDark: isDark))
    }

    /// Lines as long as words make them, with a gap after `every` few.
    private func lines(count: Int, widest: CGFloat, gap: CGFloat, ink: Color, every: Int) -> some View {
        VStack(alignment: .leading, spacing: gap) {
            ForEach(0..<max(count, 1), id: \.self) { line in
                let long = 0.62 + 0.36 * abs(sin(Double(line * 7 + seed * 13) * 1.7)), isGap = every > 0 && line % every == every - 1
                Capsule().fill(isGap ? .clear : ink).frame(width: max(widest * long, 8), height: 11)
            }
        }
    }
}

/// A friend's screen: what they like to look at, in their own colour, and the person's screen in their browser.
private struct ShowFriendsDesk: View {
    let who: Show.Player
    let size: CGSize
    let shared: CGImage

    var body: some View {
        let u = size.width / 1120, shape = RoundedRectangle(cornerRadius: 18 * u, style: .continuous), wide = 860 * u
        ZStack {
            Rectangle().fill(Color(hex: who.colour))
            if let desk = who.desk.flatMap(ShowPainting.named) { Image(decorative: desk, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: .fill) }
            VStack(spacing: 0) {
                HStack(spacing: 10 * u) {
                    ForEach(["#FF5F57", "#FEBC2E", "#28C840"], id: \.self) { Circle().fill(Color(hex: $0)).frame(width: 14 * u, height: 14 * u) }
                    Capsule().fill(.black.opacity(0.07)).frame(height: 24 * u).padding(.leading, 90 * u).padding(.trailing, 140 * u)
                }
                .padding(.horizontal, 18 * u).frame(height: 44 * u)
                Image(decorative: shared, scale: 1).resizable().interpolation(.high).frame(width: wide, height: wide * size.height / size.width)
            }
            .frame(width: wide)
            .background { Color(hex: "#F6F6F7") }
            .clipShape(shape)
            .shadow(color: .black.opacity(0.42), radius: 40 * u, y: 22 * u)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }
}
