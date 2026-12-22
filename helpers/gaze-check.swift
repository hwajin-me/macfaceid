// One matched face crop arrives over stdin. Never open a camera or persist pixels.
import Vision
import Foundation

func centered(_ eye: [CGPoint], _ pupil: CGPoint) -> Bool {
    guard eye.count >= 4, let left = eye.min(by: { $0.x < $1.x }),
          let right = eye.max(by: { $0.x < $1.x }) else { return false }
    let dx = right.x - left.x, dy = right.y - left.y
    let length = dx*dx + dy*dy
    guard length > 0.0025 else { return false }
    func height(_ p: CGPoint) -> CGFloat { ((p.y-left.y)*dx - (p.x-left.x)*dy)/length }
    let heights = eye.map(height)
    guard let lo = heights.min(), let hi = heights.max(), hi-lo > 0.12 else { return false }
    let x = ((pupil.x-left.x)*dx + (pupil.y-left.y)*dy)/length
    let y = (height(pupil)-lo)/(hi-lo)
    return (0.32...0.68).contains(x) && (0.17...0.83).contains(y)
}

func attentive(_ face: VNFaceObservation) -> Bool {
    guard let points = face.landmarks,
          let l = points.leftEye, let r = points.rightEye,
          let lp = points.leftPupil?.normalizedPoints.first,
          let rp = points.rightPupil?.normalizedPoints.first,
          let yaw = face.yaw, abs(yaw.doubleValue) < 0.42 else { return false }
    return centered(l.normalizedPoints, lp) && centered(r.normalizedPoints, rp)
}

if CommandLine.arguments.contains("--self-test") {
    let eye = [CGPoint(x: 0, y: 0), CGPoint(x: 0.5, y: 0.15),
               CGPoint(x: 1, y: 0), CGPoint(x: 0.5, y: -0.15)]
    precondition(centered(eye, CGPoint(x: 0.5, y: 0)))
    precondition(!centered(eye, CGPoint(x: 0.1, y: 0)))
    precondition(!centered(eye.map { CGPoint(x: $0.x, y: 0) }, .zero))
    print("OK")
    exit(0)
}
let data = FileHandle.standardInput.readDataToEndOfFile()
let request = VNDetectFaceLandmarksRequest()
do {
    try VNImageRequestHandler(data: data, options: [:]).perform([request])
    guard let faces = request.results, faces.count == 1, attentive(faces[0]) else { exit(1) }
    print("ATTENTIVE")
} catch { exit(2) }
