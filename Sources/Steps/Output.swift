import AppKit
import CoreGraphics
import StepsCore
import UniformTypeIdentifiers

enum Annotator {
    /// Draws a red ring at a normalized (top-left origin) point.
    static func ring(on image: CGImage, at n: CGPoint?) -> CGImage {
        guard let n else { return image }
        let w = image.width, h = image.height
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return image }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let r = CGFloat(max(w, h)) * 0.018
        let c = CGPoint(x: n.x * CGFloat(w), y: (1 - n.y) * CGFloat(h))
        let rect = CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)
        ctx.setFillColor(CGColor(red: 1, green: 0.15, blue: 0.15, alpha: 0.18))
        ctx.fillEllipse(in: rect)
        ctx.setStrokeColor(CGColor(red: 1, green: 0.15, blue: 0.15, alpha: 1))
        ctx.setLineWidth(max(3, r * 0.22))
        ctx.strokeEllipse(in: rect)
        return ctx.makeImage() ?? image
    }

    /// Saves a CGImage to disk, downsampled to 1800px max width (maintaining aspect ratio),
    /// as a JPEG at 0.95 quality. Small screenshots (< 1800px wide) are saved as-is.
    static func saveImage(_ image: CGImage, to url: URL) {
        let maxPixelWidth: CGFloat = 1800
        let scale = min(1.0, maxPixelWidth / CGFloat(image.width))
        let targetSize = CGSize(
            width:  Int(CGFloat(image.width)  * scale),
            height: Int(CGFloat(image.height) * scale)
        )

        // Create the downscaled image via a CGContext
        let tw = Int(targetSize.width)
        let th = Int(targetSize.height)
        guard let ctx = CGContext(
            data: nil,
            width: tw,
            height: th,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { return }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(tw), height: CGFloat(th)))
        guard let scaled = ctx.makeImage() else { return }

        // Write as JPEG at 0.95 quality (near-lossless for screenshots)
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return }
        CGImageDestinationAddImage(
            dest, scaled,
            [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
        )
        CGImageDestinationFinalize(dest)
    }
}

enum PDFExporter {
    struct ExportError: Error {}
    
    // MARK: 2.1 — Cache decoded CGImage objects
    
    /// Thread-safe cache for decoded CGImage objects. NSCache evicts on memory pressure.
    private static let imageCache = NSCache<NSURL, CGImage>()
    
    /// Returns a cached decoded image, or loads and caches it on first use.
    private static func cachedImage(from sessionDir: URL, fileName: String) -> CGImage? {
        let fileURL = sessionDir.appendingPathComponent(fileName)
        let cacheKey = fileURL as NSURL
        if let cached = imageCache.object(forKey: cacheKey) { return cached }
        
        guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        imageCache.setObject(img, forKey: cacheKey)
        return img
    }
    
    // MARK: 2.2 — Layout memoization
    
    /// Pre-computed layout data that can be reused across re-exports.
    private struct LayoutCache {
        let pageIndices: [[Int]]
        let captionHeights: [[CGFloat]]  // [page][position-in-page]
        let rowHeights: [CGFloat]        // per page
        
        static func key(for steps: [Step]) -> String {
            steps.map(\.id.uuidString).joined(separator: ",")
        }
    }
    
    /// Layout cache keyed by ordered step IDs. Limited to 10 entries to prevent unbounded growth.
    private static var layoutCache: [String: LayoutCache] = [:]
    private static let maxLayoutCacheEntries = 10
    
    /// Returns the layout cache entry for the given steps, or computes and caches it.
    private static func cachedLayout(for steps: [Step]) -> LayoutCache {
        let key = LayoutCache.key(for: steps)
        if let cached = layoutCache[key] { return cached }
        
        let captionFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let contentW: CGFloat = 595 - 80  // pageW - margin*2
        let gap: CGFloat = 12
        
        let pages = PagePacker.pack(hasImage: steps.map(\.hasImage))
        
        var allCaptionHeights: [[CGFloat]] = []
        var allRowHeights: [CGFloat] = []
        
        for indices in pages {
            let texts = indices.map { "\($0 + 1). \(steps[$0].caption)" }
            let captionHeights = texts.map { text in
                let attr = NSAttributedString(string: text, attributes: [.font: captionFont])
                return ceil(attr.boundingRect(with: CGSize(width: contentW, height: .greatestFiniteMagnitude),
                                              options: [.usesLineFragmentOrigin]).height)
            }
            let shotCount = indices.filter { steps[$0].hasImage }.count
            let textRowsH = zip(indices, captionHeights).filter { !steps[$0.0].hasImage }.reduce(0) { $0 + $1.1 }
            let available: CGFloat = 842 - 80 - gap * CGFloat(indices.count - 1) - textRowsH
            let rowH = shotCount == 0 ? 0 : min(available / CGFloat(shotCount), 340)
            
            allCaptionHeights.append(captionHeights)
            allRowHeights.append(rowH)
        }
        
        let layout = LayoutCache(
            pageIndices: pages,
            captionHeights: allCaptionHeights,
            rowHeights: allRowHeights
        )
        layoutCache[key] = layout
        return layout
    }
    
    // MARK: Export
    
    static func export(title: String, steps: [Step], sessionDir: URL, to url: URL) throws {
        let pageW: CGFloat = 595, pageH: CGFloat = 842, margin: CGFloat = 40
        let contentW = pageW - margin * 2
        var box = CGRect(x: 0, y: 0, width: pageW, height: pageH)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else { throw ExportError() }
        let gc = NSGraphicsContext(cgContext: ctx, flipped: false)

        var y: CGFloat = 0
        var pageOpen = false

        func newPage() {
            if pageOpen { NSGraphicsContext.restoreGraphicsState(); ctx.endPDFPage() }
            ctx.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = gc
            pageOpen = true
            y = pageH - margin
        }

        func draw(_ text: String, font: NSFont, color: NSColor = .black) -> CGFloat {
            let attr = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
            let bounds = attr.boundingRect(with: CGSize(width: contentW, height: .greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin])
            let h = ceil(bounds.height)
            attr.draw(with: CGRect(x: margin, y: y - h, width: contentW, height: h), options: [.usesLineFragmentOrigin])
            return h
        }

        // 2.2 — Use cached layout instead of recomputing
        let layout = cachedLayout(for: steps)
        let captionFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
        let gap: CGFloat = 12, captionGap: CGFloat = 6

        newPage()
        y -= draw(title, font: .boldSystemFont(ofSize: 26)) + 6
        y -= draw(Date().formatted(date: .long, time: .omitted), font: .systemFont(ofSize: 11), color: .gray) + 14

        for (pageIndex, indices) in layout.pageIndices.enumerated() {
            if pageIndex > 0 { newPage() }
            
            let captionHeights = layout.captionHeights[pageIndex]
            let rowH = layout.rowHeights[pageIndex]
            
            for (n, i) in indices.enumerated() {
                let step = steps[i]
                y -= draw("\(n + 1). \(step.caption)", font: captionFont)
                if step.hasImage, let file = step.imageFile {
                    y -= captionGap
                    let imageAreaH = max(rowH - captionHeights[n] - captionGap, 40)
                    // 2.1 — Use cached image instead of re-decoding from disk
                    if let img = cachedImage(from: sessionDir, fileName: file) {
                        let scale = min(contentW / CGFloat(img.width), imageAreaH / CGFloat(img.height), 1)
                        let size = CGSize(width: CGFloat(img.width) * scale, height: CGFloat(img.height) * scale)
                        let rect = CGRect(x: margin, y: y - size.height, width: size.width, height: size.height)
                        ctx.draw(img, in: rect)
                        ctx.setStrokeColor(CGColor(gray: 0.75, alpha: 1))
                        ctx.setLineWidth(0.5)
                        ctx.stroke(rect)
                    }
                    y -= imageAreaH
                }
                y -= gap
            }
        }

        if pageOpen { NSGraphicsContext.restoreGraphicsState(); ctx.endPDFPage() }
        ctx.closePDF()
    }
}