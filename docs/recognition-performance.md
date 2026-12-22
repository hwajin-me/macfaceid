# Local recognition measurements

The native engine has its own benchmark; it does not open the camera or read
enrolled faces:

```sh
faceid benchmark dist/Mugshot.app/Contents/Resources/models --runs 60
```

Native Core ML engine on the development Mac, synthetic input, 30 runs:
YuNet median 8.6 ms (p95 13.9), SFace with alignment median 1.9 ms (p95 6.2).
Input is copied into a packed float32 buffer; building it through
`MLShapedArray` cost about 160 ms per 640 × 480 frame.

The figures below are historical: they were measured with the former OpenCV
engine, before the native port (see `docs/native-engine.md`).

## Results on the development Mac (OpenCV engine)

OpenCV 4.14.0, synthetic 640 × 480 input for detection and an independent
112 × 112 synthetic crop for feature extraction. Median time in milliseconds
over 60 iterations after one warm-up call.

| Model | Original | INT8 | INT8 block |
| --- | ---: | ---: | ---: |
| YuNet | 7.03 | 7.38 | 7.90 |
| SFace | 9.77 | 8.43 | 9.71 |

In a separate run with 12 pairs of fresh engines, the median first detection
plus feature extraction took 28.16 ms cold and 17.52 ms after startup warm-up.
The p95 values were 31.50 and 18.67 ms. Initialization work moves to daemon
startup. A request arriving during startup can still wait. These measurements
exclude camera startup, exposure, alignment, additional frames, matching and UI.

Keep the original models and enrollment format. The INT8 timing advantage alone
does not establish matching accuracy against existing embeddings. Guided
enrollment skips SFace for angles that already have enough samples. The two
passes, accepted angles, match threshold and required matches are unchanged.

## Partial visibility

The current detector estimates two eyes, a nose and two mouth corners for
alignment. These coordinates do not establish identity. Ears are outside its
landmark set. [Periocular recognition](https://www.sciencedirect.com/science/article/pii/S0167865515002913)
and [ear recognition](https://arxiv.org/abs/1903.04143) each require purpose-built
models and evaluation. A constant-size SFace input still costs the same when
cropped. Do not treat a cropped face as a faster equivalent enrollment.

The Mac webcam lacks the [depth and infrared measurements used by Face ID](https://support.apple.com/en-am/102381).
A proposed partial mode would need separate opt-in samples, calibrated false
accept and rejection measurements under occlusion, and presentation attack
testing before use for authentication. No partial templates are collected.

## 1.5.0 processing changes

A separate synthetic microbenchmark on the same Mac measured a 640 × 480 BGR
mean in 0.14 ms with OpenCV versus 0.46 ms with NumPy. Comparing a probe
against 36 enrollment vectors took 0.056 ms versus 0.095 ms with repeated
probe normalization. These are median times across five batches of 200 calls.
Network inference models are unchanged. With the optional lighting and turn
check, frames without enough parallax skip SFace. The extra motion can take
longer than the computation saved.

The RGB check estimates relative movement using four landmarks to project the
nose from a reference frame into the next frame. It checks exposure, contrast,
left/right brightness and changes in illumination. The thresholds are heuristic
and have only been tested on synthetic geometry and light levels. It is not a
depth sensor, a presentation attack detector or a replacement for Touch ID.
