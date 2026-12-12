A real-time 3D Gaussian splatting renderer that runs natively or on the web.
Supports `.ply`, `.sog`, and experimental `.gsanim` versions 0.1 through 0.4.

## Amp orbs

`.agents/setup` installs the Linux build dependencies, SDL3 and Emscripten,
and restores the demo scene from the checked-in `docs/index.data` pack if it
is missing. It does not overwrite an existing scene. Run `./build.sh` for the
native renderer or `./build_web.sh` for WebGPU; the optional `res/priest.glb`
is included in the web build only when present. `amp orb services ensure`
builds the web demo if needed and serves it through a portal. Rebuild manually
after changing source files. The web demo requires WebGPU support; native
software rendering can use `render_mode=alpha` when GPS is unavailable.

Static scenes default to **Gaussian Point Splatting (GPS)** with a **16M work
budget** (64 MiB). Set `render_mode=alpha` or `render_mode=stochastic` to switch.
Use `gps_ss=1` for faster previews, or `gps_ss=2` (default) through `gps_ss=4`
for progressively denser sampling. A 2x grid uses four points per work item.
GPS keeps drawing fresh samples when the camera stops, reusing the projected
scene. `gps_accumulation=off` shows just the current sample.

Gaussian uploads use chunks of at most 64 MiB, preserving full float precision
and global depth sorting without requiring a single multi-GB source buffer.
PLY decoding also reads bounded batches instead of retaining the entire file.

Before upload, the renderer checks storage-buffer and compute limits and logs
the estimated scene-buffer memory requirement. With `GL_NVX_gpu_memory_info`
(typically NVIDIA), the automatic budget is 80% of currently available VRAM;
otherwise it is 1024 MiB. Set `gpu_budget_mb=4096`, for example, to specify a
different total scene-buffer cap. New allocations must also fit within 80% of
currently free VRAM when that query is supported. The cap covers scene buffers,
not window-sized render targets or other assets; leave headroom for those and
the desktop.

Scenes exceeding these limits are rejected before GPU upload, and OpenGL buffer
allocation failures cause a clean exit rather than an assertion/core dump.
Chunking removes the per-buffer size limitation, not the total memory requirement:
10 million Gaussians still need roughly 3.2 GiB of scene buffers plus the GPS
work buffer, render targets, and CPU decoding storage. A compressed `.sog` reduces
disk size, but its decoded data currently uses the same full-precision layout.

Changing **GPS Work Budget** replaces only the GPS work buffer, preserving the
rest of the loaded scene. The old buffer stays resident until its replacement
is valid, so the resize needs temporary space for both work buffers. A failed
resize keeps the previous budget and accumulated image, and displays a warning.
Set `gps_budget_m=N` at startup. Each 1M work items costs 4 MiB. The slider
stops at the device's storage block limit or 250M, whichever is lower.

Native OpenGL sizes the splat dispatch from the GPU work count. WebGPU still
dispatches the configured capacity. The native Info panel samples requested
work asynchronously and warns if the budget drops work. Increase the budget
or reduce the scene resolution if this happens. Lowering supersampling reduces
the cost per work item, not the number of items needed.

After `./build.sh`, run `xvfb-run -a python3 tests/test_gps_render.py` on Linux
with Mesa. It builds tiny PLY fixtures and checks GPU dispatch, depth ties,
temporal averaging, clipping and work-buffer resizing without the demo asset.
See [GPS performance notes](notes/gps-performance.md) for profiling details.

## GSAnim 0.4: moving geometry and RGB layers

```sh
./build.sh
./gsplat ply=scene.gsanim baked_views=scene.views.json reference_camera=on width=768 height=480
```

Omit `baked_views` and `reference_camera` for the free camera. Expand **Info**
to play, pause or scrub. `anim_time=2` starts paused at two seconds. For a
repeatable sorted-alpha capture with the second saved camera, run:

```sh
bash tests/render_gsanim.sh ply=scene.gsanim baked_views=scene.views.json \
  view=1 width=768 height=480 render_mode=alpha fixed_time=2 frames=2 \
  capture=build/frame.ppm linear_capture=build/frame.f32
```

`view` is zero-based. The raw capture is top-down float32 RGBA read from
the half-float render target. Despite the option name, 0.4 RGB is already
display-referred. Neither camera nor time changes require a scene reload.

For offline capture, supply one finite time in seconds per `views` entry in
`poses.json`. Repeat a pose to hold the camera still. Times are absolute,
so they can repeat, go backward or be negative. A static PLY ignores time
but still requires one line per pose.

```sh
bash tests/render_gsanim.sh ply=scene.gsanim baked_views=poses.json \
  width=768 height=480 render_mode=alpha \
  sequence="$PWD/build/frames" times="$PWD/times.txt"
```

The harness uploads the scene once, renders one UI-free frame per line and
writes the display RGB as `0000.ppm`, `0001.ppm`, etc. Use a fresh directory:
matching files are overwritten and extra files from earlier runs remain.
Sequence mode uses sorted alpha only and skips warmup and benchmarking.

The ZIP contains `manifest.json`, `base.ply`, `motion.bin` and `layers.bin`.
Keep both binaries even when one is empty. The base supplies fixed opacity
and DC color, with zero higher SH. All tracks and layers loop independently
over the same duration with uniformly spaced samples and no repeated endpoint.
Rigid rows share a pivot transform with shortest-arc SLERP. Deform rows use
absolute centers, shortest-arc normalized quaternion interpolation and linear
interpolation of log scales. GameSplat applies both before projecting and
sorting moving and static rows together. Signed RGB layers use step or linear
weights. GameSplat adds them to decoded RGB and clamps once before blending.

0.4 limits: 2,000,000 rows, 65,536 samples per track or layer, 256 layers,
1 MiB each for manifest and PLY header, 512 MiB archive, 256 MiB each for
motion and padded layers. All RGB layers share one GPU block at four bytes
per Gaussian per layer. Device and scene budgets still apply. The per-frame
upload is 12 bytes per layer plus 40 bytes per rigid track or deform row.
Run `xvfb-run -a python3 tests/test_gsanim_motion.py` after the native build
for generated motion, blending, wrap, invalid input and temporal history tests.

## GSAnim 0.1 and 0.2: baked appearance

```sh
./build.sh
./gsplat ply=animation_poc/tv_loop.gsanim
```

GSAnim defaults to the existing sorted alpha renderer. The Info panel provides
play/pause, time scrubbing, and state selection (`-1` follows the timeline).
WASD and mouse look stay on. The supplied scene is a **synthetic
0.4-second, 10 Hz step loop**, not the original Blender animation. Illumination
and reflections are baked; geometry and opacity never animate. No relighting,
training, or changes to the supplied asset are performed.

The loader implements `animation_poc/SPEC.md`, including signed, reference-relative
int8 deltas and step/linear looping. Geometry and packed deltas upload once;
the cull/SH shader reads appearance by original Gaussian ID before view-dependent
sorting. Only timeline uniforms change per frame. Temporal history is invalidated
when appearance changes. Linear manifests crossfade decoded SH coefficients,
including the last-to-first interval; this is a transport test, not physically
correct intermediate TV noise.

The optional `reference_views.json` beside the asset supplies Blender cameras
for setup. The fly camera starts on the first of those views (Z up, in asset
space) and can be moved. Check **Reference camera** in the Info panel to lock
the view for the slider and the A-B transition. Use `baked_views=PATH` to
specify the file explicitly, including for a reference-decoded static PLY.
For single-view fits, start locked to the saved camera at its native dimensions:

```sh
./gsplat ply=scene.gsanim baked_views=scene.views.json reference_camera=on width=768 height=480
```

Reference cameras keep asset coordinates, use a black background, and preserve
vertical FOV when expanding a square view to widescreen. The sorted
reference path renders Gaussians alone into RGBA16F before display clipping;
it applies no gamma, exposure, or tone map. Ordinary static-scene defaults stay
unchanged. GPS/stochastic modes remain available as experimental alternatives,
but sorted alpha is the reference-compatible comparison mode.

Reproduce a paused state with `anim_time=0.2` or `anim_state=2`. State selection
pauses playback; pressing Play returns to the timeline. A missing optional camera
file leaves the Z-up fly camera at the origin. POC limits are 1M Gaussians, 256
states, 65536 keys, 1 MiB metadata/header, 256 MiB resident deltas, and a 512 MiB archive.
For 0.1/0.2 tracks above 256 MiB uncompressed, the loader streams the 48-byte
rows and verifies that only the three DC coefficients change. It keeps four
bytes per row (signed RGB and padding) and uses the base PLY for higher SH.
GPU buffer and available-memory limits may impose lower caps. Unsupported
versions/encodings, invalid timelines, nonfinite values, bad schemas, forbidden
delta -128, CRC failures, and unknown/duplicate ZIP entries are rejected.

```sh
python -m unittest discover -s tests -p test_gsanim.py
python -m unittest discover -s animation_poc -p test_codec.py
python tests/test_gsanim_render.py .amp/in/artifacts/conformance
bash tests/render_gsanim.sh ply=animation_poc/tv_loop.gsanim \
  warmup=3 interval=10 csv=.amp/in/artifacts/play.csv
# Same measurement paused, or with a camera transition:
bash tests/render_gsanim.sh ply=animation_poc/tv_loop.gsanim \
  anim_time=0.1 transition=1 warmup=3 interval=10 csv=.amp/in/artifacts/paused.csv
```

The native GL measurement harness runs the actual app at 1920×1080 with VSync
off, rejects an incorrect framebuffer size, and reports wall-frame, CPU-submit,
and asynchronous GPU elapsed-query median/p95 times. CPU submission is not GPU
completion time. `frames=8 width=768 height=768 capture=PATH.ppm` captures without
benchmarking; `ui=1` includes the controls. NVIDIA free-memory deltas can include
other desktop processes; use per-process `nvidia-smi` memory alongside the logged
logical scene-buffer allocation. Shader compilation/startup and scene loading
are logged separately. The rendered tests compare every state and two asymmetric
linear samples against `codec.py` at three cameras after camera/state changes.

## GSAnim 0.3 linear light layers

```sh
./build.sh
./gsplat ply=animation_poc/coastal_layers_pilot.gsanim \
  baked_views=animation_poc/layers_validation.json
```

The pilot is an 8-second, four-layer loop. Play/pause and scrubbing remain in
Info; **Exposure (EV)** is an optional offset, default 0 (`exposure_ev=1` at
startup). The reference-camera slider and A-B transition use the per-view focal
lengths in `layers_validation.json`. Camera files are optional, external to the
archive; ordinary fly-camera navigation remains available.

Half-float layers stay resident in original Gaussian row order. Only the G×3
RGB weights upload per frame (48 bytes for the pilot). Each layer's SH sum is
clamped to zero before weighting, without a 0.5 offset or upper clamp. Sorted
alpha composites linear radiance onto black in RGBA16F; one fullscreen pass
applies the log2 shaper and exact trilinear uint16 LUT lookup, including the
background. The red-fastest LUT uses packed storage-buffer fetches rather than
backend-specific RGB16 texture filtering. Output is already display encoded;
framebuffer sRGB encoding stays disabled. `first_layer_only=1` is a diagnostic
timing baseline: all data stays resident but only the first layer is evaluated.

0.3 defaults to sorted alpha (the reference mode), but the Render Mode selector
and `render_mode=alpha|stochastic|gps` also allow experimental alternatives.
All three preserve linear HDR colour and apply the LUT after compositing or
accumulation; playback time changes reset temporal history. GPS/stochastic
are not reference-equivalent renderers. 0.2 uses each key's required outgoing
step/linear mode, including the wrap; 0.1 keeps its global mode unchanged.
0.3 limits include 256 layers, 256 MiB total layer coefficients and a LUT size
of 2–256. Existing archive, Gaussian, metadata and GPU-memory caps also apply.
Malformed layers, weights, timelines, LUTs and nonzero base SH are rejected.

```sh
python -m unittest discover -s tests -p test_gsanim.py
python -m unittest discover -s animation_poc -p test_codec.py
# Requires NumPy, Pillow, OpenCV and the untracked 16-bit reference PNGs:
python tests/test_gsanim_render.py .amp/in/artifacts/layers --layers
# 0.1/0.2 versus decoded static PLY, including camera/state changes:
python tests/test_gsanim_render.py .amp/in/artifacts/legacy
bash tests/render_gsanim.sh ply=animation_poc/coastal_layers_pilot.gsanim \
  baked_views=animation_poc/layers_validation.json warmup=3 interval=10
```

The capture harness fixes its own Xft DPI at 96 without changing the desktop,
so framebuffer dimensions and reference pixel centres are reproducible.
`linear_capture=PATH.f32` additionally writes the pre-LUT RGBA float32 readback
(top row first, reshape to height×width×4); it runs after measurement only.
This pilot was trained from only 30 views: grain, blur and floaters also appear
in the reference images and are not corrected by changing the renderer.
