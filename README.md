# XeGTAO for Godot

Ground-truth-based ambient occlusion for Godot 4.7, as a drop-in `CompositorEffect`.
It's a GLSL port of Intel's [XeGTAO](https://github.com/GameTechDev/XeGTAO), adapted
to Godot's renderers, with a few additions of my own.

<!-- BISTRO_HERO_IMAGE -->

I wrote this for an architectural modeling app I'm building in Godot
(<!-- APP_LINK -->). Godot's built-in SSAO tends to produce soft halos and misses
the tight contact shadows that make a building model read as solid. XeGTAO fixes
most of that, so I'm sharing the port.

## What you get

- **Forward+ and Mobile** renderers (tested on Vulkan; written for Metal too). Not the Compatibility renderer:
  it has no compositor effects.
- MSAA depth (2D and multisampled), perspective and **orthographic** cameras.
- **Half-resolution mode** with a depth-aware upsample, at roughly the cost of Godot's SSAO.
- **Accumulation over a few frames** while the camera is still, for a clean result
  without TAA. It resets by itself when the camera moves.
- Four quality levels (Low, Medium, High, Ultra), a spatial denoiser, and an optional
  multi-bounce term so occlusion doesn't go too dark on bright surfaces.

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

Turn Godot's own SSAO off in the `Environment` when you use this, or you'll get both.

## Settings

| Property | Default | What it does |
|---|---|---|
| `quality_level` | 2 | 0 Low, 1 Medium, 2 High, 3 Ultra (more directions and steps per pixel) |
| `half_res_ao` | false | Compute AO at half resolution and upsample. Good on laptops, tablets and phones. |
| `denoise_passes` | 2 | Spatial denoise passes (0 to 3) |
| `max_accum_frames` | 32 | Frames averaged while the camera is still (up to 64). 1 turns it off. |
| `effect_radius` | 0.85 | World-space radius in metres (scaled by `radius_multiplier`, 1.457) |
| `falloff_range` | 0.615 | How softly occlusion fades towards the edge of the radius |
| `ao_intensity` | 1.0 | 0 = no AO, 1 = full, up to 2 |
| `final_value_power` | 2.0 | Contrast of the final term |
| `multi_bounce_strength` | 0.2 | Brightens occlusion on light-coloured surfaces |
| `thin_occluder_compensation` | 0.12 | Reduces over-darkening behind thin objects |
| `min_screen_radius_px` / `max_screen_radius_px` | 48 / 144 | Clamp the radius in pixels, so very close or far geometry stays sane |

### Moving cameras

Each frame uses a different noise pattern. While the camera is still, up to
`max_accum_frames` frames are averaged and the result is clean in about half a second.
While it moves, every frame starts again from a single sample, which shows some grain.
In a game, turn on TAA (or FSR 2) so the noise averages out over time, or set
`denoise_passes` to 3 for a softer but steadier result. For a modeling or viewer app,
where the camera often stops, the defaults work as they are.

`reset_accumulation()` restarts the accumulation if something in the scene moves while
the camera doesn't. `debug_ao_only = true` shows the AO term on its own.

## How it compares

<!-- COMPARISON_IMAGES_AND_TABLE -->

Measured with `compare/compare.gd` (see below). Timings are GPU frame time from
`RenderingServer.viewport_get_measured_render_time_gpu`, averaged over 120 frames.

## Running the comparison yourself

```
godot --path . -s res://compare/compare.gd -- <scene> <views.json> <out_dir> [width] [height]
```

With no arguments it renders the demo room. It saves, for every view, the final image
and the AO term on its own for: no AO, Godot SSAO Medium and Ultra, XeGTAO High (settled
and single-frame, as seen while moving), Ultra and High at half resolution, plus `timings.json` with the GPU, driver and Godot version.
Run it windowed, not with `--headless`: it needs the GPU.

## Demo

Open the project and run it. Keys: **1** no AO, **2** Godot SSAO, **3** XeGTAO,
**V** AO only, **Q** quality, **H** half resolution. Right-drag to orbit, wheel to zoom.

## Credits

- Intel's [XeGTAO](https://github.com/GameTechDev/XeGTAO) (MIT), by Filip Strugar and
  Steve McCalla, which this is a port of.
- Jorge Jimenez, Xian-Chun Wu, Angelo Pesce and Adrian Jarabo, *Practical Real-Time
  Strategies for Accurate Indirect Occlusion*, SIGGRAPH 2016 course notes: the GTAO
  method and the multi-bounce approximation.
- Comparison scene: *Amazon Lumberyard Bistro*, Open Research Content Archive (ORCA),
  CC-BY 4.0. Not included in this repository.

## Licence

MIT. See [LICENSE](LICENSE), which also carries Intel's notice for the original XeGTAO.
