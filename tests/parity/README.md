# Native parity checks

These checks cover the Swift engine’s recognition and authentication behavior.
The scan path asserts that no helper runs before recognition starts.
See the [CI workflow](../../.github/workflows/ci.yml) for automated coverage.

Camera inspection: Camera requests BGRA from AVCaptureVideoDataOutput, so AVFoundation performs
any device-native 420v conversion. BGRImage copies B,G,R bytes without a range rescale. Its direct
420v fallback uses video-range BT.601 coefficients (Y=16 maps to black, Y=235 maps to white).
Camera requests the VGA preset; fallback chooses the format nearest 640x480, centre-crops it to
4:3 (so a 16:9 format is not stretched), then applies the half-pixel bilinear resize in BGRImage. Device frame rate is currently left at the AVFoundation
default, as in OpenCV's AVFOUNDATION VideoCapture unless CAP_PROP_FPS is set. Each capture session logs the
active device format to the daemon log (`camera: <name> <w>x<h> <fps> fps <fourCC> -> BGRA
640x480`), and every verify line reports frames and elapsed time. A live lock scan on the
development Mac processed 51 frames in 3.1 s. A paired comparison with the removed OpenCV engine
is no longer possible on the same device and is not claimed.

Motion (only the library preview's motion map; liveness uses Parallax.swift samples, not this flow)
uses Vision's high-accuracy dense optical flow, followed by hypot(dx,dy)*24, clipping to
[0,255], UInt8 truncation and the existing OpenCV VIRIDIS table. Vision is not Farneback and cannot
produce bit-identical vectors. Constant or identical images explicitly have zero motion.

Core ML owns inference threading; an OpenCV setNumThreads sweep cannot be reproduced. The native
`faceid benchmark` replaces the removed Python benchmark (see [recognition performance](../../docs/recognition-performance.md)).
Existing native synthetic cases are retained; cold/warm detection equality is now asserted.

SelftestFixture.swift embeds the exact bytes from NumPy default_rng(0).random((112,112,3))*255
cast to uint8. Like Python, blank detection is printed rather than asserted to be empty.
