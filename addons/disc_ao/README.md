# DiscAO

Ambient occlusion for Godot 4.7 with MSAA. It needs no TAA. Every frame is good on its own, and a
short, bounded history keeps it calm while the camera moves. With `history_frames` = 0 it reads no
earlier frame, so it cannot ghost.

![XeGTAO High, DiscAO High and ray tracing](../../docs/images/disc_ao_lab.jpg)

## Install

Copy `addons/disc_ao/` into your project.

```gdscript
var compositor := Compositor.new()
compositor.compositor_effects = [DiscAOCompositorEffect.new()]
$WorldEnvironment.compositor = compositor
```

Or add it to **Compositor Effects** in the editor. Leave SSAO **off** in the `Environment`:
DiscAO uses Godot's SSAO slot, so on Forward+ it darkens ambient light only, comes before fog
and leaves transparent objects alone.

| Property | Default | What it does |
|---|---|---|
| `on_final_image` | false | Forward+: multiply the AO into the finished picture instead of ambient light only, as Mobile does. Shows on sunlit and emissive surfaces (baked light in `EMISSION`), but darkens fog and glow too. Normals come from depth |
| `quality` | High | 8, 10, 12 or 16 samples per pixel |
| `half_resolution` | false | Compute a quarter of the pixels |
| `radius` | 0.85 | Reach in metres |
| `intensity`, `power` | 1, 1.3 | The defaults are closest to ray tracing. Raise `power` for darker AO |
| `thickness` | 0.6 | Average length of solids behind what the camera sees, as a fraction of `radius`. Darkens the ground under balls and overhangs; 0 turns it off |
| `light_affect` | 0 | How much AO also darkens lamps and sun (1 is closer to the XeGTAO add-on's look) |
| `bounce_albedo` | 0 | Brightens corners between light surfaces |
| `fade` | 0 | Fades distant occluders out instead of stopping at the radius |
| `smoothing_passes` | 3 | Fewer is a little faster, but leaves soft clouds on open walls |
| `history_frames` | 8 | Average up to this many frames, following the camera. 0 uses this frame alone |
| `history_margin` | 0.03 | How far that average may lie outside this frame's AO around the pixel. Bounds trails |

## Results

This table is DiscAO without history (`history_frames` = 0). For the default see Foliage below.

960 × 540, 9 views, moving camera, compared with 1024 rays per pixel. Lower is better.

| | Error | Shimmer |
|---|---|---|
| **DiscAO High** | **74.2** | **6.2** |
| DiscAO High, half resolution | 75.9 | 9.2 |
| DiscAO Ultra | 73.5 | 6.0 |
| XeGTAO High, 8 frames averaged | 136.7 | 3.1 |
| XeGTAO High, single frame | 137.4 | 11.5 |
| XeGTAO High, 8 frames, pixel limits lifted | 98.2 | 4.6 |
| GT-VBAO, 3 slices × 8 steps × 2 sides | 83.4 | 5.1 |
| CORTAO, 16 samples, own filter, no TAA | 102.7 | 46.0 |

Error is the root-mean-square difference from ray tracing × 1000. Shimmer is how much the AO of
a surface point changes between frames, also × 1000. GT-VBAO here is my own version, run
through DiscAO's tile and filter. CORTAO is designed for TAA, so this is not its best case.

- DiscAO High beats XeGTAO as shipped in all nine views, in the lab and inside Godot.
- It also beats XeGTAO with its pixel limits lifted (slower, not the default) in all nine.
- My GT-VBAO wins two views, room 1 and, barely, alley 1.
- Ultra is barely better than High. Extra samples do not find what is hidden.
- **Without its own history it shimmers more in motion than XeGTAO with history.** Averaging old frames hides shimmer
  and is also what causes ghosting. Without history XeGTAO shimmers almost twice as much as DiscAO.
- Shadows under objects spread a bit wider than in ray tracing.

### Foliage

Thin two-sided leaves, moving camera, MSAA 4x, 960 × 540 inside Godot (`compare/foliage_flicker.gd`).
Bent normals point away from the plant instead of along the leaf, as is common for soft foliage shading.
Flicker is the mean change of a surface point per frame × 1000 inside triangles; jumps are points that
change by more than 0.1.

| Bent normals | Flicker | Jumps | Error |
|---|---|---|---|
| DiscAO before (shading normals taken as geometry) | 11.7 | 1.73% | 298 |
| DiscAO, `history_frames` = 0 | 5.7 | 0.26% | 183 |
| **DiscAO, default** | **1.5** | **0.14%** | **183** |
| DiscAO, default, half resolution | 2.8 | 0.35% | 183 |
| XeGTAO High | 3.1 | 0.62% | 305 |

**Cost.** Not measured on a real GPU yet. The numbers below are from before the history and the
geometric normals, which together added about a quarter to DiscAO High on a software renderer
(640 × 360, one view: 49 to 60 ms). On a software renderer (1280 × 720, three views, three
runs, `no_ao` subtracted):

| | AO cost | Error | Texture reads per pixel, about |
|---|---|---|---|
| XeGTAO High | 166 ms | 136.7 | 74 |
| **DiscAO High** | **160 ms** | **74.2** | 82, and up to 24 in a small lookup table |
| XeGTAO High, half resolution | 71 ms | not measured | |
| DiscAO High, half resolution | 65 ms | 75.9 | 36 |

This compares the amount of work, not GPU speed. DiscAO High reads more texture data than XeGTAO High, so a
GPU limited by memory could run it slower. If it does, use half resolution: it does well under half
the work of XeGTAO High, keeps almost all the quality, and shimmers a little more (9.2). To measure it on your GPU:

```
godot --path . -s res://compare/compare.gd -- res://demo/demo_room.tscn compare/views_demo.json compare/out/disc 1920 1080 no_ao,xegtao_high,disc_medium,disc_high,disc_high_2pass,disc_high_halfres
```

Subtract `no_ao` from the others in `compare/out/disc/timings.json`.

## How it works

1. **Samples are discs** (CORTAO). Every depth sample stands for a small disc of surface. A
   lookup table gives the bits of the 32 rays it blocks, so light passes behind thin things.
2. **Things are solid, but not endless.** The camera cannot see the underside of a ball on the
   floor, yet that is what darkens the floor. Where a surface is seen from behind, one more disc
   continues it away from the camera. Nobody knows how far, so each of the 32 rays draws its own
   depth from the distribution that light meets in a random mix of solids and gaps. See
   [the physics notes](../../docs/disc_ao_physics.md).
3. **16 interlocking patterns in a 4 × 4 tile**, turned differently in every tile.
4. **A 5 × 5 filter with half weights on the border.** Each of the 16 patterns weighs exactly
   the same, so on a surface the pattern cancels out instead of being blurred.
5. **Smoothing guided by occluder distance.** Three passes with taps 12, 5 and 2 pixels away. How
   far AO is averaged follows from how far away the occluders are, as in Ward's irradiance
   caching: far on an open wall, hardly at all in a crease or at a contact.
6. **Geometry from depth.** What lies above a surface, and which pixels share it, is decided by a
   normal rebuilt from depth. The shading normal only tilts the directions light is gathered from,
   by up to 25 degrees. Otherwise foliage and normal maps shade themselves and escape the filter.
7. **A bounded history.** Points are looked up where the camera saw them last frame and dropped if
   another surface was there. The average is held close to this frame's AO, and forgotten within a
   few frames where that limit is hit.
8. **MSAA edges.** An edge pixel gets the average AO of the surfaces its depth samples hit.

I haven't seen this combination elsewhere, but I can't rule it out.

![Contact shadows under spheres](../../docs/images/disc_ao_spheres.png)

## Tested, and not tested

Tested in Godot 4.7.1 on a software Vulkan driver (`compare/disc_ao_test.gd`): both renderers,
error against ray tracing, no ghosting (without history the first frame after a camera cut or an object jump is
identical to a settled one; with it, at most 0.001% of pixels are off by more than 0.05), orthographic cameras up to 3 km away, MSAA 4x edges, half
resolution, resizing, and switching to Godot's SSAO and back.

**Not tested:** real GPUs, the Bistro or any other textured scene, VR, MSAA 2x and 8x, and
several viewports at once.

Known limits:

- Like all screen-space AO, it misses occluders that are off screen or hidden.
- Two viewports that share one `Environment` in the same frame can disturb each other.
- Moving objects have no motion vectors before the opaque pass, so they rely on the history's limit
  alone and are a little noisier. Stereo views use no history.
- On Mobile the AO multiplies the final image, so it darkens direct light, fog and transparents.
- No Compatibility renderer.

## Sources

Code read or used:

- [CORTAO](https://github.com/theagentd/CORTAO), Daniel Isheden, MIT. The occluder model, table
  and depth packing come from here; see `LICENSE-CORTAO`.
- [cortao.js](https://github.com/nilo-technologies/cortao.js), Nilo Technologies, MIT. Earlier
  single-frame CORTAO with a 4 × 4 interleaved pattern.
- [cortao-ue](https://github.com/Ananta-Studio/cortao-ue), Ananta Studio. Unreal port.
- [XeGTAO](https://github.com/GameTechDev/XeGTAO), Intel, MIT.
- [three-gtvbao](https://github.com/norio/three-gtvbao), norio, MIT.
- [Godot](https://github.com/godotengine/godot), MIT. The Forward+ renderer.

Methods:

- Jimenez, Wu, Pesce, Jarabo, *Practical Real-Time Strategies for Accurate Indirect Occlusion*, 2016 (GTAO).
- Ward, Rubinstein, Clear, *A Ray Tracing Solution for Diffuse Interreflection*, 1988 (irradiance caching).
- Therrien, Levesque, Gilet, *Screen Space Indirect Lighting with Visibility Bitmask*, 2023 (VBAO).
- Jin, Ren, Zhang, Li, *Joint Sampling and Grouping Optimization for Blue-Noise Ambient Occlusion
  with Occlusion-Point Reuse* (arXiv 2612.36645). Only its abstract was available to me; nothing here is based on it.
