// Test scenes as analytic primitives, shared by the WebGL lab and Godot (compare/lab_scene.gd
// reads lab/scenes.json, written by lab/run.mjs --export-scenes).
// prim: [type, cx,cy,cz, hx,hy,hz, rx,ry,rz]  type 0 box (half extents), 1 sphere (hx = radius),
// 2 cylinder along local Y (hx = radius, hy = half height). Rotation: Euler degrees, R = Ry*Rx*Rz (Godot YXZ).
(function (root) {
  const box = (c, s, r = [0, 0, 0]) => [0, ...c, s[0] / 2, s[1] / 2, s[2] / 2, ...r];
  const sph = (c, r) => [1, ...c, r, r, r, 0, 0, 0];
  const cyl = (c, r, h, rot = [0, 0, 0]) => [2, ...c, r, h / 2, r, ...rot];
  let seed = 1;
  const rnd = () => { seed = (seed * 16807) % 2147483647; return seed / 2147483647; };

  function room() { // the repository's demo room
    const p = [box([0, -.1, 0], [20, .2, 20]), box([0, 3, -6], [14, 6, .3]), box([-7, 3, 0], [.3, 6, 12])];
    for (let i = 0; i < 5; i++) p.push(box([-4 + i * 2.2, 2, -3], [.5, 4, .5]));
    for (let i = 0; i < 8; i++) p.push(box([3.5, .15 + i * .3, 1.5 - i * .35], [2, .3, .35]));
    p.push(sph([-3, .5, 2], .5), sph([-2.1, .4, 2.3], .4), sph([-2.6, .35, 2.9], .35), sph([-2.5, 1.2, 2.4], .4));
    p.push(box([0, .45, 3], [3, .9, 1.2]), box([0, 1, 3], [.2, .2, .2]));
    return p;
  }
  function cafe() { // thin furniture legs, railings, awning
    const p = [box([0, -.1, 0], [24, .2, 24]), box([0, 2.5, -4], [16, 5, .3]), box([0, 2.9, -2.9], [9, .08, 2.2], [18, 0, 0])];
    for (const [x, z, a] of [[-2.4, -1.2, 10], [.6, -1.6, 40], [2.9, -.2, -25], [-.9, .9, 65]]) {
      p.push(cyl([x, .74, z], .45, .04), cyl([x, .37, z], .035, .74), cyl([x, .02, z], .25, .04));
      for (const s of [-1, 1]) {
        const cx = x + s * .75 * Math.cos(a * Math.PI / 180), cz = z - s * .75 * Math.sin(a * Math.PI / 180);
        p.push(box([cx, .45, cz], [.4, .04, .4], [0, a, 0]));
        for (const [i, j] of [[-1, -1], [1, -1], [-1, 1], [1, 1]]) {
          const c = Math.cos(a * Math.PI / 180), n = Math.sin(a * Math.PI / 180), lx = i * .17, lz = j * .17;
          p.push(cyl([cx + c * lx + n * lz, .22, cz - n * lx + c * lz], .015, .45));
        }
        const o = s * .19, c = Math.cos(a * Math.PI / 180), n = Math.sin(a * Math.PI / 180);
        p.push(box([cx + c * o, .72, cz - n * o], [.03, .5, .4], [0, a, 0]));
      }
    }
    for (let i = 0; i < 22; i++) p.push(cyl([-4.2 + i * .4, .5, 2.4], .015, 1));
    p.push(box([0, 1.02, 2.4], [8.6, .05, .06]), box([0, .06, 2.4], [8.6, .04, .04]));
    p.push(box([-3.5, 1, -3.8], [1.1, 2, .12]), box([3.2, 1.7, -3.8], [1.8, 1.2, .15]), box([3.2, 1.06, -3.7], [2, .06, .3]));
    return p;
  }
  function alley() { // grazing walls, sloped roofs, pipes, crates
    const p = [box([0, -.1, 0], [10, .2, 40]), box([-2.4, 2.5, -4], [.4, 5, 24]), box([2.4, 2.5, -4], [.4, 5, 24]), box([0, 2, -14], [5, 4, .3])];
    for (let i = 0; i < 5; i++) {
      p.push(box([-2.1, 1.05, 3 - i * 3.6], [.25, 2.1, 1.1]), box([2.12, 2, 1.6 - i * 3.6], [.2, 1.1, .9]), box([2.05, 1.4, 1.6 - i * 3.6], [.4, .08, 1.1]));
      p.push(box([-1.75, 2.45, 3 - i * 3.6], [1.1, .07, 1.5], [0, 0, -22]));
    }
    p.push(cyl([2.08, 2.5, 3.2], .06, 5), cyl([2.08, 2.5, -3.9], .06, 5), cyl([-2.1, 3.3, -4], .07, 20, [90, 0, 0]));
    p.push(box([1.6, .3, 1.8], [.6, .6, .6], [0, 20, 0]), box([1.55, .8, 1.75], [.4, .4, .45], [0, -15, 0]), box([1.7, .25, .9], [.5, .5, .5], [0, 5, 0]),
      box([-1.6, .35, -.4], [.7, .7, .8], [0, 12, 0]), cyl([-1.55, .4, -2], .3, .8), cyl([-1.4, .3, -2.8], .3, .6), cyl([1.4, .3, -3], .3, .9, [90, 25, 0]));
    p.push(box([.2, .03, -1], [.8, .06, 1.2], [0, 30, 0]), sph([.3, .12, .9], .12), sph([.55, .08, 1.05], .08));
    return p;
  }
  function garden() { // blades and leaves: many depth discontinuities
    seed = 4242;
    const p = [box([0, -.1, 0], [24, .2, 24]), box([0, .9, -3], [9, 1.8, .4]), box([0, .25, -2.2], [9, .5, 1.2])];
    for (let i = 0; i < 60; i++) {
      const h = .35 + rnd() * .5, x = -1.9 + rnd() * 3.8, z = -.9 + rnd() * 1.8;
      p.push(box([x, h * .48, z], [.05, h, .012], [rnd() * 40 - 20, rnd() * 360, rnd() * 30 - 15]));
    }
    for (let i = 0; i < 22; i++) p.push(box([-2.6 + rnd() * 5, .6 + rnd() * .5, -2.3 + rnd() * .7], [.22, .012, .16], [rnd() * 70 - 35, rnd() * 360, rnd() * 50 - 25]));
    p.push(sph([1.9, .3, 1.1], .3), sph([-2.3, .22, .9], .22), sph([2.4, .16, .7], .16), cyl([-3, .4, -.6], .32, .8), cyl([3, .9, -.8], .13, 1.8));
    return p;
  }
  // cams: pos, target, vertical fov. "set": tune scenes were used to choose constants, test scenes were not.
  const S = {
    room: { set: 'tune', prims: room(), cams: [{ p: [8, 6.5, 10], t: [0, 1.5, 0], f: 60 }, { p: [-1, 1.2, 1], t: [-2.5, .6, -3.5], f: 60 }, { p: [-.5, 1.6, 4.8], t: [-2.5, .4, 2.4], f: 50 }] },
    cafe: { set: 'tune', prims: cafe(), cams: [{ p: [3.8, 1.7, 4.6], t: [-.4, .7, -1.6], f: 55 }, { p: [-2.6, 1.25, 1.6], t: [.4, .35, -1.6], f: 55 }] },
    alley: { set: 'test', prims: alley(), cams: [{ p: [.2, 1.6, 5.2], t: [-.1, 1, -4], f: 65 }, { p: [-.6, 1.1, 3.2], t: [1.5, .6, .2], f: 55 }] },
    garden: { set: 'test', prims: garden(), cams: [{ p: [.6, 1.5, 3.6], t: [0, .35, -.6], f: 55 }, { p: [2.6, .7, 2.4], t: [.2, .3, -.6], f: 50 }] },
  };
  root.LAB_SCENES = S;
  if (typeof module !== 'undefined') module.exports = S;
})(typeof window !== 'undefined' ? window : globalThis);
