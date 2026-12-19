# VideoFlow 1.0.0

A video-reactive particle engine for AutoIt: the luminance field of a playing
video advects a particle system, drawn with Direct2D over the picture.

![screenshot](screenshot.png)

Built on the two libraries of the workspace:

* **MediaFoundation 0.16.0** (`..\MediaFoundation_v0.16.0\MediaFoundation.au3`) -
  video decoding (H.264 to RGB32), audio playback and the master clock;
* **GamesData Direct2D/DirectWrite/WIC** (`C:\Users\LENOVO\Desktop\MyGitHub\GamesData\Direct2D`) -
  the drawing stack.

## Quick start

```
AutoIt3.exe VideoFlow_Demo.au3                       ; the reference clip, interactive
AutoIt3.exe VideoFlow_Demo.au3 C:\Temp\clip.mp4       ; any media file with a video stream
AutoIt3.exe VideoFlow_Demo.au3 -auto                  ; 5 s self-test, exit 0 on success
AutoIt3.exe VideoFlow_Demo.au3 -auto -shot out.png    ; ... and save the displayed frame
```

Keys: **Space** pause/resume, **F** vector-field overlay, **R** fresh particles,
**S** snapshot, **Esc** quit. The clip loops in interactive mode.

Requirements: AutoIt 3.3.16+ (3.3.18 tested), x86 or x64. The demo includes the
GamesData Direct2D UDFs by absolute path - adjust the three `#include` lines if
the repository lives elsewhere.

## Architecture

```
VideoFlow\
  VideoFlow.au3        the core: RNG, field, bilinear sampling, particle system
  VideoFlow_Demo.au3   the showcase: MF playback + D2D drawing + HUD + keys
  tests\
    Test_VideoFlow.au3   38 headless checks of the core (exit code + log)
  README.md
```

The core has **no GUI, no drawing and no media dependency**: it is a pure data
engine, which is why it can be unit-tested headless. The demo is a thin shell
that feeds it real video frames and draws the result.

## Design decisions (all measured on the reference machine)

The starting point was a survey of GamesData - the Direct2D/DirectWrite/WIC
UDFs, GEngin (sprites, collisions), the Physik Engine, the L-System fractals -
and of what MediaFoundation can feed them. The interesting intersection is
**video pixels driving a simulation**, and every choice below came from a
measurement rather than a habit:

| Question | Measurement | Decision |
|---|---|---|
| Read every frame pixel with `DllStructGetData`? | 76 800 reads = **122 ms** (1.6 us per read) | No: GDI `StretchDIBits` downsamples the frame into a 24x18 DIB natively, then only 432 cells are read: **~2 ms** |
| Bilinear field sampling per particle? | 500 particles: **45 ms** per step vs **18 ms** nearest-neighbour | Nearest cell: the field is already a smooth downsampled picture |
| Force/swirl math per particle? | (part of the 45 ms) | Precompute one (ax, ay) per cell per step, once |
| Direct2D HWND render target? | `EndDraw` waits for the DWM: **16.6 ms per present minimum**, whatever the present options; the loop measured 53-76 ms | No: render offscreen into a WIC bitmap (software D2D), then one GDI `SetDIBitsToDevice` blit (**1.5 ms**) |
| `GUIGetMsg()` every loop? | **20.5 ms per call** when the queue is empty (AutoIt sleeps) | Poll one loop in four, none in `-auto` |
| One `FillEllipse` per particle, colours interleaved? | The D2D batch flushes on every brush change | Group the particles by colour: 8 brush changes instead of 400 |
| Physics every frame? | The step is the second cost after drawing | Every other frame with `fDt = 2`: same motion, half the cost |

Two traps found on the way, worth remembering:

* `0xFFFFFFFF` is the signed 32-bit **-1** in AutoIt, and bit operations return
  **signed** 32-bit results - a xorshift state with bit 31 set came back negative
  and `_VF_RngFloat` could return negative values. The state is normalised to
  0..0xFFFFFFFF after every operation.
* `DllCall` returns **every parameter** in its result array, in order:
  `CreateDIBSection`'s `ppvBits` is at index **[4]**, not [3] - the example
  Ex_16_AudioVisualizer of MediaFoundation reads [3] (its `$pBits` was silently
  NULL, harmless only because it is unused).

## The core API

All positions are normalised to the unit square; the grid is a `$iCols` x `$iRows`
luminance map.

```autoit
; deterministic RNG (32-bit xorshift, not cryptographic)
$iState = _VF_RngSeed($iSeed)              ; any seed -> non-zero state
$i      = _VF_RngNext($iState)             ; ByRef, 0..0xFFFFFFFF
$f      = _VF_RngFloat($iState)            ; [0, 1)
$f      = _VF_RngRange($iState, $fMin, $fMax)

; the field
$aField = _VF_FieldCreate($iCols, $iRows)  ; flat [luminance, gx, gy] per cell
_VF_FieldFromDib($tDib, $aField, $iCols, $iRows)   ; from a BGRA DIB read as uint[...]
_VF_FieldGradient($aField, $iCols, $iRows)         ; central differences
$fMax = _VF_FieldMax($aField, $iCols, $iRows)
_VF_FieldSample($aField, $iCols, $iRows, $fX, $fY, $fLum, $fGx, $fGy)  ; bilinear

; the particles (flat SoA array, 7 values each: x, y, vx, vy, life, life0, colour)
$aP = _VF_ParticlesCreate($iCount, $iSeed)
_VF_ParticlesStep($aP, $iCount, $aField, $iCols, $iRows, $iRng, _
        $fForce, $fSwirl, $fDamping, $fMaxSpeed, $fDt)
$aStats = _VF_ParticlesStats($aP, $iCount) ; [average speed, average life ratio]
```

## Tests

```
AutoIt3.exe tests\Test_VideoFlow.au3
```

38 checks, 0 failure, on x86 and x64: RNG determinism and ranges, luminance and
gradient signs on synthetic pictures, bilinear sampling, particle invariants
(bounds, speed clamp, respawn, determinism, force direction). Exit code 0 only
if everything passed; the details go to `tests\Test_VideoFlow.log`.

## Performance

Reference machine (2 cores), 960x640, 200 particles, `-auto` run:

| | x86 | x64 |
|---|---|---|
| frames in a 2 s clip | 60 | 65 |
| loop | 35.0 ms (~28 fps) | 32.7 ms (~30 fps) |
| field extraction (every 2nd video frame) | 5.6 ms | 4.9 ms |
| particle step (every 2nd frame) | 5.1 ms | 4.1 ms |
| drawing + presenting | 23.4 ms | 22.7 ms |

The video itself plays at its own rate (25 fps for the reference clip): the
render loop only decides how smoothly the particles animate over it.

## Ideas for a next version

* Optical flow instead of the luminance gradient (block matching on the coarse
  grid would be cheap at 24x18) for a flow that follows motion, not edges.
* Trails: keep the previous frame and fade it by one translucent rectangle
  instead of clearing - one extra D2D call.
* A second demo scene where particles collide with the video's bright areas
  (a spatial hash of the cells, in the style of the Physik Engine).
