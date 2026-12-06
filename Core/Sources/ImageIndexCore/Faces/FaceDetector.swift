import Foundation
import CoreGraphics
import Vision

public struct DetectedFace: Sendable {
    /// Normalized, top-left origin (UI/database convention).
    public let rect: CGRect
    public let quality: Float
    public let alignedCrop: CGImage
}

/// Vision face detection + five-point alignment. Vision finds faces and
/// landmarks; identity comes from the FaceEncoder on the aligned crop.
public enum FaceDetector {
    public static let cropSide = 112
    public static let minFacePixels: CGFloat = 40

    private static let template = [
        CGPoint(x: 38.2946, y: 51.6963),
        CGPoint(x: 73.5318, y: 51.5014),
        CGPoint(x: 56.0252, y: 71.7366),
        CGPoint(x: 41.5493, y: 92.3655),
        CGPoint(x: 70.7299, y: 92.2041),
    ]

    public static func detectAndAlign(in image: CGImage) -> [DetectedFace] {
        // Without the pool, Vision runs out of pixel buffers after about 4,000 calls.
        autoreleasepool { detectAndAlignInPool(image) }
    }

    private static func detectAndAlignInPool(_ image: CGImage) -> [DetectedFace] {
        let request = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observations = request.results, !observations.isEmpty
        else { return [] }

        let captureQuality = VNDetectFaceCaptureQualityRequest()
        captureQuality.inputFaceObservations = observations
        try? handler.perform([captureQuality])
        let scored = captureQuality.results ?? []

        let imageSize = CGSize(width: image.width, height: image.height)
        var faces: [DetectedFace] = []
        for (index, observation) in observations.enumerated() {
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
            let quality = (scored.count == observations.count ? scored[index].faceCaptureQuality : nil)
                ?? observation.landmarks?.confidence ?? Float(observation.confidence)
            faces.append(DetectedFace(rect: storageRect, quality: quality, alignedCrop: crop))
        }
        return faces
    }

    private static func alignedCrop(image: CGImage, observation: VNFaceObservation, imageSize: CGSize) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: cropSide, height: cropSide,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high

        let points = facePoints(observation, imageSize: imageSize)
        context.concatenate(points.map(fitToTemplate) ?? boxTransform(observation, imageSize: imageSize))
        context.draw(image, in: CGRect(origin: .zero, size: imageSize))
        return context.makeImage()
    }

    /// Eyes, nose tip and mouth corners, in the same order as `template`.
    private static func facePoints(_ observation: VNFaceObservation, imageSize: CGSize) -> [CGPoint]? {
        guard let landmarks = observation.landmarks,
              let firstEye = landmarks.leftPupil?.pointsInImage(imageSize: imageSize).first,
              let secondEye = landmarks.rightPupil?.pointsInImage(imageSize: imageSize).first,
              let nose = landmarks.noseCrest?.pointsInImage(imageSize: imageSize),
              let lips = landmarks.outerLips?.pointsInImage(imageSize: imageSize),
              !nose.isEmpty, !lips.isEmpty, firstEye != secondEye
        else { return nil }

        let eyeMiddle = CGPoint(x: (firstEye.x + secondEye.x) / 2, y: (firstEye.y + secondEye.y) / 2)
        let lipsMiddle = average(lips)
        let towardMouth = CGVector(dx: lipsMiddle.x - eyeMiddle.x, dy: lipsMiddle.y - eyeMiddle.y)
        let across = CGVector(dx: -towardMouth.dy, dy: towardMouth.dx)
        func position(_ point: CGPoint, along direction: CGVector) -> CGFloat {
            point.x * direction.dx + point.y * direction.dy
        }
        let eyes = [firstEye, secondEye].sorted { position($0, along: across) < position($1, along: across) }
        guard let noseTip = nose.max(by: { position($0, along: towardMouth) < position($1, along: towardMouth) }),
              let mouthLeft = lips.min(by: { position($0, along: across) < position($1, along: across) }),
              let mouthRight = lips.max(by: { position($0, along: across) < position($1, along: across) })
        else { return nil }
        return [eyes[0], eyes[1], noseTip, mouthLeft, mouthRight]
    }

    /// Least-squares rotation, scale and shift onto `template`.
    private static func fitToTemplate(_ points: [CGPoint]) -> CGAffineTransform {
        let targets = template.map { CGPoint(x: $0.x, y: CGFloat(cropSide) - $0.y) }
        let sourceCenter = average(points)
        let targetCenter = average(targets)
        var cosineTerm: CGFloat = 0
        var sineTerm: CGFloat = 0
        var spread: CGFloat = 0
        for (point, target) in zip(points, targets) {
            let x = point.x - sourceCenter.x
            let y = point.y - sourceCenter.y
            let targetX = target.x - targetCenter.x
            let targetY = target.y - targetCenter.y
            cosineTerm += x * targetX + y * targetY
            sineTerm += x * targetY - y * targetX
            spread += x * x + y * y
        }
        let a = cosineTerm / spread
        let b = sineTerm / spread
        return CGAffineTransform(
            a: a, b: b, c: -b, d: a,
            tx: targetCenter.x - a * sourceCenter.x + b * sourceCenter.y,
            ty: targetCenter.y - b * sourceCenter.x - a * sourceCenter.y
        )
    }

    private static func boxTransform(_ observation: VNFaceObservation, imageSize: CGSize) -> CGAffineTransform {
        let box = observation.boundingBox
        let width = box.width * imageSize.width
        let height = box.height * imageSize.height
        let scale = CGFloat(cropSide) / (max(width, height) * 1.3)
        let centerX = box.midX * imageSize.width
        let centerY = box.midY * imageSize.height
        let middle = CGFloat(cropSide) / 2
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale, tx: middle - scale * centerX, ty: middle - scale * centerY)
    }

    private static func average(_ points: [CGPoint]) -> CGPoint {
        let sum = points.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(points.count), y: sum.y / CGFloat(points.count))
    }
}
