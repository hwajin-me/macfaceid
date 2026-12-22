# Native engine (Swift) — architecture and contracts

Mugshot bundles the Swift face engine and its CLI, with Core ML models and native helpers. The engine binary keeps its path and identity so PAM, the authorization
plugin and the app need no protocol change:

- executable: `Mugshot.app/Contents/Resources/faceid/faceid`, code-signing identifier `faceid`
- socket: `~/Library/Application Support/faceid/faceid.sock` (0600), same text protocol
- data: `~/Library/Application Support/faceid/embeddings.npy` (NumPy v1.0 `.npy`, `<f4`, shape (N,128), C order), library metadata, `adaptive.json`, `logs/daemon.log`

## Models (data, not code)

`models/coreml/YuNet.mlpackage` and `models/coreml/SFace.mlpackage` were converted once from
the OpenCV Zoo ONNX files (`face_detection_yunet_2023mar`, `face_recognition_sface_2021dec`)
with fp32 precision; parity with ONNX: SFace cos 0.9999999, YuNet outputs within 4e-6.
The app includes the compiled models under `Contents/Resources/models/`.
Existing enrollments stay valid because pre/post-processing matches OpenCV exactly:

- YuNet: input `input` Float32 (1,3,480,640), **BGR** channel order, raw 0…255 (OpenCV
  `blobFromImage` without swapRB/scale/mean). Outputs `cls_8/16/32` (1,N,1), `obj_*` (1,N,1),
  `bbox_*` (1,N,4), `kps_*` (1,N,10) for strides 8/16/32 (N = (H/s)*(W/s), row-major over
  the grid). Decode exactly as OpenCV `FaceDetectorYN` (opencv/modules/objdetect/src/face_detect.cpp):
  score = sqrt(clamp(cls,0,1) * clamp(obj,0,1)); cx = (c + bbox0) * s; cy = (r + bbox1) * s;
  w = exp(bbox2) * s; h = exp(bbox3) * s; x1 = cx - w/2; y1 = cy - h/2;
  landmarks k: ((c + kps[2k]) * s, (r + kps[2k+1]) * s); keep score >= threshold;
  NMS exactly like OpenCV `NMSBoxes(faceBoxes, scores, scoreThreshold, 0.3, keep, 1.f, topK=5000)` where `faceBoxes` are `Rect2i(int(x), int(y), int(w), int(h))` (truncated) and IoU = inter/(areaA+areaB-inter) on those integer rects; candidates sorted by descending score (stable), suppress when IoU > 0.3. Input padding: dimensions rounded up to multiples of 32 (640×480 needs none).
  Row layout (15 floats): x, y, w, h, re_x, re_y, le_x, le_y, nose_x, nose_y, rmouth_x, rmouth_y,
  lmouth_x, lmouth_y, score. Default score threshold `DETECT_CONFIDENCE` 0.7.
- Alignment: OpenCV `FaceRecognizerSF::alignCrop`: similarity transform (Umeyama, no
  reflection) from the 5 landmarks to the template
  `(38.2946,51.6963) (73.5318,51.5014) (56.0252,71.7366) (41.5493,92.3655) (70.7299,92.2041)`,
  then `warpAffine` to 112×112 with bilinear interpolation, constant 0 border.
- SFace: input `input` Float32 (1,3,112,112) in **RGB** order (OpenCV swapRB=true), raw 0…255.
  Output `embedding` (1,128). Matching uses cosine similarity of the raw vectors (OpenCV
  `FR_COSINE`: dot / (|a||b|)).

Fixtures in `tests/fixtures/native/` (raw little-endian files) pin this parity:
`sface_input_112x112_bgr.u8` → `sface_expected.f32`; `align_input_640x480_bgr.u8` +
`align_face.f32` → `align_expected_112x112_bgr.u8`; `yunet_input_640x480_bgr.u8` →
`yunet_expected_rows.f32` (score threshold 0.0001, NMS 0.3, top_k 5000; 1237 rows).
Tolerances: SFace cosine ≥ 0.9999 and max abs ≤ 1e-3; alignment mean abs pixel diff ≤ 1.0;
YuNet: same row count (±1%) and every expected row with score ≥ 0.05 matched within 0.5 px / 1e-3 score.

## Source layout (`engine/`)

| Area | Files | Responsibility |
|---|---|---|
| Core | `Core/Config.swift`, `Core/Log.swift`, `Core/I18n.swift`, `Core/NPY.swift`, `Core/Seal.swift`, `Core/Paths.swift` | constants, bundle-relative paths, log + rotation, engine.json strings, .npy I/O, seal snapshot |
| Vision | `Vision/Image.swift`, `Vision/Camera.swift`, `Vision/YuNet.swift`, `Vision/Align.swift`, `Vision/SFace.swift`, `Vision/FaceEngine.swift` | BGR image type, AVFoundation capture, detector, alignment, embedder, facade |
| Logic | `Logic/Robustness.swift`, `Logic/Parallax.swift`, `Logic/Attention.swift`, `Logic/Library.swift`, `Logic/Enroll.swift`, `Logic/Diag.swift` | adaptive templates, liveness, attention, face library, enrollment, diagnostics |
| Daemon | `Daemon/Server.swift`, `Daemon/Daemon.swift`, `Daemon/Helpers.swift`, `Daemon/PeerGate.swift`, `Daemon/VerifyClient.swift`, `Daemon/Selftest.swift` | socket server, verbs, chooser/HUD/Touch ID helpers, peer approval verification, CLI client |
| Entry | `main.swift` | `faceid daemon|enroll|library|verify|selftest|adaptive-reset|face-data|diag|benchmark` |

Frameworks: Foundation, AVFoundation, CoreML, CoreVideo, Accelerate, CryptoKit, Security.
Compile with `swiftc -O -swift-version 5` for the deployment target in `scripts/macos-target.sh`.

### Core API (shared by all areas)

```swift
struct BGRImage { let width: Int; let height: Int; var pixels: [UInt8] }   // row-major, 3 bytes/pixel B,G,R
struct FaceRow { var values: [Float] /* 15 */ ; var rect: CGRect; var score: Float; var landmarks: [CGPoint] /* 5 */ }
final class FaceEngine {                      // Vision area
  init(modelsDirectory: URL) throws          // loads YuNet.mlmodelc, SFace.mlmodelc
  func warmUp() throws
  func detect(_ image: BGRImage, threshold: Float = Config.detectConfidence) -> [FaceRow]
  static func largestFace(_ faces: [FaceRow]) -> FaceRow?
  func align(_ image: BGRImage, face: FaceRow) -> BGRImage           // 112×112
  func feature(_ image: BGRImage, face: FaceRow) -> [Float]           // 128
  func frameFeature(_ image: BGRImage, minSize: Float? = nil) -> (feature: [Float], face: FaceRow)?
}
enum Cosine { static func similarity(_ a: [Float], _ b: [Float]) -> Float; static func best(_ v: [Float], _ set: [[Float]]) -> Float }
enum NPY { static func read(_ data: Data) throws -> [[Float]]; static func write(_ rows: [[Float]]) -> Data }
```

## Security model (privileged requests)

Privileged = `VERIFY_SUDO`, `VERIFY_AUTHZ`, `VERIFY_LOCK`, or a client with euid 0. For them:

1. **Bundle only.** Models, helpers and strings are resolved from the running executable's
   bundle; environment variables never change paths or policy. The bundle (app, Contents,
   Resources, faceid dir, helpers, models) must be root-owned and not group/other-writable,
   else `ERR untrusted-install`.
2. **Seal required** (always, for every privileged verb): root-owned
   `/Library/Application Support/Mugshot/enrollment-seal.plist` (uid 0, not group/other
   writable, regular file, opened `O_NOFOLLOW`), entry for the uid with `sha256` of the exact
   `embeddings.npy` bytes read once for this request (the vectors used come from those bytes),
   `minThreshold`, `liveness`, `peerRequired`, optional `peerKey` (base64 Curve25519 signing
   public key of the approving Mac) and optional `camera` (AVCaptureDevice.uniqueID).
   Missing/invalid → `ERR unsealed` without opening the camera.
3. **Policy from the seal:** threshold = max(default 0.36, minThreshold); head turn on every
   scan if `liveness` is sealed true (missing key = true), else only when `limits` ask for it:
   `stepUp` (an outline or glare around the face, or two scans of someone else, or hovering around the bar, since the last match; default on),
   `adminTurn` (sudo, administrator and keychain dialogs, the smart card), `tokenLiveness`; `limits.attention` (default on)
   needs a frontal face with open eyes; peer required if sealed true. Two consecutive matches at
   least 0.08 above the threshold, four below that. No adaptive score lift: looks learned from a
   match are used by the test only. `limits.confirmDialogs`,
   `keychainWait`, `skipKeychain` and `skipSystem` are kept by the app.
4. **Camera:** never a virtual device (`transportType` 'virt' or non-physical device types are
   refused); if the seal names a camera, only that device.
5. **Peer approval is verified by the engine**, not trusted from the app. The engine sends the
   app `PEER_SUDO <nonce-b64>` / `PEER_AUTHZ <nonce-b64>` / `PEER_UNLOCK <nonce-b64>` on stdout
   (32 random bytes). The app's requester uses that nonce as its handshake `random`, and
   answers on stdin `<nonce-b64> APPROVED <salt-b64> <packet-b64> <signature-b64>`. The engine
   recomputes nonce' = SHA256(nonce ‖ salt), checks `PeerProof`'s packet format (nonce',
   recipient = the approving key, requester key, purpose byte matching the verb, expiry within
   lifetime ± skew), and verifies the approval signature with the **sealed `peerKey`** using the
   same domain strings as `menubar/PeerProof.swift` ("Mugshot.request.v2" / "Mugshot.approve.v2").
   Without a sealed peerKey, peer-required requests fail closed.
   The peer step runs inside the face scan, after the match and before `SUCCESS`: the HUD
   shows `PEER` ("Approve on your other Mac"), and the request budget is extended to at least
   35 s from that point, including `VERIFY_LOCK`. Clients that read the root seal and find
   `peerRequired` wait longer on the lock path: `pam_faceid` 45 s, `faceid verify --lock` 45 s.

Non-privileged `VERIFY` (the app's test button), enrollment and diagnostics keep using user
settings from the environment the app passes.

## CLI and protocol (unchanged for callers)

- `faceid daemon` — serve the socket; single instance (`daemon.lock`, wait ≤ 8 s); 8 handler
  slots, 3 s command read timeout, `ERR busy` when full; replies `OK`, `FAIL`, `CANCEL`,
  `ERR <reason>`, `PONG`. Verbs: `PING`, `VERIFY`, `VERIFY_LOCK`, `VERIFY_SUDO`,
  `VERIFY_AUTHZ [<right>\t<client>]`. Deadlines: AUTHZ and SUDO 8 s, LOCK 4.5 s, each extended to 35 s from a sealed peer step. No chooser: the scan starts at once.
  `VERIFY_SUDO` and `VERIFY_AUTHZ` are answered to euid 0 only, `VERIFY_DIALOG` and `VERIFY_TOKEN` to the user only.
  Clients accept the engine only from `/Applications/Mugshot.app` (root-owned, same signature as theirs), so an older release cannot answer.
  Client disconnect cancels the scan. Engine stdout lines for the app: `PEER_* <nonce>` only.
- `faceid verify [--lock|--authorization|--sudo]` — client; prints the reply; exit 0 OK, 3 CANCEL, 1 otherwise.
- `faceid enroll --json [--guided] [--append] [--keep-analysis]` — JSON event stream on stdout
  exactly as consumed by `menubar/EnrollmentStream.swift` (read it; keep every event name and field).
- `faceid library [replace|…]` — as consumed by `menubar/FaceLibraryView.swift` / `FaceArchive.swift`.
- `faceid face-data [forget ID|clear-images|clear-history|erase]` prints what Settings › Face
  shows as JSON, after the change if one is named.
- `faceid adaptive-reset`, `faceid selftest`, `faceid diag [seconds]`, `faceid benchmark`.
