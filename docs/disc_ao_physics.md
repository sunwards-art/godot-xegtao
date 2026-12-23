# Physics behind DiscAO: what was tried, what worked

Each idea was tested against ray tracing. Error is the root-mean-square difference × 1000 at
960 × 540, lower is better.

## How far can a single image go?

Rays were traced that may only hit surfaces the camera sees. No method that uses only visible
surfaces can beat that.

| Mean over 9 views | Error |
|---|---|
| Perfect ray tracing of visible surfaces only | 92.5 |
| DiscAO before this work | 73.8 |
| Everything known except what is off screen | 38.1 |

DiscAO is already past the first limit because it assumes that things are solid. What is left has
to come from better guesses about hidden solids. More samples cannot provide it. Remapping the
result by its brightness, viewing angle or occluder distance did not help either on scenes it was
not fitted to.

## Adopted

**1. Solids end after a random length.** In a random mix of solids and gaps with exponentially
distributed chords (a Markovian mixture, Levermore and Pomraning), a path that is inside a solid is
still inside after a distance t with probability exp(−t / L), where L is the mean chord. Nobody
knows how deep an object is behind the surface the camera sees, so DiscAO gives each of its 32 rays
its own depth from that distribution. It is one AND with a bit mask that already existed. VBAO uses one
fixed thickness for all rays, and its authors leave a better one per sample as future work.

**2. Exact size of a disc.** A disc of radius ρ at distance d has an angular radius with cosine
1 / √(1 + ρ²/d²). The previous formula was the distant approximation, wrong at contacts, exactly
where AO matters most. The exact form is also simpler: pushing an occluder into its surface is now
a plain step of one radius.

**3. Solids bulge behind their outline.** What hides behind the edge of a ball is wider than the edge
itself, so the disc placed behind it covers three times the area. One such disc does the work of the
two used before, which saves a table lookup. The factor 3 was tuned, not derived.

**4. Contrast as hidden absorption.** AO^1.3 equals adding 30% to the optical depth −ln(AO), as if
hidden blockers were spread like the visible ones (Beer-Lambert). This is a reading of the constant,
not a derivation: 1.3 was fitted.

## Tested and rejected

| Idea | Result |
|---|---|
| Directions off screen are unknown, so average only the known ones | Much worse, 61 → 73: below the screen there is mostly open floor |
| Lambert's cosine for discs seen edge-on | Worse, 61 → 68: outlines belong to solids, not to flat discs |
| Chord through a ball, 2R cos θ, as thickness | No clear gain, 61.1 → 60.8 |
| Contrast that depends on viewing angle, brightness or distance | No gain on unseen scenes |

## Results of 1 to 3

Measured in the lab, still images, each version at its own best contrast.

| | Before | After |
|---|---|---|
| 5 views used for tuning | 67.6 | 67.2 |
| 4 views kept aside | 69.9 | 69.6 |
| Garden 1 (thin sticks) | 60.3 | 62.4 |
| Around the three test spheres | 87, 88, 61 | 77, 78, 61 |

The average barely moves. The gain is in the shape of the shadows under spheres, less shimmer and one
lookup less. A setting without step 3 scored better on average (65.5), but made contacts too light
(0.31 instead of 0.19 where ray tracing has 0.14), which is easy to see. The picture won over the number.

## Making room for it

The physics made DiscAO High about 4% slower than XeGTAO High on a software renderer. The first
table says more samples cannot find what is hidden, so High went from 16 samples to 12. Fewer discs leave
gaps between them, which made contacts lighter (0.32 instead of 0.29 in the darkest parts under spheres, where ray
tracing has 0.24). Making the discs larger as their number falls brings that back to 0.29 to 0.31. The power 0.28 in that
rule was fitted.

| 5 tuning views, contrast 1.3 | 16 samples (now Ultra) | 12 samples (now High) |
|---|---|---|
| Error, each at its best contrast | 67.2 | 67.4 |
| Darkest parts under three spheres (ray traced: 0.25, 0.24, 0.24) | 0.29, 0.27, 0.28 | 0.29, 0.29, 0.31 |
| Cost, and XeGTAO High in the same runs | 183 ms, 175 ms | 165 ms, 169 ms |

Smoothing with half the taps was cheaper too, but left visible mottling on walls, so it was dropped.

## Limits of this study


The relevant parts of the arXiv papers, the two GPU Gems chapters and the PBR book were read directly.
Sources on university and publisher sites were blocked from the machine this was made on and are known from
summaries only. No speed was measured on a real GPU. What the sources read directly say about the ideas above:

- Exponentially distributed chords are what the Markovian mixture papers assume, as step 1 does. Whether real scenes
  follow it is a guess.
- The VBAO authors use one constant thickness and call a better estimate per sample future work.
- The PBR book's Beer's law and optical thickness match the reading in step 4. Its cone around a sphere uses the
  sine ρ/d; a flat disc seen face on uses the tangent, as step 2 does.
- Jin et al. (December 2026) show that pixels sharing samples in regular blocks make errors that look like
  shading and survive denoising. DiscAO turns its pattern in every block, which addresses the same problem.

I found no earlier AO method that gives each ray a random
exponential thickness, but a search is not proof that there is none.

- Levermore, Pomraning et al., radiative transfer in binary Markovian mixtures; [d'Eon, attenuation law](https://arxiv.org/abs/1903.08783); [transit lengths in Markovian mixtures](https://arxiv.org/abs/2412.19359)
- [Variants of Cauchy's mean chord formula](https://arxiv.org/abs/1908.06608) (mean chord = 4V/S)
- [View factors in radiative heat transfer](https://en.wikipedia.org/wiki/View_factor); [form factor derivation](https://sibaku.github.io/computer-graphics/2017/04/08/derivation-view-factor-fully-visible.html)
- [Jin et al. 2026, blue-noise AO with occlusion-point reuse](https://arxiv.org/abs/2612.36645); [occlusion-point reuse](https://arxiv.org/abs/2607.23122)
- [Physically Based Rendering, 4th edition](https://github.com/mmp/pbr-book-website): spheres, transmittance
- [Therrien et al. 2023, visibility bitmask](https://arxiv.org/abs/2301.11376) (VBAO)
- [Vermeer, Stochastic-Depth Ambient Occlusion](https://repository.tudelft.nl/record/uuid:debacf53-0b53-49a8-a66f-fea9e561ddff): extra random depth layers, another answer to hidden geometry
- [Durand et al. 2005, frequency analysis of light transport](https://people.csail.mit.edu/fredo/PUBLI/Fourier/index.htm); [Egan et al. 2011, directional occlusion](https://dspace.mit.edu/handle/1721.1/73078); [Schwarzhaupt et al. 2012, irradiance caching](https://cs.dartmouth.edu/~wjarosz/publications/schwarzhaupt12practical.html): why smoothing may follow occluder distance
- [Arvo 1994, irradiance Jacobian](https://www.graphics.cornell.edu/pubs/1994/Arv94.pdf); [Bunnell, disc occluders](https://developer.nvidia.com/gpugems/gpugems2/part-ii-shading-lighting-and-shadows/chapter-14-dynamic-ambient-occlusion-and); [Hoberock and Jia](https://developer.nvidia.com/gpugems/gpugems3/part-ii-light-and-shadows/chapter-12-high-quality-ambient-occlusion)
- [Loos and Sloan, Volumetric Obscurance](https://faculty.digipen.edu/~gherron/references/References/AmbientOcclusion/p151-loos.pdf); [Langer and Bülthoff on diffuse light](https://pure.mpg.de/pubman/item/item_1793477_2/component/file_3010365/MPIK-TR-81.pdf); [Jimenez et al. 2016, GTAO](https://www.iryoku.com/downloads/Practical-Realtime-Strategies-for-Accurate-Indirect-Occlusion.pdf)
