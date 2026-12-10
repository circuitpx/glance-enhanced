//
//  LivenessFeatures.swift
//  glance
//
//  Vision-facing half of liveness: turns a `FaceRecognitionResult` into a plain,
//  Vision-free `LivenessFrame` — keeps the decision logic compilable standalone.
//

import Vision
import CoreGraphics

nonisolated enum LivenessFeatureExtractor {
    /// Never fails — a face with no landmarks still yields a frame; cues that need landmarks abstain.
    ///
    /// - Parameter frame: the full camera frame, not `result.alignedImage` (a tightly-cropped
    ///   112x112 warp with no room around the face for `DeviceBezelDetector` to see a device edge).
    static func extract(
        from result: FaceRecognitionResult, frame: CGImage, faceCrop: RenderedCrop? = nil, timestamp: Date = Date()
    ) -> LivenessFrame {
        extractWithGlareOverlay(from: result, frame: frame, faceCrop: faceCrop, timestamp: timestamp, renderOverlay: false).frame
    }

    /// Fast unlock path: skips re-running `DeviceBezelDetector` when bezel overlap was already batched into
    /// `FaceDetector.detectDominantFaceForUnlock`, and accepts a glare sample computed concurrently with ArcFace.
    static func makeUnlockFrame(
        face: DetectedFace,
        alignmentTier: AlignmentTier,
        deviceOverlap: CGFloat?,
        glare: GlareSample?,
        neuralSpoofScore: Float? = nil,
        timestamp: Date = Date()
    ) -> LivenessFrame {
        makeFrame(
            face: face,
            hasReliableLandmarks: alignmentTier == .fivePoint,
            deviceOverlap: deviceOverlap,
            glare: glare,
            neuralSpoofScore: neuralSpoofScore,
            timestamp: timestamp
        )
    }

    static func extractGlare(for face: DetectedFace, faceCrop: RenderedCrop?) -> GlareSample? {
        faceCrop.flatMap { crop in
            GlareCueExtractor.extract(faceCrop: crop.image, mask: glareMask(for: face, in: crop))
        }
    }

    /// `extract`, plus Face Lab's debug image of the region the glare cue measured (see `GlareCueExtractor.analyze`).
    static func extractWithGlareOverlay(
        from result: FaceRecognitionResult, frame: CGImage, faceCrop: RenderedCrop?,
        neuralSpoofScore: Float? = nil,
        timestamp: Date = Date(), renderOverlay: Bool = true
    ) -> (frame: LivenessFrame, glareOverlay: CGImage?) {
        let face = result.face
        let deviceOverlap = DeviceBezelDetector.detect(in: frame, faceBoundingBox: face.boundingBox).faceOverlapFraction
        let glareResult = faceCrop.flatMap { crop in
            GlareCueExtractor.analyze(faceCrop: crop.image, mask: glareMask(for: face, in: crop), renderOverlay: renderOverlay)
        }
        let livenessFrame = makeFrame(
            face: face,
            hasReliableLandmarks: result.alignmentTier == .fivePoint,
            deviceOverlap: deviceOverlap,
            glare: glareResult?.sample,
            neuralSpoofScore: neuralSpoofScore,
            timestamp: timestamp
        )
        return (livenessFrame, glareResult?.overlay)
    }

    /// The face oval the glare cue measures inside, in `crop`'s pixels. Landmarks give the real head shape; without
    /// them, an oval inset from Vision's box — never the whole crop, whose margin is all background and collar.
    static func glareMask(for face: DetectedFace, in crop: RenderedCrop) -> GlareFaceMask {
        if let landmarks = face.landmarks,
           let contourRegion = landmarks.faceContour,
           let leftEye = LandmarkGeometry.eyeCenter(pupil: landmarks.leftPupil, eye: landmarks.leftEye, imageSize: face.imageSize),
           let rightEye = LandmarkGeometry.eyeCenter(pupil: landmarks.rightPupil, eye: landmarks.rightEye, imageSize: face.imageSize) {
            let toCrop = { (point: CGPoint) in crop.cropPoint(fromWorking: point) }
            let contour = LandmarkGeometry.imagePoints(of: contourRegion, imageSize: face.imageSize).map(toCrop)
            let brows = [landmarks.leftEyebrow, landmarks.rightEyebrow]
                .compactMap { $0 }
                .flatMap { LandmarkGeometry.imagePoints(of: $0, imageSize: face.imageSize) }
                .map(toCrop)
            let eyeOutlines = [landmarks.leftEye, landmarks.rightEye].compactMap { $0 }.map {
                LandmarkGeometry.imagePoints(of: $0, imageSize: face.imageSize).map(toCrop)
            }
            let innerMouth = landmarks.innerLips.map {
                LandmarkGeometry.imagePoints(of: $0, imageSize: face.imageSize).map(toCrop)
            } ?? []
            if let mask = GlareFaceMask.fit(
                contour: contour, brows: brows, eyes: (toCrop(leftEye), toCrop(rightEye)),
                eyeOutlines: eyeOutlines, innerMouth: innerMouth
            ) {
                return mask
            }
        }
        return GlareFaceMask.faceBox(crop.cropRect(fromWorking: face.boundingBox))
    }

    private static func makeFrame(
        face: DetectedFace, hasReliableLandmarks: Bool, deviceOverlap: CGFloat?, glare: GlareSample?, neuralSpoofScore: Float?, timestamp: Date
    ) -> LivenessFrame {
        guard let landmarks = face.landmarks else {
            return LivenessFrame(
                timestamp: timestamp, landmarks: [], interocularDistance: nil,
                yaw: face.yaw,
                pitch: face.pitch,
                leftEyeAspectRatio: nil, rightEyeAspectRatio: nil,
                gazeHorizontalOffset: nil,
                noseOffsetRatio: nil,
                hasReliableLandmarks: false,
                deviceOverlapFraction: deviceOverlap,
                glare: glare,
                neuralSpoofScore: neuralSpoofScore
            )
        }

        let imageSize = face.imageSize
        let points = LandmarkGeometry.allPoints(from: landmarks, imageSize: imageSize)
        let interocular = LandmarkGeometry.interocularDistance(from: landmarks, imageSize: imageSize)
        let leftEAR = landmarks.leftEye.flatMap { LandmarkGeometry.eyeAspectRatio(of: $0, imageSize: imageSize) }
        let rightEAR = landmarks.rightEye.flatMap { LandmarkGeometry.eyeAspectRatio(of: $0, imageSize: imageSize) }
        let gazeOffset = LandmarkGeometry.gazeHorizontalOffset(from: landmarks, imageSize: imageSize)

        let eyeLeft = LandmarkGeometry.eyeCenter(pupil: landmarks.leftPupil, eye: landmarks.leftEye, imageSize: imageSize)
        let eyeRight = LandmarkGeometry.eyeCenter(pupil: landmarks.rightPupil, eye: landmarks.rightEye, imageSize: imageSize)

        var noseOffsetRatio: CGFloat?
        if let interocular, interocular > 0, let eyeLeft, let eyeRight,
           let nose = landmarks.nose, let noseCenter = LandmarkGeometry.centroid(of: nose, imageSize: imageSize) {
            // Project onto the face's own eye-to-eye axis (roll-invariant!) so tilting your head sideways
            // while looking at the screen never creates fake horizontal nose asymmetry.
            let (leftE, rightE) = eyeLeft.x <= eyeRight.x ? (eyeLeft, eyeRight) : (eyeRight, eyeLeft)
            let dx = rightE.x - leftE.x
            let dy = rightE.y - leftE.y
            let eyeDist = hypot(dx, dy)
            if eyeDist > 0 {
                let ux = dx / eyeDist
                let uy = dy / eyeDist
                let eyeMidX = (leftE.x + rightE.x) / 2
                let eyeMidY = (leftE.y + rightE.y) / 2
                let relX = noseCenter.x - eyeMidX
                let relY = noseCenter.y - eyeMidY
                noseOffsetRatio = (relX * ux + relY * uy) / eyeDist
            }
        }

        return LivenessFrame(
            timestamp: timestamp,
            landmarks: points,
            interocularDistance: interocular,
            yaw: face.yaw,
            pitch: face.pitch,
            leftEyeAspectRatio: leftEAR, rightEyeAspectRatio: rightEAR,
            gazeHorizontalOffset: gazeOffset,
            noseOffsetRatio: noseOffsetRatio,
            hasReliableLandmarks: hasReliableLandmarks,
            deviceOverlapFraction: deviceOverlap,
            glare: glare,
            neuralSpoofScore: neuralSpoofScore
        )
    }
}
