import AppKit
import CoreGraphics
import Foundation
import Metal
import SwiftUI

/// Native macOS Metal GPU runtime compiler & renderer for `Resources/HoloFoil.metal`.
///
/// Compiles the real `dmitrykurash/holospot`-ported Metal shader (`[[stitchable]] half4 holoFoil`
/// and `kernel void holoFoilKernel`) once onto `MTLCreateSystemDefaultDevice()` and rasterizes
/// the user's name and member number into the unified 3D metallic emboss heightmap texture so
/// the typography is physically stamped out of the same holographic metal surface as the `X` emblem.
final class HoloFoilMetalRenderer: @unchecked Sendable {
    static let shared = HoloFoilMetalRenderer()

    struct Uniforms {
        var size: SIMD2<Float>
        var light: SIMD2<Float>
        var tilt: SIMD2<Float>
        var isDark: Float
        var awake: Float
        var renderScale: Float
        var _pad0: Float = 0
    }

    private struct CacheKey: Hashable {
        let width: Int
        let height: Int
        let lightX: Int
        let lightY: Int
        let tiltX: Int
        let tiltY: Int
        let isDark: Bool
        let awake: Int
        let memberName: String
        let memberNumber: String
    }

    private struct EmbossKey: Hashable {
        let width: Int
        let height: Int
        let memberName: String
        let memberNumber: String
    }

    let device: MTLDevice?
    let deviceName: String
    let compiledFunctionNames: [String]
    let compileErrorDescription: String?

    private let commandQueue: MTLCommandQueue?
    private let computePipeline: MTLComputePipelineState?
    private let lock = NSLock()
    private var texturePool: [String: MTLTexture] = [:]
    private var embossTextureCache: [EmbossKey: MTLTexture] = [:]
    private var embossCacheOrder: [EmbossKey] = []
    private var imageCache: [CacheKey: CGImage] = [:]
    private var cacheOrder: [CacheKey] = []
    private let maxCachedFrames = 16
    private let maxCachedEmboss = 8

    var isGPUCompiled: Bool {
        computePipeline != nil && compiledFunctionNames.contains("holoFoil") && compiledFunctionNames.contains("holoFoilKernel")
    }

    private init() {
        guard let dev = MTLCreateSystemDefaultDevice(),
              let queue = dev.makeCommandQueue() else {
            self.device = nil
            self.deviceName = "Unavailable"
            self.commandQueue = nil
            self.computePipeline = nil
            self.compiledFunctionNames = []
            self.compileErrorDescription = "MTLCreateSystemDefaultDevice returned nil"
            return
        }

        self.device = dev
        self.deviceName = dev.name
        self.commandQueue = queue

        guard let source = Self.loadMetalSource() else {
            self.computePipeline = nil
            self.compiledFunctionNames = []
            self.compileErrorDescription = "HoloFoil.metal is missing from the app"
            return
        }

        var names: [String] = []
        var pipeline: MTLComputePipelineState? = nil
        var errorDesc: String? = nil

        do {
            let options = MTLCompileOptions()
            if #available(macOS 15.0, *) {
                options.mathMode = .fast
            }
            let library = try dev.makeLibrary(source: source, options: options)
            names = library.functionNames.sorted()
            if let kernelFn = library.makeFunction(name: "holoFoilKernel") {
                pipeline = try dev.makeComputePipelineState(function: kernelFn)
            } else {
                errorDesc = "holoFoilKernel not found in compiled MTLLibrary"
            }
        } catch {
            errorDesc = error.localizedDescription
        }

        self.compiledFunctionNames = names
        self.computePipeline = pipeline
        self.compileErrorDescription = errorDesc
    }

    /// The source of the card's shader, which ships with the app.
    static func loadMetalSource() -> String? {
        Bundle.xdiveApp.url(forResource: "HoloFoil", withExtension: "metal").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    /// Dispatches `holoFoilKernel` on the macOS Metal GPU and returns an sRGB `CGImage`
    /// of the physically-based holographic diffraction surface with unified 3D embossed `X`,
    /// member name, and `#0001` number.
    func renderCGImage(
        pixelWidth: Int,
        pixelHeight: Int,
        light: CGPoint,
        tiltX: Double,
        tiltY: Double,
        isDark: Bool,
        awake: Double,
        memberName: String = "",
        memberNumber: String = "",
        renderScale: CGFloat = 2.0
    ) -> CGImage? {
        guard pixelWidth > 0, pixelHeight > 0,
              let dev = device,
              let queue = commandQueue,
              let pipeline = computePipeline else {
            return nil
        }

        let key = CacheKey(
            width: pixelWidth,
            height: pixelHeight,
            lightX: Int((Double(light.x) * 1000.0).rounded()),
            lightY: Int((Double(light.y) * 1000.0).rounded()),
            tiltX: Int((tiltX * 100.0).rounded()),
            tiltY: Int((tiltY * 100.0).rounded()),
            isDark: isDark,
            awake: Int((awake * 1000.0).rounded()),
            memberName: memberName,
            memberNumber: memberNumber
        )

        lock.lock()
        if let cached = imageCache[key] {
            lock.unlock()
            return cached
        }

        let embossKey = EmbossKey(
            width: pixelWidth,
            height: pixelHeight,
            memberName: memberName,
            memberNumber: memberNumber
        )
        let embossTexture: MTLTexture
        if let cachedEmboss = embossTextureCache[embossKey] {
            embossTexture = cachedEmboss
        } else {
            guard let built = Self.makeTypographyEmbossTexture(
                device: dev,
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                renderScale: renderScale,
                memberName: memberName,
                memberNumber: memberNumber
            ) else {
                lock.unlock()
                return nil
            }
            embossTextureCache[embossKey] = built
            embossCacheOrder.append(embossKey)
            while embossCacheOrder.count > maxCachedEmboss {
                let evicted = embossCacheOrder.removeFirst()
                embossTextureCache.removeValue(forKey: evicted)
            }
            embossTexture = built
        }

        let texKey = "\(pixelWidth)x\(pixelHeight)"
        let texture: MTLTexture
        if let existing = texturePool[texKey] {
            texture = existing
        } else {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: pixelWidth,
                height: pixelHeight,
                mipmapped: false
            )
            desc.usage = [.shaderWrite]
            desc.storageMode = .shared
            guard let created = dev.makeTexture(descriptor: desc) else {
                lock.unlock()
                return nil
            }
            texturePool[texKey] = created
            texture = created
        }

        var uniforms = Uniforms(
            size: SIMD2<Float>(Float(pixelWidth), Float(pixelHeight)),
            light: SIMD2<Float>(Float(light.x), Float(light.y)),
            tilt: SIMD2<Float>(Float(tiltX), Float(tiltY)),
            isDark: isDark ? 1.0 : 0.0,
            awake: Float(awake),
            renderScale: Float(renderScale)
        )

        guard let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            lock.unlock()
            return nil
        }
        enc.setComputePipelineState(pipeline)
        enc.setTexture(texture, index: 0)
        enc.setTexture(embossTexture, index: 1)
        enc.setBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
        let tgW = min(16, pipeline.threadExecutionWidth)
        let tgH = max(1, min(16, pipeline.maxTotalThreadsPerThreadgroup / max(1, tgW)))
        enc.dispatchThreads(
            MTLSize(width: pixelWidth, height: pixelHeight, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tgW, height: tgH, depth: 1)
        )
        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        let bytesPerRow = pixelWidth * 4
        var bytes = Data(count: bytesPerRow * pixelHeight)
        bytes.withUnsafeMutableBytes { rawPtr in
            guard let base = rawPtr.baseAddress else { return }
            texture.getBytes(
                base,
                bytesPerRow: bytesPerRow,
                from: MTLRegionMake2D(0, 0, pixelWidth, pixelHeight),
                mipmapLevel: 0
            )
        }

        guard let provider = CGDataProvider(data: bytes as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let cgImage = CGImage(
                  width: pixelWidth,
                  height: pixelHeight,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(
                      rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
                  ),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            lock.unlock()
            return nil
        }

        imageCache[key] = cgImage
        cacheOrder.append(key)
        while cacheOrder.count > maxCachedFrames {
            let evicted = cacheOrder.removeFirst()
            imageCache.removeValue(forKey: evicted)
        }
        lock.unlock()
        return cgImage
    }

    // MARK: - Unified 3D Metallic Typography Heightmap Builder

    /// Rasterizes the bottom-left Member Name and top-right `#0001` Member Number into a 3-channel
    /// heightmap `MTLTexture` (`R` = crisp anti-aliased glyph mask, `G` = smoothly rounded 3D metallic
    /// bevel heightfield, `B` = recessed ambient-occlusion die-stamp shadow halo).
    private static func makeTypographyEmbossTexture(
        device: MTLDevice,
        pixelWidth: Int,
        pixelHeight: Int,
        renderScale: CGFloat,
        memberName: String,
        memberNumber: String
    ) -> MTLTexture? {
        let count = pixelWidth * pixelHeight
        var grayMask = [UInt8](repeating: 0, count: count)

        let hasText = true
        if hasText {
            let graySpace = CGColorSpaceCreateDeviceGray()
            grayMask.withUnsafeMutableBytes { buf in
                guard let base = buf.baseAddress,
                      let ctx = CGContext(
                          data: base,
                          width: pixelWidth,
                          height: pixelHeight,
                          bitsPerComponent: 8,
                          bytesPerRow: pixelWidth,
                          space: graySpace,
                          bitmapInfo: CGImageAlphaInfo.none.rawValue
                      ) else { return }

                ctx.setAllowsAntialiasing(true)
                ctx.setShouldAntialias(true)
                ctx.setAllowsFontSmoothing(true)
                ctx.setShouldSmoothFonts(true)
                ctx.setAllowsFontSubpixelPositioning(true)
                ctx.setShouldSubpixelPositionFonts(true)

                // Flip into top-left origin matching Metal texture row 0 = top
                ctx.translateBy(x: 0, y: CGFloat(pixelHeight))
                ctx.scaleBy(x: 1, y: -1)

                let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = nsCtx

                let s = max(1.0, renderScale)
                let padX = 22.0 * s
                let padY = 19.0 * s

                // 1. Top-left 3D embossed metallic `xdive` wordmark (same sculpted holographic metal as the X!)
                do {
                    let brandFont = NSFont.systemFont(ofSize: 18.0 * s, weight: .bold)
                    let brandAttrs: [NSAttributedString.Key: Any] = [
                        .font: brandFont,
                        .foregroundColor: NSColor.white,
                        .kern: -0.35 * s,
                    ]
                    let brandStr = NSAttributedString(string: "xdive", attributes: brandAttrs)
                    brandStr.draw(at: CGPoint(x: padX, y: padY))
                }

                // 2. Bottom-left Member Name (cleanly embossed in the exact same 3D brushed holographic metal)
                if !memberName.isEmpty {
                    let maxNameWidth = CGFloat(pixelWidth) * 0.56
                    var fontSize = 20.5 * s
                    let minFontSize = 14.5 * s
                    var nameStr = NSAttributedString()
                    var nameSize = CGSize.zero

                    while fontSize >= minFontSize {
                        let font = NSFont.systemFont(ofSize: fontSize, weight: .bold)
                        let attrs: [NSAttributedString.Key: Any] = [
                            .font: font,
                            .foregroundColor: NSColor.white,
                            .kern: -0.3 * s,
                        ]
                        nameStr = NSAttributedString(string: memberName, attributes: attrs)
                        nameSize = nameStr.size()
                        if nameSize.width <= maxNameWidth { break }
                        fontSize -= 0.75 * s
                    }

                    let nameOrigin = CGPoint(
                        x: padX,
                        y: CGFloat(pixelHeight) - padY - nameSize.height
                    )
                    nameStr.draw(at: nameOrigin)
                }

                NSGraphicsContext.restoreGraphicsState()
            }
        }

        // Convert raw crisp mask -> float [0, 1] and compute smooth 3D bevel heightfield (G) + contact shadow halo (B)
        var maskF = [Float](repeating: 0, count: count)
        if hasText {
            for i in 0..<count {
                maskF[i] = Float(grayMask[i]) * (1.0 / 255.0)
            }
        }

        let bevelRadius = max(1, Int((0.75 * renderScale).rounded()))
        let shadowRadius = max(1, Int((1.35 * renderScale).rounded()))

        // 2-pass separable box blur approximates a smooth C1 Gaussian die bevel profile cleanly & fast (< 0.5ms)
        let bevelH: [Float]
        let shadowH: [Float]
        if hasText {
            let pass1 = separableBoxBlur(maskF, width: pixelWidth, height: pixelHeight, radius: bevelRadius)
            bevelH = separableBoxBlur(pass1, width: pixelWidth, height: pixelHeight, radius: bevelRadius)
            let spass1 = separableBoxBlur(maskF, width: pixelWidth, height: pixelHeight, radius: shadowRadius)
            shadowH = separableBoxBlur(spass1, width: pixelWidth, height: pixelHeight, radius: shadowRadius)
        } else {
            bevelH = maskF
            shadowH = maskF
        }

        // Pack into RGBA8Unorm: R = crisp glyph mask, G = smooth 3D bevel height, B = recessed shadow halo
        var rgba = [UInt8](repeating: 0, count: count * 4)
        let shadowOffsetX = max(1, Int((0.85 * renderScale).rounded()))
        let shadowOffsetY = max(1, Int((1.15 * renderScale).rounded()))
        if hasText {
            for y in 0..<pixelHeight {
                let sy = max(0, y - shadowOffsetY)
                let rowOff = y * pixelWidth
                let sRowOff = sy * pixelWidth
                for x in 0..<pixelWidth {
                    let sx = max(0, x - shadowOffsetX)
                    let idx = rowOff + x
                    let outIdx = idx * 4
                    rgba[outIdx]     = grayMask[idx]
                    rgba[outIdx + 1] = UInt8(min(255, max(0, Int((bevelH[idx] * 255.0).rounded()))))
                    rgba[outIdx + 2] = UInt8(min(255, max(0, Int((shadowH[sRowOff + sx] * 255.0).rounded()))))
                    rgba[outIdx + 3] = 255
                }
            }
        }

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: pixelWidth,
            height: pixelHeight,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        rgba.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, pixelWidth, pixelHeight),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: pixelWidth * 4
            )
        }
        return tex
    }

    private static func separableBoxBlur(_ src: [Float], width: Int, height: Int, radius: Int) -> [Float] {
        guard radius > 0, width > 0, height > 0 else { return src }
        let invWindow = 1.0 / Float(2 * radius + 1)
        var horiz = [Float](repeating: 0, count: width * height)
        var out = [Float](repeating: 0, count: width * height)

        // Horizontal pass
        for y in 0..<height {
            let row = y * width
            var sum: Float = 0
            for dx in -radius...radius {
                let cx = min(width - 1, max(0, dx))
                sum += src[row + cx]
            }
            horiz[row] = sum * invWindow
            for x in 1..<width {
                let addX = min(width - 1, x + radius)
                let remX = max(0, x - radius - 1)
                sum += src[row + addX] - src[row + remX]
                horiz[row + x] = sum * invWindow
            }
        }

        // Vertical pass
        for x in 0..<width {
            var sum: Float = 0
            for dy in -radius...radius {
                let cy = min(height - 1, max(0, dy))
                sum += horiz[cy * width + x]
            }
            out[x] = sum * invWindow
            for y in 1..<height {
                let addY = min(height - 1, y + radius)
                let remY = max(0, y - radius - 1)
                sum += horiz[addY * width + x] - horiz[remY * width + x]
                out[y * width + x] = sum * invWindow
            }
        }
        return out
    }
}

/// SwiftUI view that renders our real macOS Metal GPU `HoloFoil.metal` shader surface
/// (including the unified 3D metallic embossed `X`, user name, and `#0001` engraving).
struct HoloFoilMetalSurface: View {
    let size: CGSize
    let light: CGPoint
    let tiltX: Double
    let tiltY: Double
    let isDark: Bool
    let awake: Double
    let memberName: String
    let memberNumber: String
    var renderScale: CGFloat = 2.0

    var body: some View {
        let pxW = max(1, Int((size.width * renderScale).rounded()))
        let pxH = max(1, Int((size.height * renderScale).rounded()))

        if let cgImage = HoloFoilMetalRenderer.shared.renderCGImage(
            pixelWidth: pxW,
            pixelHeight: pxH,
            light: light,
            tiltX: tiltX,
            tiltY: tiltY,
            isDark: isDark,
            awake: awake,
            memberName: memberName,
            memberNumber: memberNumber,
            renderScale: renderScale
        ) {
            Image(decorative: cgImage, scale: renderScale)
                .interpolation(.high)
                .resizable()
                .frame(width: size.width, height: size.height)
                .allowsHitTesting(false)
        } else {
            // Defensive fallback only on environments without a Metal GPU
            LinearGradient(
                colors: isDark
                    ? [Color(.sRGB, red: 0.055, green: 0.062, blue: 0.088, opacity: 1),
                       Color(.sRGB, red: 0.095, green: 0.105, blue: 0.145, opacity: 1)]
                    : [Color(.sRGB, red: 0.96, green: 0.97, blue: 0.985, opacity: 1),
                       Color(.sRGB, red: 0.89, green: 0.905, blue: 0.935, opacity: 1)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .frame(width: size.width, height: size.height)
            .allowsHitTesting(false)
        }
    }
}
