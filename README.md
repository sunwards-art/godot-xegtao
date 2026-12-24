# XeGTAO for Godot

I ported Intel's XeGTAO ambient occlusion to Godot 4.7 and open sourced it.

![Godot SSAO and XeGTAO side by side, AO only, in the Lumberyard Bistro](docs/images/ao_terrace_awning.jpg)

I'm making a game and needed a quick modelling tool that is becoming its own app now. Since
I'm an architecture student, I'm combining game optimization with CAD and this implementation will help.

In Godot, the built-in SSAO runs well but it wasn't giving me the tight contact shadows I needed. So I ported Intel's [XeGTAO](https://github.com/GameTechDev/XeGTAO)
(ground-truth-based ambient occlusion) as a drop-in CompositorEffect. It's free and
MIT-licensed. At half resolution, performance is similar to Godot's AO, should work on most games and won´t take much to add into any project.

**What it does:**

* Drop-in CompositorEffect, no engine changes. Forward+ and Mobile renderers.
* Works with MSAA and orthographic cameras.
* Reprojected temporal accumulation, so it stays clean while the camera moves, without TAA.
* Moving objects don't leave AO trails: history follows Godot's motion vectors and is
  clamped where the AO changed.
* Four quality levels, an edge-aware denoiser, a half-resolution mode and an optional multi bounce term.

Measured on my RTX 3050 Ti laptop, 1080p, MSAA 4x: about +2 ms for XeGTAO High, +0.5 to 1 ms
at half resolution, versus +1 ms for Godot's SSAO on Medium.

**Things to know:**

* It's applied to the final image, so it also darkens direct light. Godot's SSAO only affects
  ambient light by default. For a stylised or architectural look that's often what you want,
  but it isn't physically correct in full sun. Still looks good in my opinion.
* Moving objects and the contact shadows around them average fewer frames, so they're a
  little noisier than the rest of the image while they move.
* No Compatibility renderer (it has no compositor effects).

## DiscAO

The repository also has a second effect, [`addons/disc_ao/`](addons/disc_ao/README.md). It is closer
to ray tracing than XeGTAO in all nine test views. A short, bounded history keeps it calm in motion;
turn that off and it works from a single frame and cannot ghost. It has not been timed on a real GPU
yet. Open
[`lab/index.html`](lab/index.html) to compare them live in a browser.

![XeGTAO High, DiscAO High and ray tracing](docs/images/disc_ao_lab.jpg)

## Video

[![Watch the comparison video on YouTube](https://img.youtube.com/vi/jFi2SL598IM/maxresdefault.jpg)](https://youtu.be/jFi2SL598IM)

[**Watch on YouTube**](https://youtu.be/jFi2SL598IM) (83 s, 1080p): a flythrough of the
Bistro showing only the AO term. Side by side first, then Godot's SSAO, then XeGTAO.

## More comparisons

All AO only, Godot SSAO (Medium) on the left, XeGTAO (High) on the right, 1080p.

![Plaza with the scooter](docs/images/ao_plaza_scooter.jpg)

![Archway](docs/images/ao_archway.jpg)

![Terrace tables](docs/images/ao_terrace_tables.jpg)

## With lighting

The final image without AO (left) and with XeGTAO (right). The scene's fog is turned off
for both, because XeGTAO is applied after fog and would darken it too.

![Terrace under the awning, no AO and XeGTAO](docs/images/lit_terrace_awning.jpg)

![Plaza with the scooter, no AO and XeGTAO](docs/images/lit_plaza_scooter.jpg)

![Archway, no AO and XeGTAO](docs/images/lit_archway.jpg)

![Terrace tables, no AO and XeGTAO](docs/images/lit_terrace_tables.jpg)

## Install

Copy `addons/xegtao/` into your project. No plugin needs enabling.

```gdscript
var effect := XeGTAOCompositorEffect.new()
var compositor := Compositor.new()
compositor.compositor_effects = [effect]
$WorldEnvironment.compositor = compositor   # or a Camera3D's compositor
```

Or in the editor: on your `WorldEnvironment` (or `Camera3D`), create a `Compositor`,
add an element to **Compositor Effects** and pick `XeGTAOCompositorEffect`.

Turn Godot's own SSAO off in the `Environment` when you use this, or you'll get both. Although I´ve been mixing them and got some interesting results.

## Settings

| Property | Default | What it does |
|---|---|---|
| `quality_level` | 2 | 0 Low, 1 Medium, 2 High, 3 Ultra (more directions and steps per pixel) |
| `half_res_ao` | false | Compute AO at half resolution and upsample. Good on laptops, tablets and phones. |
| `denoise_passes` | 2 | Spatial denoise passes (0 to 3) |
| `max_accum_frames` | 32 | Frames averaged while the camera is still (up to 64). 1 turns it off. |
| `motion_accum_frames` | 8 | Frames averaged while the camera moves, and on moving objects |
| `use_motion_vectors` | true | Follow moving objects with Godot's motion vectors (Forward+ only; adds a velocity buffer) |
| `history_clamp` | true | Clamp the history to this frame's local AO range, so moving shadows don't trail |
| `history_clamp_margin` | 0.08 | How far the history may be off before most of it is dropped |
| `effect_radius` | 0.85 | World-space radius in metres (scaled by `radius_multiplier`, 1.457) |
| `falloff_range` | 0.615 | How softly occlusion fades towards the edge of the radius |
| `ao_intensity` | 1.0 | 0 = no AO, 1 = full, up to 2 |
| `final_value_power` | 2.0 | Contrast of the final term |
| `multi_bounce_strength` | 0.2 | Brightens occlusion on light-coloured surfaces |
| `thin_occluder_compensation` | 0.12 | Reduces over-darkening behind thin objects |
| `min_screen_radius_px` / `max_screen_radius_px` | 48 / 144 | Clamp the radius in pixels, so very close or far geometry stays sane |

`debug_ao_only = true` shows the AO term on its own.

### Moving cameras

Each frame samples a different noise pattern, and the results are averaged over time.
The history is reprojected: every pixel finds where it was in the previous frame (from
depth and the two camera matrices) and keeps averaging there, so moving shots are clean
too, without TAA. Where a surface has just come into view, its history is dropped and
it starts again. `max_accum_frames` (32) is used while the camera is still,
`motion_accum_frames` (8) while it moves; lower it if fast moves leave AO trailing.

### Moving objects

Two things go wrong when an object moves: its own surface reads history from where
something else was, and the contact shadow it leaves behind stays in the history of the
static floor under it. XeGTAO handles both:

* With `use_motion_vectors` (Forward+), pixels whose Godot motion vector differs from the
  camera reprojection belong to a moving object. Their history is read from where the
  object was last frame and averaged over `motion_accum_frames`.
* With `history_clamp`, the history of every pixel is clamped to the range of this frame's
  AO in its 3x3 neighbourhood. Where it was more than `history_clamp_margin` outside that
  range (a shadow came or went) most of the history is dropped, so the new AO shows within
  a few frames. In a still scene the clamp changes nothing measurable.

If you only redraw while `needs_more_accumulation()` is true, call `notify_scene_changed()`
after objects move: it keeps the history and asks for another full set of frames.

`compare/moving_objects.gd` measures this: a box and a ball slide past a wall for 48
frames, then the AO is compared with a fully converged render of the same frame.

| | Mean error | Pixels off by > 0.1 |
|---|---|---|
| Before (depth check only) | 0.0058 | 1.51% |
| History clamp | 0.0007 | 0.02% |
| History clamp + motion vectors | 0.0007 | 0.03% |

With the camera orbiting at the same time: 0.0031 / 0.79% before, 0.0007 / 0.02% after.
In this test the clamp does most of the work; motion vectors help surfaces that carry their
own AO detail (crevices, interiors) as they move, which the scores here don't show.

## Demo

Open this project and run it. Keys: **1** no AO, **2** Godot SSAO, **3** XeGTAO, **4** DiscAO,
**V** AO only, **Q** quality, **H** half resolution. Right-drag to orbit, wheel to zoom.

## Running the comparison yourself

Everything used for the images and video is in `compare/`.

**Stills and timings** (run windowed, not `--headless`: it needs the GPU):

```
godot --path . -s res://compare/compare.gd -- <scene> <views.json> <out_dir> [width] [height] [modes]
```

With no arguments it renders the demo room. For every view it saves the final image and
the AO term on its own for no AO, Godot SSAO Medium and Ultra, XeGTAO High (settled and
single-frame), Ultra and High at half resolution, plus `timings.json` with the GPU, driver
and Godot version. Timings are GPU frame time from
`RenderingServer.viewport_get_measured_render_time_gpu`, averaged over 120 frames.

**The Bistro.** Clone [Bistro-Demo-Tweaked](https://github.com/Jamsers/Bistro-Demo-Tweaked)
into `compare/scenes/`, open it once in Godot 4.7, then copy `addons/xegtao/` into it, and
`compare/*.gd` plus `compare/bistro/*` into a folder called `xegtao_compare/` inside it.
`compare/bistro/views_bistro.json` holds the views, the flythrough path and the settings
used here (native 1080p, MSAA 4x, no TAA, the demo's SSR and SSIL off).

**Video.** `compare/bistro/record_all.sh` records one real-time flythrough per mode with
ffmpeg (fullscreen; leave the computer alone while it runs), and `compare/make_video.py`
cuts them at the first moving frame so they line up, then builds the video.

## Credits

- Intel's [XeGTAO](https://github.com/GameTechDev/XeGTAO) by Filip Strugar and Steve
  McCalla (MIT), which this is a port of.
- [CORTAO](https://github.com/theagentd/CORTAO) by Daniel Isheden (MIT): the occluder model DiscAO
  is built on. DiscAO's full list of sources is in [its README](addons/disc_ao/README.md#sources).
- GTAO method and the multi-bounce approximation: Jorge Jimenez, Xian-Chun Wu, Angelo
  Pesce and Adrian Jarabo, *Practical Real-Time Strategies for Accurate Indirect
  Occlusion*, SIGGRAPH 2016.
- Comparison scene: *Amazon Lumberyard Bistro*, Open Research Content Archive (ORCA),
  CC BY 4.0. Godot port by Logan Preshaw, tweaks by John James Gutib (Jamsers). Not
  included in this repository.
- Video music: Erik Satie, *Gymnopédie No. 1*, performed by Robin Alciatore (Musopen),
  public domain.

## Licence

MIT. See [LICENSE](LICENSE). The original XeGTAO is Intel's, also MIT: its notice is in
[LICENSE-XEGTAO](LICENSE-XEGTAO) and must stay with the code.

I hope this helps you!
Feel free to contribute :)
