import AppKit
import ImageIO
import PLWire
import UniformTypeIdentifiers

package enum MacWallpaper {
    static func currentReply() async -> Data {
        let (url, fillColor) = await currentSource()
        return reply(imageURL: url, fillColor: fillColor)
    }

    @MainActor
    private static func currentSource() -> (URL?, String?) {
        // The first screen is the primary display. NSScreen.main follows the active window.
        guard let screen = NSScreen.screens.first else { return (nil, nil) }
        let workspace = NSWorkspace.shared
        let url = workspace.desktopImageURL(for: screen)
        let color = workspace.desktopImageOptions(for: screen)?[.fillColor] as? NSColor
        guard let rgb = color?.usingColorSpace(.sRGB) else { return (url, nil) }
        let components = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent].map {
            String(Int((min(1, max(0, $0)) * 255).rounded()))
        }
        return (url, components.joined(separator: " "))
    }

    package static func reply(imageURL: URL?, fillColor: String?) -> Data {
        var metadata: [Proto.Field] = []
        var payload: Data?
        var isDirectory: ObjCBool = false
        if let imageURL, imageURL.isFileURL,
           FileManager.default.fileExists(atPath: imageURL.path, isDirectory: &isDirectory), !isDirectory.boolValue {
            metadata.append(.init(2, .integer(1)))
            payload = jpeg(from: imageURL)
        } else if let fillColor, !fillColor.isEmpty {
            // The PC response uses type 2 for its RGB string, despite the shared enum's Lockscreen name.
            metadata.append(.init(2, .integer(2)))
            payload = Data(fillColor.utf8)
        }
        if let payload { metadata.append(.init(3, .bytes(payload))) }

        // Leave default ID and failure status unset. Windows always includes one metadata entry.
        var response: [Proto.Field] = [.init(1, .bytes(Proto.encode(metadata)))]
        if payload != nil { response.append(.init(2, .integer(1))) }
        return Proto.encode(response)
    }

    private static func jpeg(from url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return nil }
        let index = CGImageSourceGetPrimaryImageIndex(source)
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? Int, pixelWidth > 0,
              let pixelHeight = properties[kCGImagePropertyPixelHeight] as? Int, pixelHeight > 0 else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let swapsAxes = (5...8).contains(orientation)
        let width = swapsAxes ? pixelHeight : pixelWidth
        let height = swapsAxes ? pixelWidth : pixelHeight
        let targetHeight = min(height, 512)
        let targetWidth = height > targetHeight
            ? max(1, Int((Double(width) * Double(targetHeight) / Double(height)).rounded(.toNearestOrEven)))
            : width
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(targetWidth, targetHeight)
        ]
        guard var image = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else { return nil }
        if image.width != targetWidth || image.height != targetHeight {
            // ImageIO can round the shorter side differently from the PC's resize calculation.
            guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: targetWidth, height: targetHeight,
                                          bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            guard let resized = context.makeImage() else { return nil }
            image = resized
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        let compression = [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary
        CGImageDestinationAddImage(destination, image, compression)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }
}
