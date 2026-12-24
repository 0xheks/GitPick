import AppKit

// The 1024-point design uses the standard macOS inset. Rasterize each size
// separately so the small toolbar and Finder variants retain crisp edges.
func icon(_ size: Int) throws -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                        bytesPerRow: 0, space: space,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    ctx.scaleBy(x: scale, y: scale)

    func color(_ rgb: Int, _ alpha: CGFloat = 1) -> CGColor {
        let components = [16, 8, 0].map { CGFloat((rgb >> $0) & 255) / 255 }
        return CGColor(colorSpace: space, components: components + [alpha])!
    }
    func gradient(_ colors: [Int], from: CGPoint, to: CGPoint) {
        let ramp = CGGradient(colorsSpace: space, colors: colors.map { color($0) } as CFArray, locations: nil)!
        ctx.drawLinearGradient(ramp, start: from, end: to,
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }
    func shadow(_ path: CGPath, offset: CGFloat, blur: CGFloat, alpha: CGFloat) {
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -offset * scale),
                      blur: blur * scale, color: color(0x10082F, alpha))
        ctx.addPath(path)
        ctx.setFillColor(color(0x302381))
        ctx.fillPath()
        ctx.restoreGState()
    }

    // Four identical continuous corners, with a slight highlight on the rim.
    let tile = CGMutablePath()
    tile.move(to: CGPoint(x: 512, y: 924))
    for n in 0..<4 {
        let rotate = CGAffineTransform(translationX: 512, y: 512)
            .rotated(by: -.pi / 2 * CGFloat(n))
        tile.addLine(to: CGPoint(x: 135, y: 412), transform: rotate)
        tile.addCurve(to: CGPoint(x: 362, y: 362),
                      control1: CGPoint(x: 260, y: 412),
                      control2: CGPoint(x: 312, y: 412), transform: rotate)
        tile.addCurve(to: CGPoint(x: 412, y: 135),
                      control1: CGPoint(x: 412, y: 312),
                      control2: CGPoint(x: 412, y: 260), transform: rotate)
    }
    tile.closeSubpath()
    shadow(tile, offset: 18, blur: 30, alpha: 0.32)
    ctx.addPath(tile)
    ctx.clip()
    gradient([0x718AFF, 0x504AEA, 0x302387, 0x1B1655],
             from: CGPoint(x: 330, y: 960), to: CGPoint(x: 630, y: 60))
    ctx.addPath(tile)
    ctx.setLineWidth(10)
    ctx.setStrokeColor(color(0xFFFFFF, 0.14))
    ctx.strokePath()

    // Stroke all lines and rings as a single silhouette to avoid seams at joins.
    ctx.translateBy(x: -4, y: -9)
    let branch = CGMutablePath()
    branch.move(to: CGPoint(x: 342, y: 408))
    branch.addLine(to: CGPoint(x: 342, y: 622))
    branch.move(to: CGPoint(x: 342, y: 408))
    branch.addCurve(to: CGPoint(x: 656, y: 639),
                    control1: CGPoint(x: 342, y: 568),
                    control2: CGPoint(x: 656, y: 397))
    for y: CGFloat in [319, 702] {
        branch.addEllipse(in: CGRect(x: 269, y: y - 73, width: 146, height: 146))
    }
    let shape = branch.copy(strokingWithWidth: 60, lineCap: .round, lineJoin: .round, miterLimit: 0)
    ctx.saveGState()
    shadow(shape, offset: 12, blur: 23, alpha: 0.3)
    ctx.addPath(shape)
    ctx.clip()
    gradient([0xFFFFFF, 0xF5F8FF, 0xD6E3FF],
             from: CGPoint(x: 300, y: 660), to: CGPoint(x: 330, y: 205))
    ctx.restoreGState()

    let badge = CGPath(ellipseIn: CGRect(x: 508, y: 495, width: 296, height: 296), transform: nil)
    shadow(badge, offset: 10, blur: 22, alpha: 0.27)
    ctx.addPath(badge)
    ctx.clip()
    gradient([0xB0FFE6, 0x59F6C7, 0x28D9B3],
             from: CGPoint(x: 620, y: 790), to: CGPoint(x: 684, y: 492))
    ctx.setLineWidth(47)
    ctx.setLineJoin(.round)
    ctx.setLineCap(.round)
    ctx.setStrokeColor(color(0x202061))
    ctx.move(to: CGPoint(x: 582, y: 645))
    ctx.addLine(to: CGPoint(x: 635, y: 593))
    ctx.addLine(to: CGPoint(x: 732, y: 692))
    ctx.strokePath()

    let bitmap = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    guard let data = bitmap.representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    return data
}

// Some sandboxed builds cannot run the system icon service. ICNS also
// supports a simple sequence of PNG records with big-endian lengths.
func record(_ tag: String, _ bytes: Data) -> Data {
    let length = UInt32(bytes.count + 8).bigEndian
    return Data(tag.utf8) + withUnsafeBytes(of: length) { Data($0) } + bytes
}

func generate(in output: URL) throws {
    let fm = FileManager.default
    let set = output.appendingPathComponent("\(UUID().uuidString).iconset", isDirectory: true)
    try fm.createDirectory(at: set, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: set) }
    let target = output.appendingPathComponent("AppIcon.icns")
    var records = Data()
    for (points, base, retina) in [(16, "ic04", "ic11"), (32, "ic05", "ic12"),
                                   (128, "ic07", "ic13"), (256, "ic08", "ic14"), (512, "ic09", "ic10")] {
        for scale in [1, 2] {
            let size = points * scale
            let suffix = scale == 1 ? "" : "@2x"
            let name = "icon_\(points)x\(points)\(suffix).png"
            let data = try icon(size)
            try data.write(to: set.appendingPathComponent(name))
            records.append(record(scale == 1 ? base : retina, data))
            if size == 1024 { try data.write(to: output.appendingPathComponent("AppIcon.png")) }
        }
    }
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    task.arguments = ["-c", "icns", "-o", target.path, set.path]
    task.standardError = FileHandle.nullDevice
    try task.run()
    task.waitUntilExit()
    if task.terminationStatus != 0 {
        try record("icns", records).write(to: target, options: .atomic)
    }
}

guard CommandLine.arguments.count == 2 else {
    fputs("用法：swift Tools/MakeIcon.swift <输出目录>\n", stderr)
    exit(2)
}
do {
    try generate(in: URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true))
} catch {
    fputs("无法生成图标。\(error.localizedDescription)\n", stderr)
    exit(1)
}
