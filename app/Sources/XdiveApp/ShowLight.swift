import AppKit
import Metal
import QuartzCore
import simd
import XdiveCore

/// Draws the light of one moment of a show (`Resources/ShowLight.metal`): on the stage's own layer, or as a picture.
@MainActor final class ShowLight {
    /// Laid out as in the shader.
    private struct Stage {
        var size = SIMD4<Float>(), house = SIMD4<Float>(), lamp = SIMD4<Float>(), pool = SIMD4<Float>(), mark = SIMD4<Float>()
        var upperAt = SIMD4<Float>(), lowerAt = SIMD4<Float>()
        var upperTurn = matrix_identity_float4x4, lowerTurn = matrix_identity_float4x4
        var eye = SIMD4<Float>(), looks = SIMD4<Float>(), counts = SIMD4<Int32>(), more = SIMD4<Int32>()
    }
    private struct Two { var at = SIMD4<Float>(), more = SIMD4<Float>() }

    /// Half the height the hall's camera sees at a distance of one.
    nonisolated static let view = 0.325
    nonisolated static let most = (glows: 12, windows: 14, rings: 6, screens: 8, opens: 4)

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let onStage, inPicture: MTLRenderPipelineState
    private let nothing: MTLTexture
    /// The pictures of the hall's screens; the person's own is the first.
    private var pictures: [MTLTexture] = []

    static let onScreen = MTLPixelFormat.rgba16Float

    init?(source: URL?) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(), let source, let words = try? String(contentsOf: source, encoding: .utf8) else { return nil }
        do {
            let library = try device.makeLibrary(source: words, options: nil)
            func pipeline(_ format: MTLPixelFormat) throws -> MTLRenderPipelineState {
                let how = MTLRenderPipelineDescriptor()
                how.vertexFunction = library.makeFunction(name: "showCorner")
                how.fragmentFunction = library.makeFunction(name: "showLight")
                how.colorAttachments[0].pixelFormat = format
                return try device.makeRenderPipelineState(descriptor: how)
            }
            (onStage, inPicture) = (try pipeline(Self.onScreen), try pipeline(.rgba32Float))
        } catch {
            NSLog("show: the light cannot be drawn: %@", "\(error)")
            return nil
        }
        let empty = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: 1, height: 1, mipmapped: false)
        guard let nothing = device.makeTexture(descriptor: empty) else { return nil }
        nothing.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: [UInt8](repeating: 0, count: 4), bytesPerRow: 4)
        (self.device, self.queue, self.nothing) = (device, queue, nothing)
    }

    /// Takes the pictures that hang in the hall, the person's own screen first.
    func hang(_ images: [CGImage]) {
        pictures = images.prefix(Self.most.screens).compactMap(texture)
        guard let buffer = queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() else { return }
        for picture in pictures where picture.mipmapLevelCount > 1 { blit.generateMipmaps(for: picture) }
        blit.endEncoding()
        buffer.commit()
        buffer.waitUntilCompleted()
    }

    private func texture(_ image: CGImage) -> MTLTexture? {
        let (wide, high) = (image.width, image.height), how = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: wide, height: high, mipmapped: true)
        how.usage = [.shaderRead, .renderTarget]
        guard let made = device.makeTexture(descriptor: how), let space = CGColorSpace(name: CGColorSpace.sRGB),
              let page = CGContext(data: nil, width: wide, height: high, bitsPerComponent: 8, bytesPerRow: wide * 4, space: space,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        page.draw(image, in: CGRect(x: 0, y: 0, width: wide, height: high))
        guard let bytes = page.data else { return nil }
        made.replace(region: MTLRegionMake2D(0, 0, wide, high), mipmapLevel: 0, withBytes: bytes, bytesPerRow: wide * 4)
        return made
    }

    // MARK: Drawing

    /// Draws a moment on the stage. `scale`: pixels for one point. `above`: how much brighter than white the display can be now.
    func draw(_ now: ShowNow, on layer: CAMetalLayer, scale: CGFloat, above: Double) {
        guard let next = layer.nextDrawable(), let buffer = queue.makeCommandBuffer() else { return }
        encode(now, into: next.texture, with: onStage, buffer, scale: scale, above: min(max(above, 1), 3), samples: 2)
        buffer.present(next)
        buffer.commit()
    }

    /// The same moment as a picture with a clear ground, for a file.
    func picture(_ now: ShowNow, scale: CGFloat, samples: Int = 4) -> CGImage? {
        let (wide, high) = (Int(now.stage.size.width * scale), Int(now.stage.size.height * scale))
        let how = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba32Float, width: wide, height: high, mipmapped: false)
        how.usage = [.renderTarget, .shaderRead]
        how.storageMode = .shared
        guard let paper = device.makeTexture(descriptor: how), let buffer = queue.makeCommandBuffer() else { return nil }
        encode(now, into: paper, with: inPicture, buffer, scale: scale, above: 1, samples: samples)
        buffer.commit()
        buffer.waitUntilCompleted()
        var light = [Float](repeating: 0, count: wide * high * 4)
        paper.getBytes(&light, bytesPerRow: wide * 16, from: MTLRegionMake2D(0, 0, wide, high), mipmapLevel: 0)
        // Light without cover stays as it is: colour may be more than its alpha, and lying over a picture it brightens it.
        let data = light.withUnsafeBytes { Data($0) } as CFData
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let from = CGDataProvider(data: data) else { return nil }
        return CGImage(width: wide, height: high, bitsPerComponent: 32, bitsPerPixel: 128, bytesPerRow: wide * 16, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
                       provider: from, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private func encode(_ now: ShowNow, into paper: MTLTexture, with pipeline: MTLRenderPipelineState, _ buffer: MTLCommandBuffer, scale: CGFloat, above: Double, samples: Int) {
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = paper
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let pen = buffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        func at(_ p: CGPoint) -> (Float, Float) { (Float(p.x * scale), Float(p.y * scale)) }
        let unit = now.stage.unit, light = now.light, metal = now.metal
        var s = Stage()
        s.size = SIMD4(Float(paper.width), Float(paper.height), Float(unit * scale), Float(now.alive))
        s.house = SIMD4(Float(light.dark), 1, Float(above), Float(samples))
        let (lamp, on) = (at(light.lamp), at(light.on))
        s.lamp = SIMD4(lamp.0, lamp.1, on.0, on.1)
        let wide = Float(light.wide * unit * scale)
        s.pool = SIMD4(wide, wide * 0.78, Float(light.beam), Float(light.pool))
        if metal.seen > 0 {
            let middle = at(metal.middle)
            s.mark = SIMD4(middle.0, middle.1, Float(metal.size * scale), Float(metal.seen))
            (s.upperAt, s.upperTurn) = Self.half(metal.upper)
            (s.lowerAt, s.lowerTurn) = Self.half(metal.lower)
        }
        var glows = now.glows.prefix(Self.most.glows).map { glow -> Two in
            let p = at(glow.at)
            return Two(at: SIMD4(p.0, p.1, Float(glow.far * scale), Float(glow.strong)), more: SIMD4(glow.colour, 1))
        }
        var windows = now.hall == nil ? now.stage.windows.prefix(Self.most.windows).map { window -> SIMD4<Float> in
            let p = at(CGPoint(x: window.midX, y: window.midY))
            return SIMD4(p.0, p.1, Float(window.width / 2 * scale), Float(window.height / 2 * scale))
        } : []
        var rings = now.rings.prefix(Self.most.rings).map { ring -> Two in
            let p = at(ring.from)
            return Two(at: SIMD4(p.0, p.1, Float(ring.far * scale), Float(ring.strong)), more: SIMD4(Float(46 * unit * scale), 0, 0, 0))
        }
        var screens: [Two] = []
        if let hall = now.hall, !pictures.isEmpty {
            s.eye = SIMD4(SIMD3<Float>(hall.eye), Float(hall.here))
            s.looks = SIMD4(SIMD3<Float>(hall.looks), Float(Self.view))
            screens = hall.screens.prefix(pictures.count).map {
                Two(at: SIMD4(Float($0.at.x), Float($0.at.y), Float($0.at.z), Float($0.yaw)), more: SIMD4(Float($0.half.width), Float($0.half.height), Float($0.lit), Float($0.corner)))
            }
        }
        var opens = now.opens.prefix(Self.most.opens).map { open -> Two in
            let middle = at(CGPoint(x: open.frame.midX, y: open.frame.midY))
            return Two(at: SIMD4(middle.0, middle.1, Float(open.frame.width / 2 * scale), Float(open.frame.height / 2 * scale)), more: SIMD4(Float(open.corner * scale), Float(open.strong), 0, 0))
        }
        s.counts = SIMD4(Int32(glows.count), Int32(windows.count), Int32(rings.count), Int32(screens.count))
        s.more.x = Int32(opens.count)
        // The shader's arrays are never empty.
        if glows.isEmpty { glows = [Two()] }
        if windows.isEmpty { windows = [SIMD4()] }
        if rings.isEmpty { rings = [Two()] }
        if screens.isEmpty { screens = [Two(at: SIMD4(), more: SIMD4(1, 1, 0, 0))] }
        if opens.isEmpty { opens = [Two()] }
        pen.setRenderPipelineState(pipeline)
        pen.setFragmentBytes(&s, length: MemoryLayout<Stage>.stride, index: 0)
        pen.setFragmentBytes(glows, length: MemoryLayout<Two>.stride * glows.count, index: 1)
        pen.setFragmentBytes(windows, length: MemoryLayout<SIMD4<Float>>.stride * windows.count, index: 2)
        pen.setFragmentBytes(rings, length: MemoryLayout<Two>.stride * rings.count, index: 3)
        pen.setFragmentBytes(screens, length: MemoryLayout<Two>.stride * screens.count, index: 4)
        pen.setFragmentBytes(opens, length: MemoryLayout<Two>.stride * opens.count, index: 5)
        for place in 0..<Self.most.screens { pen.setFragmentTexture(place < pictures.count ? pictures[place] : nothing, index: place) }
        pen.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        pen.endEncoding()
    }

    private static func half(_ half: Show.HalfNow) -> (SIMD4<Float>, simd_float4x4) {
        func turn(_ by: Double, _ axis: SIMD3<Float>) -> simd_quatf { simd_quatf(angle: Float(by), axis: axis) }
        let whole = turn(half.yaw, [0, 1, 0]) * turn(half.pitch, [1, 0, 0]) * turn(half.roll, [0, 0, 1])
        return (SIMD4(SIMD3<Float>(half.at), 0), simd_float4x4(whole))
    }
}

/// Everything there is to see in one moment, ready to be drawn.
struct ShowNow {
    struct Glow { var at: CGPoint, far: CGFloat, strong: Double, colour: SIMD3<Float> }
    /// Something on the desktop that stays bright while the rest is dark.
    struct Open: Equatable { var frame: CGRect, corner: CGFloat, strong: Double }
    struct HallNow {
        struct Screen { var who: String, at: SIMD3<Double>, half: CGSize, yaw, lit, corner: Double }
        /// How much of it is there: it comes and goes over the desktop it looks like.
        var here: Double
        /// How far the camera is from home: 0 to 1, and a little more while it drifts.
        var away: Double
        var eye, looks: SIMD3<Double>
        var screens: [Screen]

        /// Where a point of the hall is seen on the stage, and how big a length of one is there, in points.
        func seen(_ point: SIMD3<Double>, on stage: CGSize) -> (at: CGPoint, one: CGFloat)? {
            let ahead = simd_normalize(looks - eye), right = simd_normalize(simd_cross(ahead, SIMD3(0, 1, 0))), up = simd_cross(right, ahead), to = point - eye
            let deep = simd_dot(to, ahead)
            guard deep > 0.01 else { return nil }
            let one = stage.height / 2 / (deep * ShowLight.view)
            return (CGPoint(x: stage.width / 2 + simd_dot(to, right) * one, y: stage.height / 2 - simd_dot(to, up) * one), CGFloat(one))
        }
    }

    /// Where the film is, and how long everything has been breathing: that goes on while the film waits.
    var time, alive: Double
    var stage: ShowStage
    var light: Show.LightNow
    var metal: Show.MetalNow
    var rings: [(from: CGPoint, far: CGFloat, strong: Double)]
    var seen: [Show.Seen]
    var glows: [Glow]
    var page: Show.PageNow?
    var ink: [Show.InkNow]
    var hall: HallNow?
    var opens: [Open] = []
    /// What the person is called, and their own card while it is open.
    var name: String
    var you: Show.Card?
    /// How much of everything is gone for a moment.
    private(set) var veil = 0.0

    init(_ show: Show, at time: Double, alive: Double? = nil, on stage: ShowStage, name: String) {
        let alive = alive ?? time
        (self.time, self.alive, self.stage, self.name) = (time, alive, stage, name)
        you = name.isEmpty ? nil : show.cards.last { $0.who == "you" && $0.at <= time && time < $0.until + 0.3 }
        (light, metal, rings, seen) = (show.light(at: time, on: stage), show.metal(at: time, alive: alive, on: stage), show.rings(at: time, on: stage), show.seen(at: time, alive: alive, on: stage))
        (page, ink) = (show.page(at: time, on: stage), show.ink(at: time, on: stage))
        hall = HallNow(show, at: time, on: stage)
        if let hall {
            metal.seen *= 1 - hall.here
            for at in seen.indices { Self.step(&seen[at], back: hall, show, on: stage, at: time, alive: alive, pace: Double(at)) }
        }
        glows = seen.map { one in
            let landed = one.act.map { _ in max(0, 1 - one.since / 0.5) } ?? 0, loud = one.speaks == nil ? 0.0 : 0.5
            return Glow(at: one.tip, far: (150 + 60 * landed + 50 * loud) * stage.unit * one.scale, strong: one.here * (0.62 + 0.5 * landed + loud), colour: Self.light(show.cast[one.who]?.colour ?? "#FFFFFF"))
        }
    }

    /// Nothing but light.
    init(_ light: Show.LightNow, alive: Double, on stage: ShowStage) {
        (time, self.alive, self.stage, self.light, metal, name) = (0, alive, stage, light, Show.MetalNow(), "")
        (rings, seen, glows, ink) = ([], [], [], [])
    }

    /// The stage goes dark, and whoever is on it with it.
    mutating func dim(by part: Double) {
        guard part > 0 else { return }
        veil = part
        light.dark = 1 - (1 - light.dark) * (1 - part)
        (light.beam, light.pool, metal.seen) = (light.beam * (1 - part), light.pool * (1 - part), metal.seen * (1 - part))
        for at in glows.indices { glows[at].strong *= 1 - part }
        for at in rings.indices { rings[at].strong *= 1 - part }
        hall?.here *= 1 - part
    }

    /// They are on the person's screen and get small with it. As their light goes on, friends go to their own screens and the AIs come
    /// out and stand before it.
    private static func step(_ one: inout Show.Seen, back hall: HallNow, _ show: Show, on stage: ShowStage, at time: Double, alive: Double, pace: Double) {
        let wide = stage.size.width, high = stage.size.height
        if let mine = hall.seen(SIMD3(one.tip.x / wide - 0.5, (high / 2 - one.tip.y) / wide, 0.004), on: stage.size) { (one.tip, one.scale) = (mine.at, Double(mine.one / wide)) }
        let there: (at: CGPoint, scale: Double), began: Double
        if let screen = hall.screens.first(where: { $0.who == one.who }), let row = show.hall.screens.first(where: { $0.who == one.who }) {
            let x = screen.half.width * (0.1 + 0.4 * sin(alive * 0.8 + pace * 2)), y = screen.half.height * (0.1 + 0.4 * cos(alive * 0.65 + pace))
            guard let on = hall.seen(screen.at + SIMD3(cos(screen.yaw) * x, y, -sin(screen.yaw) * x), on: stage.size) else { return }
            (there, began) = ((on.at, Double(on.one / wide)), row.at)
        } else if let row = show.hall.faces.first(where: { $0.who == one.who }), let on = hall.seen(SIMD3(row.x, row.y, row.z), on: stage.size) {
            let sway = CGPoint(x: sin(alive * 1.13 + pace * 3) * 5 * stage.unit, y: cos(alive * 0.87 + pace * 2) * 4 * stage.unit)
            (there, began) = ((CGPoint(x: on.at.x + sway.x, y: on.at.y + sway.y), row.size), row.at)
        } else { return }
        let part = ShowEase.back(min(max((time - began + 0.55) / 0.55, 0), 1)) * min(max(hall.away * 2.2, 0), 1)
        one.tip = Show.mix(one.tip, there.at, part)
        one.scale += (there.scale - one.scale) * part
    }

    /// `#RRGGBB` as light.
    static func light(_ hex: String) -> SIMD3<Float> {
        let number = UInt32(hex.dropFirst(), radix: 16) ?? 0xFFFFFF
        return SIMD3(Float(number >> 16 & 255), Float(number >> 8 & 255), Float(number & 255)) / 255
    }
}

extension ShowNow.HallNow {
    /// The hall in widths of the person's own screen, which stands in the middle and faces you.
    init?(_ show: Show, at time: Double, on stage: ShowStage) {
        guard let back = show.back(at: time) else { return nil }
        let shape = stage.size.height / stage.size.width, home = shape / 2 / ShowLight.view, hall = show.hall
        here = min((time - hall.at) / 0.2, max((hall.until - time) / 0.35, 0), 1)
        away = back
        // On a narrow screen it stands further away, so that everybody's screen is in the picture.
        eye = SIMD3(hall.camera[0] * back, hall.camera[1] * back, home + hall.camera[2] * back * max(1, 1.55 * shape))
        looks = SIMD3(hall.looks[0], hall.looks[1], 0) * min(back, 1)
        screens = [Screen(who: "you", at: .zero, half: CGSize(width: 0.5, height: shape / 2), yaw: 0, lit: 1, corner: 0.012 * min(back * 3, 1))] + hall.screens.map {
            let on = min(max((time - $0.at) / 0.5, 0), 1)
            // A lamp that catches: it is there, dips, and stays.
            return Screen(who: $0.who, at: SIMD3($0.x, $0.y, $0.z), half: CGSize(width: $0.wide / 2, height: $0.wide * shape / 2), yaw: $0.yaw * .pi / 180,
                          lit: on >= 1 ? 1 : ShowEase.out(on) * (1 - 0.35 * sin(on * .pi * 3) * (1 - on)), corner: 0.010)
        }
    }
}
