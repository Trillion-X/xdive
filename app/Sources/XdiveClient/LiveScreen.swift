import CoreVideo
import Foundation
import os
import ShareLiveData
import XdiveCore

/// What the pictures of a screen go on. `LiveBoard` is the real one: memory that other programs look at.
protocol PictureBoard: AnyObject {
    var width: Int { get }
    var height: Int { get }
    /// The number of the look it is now. Nil: it could not be shown.
    func put(_ picture: CVPixelBuffer, changed: [LiveArea]?, cover: [LiveArea], note: LivePictureNote, noteIsNews: Bool) -> UInt64?
    func stillTrue(at nanoseconds: UInt64)
    func changed(after number: UInt64, in area: LiveArea) -> Bool
    func handOver(to socket: Int32, with line: String) -> Bool
}

extension LiveBoard: PictureBoard {
    func put(_ picture: CVPixelBuffer, changed: [LiveArea]?, cover: [LiveArea], note: LivePictureNote, noteIsNews: Bool) -> UInt64? {
        show(picture, changed: changed, cover: cover, note: note, noteIsNews: noteIsNews)?.number
    }
}

/// One screen as the service on this computer and its AIs see it: in memory they all look at, always as it is now. The board
/// is there only while somebody looks. When it goes, everybody who could see it is told and what was on it is wiped.
///
/// Looks are numbered for as long as this lives, across boards. An AI's command names the look it is about, and here is what
/// that look showed and whether the place it means has changed since.
public final class LiveScreen: @unchecked Sendable {
    private let make: (Int, Int, UInt64) -> PictureBoard?
    private let lock = NSLock()
    /// Gives the service the right to look. False: it is gone. Nil: there is none now.
    private var give: ((PictureBoard) -> Bool)?
    /// How many pictures a second somebody wants, and who hears it when that changes.
    private var wanted = 0
    private var tell: () -> Void = {}
    private var board: PictureBoard?
    /// Whose pictures are on it. A capture that ended takes only its own away.
    private weak var shower: AnyObject?
    private var newest: UInt64
    /// What the pictures showed from each of these looks on. Only the last few: a command is about the newest.
    private var places: [(from: UInt64, mapping: Mapping)] = []
    /// When each of the last looks came (`ProcessInfo.systemUptime`).
    private var times: [(number: UInt64, at: Double)] = []

    init(after: UInt32, make: @escaping (Int, Int, UInt64) -> PictureBoard? = { LiveBoard(width: $0, height: $1, after: $2) }) {
        newest = UInt64(after)
        self.make = make
    }

    /// Whether this app carries what it takes to show a screen live.
    static let canShow = LiveBoard(width: 64, height: 64) != nil

    /// Whether anything is there to be looked at now.
    var isShown: Bool { lock.withLock { board != nil } }

    /// From now on whoever `give` gives the right to may look, and nobody else: what was there before goes. Nil: nobody may.
    func isFor(_ give: ((PictureBoard) -> Bool)?) {
        lock.withLock { (self.give, board) = (give, nil) }
        want(0)
    }

    /// How many pictures a second somebody wants. 0: nobody looks.
    var wish: Int { lock.withLock { wanted } }

    func want(_ pictures: Int) {
        lock.withLock {
            wanted = pictures
            tell()
        }
    }

    /// Whoever brings the pictures from now on hears when more or fewer are wanted.
    func onWish(_ tell: @escaping () -> Void) { lock.withLock { self.tell = tell } }

    /// Puts a picture of `area` on the board, and answers with the number of the look it is now. The number stays the same
    /// when nothing really changed. Nil: nobody can look any more. `changed`: where it may differ from the one before, nil
    /// when nobody knows. `cover` is black before anybody can see it.
    /// `app`: the running copy whose windows alone it shows.
    func show(_ picture: CVPixelBuffer, of area: DisplayGeometry, app: ProcessIdentity? = nil, changed: [LiveArea]?, cover: [LiveArea], shownAt: UInt64, missed: UInt32,
              for whose: AnyObject, now: Double = ProcessInfo.processInfo.systemUptime) -> UInt32? {
        lock.lock()
        defer { lock.unlock() }
        guard let give else { return nil }
        let (w, h) = (CVPixelBufferGetWidth(picture), CVPixelBufferGetHeight(picture))
        var fresh: PictureBoard?
        if board?.width != w || board?.height != h || shower !== whose {
            fresh = make(w, h, newest)
            shower = whose
        }
        guard let board = fresh ?? board, board.width == w, board.height == h else { return nil }
        var mapping = Self.mapping(width: w, height: h, area: area)
        mapping.observe(app)
        let isElsewhere = places.last?.mapping != mapping
        let note = LivePictureNote(shown_at: shownAt, left: area.x, top: area.y, scale: area.scale, source: UInt64(area.id), left_out: 0,
                                   width: UInt32(w), height: UInt32(h), missed: missed, rest: 0)
        guard let number = board.put(picture, changed: fresh == nil ? changed : nil, cover: cover, note: note, noteIsNews: isElsewhere) else { return nil }
        if number != newest {
            newest = number
            times.append((newest, now))
            if times.count > 256 { times.removeFirst(times.count - 256) }
        }
        if isElsewhere {
            places.append((newest, mapping))
            if places.count > 8 { places.removeFirst() }
        }
        if let fresh {
            // Only now, so nobody ever finds it empty. The one before is wiped as it goes.
            self.board = give(fresh) ? fresh : nil
            guard self.board != nil else { return nil }
        }
        return UInt32(truncatingIfNeeded: newest)
    }

    /// The screen still looks like the newest picture.
    func stillTrue(at nanoseconds: UInt64) { lock.withLock { board?.stillTrue(at: nanoseconds) } }

    /// Nobody looks, or nobody may: the board goes, with all that was on it. Not when another capture shows its pictures by now.
    func rest(for whose: AnyObject) {
        lock.withLock { if shower == nil || shower === whose { board = nil } }
    }

    /// How a spot in the picture an AI has becomes a place on the screen, as it was in that look. Nil: no such look.
    func mapping(of number: UInt32) -> Mapping? {
        lock.withLock { UInt64(number) > newest ? nil : places.last { $0.from <= UInt64(number) }?.mapping }
    }

    /// Whether the place a command was meant for looks different now from how it did in that look, and has for longer than
    /// `ms`: what an AI wants to press may be gone. A change just now is most often its own step before this one.
    func isStale(_ number: UInt32?, at point: (x: Int, y: Int), ms: Double, now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let number = number.map(UInt64.init), number < newest, let then = places.last(where: { $0.from <= number }),
              let next = times.first(where: { $0.number > number }), (now - next.at) * 1000 > ms else { return false }
        guard let board, let mapping = places.last?.mapping, mapping == then.mapping else { return true }
        let by = Double(board.width) / Double(mapping.shotW), around = 16.0
        let side = Int32((2 * around * by).rounded(.up))
        return board.changed(after: number, in: LiveArea(x: Int32((Double(point.x) - around) * by), y: Int32((Double(point.y) - around) * by), w: side, h: side))
    }

    /// The whole picture an AI gets of a screen this many pixels large. The service works out the same size by itself.
    static func mapping(width: Int, height: Int, area: DisplayGeometry) -> Mapping {
        let (w, h) = Mapping.frameSize(widthPt: Double(width), heightPt: Double(height), scale: 1, maxEdge: CaptureOptions().maxEdge)
        return Mapping(shotW: w, shotH: h, display: area)
    }

    /// The pixels a live picture of `area` has: all there are, an even number each way because two by two share a colour. And
    /// the part of `area` they show.
    static func pixels(of area: DisplayGeometry) -> (width: Int, height: Int, area: DisplayGeometry) {
        let even = { (points: Double) in max(2, Int((points * area.scale).rounded()) & ~1) }
        let (w, h) = (even(area.widthPt), even(area.heightPt))
        var shows = area
        (shows.widthPt, shows.heightPt) = (Double(w) / area.scale, Double(h) / area.scale)
        return (w, h, shows)
    }
}

/// The line to the service on this computer over which it gets the right to look at one screen of this app, and says how many
/// pictures a second somebody wants. Both prove who they are first. When it closes, there is nothing to look at any more.
final class LiveLine: @unchecked Sendable {
    private let socket: Int32
    private let queue = DispatchQueue(label: "ai.xdive.live-line")
    private var source: DispatchSourceRead?
    private var heard = Data()
    /// Nothing is handed over once the socket is closed: its number may be another one's by then.
    private let isOpen = OSAllocatedUnfairLock(initialState: true)

    private init(_ socket: Int32) { self.socket = socket }

    deinit { if source == nil { Darwin.close(socket) } }

    /// Nil: nobody answers there, or not the service this app belongs to. It waits for the answer, so not on the main thread.
    static func open(_ path: String, session: String, token: String?, waits seconds: Int = 3) -> LiveLine? {
        guard let line = connected(to: path, waits: seconds).map(LiveLine.init) else { return nil }
        var ask = ["op": "live_picture", "session": session]
        var proof: String?
        if let token {
            let nonce = BrainLaunch.newOwnerToken() + "livepicture"  // the ending says what it is for, so it opens nothing else
            ask["owner_nonce"] = nonce
            ask["owner_proof"] = BrainLaunch.ownerProof(token: token, role: .app, nonce: nonce)
            proof = BrainLaunch.ownerProof(token: token, role: .brain, nonce: nonce)
        }
        guard line.say(ask), let answer = line.read()["value"] as? [String: Any] else { return nil }
        if let proof {
            guard let its = answer["owner_proof"] as? String, BrainLaunch.proofsMatch(its, proof) else { return nil }
        }
        return line
    }

    /// From now on `wish` hears how many pictures a second somebody wants, and `closed` when the service is gone.
    func listen(_ wish: @escaping (Int) -> Void, closed: @escaping () -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: socket, queue: queue)
        self.source = source
        let tell = { [weak self] in
            while let self, let line = self.nextLine() {
                if let wanted = (line["value"] as? [String: Any])?["pictures_a_second"] as? Int { wish(wanted) }
            }
        }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            if self.hear() { tell() } else { source.cancel() }
        }
        source.setCancelHandler { [self] in
            isOpen.withLock {
                $0 = false
                Darwin.close(socket)
            }
            closed()
        }
        source.resume()
        queue.async(execute: tell)  // what came with the first answer
    }

    /// Gives the service the right to look at this board, and only to look.
    func give(_ board: PictureBoard) -> Bool {
        isOpen.withLockUnchecked { $0 && board.handOver(to: socket, with: #"{"board":"live"}"#) }
    }

    func close() { source?.cancel() }

    // MARK: The socket

    private static func connected(to path: String, waits seconds: Int) -> Int32? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let name = Array(path.utf8)
        guard !name.isEmpty, name.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: name) }
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { return nil }
        var on: Int32 = 1, most = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &most, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(socket, SOL_SOCKET, SO_SNDTIMEO, &most, socklen_t(MemoryLayout<timeval>.size))
        _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
        let done = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard done == 0 else {
            Darwin.close(socket)
            return nil
        }
        return socket
    }

    private func say(_ what: [String: String]) -> Bool {
        guard var line = try? JSONSerialization.data(withJSONObject: what) else { return false }
        line.append(0x0A)
        return line.withUnsafeBytes { Darwin.send(socket, $0.baseAddress, $0.count, 0) } == line.count
    }

    /// The next whole line, waiting for it. Empty: none came.
    private func read() -> [String: Any] {
        while true {
            if let line = nextLine() { return line }
            guard hear() else { return [:] }
        }
    }

    private func hear() -> Bool {
        var some = [UInt8](repeating: 0, count: 1024)
        let n = Darwin.recv(socket, &some, some.count, 0)
        guard n > 0 else { return n < 0 && (errno == EINTR || errno == EAGAIN) && source != nil }
        heard.append(contentsOf: some[..<n])
        return heard.count < 65536
    }

    private func nextLine() -> [String: Any]? {
        guard let end = heard.firstIndex(of: 0x0A) else { return nil }
        let line = heard[heard.startIndex..<end]
        heard = Data(heard[heard.index(after: end)...])
        return (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] ?? [:]
    }
}
