// What the graphics layers of a real stage on a real display say of themselves, every two seconds. Copied beside the stage's tests by paints.sh.
import AppKit
import WebKit
import XCTest
@testable import MomentStage

@MainActor final class PaintsProbe: XCTestCase {
    private static let listener = """
    window.heardHere = []; window.draws = 0; window.frames = 0;
    const note = (words) => { if (heardHere.length < 60) heardHere.push(`${Math.round(performance.now())}: ${words}`); };
    for (const how of ['warn', 'error']) { const was = console[how]; console[how] = (...all) => { note(`${how} ${all.join(' ')}`); was.apply(console, all); }; }
    addEventListener('unhandledrejection', (e) => note(`rejected ${e.reason?.message ?? e.reason}`));
    addEventListener('webglcontextlost', () => note('context lost'), true);
    addEventListener('webglcontextrestored', () => note('context restored'), true);
    const G = WebGL2RenderingContext.prototype, get = HTMLCanvasElement.prototype.getContext;
    window.contexts = new Set();
    HTMLCanvasElement.prototype.getContext = function (kind, ...more) {
      const from = performance.now(), it = get.call(this, kind, ...more);
      if (kind === 'webgl2' && !contexts.has(it)) { note(`webgl2 ${it ? 'came' : 'NOTHING'} after ${Math.round(performance.now() - from)} ms`); if (it) { contexts.add(it); note(`card ${it.getParameter(it.RENDERER)}`); } }
      return it;
    };
    for (const name of ['getProgramParameter', 'compileShader', 'linkProgram', 'finish', 'readPixels', 'texSubImage3D', 'generateMipmap']) {
      const was = G[name];
      G[name] = function (...all) { const from = performance.now(), it = was.apply(this, all), ms = performance.now() - from; if (ms > 60) note(`${name} took ${Math.round(ms)} ms, said ${it}`); return it; };
    }
    for (const name of ['drawArrays', 'drawArraysInstanced', 'drawElements']) { const was = G[name]; G[name] = function (...all) { window.draws += 1; return was.apply(this, all); }; }
    const tick = () => { window.frames += 1; requestAnimationFrame(tick); }; requestAnimationFrame(tick);
    """
    private static let question = """
    JSON.stringify({ at: Math.round(performance.now()), frames, draws, density: devicePixelRatio, wide: innerWidth, tall: innerHeight, seen: document.visibilityState,
      layers: [...contexts].map((gl) => ({ lost: gl.isContextLost(), error: gl.getError(), on: gl.canvas.isConnected, wide: gl.canvas.width, tall: gl.canvas.height, box: Object.values(gl.canvas.getBoundingClientRect().toJSON()).slice(0, 4).map(Math.round) })),
      said: heardHere.splice(0) })
    """

    func testWhatTheLayersSay() throws {
        let tool = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../..").standardizedFileURL
        let all = try XCTUnwrap(NSScreen.main).visibleFrame, wide = (all.width / 2).rounded(.down) - 2, tall = min(all.height, wide * 0.625)
        let row: [String: Any] = ["id": "looks", "words": "A coin and water.", "do": [
            ["play": "picture:gold-coin", "for": "stay", "with": ["size": 0.3]], ["play": "effect:water", "for": "stay"], ["text": "Hello", "for": "stay"]]]
        var rigs: [Rig] = []
        defer { rigs.forEach { $0.close() } }
        let began = Date()
        for side in 0..<2 {
            let rig = try Rig(files: tool), frame = CGRect(x: all.minX + CGFloat(side) * (wide + 4), y: all.maxY - tall, width: wide, height: tall)
            rigs.append(rig)
            rig.screens = [Screen(id: 1, frame: frame)]
            rig.mouse = CGPoint(x: frame.midX, y: frame.midY)
            rig.stage.prepare = { $0.configuration.userContentController.addUserScript(WKUserScript(source: Self.listener, injectionTime: .atDocumentStart, forMainFrameOnly: true)) }
            rig.stage.play(row, with: ["key": "k", "by": "Juno"])
            for _ in 0..<(side == 0 ? 9 : 14) {
                rigs.forEach { $0.pause(2 / Double(rigs.count)) }
                for (n, one) in rigs.enumerated() {
                    one.stage.live.first?.webView.evaluateJavaScript(Self.question) { print("PAINTS \(Int(Date().timeIntervalSince(began))) s, stage \(n): \($0 ?? $1 ?? "nothing")") }
                }
            }
        }
        rigs[0].pause(1)
    }
}
