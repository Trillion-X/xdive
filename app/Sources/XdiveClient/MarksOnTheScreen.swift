import AppKit
import Foundation
import ScreenLookMacChrome
import XdiveCore
import os

/// What an AI draws on the screen (`mark.show`, `mark.clear`): each spot is checked, the AI is told what will be seen, then
/// the hand sends its strokes to the drawing layer.
extension ClientSession {
    /// The answer to what an AI asked for on the screen, sent before anything is drawn.
    func answer(_ cmdID: String, ok: Bool = true, _ observed: some Encodable) {
        send(EventType.commandResults, CommandResults(results: [CommandResult(cmdID: cmdID, ok: ok, at: clock.now(), observed: try? JSONValue.from(observed))]))
    }

    /// `mark.show`: each spot is checked off the main thread, registered in `LiveMarks` first so the renderer owns the
    /// visible result, and only then answered with truthful `painted` vs `accepted` vs `unavailable` outcomes.
    func showMarks(_ m: MarkShow) {
        guard seenCmds.take(m.cmd_id) else {
            events.log("cmd \(m.cmd_id): delivered again, not run")
            return
        }
        if let edit = m.edit {
            Task { @MainActor in
                guard let o = self.overlay, self.config.captureMode == .screen, self.config.drawingsVisible,
                      o.things.shows(m.by), let result = await o.screenLayer.editInk(m.by, edit: edit, display: self.latest?.display.id ?? self.ownDisplay.id),
                      result != .bool(false) else {
                    self.answer(m.cmd_id, ok: false, JSONValue.null)
                    return
                }
                self.answer(m.cmd_id, ["drawing": result])
            }
            return
        }
        // Without a screen overlay, nothing can be painted: fail truthfully instead of returning fake success.
        let sharing = m.marks.contains { $0.at?.first?.global == true }
        guard let o = overlay else {
            answer(m.cmd_id, MarkResult(marks: m.marks.map {
                MarkOutcome(id: $0.id, ok: false, why: $0.kind == .cover ? "seen" : "no_overlay", state: "unavailable")
            }, cleared: nil))
            return
        }
        if o.screenLayer.isPaused {
            answer(m.cmd_id, MarkResult(marks: m.marks.map {
                MarkOutcome(id: $0.id, ok: false, why: "paused", state: "unavailable")
            }, cleared: nil))
            return
        }
        let mapping = latest ?? Displays.mapping(for: ownDisplay)
        let displayID = ownDisplay.id
        let requests = m.marks.map { mark in
            MarkRequest(mark: mark, by: m.by, at: (mark.at ?? []).map { markSource($0, mapping) }, to: mark.to.map { markSource($0, mapping) })
        }
        let sight = MarkSight(), around = tables.newest.compactMap { MarkSight.frame($0.snapshot.frame) }
        axWork.async { [weak self] in
            guard let self else { return }
            self.hideCovered(requests.map { self.checkMark($0, sight: sight) }) { checked in
                Task { @MainActor in
                    var refused = Set<String>()
                    for path in Set(m.marks.compactMap(\.layer)) {
                        let check = JSONValue.object(["action": "canDraw", "layer": .string(path)])
                        if await o.screenLayer.editInk(m.by, edit: check, display: mapping.display.id) != .bool(true) {
                            refused.insert(path)
                        }
                    }
                    var visible = o.things.shows(m.by) && !o.screenLayer.isPaused
                    if sharing {
                        let check = JSONValue.object(["action": "canDraw"])
                        let allowed = await o.screenLayer.editInk(m.by, edit: check, display: mapping.display.id)
                        visible = visible && allowed == .bool(true)
                    }
                    let accepted = checked.map { result, mark -> (MarkOutcome, NewMark?) in
                        guard visible, mark?.layer.map(refused.contains) != true else {
                            return (MarkOutcome(id: result.id, ok: false, why: "hidden", state: "unavailable"), nil)
                        }
                        return (result, mark)
                    }
                    let now = BuddyModel.now
                    o.marks.show(accepted.compactMap { $0.1 }, around: around, now: now)
                    o.marks.step(now: now)
                    let shownByID = Dictionary(uniqueKeysWithValues: o.marks.shown.map { ($0.id, $0) })
                    let outcomes: [MarkOutcome] = accepted.map { outcome, newMark in
                        guard outcome.ok, let newMark else {
                            return MarkOutcome(id: outcome.id, ok: false, why: outcome.why, spot: outcome.spot, state: outcome.state ?? "refused")
                        }
                        let live = shownByID[outcome.id]
                        let isPainted = live.map { $0.opacity > 0 || $0.drawn > 0 } ?? false
                        return MarkOutcome(
                            id: outcome.id,
                            ok: true,
                            state: isPainted ? "painted" : "accepted",
                            display: displayID,
                            seconds: newMark.seconds
                        )
                    }
                    self.answer(m.cmd_id, MarkResult(marks: outcomes, cleared: nil))
                }
            }
        }
    }

    /// What a mark covers is black for everybody who watches this screen before its AI hears that it is covered. When somebody could
    /// still see it, nothing is drawn, and the AI hears that. `then` runs on main.
    private func hideCovered(_ checked: [(MarkOutcome, NewMark?)], then: @escaping ([(MarkOutcome, NewMark?)]) -> Void) {
        var checked = checked
        let look: MarkLook = MacLook.current.rows()
        let all = DispatchGroup(), seen = OSAllocatedUnfairLock(initialState: Set<Int>())
        for index in checked.indices {
            guard let mark = checked[index].1, mark.kind == .cover, !mark.at.isEmpty else { continue }
            all.enter()
            checked[index].1?.cover = mask.cover(.init(covering: mark.at, room: CGFloat(look.room.cover))) { isBlack in
                if !isBlack { seen.withLock { _ = $0.insert(index) } }
                all.leave()
            }
        }
        all.notify(queue: .main) { [checked] in
            let still = seen.withLock { $0 }
            then(checked.enumerated().map { still.contains($0) ? (MarkOutcome(id: $1.0.id, ok: false, why: "seen"), nil) : $1 })
        }
    }

    /// `mark.clear`: one AI's marks, or all of them when no id is named.
    func clearMarks(_ c: MarkClear) {
        guard seenCmds.take(c.cmd_id) else {
            events.log("cmd \(c.cmd_id): delivered again, not run")
            return
        }
        guard !c.by.isEmpty else { answer(c.cmd_id, ok: false, JSONValue.null); return }
        Task { @MainActor in
            let place = c.in.map { $0.count == 4 ? CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) : .null }
            let moving = self.overlay?.marks.clear(by: c.by, ids: c.ids ?? [], in: place) ?? 0
            let saved = await self.overlay?.screenLayer.clearInk(c.by, ids: c.ids ?? [], area: c.in) ?? 0
            self.answer(c.cmd_id, MarkResult(marks: nil, cleared: moving + saved))
        }
    }

    /// A spot as this app reads it now: its rectangle in points, and the thing it is on, from the table.
    func markSource(_ spot: MarkSpotWire, _ newest: Mapping) -> MarkSpotSource {
        if spot.drawing != nil || spot.global == true {
            let rect = CGRect(x: spot.x, y: spot.y, width: spot.w, height: spot.h).standardized
            return MarkSpotSource(rect: rect, thing: .none, words: spot.words)
        }
        var mapping = newest
        if let of = spot.of, of.count == 2, of.allSatisfy({ (1...100_000).contains($0) }) { (mapping.shotW, mapping.shotH) = (Int(of[0]), Int(of[1])) }
        let a = mapping.toGlobal(spot.x, spot.y), b = mapping.toGlobal(spot.x + spot.w, spot.y + spot.h)
        let rect = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized
        guard let table = spot.table, let n = spot.n else { return MarkSpotSource(rect: rect, thing: .none, words: spot.words) }
        guard let entry = tables.lookup(table: table, n: n), let listed = MarkSight.frame(entry.snapshot.frame) else {
            return MarkSpotSource(rect: rect, thing: .missing, words: spot.words)
        }
        let own = entry.snapshot.pid == getpid() ? OwnThing.all.first { $0.key == entry.snapshot.name } : nil
        let its = entry.info, isWhole = spot.words == nil && [spot.x, spot.y, spot.w, spot.h] == [its.x, its.y, its.w, its.h].map(Double.init)
        return MarkSpotSource(rect: rect, thing: own.map { .own($0, listed: listed) } ?? .node(entry.ref, listed: listed), words: spot.words, isWhole: isWhole)
    }

    /// One mark, checked off the main thread. A refused spot refuses the mark and says which spot and why.
    func checkMark(_ request: MarkRequest, sight: MarkSight) -> (MarkOutcome, NewMark?) {
        let id = request.mark.id
        var spots: [MarkSpot] = []
        for (index, source) in request.at.enumerated() {
            switch checkMarkSpot(source, sight: sight, isCover: request.mark.kind == .cover) {
            case .refused(let why): return (MarkOutcome(id: id, ok: false, why: why, spot: index), nil)
            case .ok(let spot): spots.append(spot)
            }
        }
        var to: MarkSpot?
        if let source = request.to {
            switch checkMarkSpot(source, sight: sight) {
            case .refused(let why): return (MarkOutcome(id: id, ok: false, why: why, spot: request.at.count), nil)
            case .ok(let spot): to = spot
            }
        }
        let look: MarkLook = MacLook.current.rows()
        if request.mark.kind == .draw, request.mark.draw.flatMap({ MarkShape.path($0, in: MarkSight.whole, look) }) == nil {
            return (MarkOutcome(id: id, ok: false, why: "unreadable"), nil)
        }
        let mark = NewMark(id: id, by: request.by, kind: request.mark.kind, at: spots, to: to, text: request.mark.text,
                           number: request.mark.number, path: request.mark.draw,
                           view: request.mark.view.flatMap { $0.count == 2 ? CGSize(width: $0[0], height: $0[1]) : nil },
                           seconds: request.mark.seconds, says: request.mark.says, color: request.mark.color, width: request.mark.width,
                           layer: request.mark.layer, on: request.mark.at?.compactMap(\.drawing).first)
        return (MarkOutcome(id: id, ok: true), mark)
    }

    /// One spot: its thing is there, it is on the screen, no other program's window lies over its middle, and it is not over a
    /// password field. Where it is now, and how it is looked at again, when it stands on a thing.
    func checkMarkSpot(_ source: MarkSpotSource, sight: MarkSight, isCover: Bool = false) -> MarkSpotCheck {
        var rect = source.rect
        var owner: pid_t?
        var look: (@Sendable () -> MarkPlace)?
        var now: (@Sendable () -> SecureFieldMask.Field.Now)?
        var thingless = false
        switch source.thing {
        case .missing:
            return .refused("gone")
        case .none:
            thingless = true
        case .own(let thing, let listed):
            // Only xdive itself knows where that is, and only main can ask it.
            let share = MarkSight.share(of: source.rect, in: listed)
            let look: @Sendable () -> MarkPlace = {
                let place = AsksItself.onMain(within: AsksItself.longest, otherwise: MarkPlace.hidden) { MainActor.assumeIsolated { OwnControls.place(of: thing) } }
                return if case .at(let frame) = place { .at(MarkSight.rect(share, in: frame)) } else { place }
            }
            switch look() {
            case .gone: return .refused("gone")
            case .hidden, .silent: return .refused("covered")
            case .at(let rect): return sight.onDisplay(CGPoint(x: rect.midX, y: rect.midY)) ? .ok(MarkSpot(rect: rect, look: look, now: nil, app: getpid())) : .refused("off_screen")
            }
        case .node(let node, let listed):
            guard let snapshot = ElementReader.snapshot(node), let frame = MarkSight.frame(snapshot.frame) else { return .refused("gone") }
            var share = MarkSight.share(of: source.rect, in: listed)
            if let words = source.words {
                // The words are read where the thing is now; none found, or a secure field, means the whole thing.
                let found = AXSearch.isSecure(role: node.role, subrole: node.subrole) ? nil : MarkSight.wordsRect(of: node, words: words)
                share = found.map { MarkSight.share(of: $0, in: frame) } ?? MarkSight.whole
            }
            rect = MarkSight.rect(share, in: frame)
            owner = snapshot.pid
            let thing = MarkThingLook(node: node, share: share, isWhole: source.isWhole, size: frame.size, sight: sight, isCover: isCover)
            look = { thing.place() }
            if snapshot.pid != getpid() { now = { thing.now() } }  // xDive's own are never asked beside main
        }
        let middle = CGPoint(x: rect.midX, y: rect.midY)
        guard sight.onDisplay(middle) else { return .refused("off_screen") }
        let found = drawLookup(middle, owner, thingless)
        if SecureFields.covers(rect, fields: found.fields) { return .refused("password") }
        if sight.covered(middle, owner: owner ?? found.window?.pid) { return .refused("covered") }
        return .ok(MarkSpot(rect: rect, look: look, now: now, app: owner))
    }
}
