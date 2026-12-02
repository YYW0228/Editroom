//
//  PersonMask.swift — Editroom
//
//  Live AI cut-out: Vision segments the person in every frame and drops everything else,
//  so a presenter floats over the clips underneath — no green screen to light, no fixed
//  shape to draw, and the mask tracks the body as it moves.
//

import CoreImage
import Vision

/// Keys a video layer's background out with a per-frame person segmentation, drawn over the
/// layer's own pixels at composite time (playback, scrubbing and export alike). The result is
/// an alpha-matted layer: pair it with `ClipTransform` and a lower track to make a
/// picture-in-picture presenter that sits exactly where you put it and nothing shows behind.
final class PersonMaskFilter: @unchecked Sendable {
    static let shared = PersonMaskFilter()

    /// The network only needs a silhouette: the mask is rendered small and scales back over
    /// the layer, its feathered edges surviving the enlargement.
    private static let workSide = 512.0

    private let lock = NSLock()
    /// One reused scratch buffer per layer size — frames run at 30-60 a second.
    private var scratch: [String: CVPixelBuffer] = [:]

    /// `image` with everything that isn't the person made transparent; nil when Vision can't
    /// help, and the caller draws the layer whole rather than cutting it wrong.
    func apply(_ image: CIImage, slot: Int, context: CIContext) -> CIImage? {
        let e = image.extent
        guard e.width > 1, e.height > 1 else { return nil }
        let k = Self.workSide / max(e.width, e.height)
        let w = max(8, Int(e.width * k)), h = max(8, Int(e.height * k))
        let key = "\(slot)-\(w)x\(h)"
        lock.lock()
        var buffer = scratch[key]
        if buffer == nil {
            var created: CVPixelBuffer?
            let attrs = [kCVPixelBufferMetalCompatibilityKey: true,
                         kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary
            if CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, attrs, &created) == noErr {
                scratch[key] = created
            }
            buffer = created
        }
        lock.unlock()
        guard let small = buffer else { return nil }

        let moved = image
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / e.width, y: CGFloat(h) / e.height))
        context.render(moved, to: small)

        let request = VNGeneratePersonSegmentationRequest()
        // accurate keeps the hairline: balanced shaves the crown off the silhouette.
        request.qualityLevel = .accurate
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        let handler = VNImageRequestHandler(cvPixelBuffer: small, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let cutout = request.results?.first?.pixelBuffer else { return nil }

        var mask = CIImage(cvPixelBuffer: cutout)
        // Soften the silhouette edge before it enlarges, so the outline fades instead of
        // showing stair-steps. (CIDilate on this Vision buffer kills the CI extent — blur only.)
        mask = mask.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 2])
        let me = mask.extent
        guard me.width > 0, me.height > 0 else { return nil }
        if me.width != e.width || me.height != e.height {
            mask = mask.transformed(by: CGAffineTransform(scaleX: e.width / me.width, y: e.height / me.height))
        }
        if mask.extent.origin != .zero {
            mask = mask.transformed(by: CGAffineTransform(translationX: -mask.extent.minX, y: -mask.extent.minY))
        }
        // White (the person) keeps the picture, black (the room) becomes nothing.
        return image.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputImageKey: image,
            kCIInputMaskImageKey: mask,
            kCIInputBackgroundImageKey: CIImage(),
        ]).cropped(to: image.extent)
    }

    /// Frees the buffers of one layer (or all of them, on memory pressure).
    func purge(_ slot: Int? = nil) {
        lock.lock()
        if let slot {
            scratch = scratch.filter { !$0.key.hasPrefix("\(slot)-") }
        } else {
            scratch.removeAll()
        }
        lock.unlock()
    }
}
