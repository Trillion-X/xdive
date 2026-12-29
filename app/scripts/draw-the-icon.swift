import AppKit
import ImageIO

let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!

func load(_ path: String) -> CGImage? {
    let url = URL(fileURLWithPath: path)
    return CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
}

func pixels(_ image: CGImage) -> Data {
    let context = CGContext(data: nil, width: image.width, height: image.height,
                            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: sRGB,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return Data(bytes: context.data!, count: context.bytesPerRow * context.height)
}

let args = Array(CommandLine.arguments.dropFirst())
if args.first == "--compare" {
    for index in stride(from: 1, to: args.count, by: 2) {
        let generated = args[index], committed = args[index + 1]
        guard let first = load(generated), let second = load(committed),
              first.width == second.width, first.height == second.height else {
            FileHandle.standardError.write(Data("Cannot compare \(generated) with \(committed)\n".utf8))
            exit(1)
        }
        let reference = pixels(first), saved = pixels(second)
        let error = zip(reference, saved).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        // Minor antialiasing and encoder differences across macOS versions are fine.
        guard Double(error) / Double(reference.count) < 0.5 else {
            FileHandle.standardError.write(Data("Regenerate the xDive icons: \(committed)\n".utf8))
            exit(1)
        }
    }
    exit(0)
}

let artwork = load(args[0])!

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func icon(pixels: Int, mobile: Bool) -> Data {
    let alpha: CGImageAlphaInfo = mobile ? .noneSkipLast : .premultipliedLast
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                            bytesPerRow: 0, space: sRGB, bitmapInfo: alpha.rawValue)!
    context.interpolationQuality = .high
    let scale = CGFloat(pixels) / 1024
    context.scaleBy(x: scale, y: scale)
    let canvas = CGRect(x: 0, y: 0, width: 1024, height: 1024)
    let tile = mobile ? canvas : canvas.insetBy(dx: 100, dy: 100)
    let shape = CGPath(roundedRect: tile, cornerWidth: mobile ? 0 : 185,
                       cornerHeight: mobile ? 0 : 185, transform: nil)
    if !mobile {
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 22 * scale,
                          color: color(0x0e122a, alpha: 0.30))
        context.addPath(shape)
        context.setFillColor(color(0xfbf7ec))
        context.fillPath()
        context.restoreGState()
    }
    context.addPath(shape)
    context.clip()
    let paper = CGGradient(colorsSpace: sRGB, colors: [color(0xfffdf6), color(0xf6eed9)] as CFArray,
                           locations: [0, 1])!
    context.drawLinearGradient(paper, start: CGPoint(x: tile.midX, y: tile.maxY),
                               end: CGPoint(x: tile.midX, y: tile.minY), options: [])
    let inset = tile.width * (mobile ? 0.16 : 0.10)
    context.draw(artwork, in: tile.insetBy(dx: inset, dy: inset))
    return NSBitmapImageRep(cgImage: context.makeImage()!).representation(using: .png, properties: [:])!
}

if args[1] != "-" {
    let output = URL(fileURLWithPath: args[1], isDirectory: true)
    for size in [16, 32, 128, 256, 512] {
        try icon(pixels: size, mobile: false).write(to: output.appendingPathComponent("icon_\(size)x\(size).png"))
        try icon(pixels: size * 2, mobile: false).write(to: output.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
    }
}
if args[2] != "-" {
    try icon(pixels: 1024, mobile: true).write(to: URL(fileURLWithPath: args[2]), options: .atomic)
}
