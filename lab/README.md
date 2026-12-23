# AO lab

Runs the shader code from the Godot add-ons in WebGL 2 and compares it with ray tracing.
Open `index.html` in a browser; it needs no server.

- `node lab/build.mjs <path to a CORTAO clone>` rebuilds `generated.js` after a shader change.
- `node lab/run.mjs --size 960x540 --rays 1024 --motion --images --out lab/out` measures every
  configuration in `configs.json` (needs Playwright). `results.js` is its `results.json`.
- `node lab/shimmer.mjs '{"a":{"kind":"disc"}}'` splits shimmer into flat areas and edges.

`room` and `cafe` were used to choose constants. `alley` and `garden` were kept for testing, but I
did see their scores while working, so they are not a strictly blind test. The contrast (`power`), and the fix
for shadows under spheres, were then chosen with all four scenes in view.

`generated.js` contains code from XeGTAO (Intel, MIT, `LICENSE-XEGTAO`) and CORTAO (Daniel
Isheden, MIT, `addons/disc_ao/LICENSE-CORTAO`).
