// Sampling noise only: each DiscAO variant against the average of many differently rotated runs of itself.
// node lab/noise.mjs '{"name":{...config}}' [size]
import { createRequire } from 'module'; import path from 'path'; import { fileURLToPath } from 'url';
const require = createRequire(import.meta.url); let pw; try { pw = require('playwright'); } catch { pw = require(process.env.PLAYWRIGHT || '/opt/node22/lib/node_modules/playwright'); }
const here = path.dirname(fileURLToPath(import.meta.url)), cfgs = JSON.parse(process.argv[2]), [w, h] = (process.argv[3] || '640x360').split('x').map(Number);
const b = await pw.chromium.launch({ args: ['--use-angle=swiftshader', '--enable-unsafe-swiftshader', '--ignore-gpu-blocklist'] }), page = await b.newPage(); page.on('pageerror', e => console.log(e.message)); await page.goto('file://' + path.join(here, 'eval.html'));
const r = await page.evaluate(([cfgs, w, h]) => { const lab = new Lab(document.getElementById('c')), out = {}; for (const [s, c] of [['room', 1], ['room', 2], ['cafe', 0], ['alley', 1], ['garden', 0]]) { lab.setScene(LAB_SCENES[s].prims); lab.gbuffer(lab.camera(LAB_SCENES[s].cams[c], w, h)); const g = lab.read(lab.tex.get('g')), z0 = new Float32Array(w * h);
  for (const k in cfgs) { const cfg = { radius: .85, ...cfgs[k] }, sum = new Float32Array(w * h), N = 48; const a = lab.copyR(lab.run(cfg)); for (let i = 1; i <= N; i++) { const q = lab.copyR(lab.run({ ...cfg, second: 0, phase: i })); for (let j = 0; j < sum.length; j++) sum[j] += q[j] / N; }
    const m = LAB_METRICS.error(a, sum, g, w, h); (out[k] = out[k] || []).push([m.grain * 1000, m.blotch * 1000]); } } return out; }, [cfgs, w, h]);
await b.close(); for (const k in r) console.log(k.padEnd(18), 'grain/blotch', r[k].map(v => v.map(x => x.toFixed(1)).join('/').padStart(9)).join(' '), '  mean', [0, 1].map(i => (r[k].reduce((a, v) => a + v[i], 0) / r[k].length).toFixed(2)).join(' / '));
