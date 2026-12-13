import Foundation
import PDFKit
import ImageIO

private func viewImage(_ data: Data, arguments: [String]) {
    guard arguments.count == 1 || arguments.count == 5,
          let edge = Int(arguments[0]), (64...1536).contains(edge),
          data.count <= 8 * 1024 * 1024,
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let type = CGImageSourceGetType(source) as String?,
          type == "public.png" || type == "public.jpeg",
          CGImageSourceGetCount(source) == 1,
          CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let rawWidth = properties[kCGImagePropertyPixelWidth] as? Int,
          let rawHeight = properties[kCGImagePropertyPixelHeight] as? Int else { exit(1) }
    guard (1...16384).contains(rawWidth), (1...16384).contains(rawHeight),
          rawWidth * rawHeight <= 24_000_000 else { exit(3) }
    let rotated = (5...8).contains(properties[kCGImagePropertyOrientation] as? Int ?? 1)
    let width = rotated ? rawHeight : rawWidth
    let height = rotated ? rawWidth : rawHeight
    let bounds = CGRect(x: 0, y: 0, width: width, height: height)
    var crop = bounds
    if arguments.count == 5 {
        guard let left = Int(arguments[1]), let top = Int(arguments[2]),
              let across = Int(arguments[3]), let down = Int(arguments[4]),
              across > 0, down > 0 else { exit(2) }
        crop = CGRect(x: left, y: top, width: across, height: down)
        guard bounds.contains(crop) else { exit(2) }
    }
    let longest = max(width, height)
    guard let upright = CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: crop == bounds ? min(edge, longest) : longest
    ] as CFDictionary) else { exit(1) }
    let region: CGImage
    if crop == bounds {
        region = upright
    } else {
        guard upright.width == width, upright.height == height,
              let clipped = upright.cropping(to: crop) else { exit(1) }
        region = clipped
    }
    var scale = min(1, CGFloat(edge) / CGFloat(max(region.width, region.height)))
    for _ in 0..<5 {
        let across = max(1, Int((CGFloat(region.width) * scale).rounded()))
        let down = max(1, Int((CGFloat(region.height) * scale).rounded()))
        guard let color = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: across, height: down, bitsPerComponent: 8,
                                    bytesPerRow: 0, space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { exit(1) }
        canvas.interpolationQuality = .high
        canvas.draw(region, in: CGRect(x: 0, y: 0, width: across, height: down))
        guard let image = canvas.makeImage(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { exit(1) }
        if png.count <= 1024 * 1024 {
            FileHandle.standardOutput.write(Data("\(width) \(height)\n".utf8))
            FileHandle.standardOutput.write(png)
            return
        }
        scale *= 0.75
    }
    exit(1)
}

// Bytes arrive over stdin; this helper never accepts a model-supplied path.
let data = FileHandle.standardInput.readDataToEndOfFile()
if CommandLine.arguments.dropFirst().first == "--view-image" {
    viewImage(data, arguments: Array(CommandLine.arguments.dropFirst(2)))
    exit(0)
}
if CommandLine.arguments.contains("--thumbnail") {
    guard data.count <= 8 * 1024 * 1024,
          let source = CGImageSourceCreateWithData(data as CFData, nil),
          let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 360] as CFDictionary),
          let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.6]),
          jpeg.count <= 100000 else { exit(1) }
    FileHandle.standardOutput.write(jpeg)
    exit(0)
}
guard data.count <= 8 * 1024 * 1024,
      let document = PDFDocument(data: data), !document.isLocked else { exit(1) }
var text = ""
var used = 0
for index in 0..<min(document.pageCount, 100) {
    let page = document.page(at: index)?.string ?? ""
    if used >= 200_000 { break }
    for character in page + "\n" {
        let size = String(character).utf8.count
        if used + size > 200_000 { break }
        text.append(character); used += size
    }
}
FileHandle.standardOutput.write(Data(text.utf8))
