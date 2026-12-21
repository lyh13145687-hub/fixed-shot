import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(EXIT_FAILURE)
}

guard CommandLine.arguments.count == 3 else {
    fail("Usage: swift render-icon.swift <source.png> <app-icon.png>")
}

let sourceURL = URL(fileURLWithPath: CommandLine.arguments[1])
let outputURL = URL(fileURLWithPath: CommandLine.arguments[2])
guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
    fail("无法读取图标原图")
}

let canvasSize = 1024
guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil, width: canvasSize, height: canvasSize, bitsPerComponent: 8,
        bytesPerRow: 0, space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
      ) else {
    fail("无法生成图标画布")
}

// ICNS 内含圆角和透明留白，兼容 macOS 14 与 15。
let face = CGRect(x: 100, y: 100, width: 824, height: 824)
let mask = CGPath(roundedRect: face, cornerWidth: 184, cornerHeight: 184, transform: nil)
context.setAllowsAntialiasing(true)
context.setShouldAntialias(true)
context.addPath(mask)
context.clip()
context.interpolationQuality = .high
context.draw(image, in: face)

guard let icon = context.makeImage(),
      let destination = CGImageDestinationCreateWithURL(
        outputURL as CFURL, UTType.png.identifier as CFString, 1, nil
      ) else {
    fail("无法创建图标 PNG")
}

CGImageDestinationAddImage(destination, icon, nil)
guard CGImageDestinationFinalize(destination) else {
    fail("无法保存图标 PNG")
}
