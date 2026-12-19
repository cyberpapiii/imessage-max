import Foundation
import CoreImage
import CoreGraphics
import ImageIO

enum ImageVariant: String, CaseIterable {
    case vision
    case thumb
    case full

    static let visionDimension = 1568

    var maxDimension: Int? {
        switch self {
        case .vision: return Self.visionDimension
        case .thumb: return 400
        case .full: return nil
        }
    }
}

struct ImageResult {
    let data: Data
    let format: String
    let width: Int
    let height: Int
}

struct ImageMetadata {
    let filename: String
    let sizeBytes: Int
    let width: Int
    let height: Int
}

struct ImageProcessor {
    private static let sharedContext = CIContext(options: [
        .useSoftwareRenderer: false,
        .highQualityDownsample: true
    ])

    private static let maxFullVariantBytes = 8 * 1024 * 1024

    static let maxFullVariantPixels = 50_000_000

    func getMetadata(at path: String) -> ImageMetadata? {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)

        guard let (width, height) = Self.dimensions(at: url) else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? Int
        else { return nil }

        return ImageMetadata(
            filename: url.lastPathComponent,
            sizeBytes: size,
            width: width,
            height: height
        )
    }

    func process(at path: String, variant: ImageVariant) -> ImageResult? {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)

        if let maxDim = variant.maxDimension {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDim,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return jpeg(cgImage)
        }

        if Self.exceedsFullVariantPixels(at: url) {
            return process(at: path, variant: .vision)
        }
        guard let ciImage = CIImage(contentsOf: url) else { return nil }

        guard let result = jpeg(ciImage) else { return nil }
        if result.data.count > Self.maxFullVariantBytes {
            return process(at: path, variant: .vision)
        }
        return result
    }

    /// Encodes an image that is already at its final size, such as a video
    /// frame or a rendered PDF page.
    func jpeg(_ cgImage: CGImage) -> ImageResult? {
        jpeg(CIImage(cgImage: cgImage))
    }

    private func jpeg(_ image: CIImage) -> ImageResult? {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let data = Self.sharedContext.jpegRepresentation(of: image, colorSpace: colorSpace, options: [:])
        else { return nil }
        return ImageResult(data: data, format: "jpeg", width: Int(image.extent.width), height: Int(image.extent.height))
    }

    private static func dimensions(at url: URL) -> (Int, Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        return (width, height)
    }

    static func exceedsFullVariantPixels(at url: URL) -> Bool {
        guard let (width, height) = dimensions(at: url) else { return false }
        if width <= 0 || height <= 0 { return true }
        let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
        return overflow || pixels > maxFullVariantPixels
    }
}
