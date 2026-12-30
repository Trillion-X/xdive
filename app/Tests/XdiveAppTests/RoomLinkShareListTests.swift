import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp

/// Nothing here opens the share list or sends anything: the tests answer for macOS.
@MainActor
struct RoomLinkShareListTests {
    private let link = "https://join.example/r/room-1#t=p&k=q"
    private let picker = NSSharingServicePicker(items: ["x"])
    private let messages = NSSharingService(named: .composeMessage)

    /// A room with a link nobody has yet. It has no host token, so the app never gets as far as capturing the screen.
    private func linkOnlyRoom() async -> LiveSurfaceShareController {
        let share = LiveSurfaceShareController(
            transport: { payload in
                payload["op"] as? String == "surface_share"
                    ? ["ok": true, "active": true, "room_id": "room-1", "signal_url": "https://join.example",
                       "public_url": "https://join.example/r/room-1#t=p", "reach_scope": "global"]
                    : ["ok": true, "active": false]
            }
        )
        #expect(await share.ensureShareLink())
        #expect(!share.isLive)
        return share
    }

    @Test func closingTheListStartsNothingAndPickingStartsItOnce() async throws {
        let share = await linkOnlyRoom()
        var held: [Bool] = []
        let list = RoomLinkShareList(link: try #require(share.shareLink), sharing: share) { held.append($0) }

        list.sharingServicePicker(picker, didChoose: nil)
        #expect(!share.isLive, "Escape sent the screen")

        let service = try #require(messages)
        list.sharingServicePicker(picker, didChoose: service)
        #expect(share.isLive)
        list.sharingServicePicker(picker, didChoose: service)
        #expect(share.isLive)
        #expect(held == [false], "the Invite view is let go once, when the list closes")
    }

    /// A window that can go away without ever having been on the screen.
    private final class Window: NSWindow {
        private var there = true
        override var isVisible: Bool { there }
        func goAway() {
            willChangeValue(for: \.isVisible)
            there = false
            didChangeValue(for: \.isVisible)
        }
    }

    @Test func theInviteViewIsLetGoWhenItsWindowGoesAwayOrTheLinkStopsWorking() async throws {
        for goes in ["window", "link gone", "link changed", "nothing"] {
            let share = await linkOnlyRoom()
            var held: [Bool] = []
            let list = RoomLinkShareList(link: try #require(share.shareLink), sharing: share) { held.append($0) }
            let window = Window(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            list.closeWithout(window)
            #expect(held.isEmpty)
            switch goes {
            case "window": window.goAway()
            case "link gone": share.shareLink = nil
            case "link changed": share.shareLink = "https://join.example/r/room-2#t=p"
            default: share.shareLink = share.shareLink
            }
            #expect(held == (goes == "nothing" ? [] : [false]), "\(goes)")
            list.sharingServicePicker(picker, didChoose: nil)
            #expect(held == [false], "\(goes)")
            #expect(!share.isLive)
        }
    }

    /// Before, one Escape closed the main window, and the list and Invite went with it.
    @Test func escapeClosesTheListThenInviteAndOnlyThenTheWindow() async throws {
        let share = await linkOnlyRoom(), small = ScreenLookHoverPopoverGroup(), anchor = PopoverAnchorState()
        var held: [Bool] = [], inviteCloses = 0, mentionCloses = 0
        small.register(id: "invite", onPresent: {}, onDismiss: { inviteCloses += 1 })
        small.toggleClickPin(id: "invite")
        anchor.isMentionPickerOpen = true
        anchor.onDismissMentionPicker = { [unowned anchor] in
            mentionCloses += 1
            anchor.isMentionPickerOpen = false
        }
        anchor.onCloseInFront = { PopoverView.closeInFront(of: small) }
        RoomLinkShareList(link: try #require(share.shareLink), sharing: share) { held.append($0) }.isInFront()

        #expect(anchor.stepBack())
        #expect(held == [false] && inviteCloses == 0 && small.activeID == "invite", "first the list, and Invite stays")
        #expect(anchor.stepBack())
        #expect(inviteCloses == 1 && mentionCloses == 0 && small.activeID == nil)
        #expect(anchor.stepBack())
        #expect(mentionCloses == 1)
        #expect(!anchor.stepBack(), "now it's the window's turn")
        #expect(!share.isLive, "Escape sent the screen")
    }

    /// Before, every click on "Send link…" opened a new list, also while one was open. The view here is in no window, so none can open.
    @Test func aSecondClickOnSendLinkClosesTheList() async throws {
        let share = await linkOnlyRoom(), link = try #require(share.shareLink)
        var held: [Bool] = [], opened: [Bool] = []
        RoomLinkShareList(link: link, sharing: share) { held.append($0) }.isInFront()
        RoomLinkShareList.open(link, sharing: share, from: NSView()) { opened.append($0) }
        #expect(held == [false], "the list stayed open")
        #expect(opened.isEmpty && !share.isLive)
        #expect(!RoomLinkShareList.pressCloses(begun: 0), "the next click opens it again")
    }

    /// macOS closes the list when the mouse goes down, and the button acts when it comes up.
    @Test func theClickThatAlreadyClosedTheListDoesNotOpenItAgain() async throws {
        let share = await linkOnlyRoom(), link = try #require(share.shareLink)
        func closedByTheMac() {
            let list = RoomLinkShareList(link: link, sharing: share) { _ in }
            list.isInFront()
            list.sharingServicePicker(picker, didChoose: nil)
        }
        let down = ProcessInfo.processInfo.systemUptime
        closedByTheMac()
        #expect(RoomLinkShareList.pressCloses(begun: down))
        #expect(!RoomLinkShareList.pressCloses(begun: down), "it counts for one click")
        closedByTheMac()
        #expect(!RoomLinkShareList.pressCloses(begun: ProcessInfo.processInfo.systemUptime + 1), "a later click opens it")
        closedByTheMac()
        #expect(!RoomLinkShareList.pressCloses(begun: nil), "so does a key or a screen reader")
        #expect(!share.isLive)
    }

    /// One that only hovers goes with the window: nobody has to press twice because the pointer rests on something.
    @Test func escapeDoesNotStopAtWhatOnlyHovers() {
        let small = ScreenLookHoverPopoverGroup(coldDwellMs: 0)
        small.register(id: "invite", onPresent: {}, onDismiss: {})
        small.beginHover(id: "invite")
        #expect(small.activeID == "invite")
        #expect(!PopoverView.closeInFront(of: small))
    }

    @Test func aLinkThatIsGoneOrChangedStartsNothing() async throws {
        let service = try #require(messages)
        for now in [nil, "https://join.example/r/room-2#t=p"] {
            let share = await linkOnlyRoom()
            let list = RoomLinkShareList(link: try #require(share.shareLink), sharing: share) { _ in }
            share.shareLink = now
            list.sharingServicePicker(picker, didChoose: service)
            #expect(!share.isLive)
        }
    }

    @Test func theLinkArrivesWholeInAFormTheMacCanSend() throws {
        let items = try #require(RoomLinkShareList.items(link))
        #expect((items.last as? URL)?.absoluteString == link, "the part after # is the key to the room")
        #expect(items.first is String)
        #expect(try #require(messages).canPerform(withItems: items), "Messages doesn't take this, so the list may be empty")
        #expect(RoomLinkShareList.items("") == nil)
    }

    /// Copying the link or showing its code shares the screen. That stands in the box before they press, not only under a resting pointer.
    @Test func theInviteViewSaysWhatTheLinkShows() async {
        let share = LiveSurfaceShareController(transport: { _ in ["ok": true] })
        #expect(!share.isSeen && share.whatTheLinkShows == "Whoever gets the link sees your whole main screen.")
        (share.isSharing, share.shareLink) = (true, link)
        #expect(share.isSeen && share.whatTheLinkShows == "Whoever has the link sees your whole main screen now.")
        #expect(LiveSurfaceShareController.whatTheLinkShows(scope: "window", app: "Safari", isSeen: false) == "Whoever gets the link sees one window of Safari.")
    }

    /// Set XDIVE_SHOTS to a folder to look at the pictures.
    @Test func theInviteViewFitsWithAndWithoutALink() throws {
        for (state, now) in [("link", link), ("starting", nil), ("seen", link)] as [(String, String?)] {
            for (name, look) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                let share = LiveSurfaceShareController(transport: { _ in ["ok": true] })
                (share.shareLink, share.isSharing) = (now, state == "seen")
                let host = NSHostingView(rootView: InviteHoverPopoverView(
                    surfaceShare: share, roomDisplayName: "Studio", controlSocketPort: 1,
                    inviteCopied: .constant(false), showShareQRPopover: .constant(false)
                ).background(Color(nsColor: .windowBackgroundColor)))
                host.appearance = NSAppearance(named: look)
                host.frame = CGRect(origin: .zero, size: host.fittingSize)
                host.layoutSubtreeIfNeeded()
                #expect(host.fittingSize.width == CGFloat(MacLook.current.rows(MenuCardLook.self).narrow), "a line pushes the card wider")
                let picture = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: picture)
                if let folder = ProcessInfo.processInfo.environment["XDIVE_SHOTS"] {
                    try picture.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: folder).appendingPathComponent("invite-\(state)-\(name).png"))
                }
            }
        }
    }
}
