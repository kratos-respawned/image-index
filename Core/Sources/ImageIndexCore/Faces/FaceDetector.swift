import Foundation
import CoreGraphics
import Vision

public struct DetectedFace: Sendable {
    /// Normalized, top-left origin (UI/database convention).
    public let rect: CGRect
    public let quality: Float
    public let alignedCrop: CGImage
}

/// Vision face detection + landmark-based alignment. Vision finds faces and
/// eye positions; identity comes from the FaceEncoder on the aligned crop.
public enum FaceDetector {
    public static let cropSide = 160
    public static let minFacePixels: CGFloat = 40

    public static func detectAndAlign(in image: CGImage) -> [DetectedFace] {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observations = request.results, !observations.isEmpty
        else { return [] }

        let imageSize = CGSize(width: image.width, height: image.height)
        var faces: [DetectedFace] = []
        for observation in observations {
            let box = observation.boundingBox // normalized, bottom-left origin
            let pixelWidth = box.width * imageSize.width
            let pixelHeight = box.height * imageSize.height
            guard min(pixelWidth, pixelHeight) >= minFacePixels else { continue }

            guard let crop = alignedCrop(image: image, observation: observation, imageSize: imageSize) else { continue }

            let storageRect = CGRect(
                x: box.origin.x,
                y: 1 - box.origin.y - box.height, // flip to top-left origin
                width: box.width,
                height: box.height
            )
            let quality = observation.landmarks?.confidence ?? Float(observation.confidence)
            faces.append(DetectedFace(rect: storageRect, quality: quality, alignedCrop: crop))
        }
        return faces
    }

    /// Rotate so the eye line is horizontal, then crop a padded square around
    /// the face into a 160×160 image (the embedder's training-time framing).
    private static func alignedCrop(image: CGImage, observation: VNFaceObservation, imageSize: CGSize) -> CGImage? {
        let box = observation.boundingBox
        let facePixelRect = CGRect(
            x: box.origin.x * imageSize.width,
            y: box.origin.y * imageSize.height,
            width: box.width * imageSize.width,
            height: box.height * imageSize.height
        )
        let center = CGPoint(x: facePixelRect.midX, y: facePixelRect.midY)
        let side = max(facePixelRect.width, facePixelRect.height) * 1.3

        var angle: CGFloat = 0
        if let landmarks = observation.landmarks,
           let left = landmarks.leftEye?.pointsInImage(imageSize: imageSize),
           let right = landmarks.rightEye?.pointsInImage(imageSize: imageSize),
           !left.isEmpty, !right.isEmpty {
            let leftCenter = average(left)
            let rightCenter = average(right)
            angle = atan2(rightCenter.y - leftCenter.y, rightCenter.x - leftCenter.x)
        }

        let target = CGFloat(cropSide)
        guard let context = CGContext(
            data: nil, width: cropSide, height: cropSide,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high

        // Map face center → crop center, undoing the eye-line rotation.
        context.translateBy(x: target / 2, y: target / 2)
        context.scaleBy(x: target / side, y: target / side)
        context.rotate(by: -angle)
        context.translateBy(x: -center.x, y: -center.y)
        context.draw(image, in: CGRect(origin: .zero, size: imageSize))
        return context.makeImage()
    }

    private static func average(_ points: [CGPoint]) -> CGPoint {
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }
}
