// WebGL2 lab: runs every AO method on the same ray-traced G-buffer and measures it against ray-traced truth.
(function () {
const VS = `#version 300 es
void main(){ gl_Position=vec4(gl_VertexID==1?3.:-1.,gl_VertexID==2?3.:-1.,0,1); }`;
const ES = `#version 300 es
precision highp float; precision highp int; precision highp sampler2D; precision highp usampler2D; precision highp usampler3D;
`;
const BITS = `int bitCount(uint v){ v=v-((v>>1)&0x55555555u); v=(v&0x33333333u)+((v>>2)&0x33333333u); return int((((v+(v>>4))&0x0F0F0F0Fu)*0x01010101u)>>24); }
`;
const GA = Math.PI * (3 - Math.sqrt(5));

class Lab {
  constructor(canvas) {
    const gl = this.gl = canvas.getContext('webgl2', { antialias: false, preserveDrawingBuffer: true });
    if (!gl || !gl.getExtension('EXT_color_buffer_float')) throw Error('WebGL2 with float render targets is needed');
    this.canvas = canvas; this.progs = new Map(); this.tex = new Map(); this.fbo = gl.createFramebuffer(); gl.bindVertexArray(gl.createVertexArray());
    this.lut32 = this.makeTable(32, gl.R32UI, gl.RED_INTEGER, gl.UNSIGNED_INT, Uint32Array);
    this.lut16 = this.makeTable(16, gl.R16UI, gl.RED_INTEGER, gl.UNSIGNED_SHORT, Uint16Array);
  }
  // CORTAO's occluder table: which rays a disc in a given direction and of a given size blocks.
  makeTable(rays, ifmt, fmt, type, Arr) {
    const gl = this.gl, D = 24, R = 16, out = new Arr(D * D * R), dirs = [];
    for (let i = 0; i < rays; i++) { const r = Math.sqrt((i + .5) / rays), a = i * GA; dirs.push([Math.cos(a) * r, Math.sin(a) * r, Math.sqrt(1 - r * r)]); }
    for (let k = 0; k < R; k++) { const rad = Math.SQRT2 * (k + .5) / R, lim = 1 - rad * rad * .5, best = dirs.map(() => [0, -1]);
      for (let y = 0; y < D; y++) for (let x = 0; x < D; x++) { const ex = (x + .5) / D * 2 - 1, ey = (y + .5) / D * 2 - 1, z = Math.max(1 - ex * ex - ey * ey, 0), m = 2 * Math.sqrt(z), d = [ex * m, ey * m, 2 * z - 1]; let b = 0;
        const at = k * D * D + y * D + x; if (d[2] !== -1) dirs.forEach((q, i) => { const c = q[0] * d[0] + q[1] * d[1] + q[2] * d[2]; if (c > best[i][1]) best[i] = [at, c]; if (c > lim) b |= 1 << i; }); out[at] = b >>> 0; }
      best.forEach((b, i) => { out[b[0]] = (out[b[0]] | (1 << i)) >>> 0; }); }
    const t = gl.createTexture(); gl.bindTexture(gl.TEXTURE_3D, t); gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1); gl.texImage3D(gl.TEXTURE_3D, 0, ifmt, D, D, R, 0, fmt, type, out);
    for (const p of [gl.TEXTURE_MIN_FILTER, gl.TEXTURE_MAG_FILTER]) gl.texParameteri(gl.TEXTURE_3D, p, gl.NEAREST);
    for (const p of [gl.TEXTURE_WRAP_S, gl.TEXTURE_WRAP_T, gl.TEXTURE_WRAP_R]) gl.texParameteri(gl.TEXTURE_3D, p, gl.CLAMP_TO_EDGE);
    t.is3D = true; return t;
  }
  prog(src) {
    let p = this.progs.get(src); if (p) return p; const gl = this.gl; p = gl.createProgram();
    for (const [t, s] of [[gl.VERTEX_SHADER, VS], [gl.FRAGMENT_SHADER, ES + src]]) { const sh = gl.createShader(t); gl.shaderSource(sh, s); gl.compileShader(sh);
      if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) { const log = gl.getShaderInfoLog(sh), n = +(/ERROR: \d+:(\d+)/.exec(log) || [])[1]; throw Error(log + '\n' + s.split('\n').slice(Math.max(0, n - 3), n + 2).join('\n')); } gl.attachShader(p, sh); }
    gl.linkProgram(p); if (!gl.getProgramParameter(p, gl.LINK_STATUS)) throw Error(gl.getProgramInfoLog(p)); p.loc = {}; this.progs.set(src, p); return p;
  }
  target(name, w, h, fmt, levels = 1) {
    const gl = this.gl; let t = this.tex.get(name); if (t && t.w === w && t.h === h && t.fmt === fmt && t.levels === levels) return t; if (t) gl.deleteTexture(t);
    t = gl.createTexture(); Object.assign(t, { w, h, fmt, levels }); gl.bindTexture(gl.TEXTURE_2D, t); gl.texStorage2D(gl.TEXTURE_2D, levels, gl[fmt], w, h);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST_MIPMAP_NEAREST); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE); this.tex.set(name, t); return t;
  }
  // draw a full-screen pass. outs: [texture | [texture, level]]; uniforms by name; ubo: {block: ArrayBuffer}
  pass(src, outs, uni = {}, ubo = {}, opt = {}) {
    const gl = this.gl, p = this.prog(src); gl.useProgram(p); let w, h;
    if (outs) { gl.bindFramebuffer(gl.FRAMEBUFFER, this.fbo); for (let i = 0; i < 4; i++) { const o = outs[i], t = Array.isArray(o) ? o[0] : o, l = Array.isArray(o) ? o[1] : 0; gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0 + i, gl.TEXTURE_2D, t || null, l); if (i === 0) { w = Math.max(1, t.w >> l); h = Math.max(1, t.h >> l); } }
      gl.drawBuffers(outs.map((_, i) => gl.COLOR_ATTACHMENT0 + i)); } else { gl.bindFramebuffer(gl.FRAMEBUFFER, null); w = this.canvas.width; h = this.canvas.height; }
    gl.viewport(0, 0, w, h); let unit = 0;
    for (const k in uni) { const v = uni[k]; let l = p.loc[k]; if (l === undefined) l = p.loc[k] = gl.getUniformLocation(p, k); if (l === null) continue;
      if (v instanceof WebGLTexture) { gl.activeTexture(gl.TEXTURE0 + unit); const T = v.is3D ? gl.TEXTURE_3D : gl.TEXTURE_2D; gl.bindTexture(T, v);
          if (!v.is3D) { gl.texParameteri(T, gl.TEXTURE_BASE_LEVEL, 0); gl.texParameteri(T, gl.TEXTURE_MAX_LEVEL, opt.maxLevel !== undefined && v.levels > 1 ? opt.maxLevel : v.levels - 1); } gl.uniform1i(l, unit++); }
      else if (typeof v === 'number') gl.uniform1f(l, v); else if (v.i !== undefined) gl.uniform1i(l, v.i); else if (v.u !== undefined) gl.uniform1ui(l, v.u); else if (v.length === 9) gl.uniformMatrix3fv(l, false, v); else gl['uniform' + v.length + 'fv'](l, v); }
    let bp = 0; for (const k in ubo) { const idx = gl.getUniformBlockIndex(p, k); if (idx === gl.INVALID_INDEX) throw Error('no block ' + k); this.ubos = this.ubos || {}; const b = this.ubos[k] = this.ubos[k] || gl.createBuffer(); gl.bindBuffer(gl.UNIFORM_BUFFER, b); gl.bufferData(gl.UNIFORM_BUFFER, ubo[k], gl.DYNAMIC_DRAW); gl.uniformBlockBinding(p, idx, bp); gl.bindBufferBase(gl.UNIFORM_BUFFER, bp++, b); }
    if (opt.blend) { gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE); } gl.drawArrays(gl.TRIANGLES, 0, 3); if (opt.blend) gl.disable(gl.BLEND);
  }
  read(t, ch = 4) { const gl = this.gl; gl.bindFramebuffer(gl.FRAMEBUFFER, this.fbo); for (let i = 0; i < 4; i++) gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0 + i, gl.TEXTURE_2D, i ? null : t, 0); gl.readBuffer(gl.COLOR_ATTACHMENT0); const a = new Float32Array(t.w * t.h * 4); gl.readPixels(0, 0, t.w, t.h, gl.RGBA, gl.FLOAT, a); return a; }
  copyR(t) { const o = this.target('_copy', t.w, t.h, 'RGBA32F'); this.pass(`uniform sampler2D u; layout(location=0) out vec4 o; void main(){ o=texelFetch(u,ivec2(gl_FragCoord.xy),0); }`, [o], { u: t }); const a = this.read(o), r = new Float32Array(t.w * t.h); for (let i = 0; i < r.length; i++) r[i] = a[i * 4]; return r; }

  setScene(prims) {
    const gl = this.gl, d = new Float32Array(prims.length * 20), D = Math.PI / 180;
    prims.forEach((p, i) => { const [rx, ry, rz] = p.slice(7).map(v => v * D), [cx, sx, cy, sy, cz, sz] = [Math.cos(rx), Math.sin(rx), Math.cos(ry), Math.sin(ry), Math.cos(rz), Math.sin(rz)];
      const m = [[cy * cz + sy * sx * sz, cx * sz, -sy * cz + cy * sx * sz], [-cy * sz + sy * sx * cz, cx * cz, sy * sz + cy * sx * cz], [sy * cx, -sx, cy * cx]]; // columns of Ry*Rx*Rz
      d.set([p[0], p[1], p[2], p[3], p[4], p[5], p[6], 0, ...m[0], 0, ...m[1], 0, ...m[2], 0], i * 20); });
    if (this.prims) gl.deleteTexture(this.prims); const t = this.prims = gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D, t); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA32F, 5, prims.length, 0, gl.RGBA, gl.FLOAT, d);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.NEAREST); t.levels = 1; this.primCount = prims.length;
  }
  camera(c, w, h) {
    const sub = (a, b) => a.map((v, i) => v - b[i]), nrm = a => { const l = Math.hypot(...a); return a.map(v => v / l); }, crs = (a, b) => [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]];
    const z = nrm(sub(c.p, c.t)), x = nrm(crs([0, 1, 0], z)), y = crs(z, x), ty = Math.tan(c.f * Math.PI / 360), tx = ty * w / h;
    return { pos: c.p, x, y, z, rot: new Float32Array([...x, ...y, ...z]), tx, ty, w, h, unproj: [2 * tx, -2 * ty, -tx, ty] }; // uv origin is the top-left corner, as in Godot
  }
  tr(cam) { return { uPrims: this.prims, uPrimCount: { i: this.primCount }, uCamRot: cam.rot, uCamPos: cam.pos, uUnproj: cam.unproj, uRes: [cam.w, cam.h] }; }
  gbuffer(cam) { const T = LAB_TRACER, g = this.target('g', cam.w, cam.h, 'RGBA32F'); this.pass(T.COMMON + T.GBUFFER, [g], this.tr(cam)); this.cam = cam; return g; }
  truth(radius, rays = 512, soft = 1) { const T = LAB_TRACER, cam = this.cam, a = this.target('truth', cam.w, cam.h, 'RGBA32F'), per = 32, gl = this.gl; gl.bindFramebuffer(gl.FRAMEBUFFER, this.fbo); gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, a, 0); gl.drawBuffers([gl.COLOR_ATTACHMENT0]); gl.clearColor(0, 0, 0, 0); gl.clear(gl.COLOR_BUFFER_BIT);
    gl.getExtension('EXT_float_blend'); const n = Math.ceil(rays / per); for (let i = 0; i < n; i++) { this.pass(T.COMMON + T.TRUTH, [a], { ...this.tr(cam), uG: this.tex.get('g'), uRadius: radius, uSoft: soft, uRays: { i: per }, uSeed: { i } }, {}, { blend: true }); gl.finish(); }
    const d = this.read(a), r = new Float32Array(cam.w * cam.h); for (let i = 0; i < r.length; i++) r[i] = d[i * 4] / n; return r; }

  // ---------------------------------------------------------------- XeGTAO (this repository's port)
  xegtao(o) {
    const S = LAB_SRC, g = this.tex.get('g'), cam = this.cam, { w, h } = cam, q = [[1, 2], [2, 2], [3, 4], [9, 3]][o.quality ?? 2], far = 2000, pxs = h / 1080;
    const st = o.state || {}, prev = st.prev, f = new Float32Array(84), mv = (a, i) => f.set(a, i * 4), cap = o.accum || 0;
    mv([w, h, 1 / w, 1 / h], 0); mv([1, 1, .05, far], 1); mv(cam.unproj, 2); mv([cam.unproj[0] / w, cam.unproj[1] / h, 0, (o.frame || 0) % 64], 3);
    mv([o.radius, .615, 1.457, o.power ?? 2], 4); mv([1.2, 2, .12, 3.3], 5); mv([(o.minPx ?? 48) * pxs, 32, 1, 0], 6); mv([q[0], q[1], 1, 0], 7); mv([0, 0, 0, 0], 8); mv([(o.maxPx ?? 144) * pxs, prev ? 1 : 0, cap > 1 ? 1 : 0, Math.max(1, cap)], 9); mv([w, h, 0, 0], 10);
    if (prev) { const same = prev.pos.every((v, i) => v === cam.pos[i]) && prev.z.every((v, i) => v === cam.z[i]); mv([same ? 1 : 0, .02, 1, 1], 11); const dot = (a, b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2], d = cam.pos.map((v, i) => v - prev.pos[i]);
      const cur = [cam.x, cam.y, cam.z], pa = [prev.x, prev.y, prev.z]; for (let c = 0; c < 3; c++) mv([dot(pa[0], cur[c]), dot(pa[1], cur[c]), dot(pa[2], cur[c]), 0], 12 + c); mv([dot(pa[0], d), dot(pa[1], d), dot(pa[2], d), 1], 15);
      mv([1 / prev.tx, 0, 0, 0], 16); mv([0, 1 / prev.ty, 0, 0], 17); mv([0, 0, 0, -1], 18); mv([0, 0, .1, 0], 19); }
    mv([0, 8, .08, 1], 20); const ubo = { GTAOConsts: f };
    const dep = this.target('xe_d', w, h, 'R32F', 5); this.pass(`uniform sampler2D g; uniform float far; layout(location=0) out vec4 o; void main(){ float z=texelFetch(g,ivec2(gl_FragCoord.xy),0).w; o=vec4(z>0.?z:far*2.,0,0,1); }`, [dep], { g, far });
    for (let m = 1; m < 5; m++) this.pass(S.xe_mip, [[dep, m]], { u_src: dep, u_lod: { i: m - 1 } }, ubo, { maxLevel: m - 1 });
    const nt = this.target('xe_n', w, h, 'RGBA32F'); this.pass(`uniform sampler2D g; layout(location=0) out vec4 o; void main(){ vec4 a=texelFetch(g,ivec2(gl_FragCoord.xy),0); o=vec4(a.xyz*.5+.5,0); }`, [nt], { g });
    let a = this.target('xe_a', w, h, 'RGBA8'), b = this.target('xe_b', w, h, 'RGBA8'); const e = this.target('xe_e', w, h, 'RGBA8');
    this.pass(S.xe_main, [a, e], { u_working_depth: dep, u_normal_roughness: nt }, ubo); const dp = o.denoise ?? 2;
    for (let i = 0; i < dp; i++) { this.pass(S.xe_denoise, [b], { u_source_ao: a, u_source_edges: e, u_final: { i: i === dp - 1 ? 1 : 0 } }, ubo);[a, b] = [b, a]; }
    if (cap <= 1) return a; const id = st.flip = 1 - (st.flip || 0), hs = [this.target('xe_h0', w, h, 'RGBA32F'), this.target('xe_h1', w, h, 'RGBA32F')];
    this.pass(S.xe_accum, [hs[id]], { u_working_depth: dep, u_final_ao: a, u_history_in: hs[1 - id], u_velocity: e }, ubo); st.prev = cam; return hs[id];
  }
  // ---------------------------------------------------------------- packed depth + normal pyramid (CORTAO / DiscAO)
  packed(name, common, ubo, w, h, levels, step = 1) {
    const t = this.target(name, w, h, 'R32UI', levels), g = this.tex.get('g');
    this.pass(common + `uniform sampler2D g; layout(location=0) out uvec4 o; void main(){ vec4 a=texelFetch(g,ivec2(gl_FragCoord.xy)*${step},0); o=uvec4(a.w>0.?DAO_PACK(a.w,a.xyz):0u,0,0,0); }`, [t], { g }, ubo);
    for (let m = 1; m < levels; m++) this.pass(`uniform usampler2D s; uniform int l; layout(location=0) out uvec4 o; void main(){ ivec2 c=ivec2(gl_FragCoord.xy); o=texelFetch(s,min(c*2+(c.yx&1),textureSize(s,l)-1),l); }`, [[t, m]], { s: t, l: { i: m - 1 } }, {}, { maxLevel: m - 1 });
    return t;
  }
  // ---------------------------------------------------------------- CORTAO reference
  cortao(o) {
    const S = LAB_SRC, cam = this.cam, { w, h } = cam, N = o.samples || 16, seed = (o.seed ?? 12345) >>> 0, W = `uniform uint uSeed; uniform float uR; uniform vec4 uUn; uniform float uTx;\n`;
    const pre = `uniform usampler2D pk; uniform usampler3D lut; uniform sampler2D nrm; layout(location=0) out vec4 o;\n`;
    const packed = this.packed('co_p', S.co_prepass.replace(/void cortao_prepass[\s\S]*$/, '') + 'float cortao_loadDepth(ivec2 p){return 0.;} vec3 cortao_loadNormal(ivec2 p){return vec3(0);} void cortao_writePackedData(ivec2 a,int b,uint c){}\nuniform uint uS;\n#define DAO_PACK(z,n) ((floatBitsToUint(z)&~1023u)|(cortao_encodeNormal(n,vec2(cortao_unpack16(cortao_hash(cortao_seed(uvec2(gl_FragCoord.xy))+uS)))/65535.)&1023u))\n', {}, w, h, 6);
    const mc = cam.ty * .2 * 2, mainSrc = `#define CORTAO_SAMPLE_COUNT ${N}\n#define CORTAO_RAY_COUNT 32\n` + BITS + S.co_main + pre + W + `
      uint cortao_samplePackedData(vec2 t,float m){ if(any(lessThan(t,vec2(0)))||any(greaterThanEqual(t,vec2(1))))return 0u; return textureLod(pk,t,m).r; }
      vec3 cortao_loadNormal(ivec2 p){ return texelFetch(nrm,p,0).xyz; } uint cortao_sampleOccluderLookupTable(vec3 t){ return textureLod(lut,t,0.).r; }
      void cortao_writeResult(ivec2 p,float a,vec3 b,mat3 c,uint r){ o=vec4(a,0,0,1); }
      void main(){ o=vec4(1); CORTAOMainPassParameters P; P.packedResolution=${w | (h << 16)}u; P.randomSeed=uSeed; P.normalBias=uTx/${w}.*1.41421356; P.radius=uR; P.unprojectParams=uUn;
        P.projectionParams=vec4(1./uUn.x,1./uUn.y,uUn.z/uUn.x,uUn.w/uUn.y); P.maxApparentCircleRadiusCoefficient=${(mc / Math.hypot(mc, 1)).toFixed(6)}; P.mipBias=${(Math.log2(h * .5 / cam.ty) - 4).toFixed(6)}; P.inverseMaxSlopeCompensation=.25; P.backfaceThreshold=.5; P.backfaceBoost=0.;
        cortao_mainPass(uvec2(gl_FragCoord.xy),P); }`;
    const a = this.target('co_a', w, h, 'RGBA8'), b = this.target('co_b', w, h, 'RGBA8');
    this.pass(mainSrc, [a], { pk: packed, lut: this.lut32, nrm: this.tex.get('g'), uSeed: { u: seed }, uR: o.radius, uUn: cam.unproj, uTx: cam.tx }); if (!o.filter) return a;
    this.pass(`#define CORTAO_LARGE_FILTER ${o.filter > 1 ? 1 : 0}\n#define CORTAO_FILTER_SYMMETRY 1\n` + S.co_filter + `uniform usampler2D pk; uniform sampler2D ao; layout(location=0) out vec4 o;
      #define G(T,c) ivec2 p=ivec2(floor(t*vec2(${w},${h})-.5+1e-3))+f; ivec2 m=ivec2(${w},${h})-1; return c(texelFetch(T,clamp(p+ivec2(0,1),ivec2(0),m),0).r,texelFetch(T,clamp(p+1,ivec2(0),m),0).r,texelFetch(T,clamp(p+ivec2(1,0),ivec2(0),m),0).r,texelFetch(T,clamp(p,ivec2(0),m),0).r);
      uvec4 cortao_gatherPackedData(vec2 t,ivec2 f){ G(pk,uvec4) } vec4 cortao_gatherSSAO(vec2 t,ivec2 f){ G(ao,vec4) }
      void cortao_writeFilterOutput(ivec2 p,float s){ if(p==ivec2(gl_FragCoord.xy))o=vec4(s,0,0,1); }
      void main(){ o=vec4(1); CORTAOFilterPassParameters P; P.packedResolution=${w | (h << 16)}u; P.depthSensitivity=512.; P.normalSensitivity=128.; cortao_filterPass(uvec2(gl_FragCoord.xy)>>1u,P); }`, [b], { pk: packed, ao: a }); return b;
  }
  // ---------------------------------------------------------------- DiscAO
  daoParams(o, w, h, step) {
    const cam = this.cam, f = new Float32Array(4 * (8 + 4 + 16 + 512)), u = new Uint32Array(f.buffer), mv = (a, i) => f.set(a, i * 4), N = o.samples ?? 12; const c = DISC_AO.defaults(o);
    mv([w, h, 1 / w, 1 / h], 0); mv([cam.w, cam.h, step, 0], 1); mv(cam.unproj, 2); mv([1, 0, 0, 0], 3); const mc = cam.ty * c.maxScreen * 2; mv([o.radius, mc / Math.hypot(mc, 1), cam.tx / w * c.bias, c.fade], 4);
    mv([c.mipBias, 1 / c.maxSlope, c.backface, c.size * (12 / N) ** .28], 5); mv([c.tol, c.reachPx, c.thickness, 0], 6); mv([1, c.power, 0, 0], 7);
    u.set(DISC_AO.fadeMasks(), 32); f.set(DISC_AO.turns(o), 48); f.set(DISC_AO.discs(N, c), 112); return f;
  }
  disc(o) {
    const S = LAB_SRC, cam = this.cam, step = o.half ? 2 : 1, w = Math.floor(cam.w / step), h = Math.floor(cam.h / step), N = o.samples ?? 12; const ubo = { DiscAOParams: this.daoParams(o, w, h, step) };
    const C = '#define DAO_UBO_LAYOUT std140\n' + BITS + S.CORE_PARAMS + S.CORE_COMMON + (o.defs || ''), g = this.tex.get('g');
    const pk = this.packed('da_p', C + '#define DAO_PACK dao_pack\n', ubo, w, h, 6, step), n = this.target('da_n', w, h, 'R32UI'), IN = `uniform usampler2D u_packed; uniform usampler2D u_noisy; uniform sampler2D u_g; layout(location=0) out uvec4 o;\n`;
    const main = (f, x = '') => `void main(){ ivec2 px=ivec2(gl_FragCoord.xy); vec4 g=texelFetch(u_g,px*${step},0); vec3 r=vec3(1); if(g.w>0.) r=${f}(px,g.w,g.xyz${x}); o=uvec4(dao_encode(dao_depth_key(g.w),r),0,0,0); }`;
    this.pass(C + `#define DAO_SAMPLES ${N}\n` + IN + `uniform usampler3D u_table;\n` + (o.vbao ? `#define VB_SLICES ${o.vbao[0]}\n#define VB_STEPS ${o.vbao[1]}\n` + LAB_VBAO : S.CORE_TRACE) + `vec3 trace3(ivec2 p,float z,vec3 n){ return vec3(dao_trace(p,z,n,n),1.); }\n` + main('trace3'), [n], { u_packed: pk, u_table: this.lut32, u_g: g, u_thick: o.thick ?? .1 }, ubo);
    let src = n; const passes = o.filter === 0 ? 0 : 1 + (o.second === 0 ? 0 : (o.steps = o.steps || [12, 5, 2]).length);
    for (let i = 0; i < passes; i++) { const t = this.target('da_r' + (i & 1), w, h, 'R32UI'); this.pass(C + IN + S.CORE_FILTER + (i ? main('dao_smooth', ',' + o.steps[i - 1]) : main('dao_filter')), [t], { u_noisy: src, u_g: g }, ubo); src = t; }
    const res = this.target('da_out', cam.w, cam.h, 'RGBA16F');
    this.pass(C + `uniform usampler2D u_ao; uniform sampler2D u_g; layout(location=0) out vec4 o;\n#define DAO_DEPTH_SAMPLES 1\nfloat dao_depth_at(ivec2 p,int i){ return texelFetch(u_g,p,0).w; }\n` + S.CORE_OUTPUT + `void main(){ o=vec4(dao_shape(dao_output(ivec2(gl_FragCoord.xy)))); }`, [res], { u_ao: src, u_g: g }, ubo); return res;
  }
  run(m) { return this[m.kind](m); }
}
window.DISC_AO = {
  defaults: o => ({ maxScreen: .4, bias: 1, fade: 1, mipBias: -4, maxSlope: 10, backface: .5, size: 1.3, thickness: .6, tol: 1.2, reachPx: .15, skew: 3, power: 1.3, ringMix: 11, angMix: 5, ...o }),
  // Rays get different reach: ray j stops counting at the (j-th of 32) step between fade start and radius.
  fadeMasks() { const order = []; for (let j = 0; j < 32; j++) { let r = 0; for (let b = 0; b < 5; b++) if (j & (1 << b)) r |= 16 >> b; order.push(r); } const m = []; for (let k = 0; k < 16; k++) { let v = 0; order.forEach((r, j) => { if ((r + .5) / 32 > (k + .5) / 16) v |= 1 << j; }); m.push(v >>> 0); } return m; },
  turns(o) { const a = []; for (let p = 0; p < 16; p++) { const t = ((p * 5 % 16 + .5) / 16) * 2 * Math.PI; a.push(Math.cos(t), Math.sin(t), 0, 0); } return a; },
  // 16 patterns of N samples: ring i of every pattern shares one annulus, inside which the 16 patterns form a rank-1 lattice (turn, radius).
  discs(N, c) { const a = new Float32Array(16 * 32 * 4), e = c.skew * .5; for (let p = 0; p < 16; p++) for (let i = 0; i < N; i++) { const i0 = (i / N) ** e, i1 = ((i + 1) / N) ** e, dith = ((p * 7 + i * (c.ringMix) + .5 * 1) % 16 + .0) / 16 + 1 / 64, ang = i * GA + ((p + i * (c.angMix)) % 16 + .5) / 16 * 2 * Math.PI, r = i0 + (i1 - i0) * dith; a.set([Math.cos(ang) * r, Math.sin(ang) * r, Math.sqrt(i1 * i1 - i0 * i0), Math.log2(i1)], (p * 32 + i) * 4); } return a; },
};
// ---------------------------------------------------------------- metrics
window.LAB_METRICS = {
  // rmse, bias, and grain: the part of the error a 7x7 mean does not explain, where the truth itself is smooth.
  error(ao, gt, g, w, h) { let n = 0, s = 0, b = 0, hf = 0, hn = 0; const N = w * h, e = new Float32Array(N); for (let i = 0; i < N; i++) if (g[i * 4 + 3] > 0) { e[i] = ao[i] - gt[i]; s += e[i] * e[i]; b += e[i]; n++; }
    for (let y = 3; y < h - 3; y++) for (let x = 3; x < w - 3; x++) { const i = y * w + x, z = g[i * 4 + 3]; if (!(z > 0)) continue; let m = 0, c = 0, lo = 9, hi = -9; for (let v = -3; v <= 3; v++) for (let u = -3; u <= 3; u++) { const j = i + v * w + u; if (g[j * 4 + 3] > 0 && g[i * 4] * g[j * 4] + g[i * 4 + 1] * g[j * 4 + 1] + g[i * 4 + 2] * g[j * 4 + 2] > .95 && Math.abs(g[j * 4 + 3] - z) < .05 * z) { m += e[j]; c++; lo = Math.min(lo, gt[j]); hi = Math.max(hi, gt[j]); } } if (c > 24 && hi - lo < .15) { const d = e[i] - m / c; hf += d * d; hn++; } }
    return { rmse: Math.sqrt(s / n), bias: b / n, grain: Math.sqrt(hf / Math.max(1, hn)), blotch: this.blotch(e, gt, g, w, h) }; },
  // blotch: patches 3 to 13 pixels wide that a denoiser leaves behind (5x5 mean minus 17x17 mean of the error on one flat surface).
  blotch(e, gt, g, w, h) { let s = 0, n = 0; for (let y = 8; y < h - 8; y += 2) for (let x = 8; x < w - 8; x += 2) { const i = y * w + x, z = g[i * 4 + 3]; if (!(z > 0)) continue; let a = 0, b = 0, ok = true, lo = 9, hi = -9; for (let v = -8; v <= 8 && ok; v += 1) for (let u = -8; u <= 8; u += 1) { const j = i + v * w + u; if (g[i * 4] * g[j * 4] + g[i * 4 + 1] * g[j * 4 + 1] + g[i * 4 + 2] * g[j * 4 + 2] < .98 || Math.abs(g[j * 4 + 3] - z) > .2 * z) { ok = false; break; } b += e[j]; lo = Math.min(lo, gt[j]); hi = Math.max(hi, gt[j]); if (u * u <= 4 && v * v <= 4) a += e[j]; } if (!ok || hi - lo > .3) continue; const d = a / 25 - b / 289; s += d * d; n++; } return Math.sqrt(s / Math.max(1, n)); },
  // shimmer: AO belongs to surfaces, so how much it changes at a surface point from one frame to the next.
  // Returns [sum of squares in flat areas, count, sum near edges, count].
  surface(e0, g0, c0, e1, g1, c1) { const { w, h } = c1; const S = [0, 0, 0, 0]; const dot = (a, b) => a[0] * b[0] + a[1] * b[1] + a[2] * b[2]; for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) { const i = y * w + x, z = g1[i * 4 + 3]; if (!(z > 0)) continue; const vx = ((x + .5) / w * c1.unproj[0] + c1.unproj[2]) * z, vy = ((y + .5) / h * c1.unproj[1] + c1.unproj[3]) * z; const p = [0, 1, 2].map(k => c1.pos[k] + c1.x[k] * vx + c1.y[k] * vy - c1.z[k] * z - c0.pos[k]); const pz = -dot(p, c0.z); if (pz <= 0) continue;
      const fx = (dot(p, c0.x) / pz - c0.unproj[2]) / c0.unproj[0] * w - .5, fy = (dot(p, c0.y) / pz - c0.unproj[3]) / c0.unproj[1] * h - .5, X = Math.floor(fx), Y = Math.floor(fy); if (X < 0 || Y < 0 || X >= w - 1 || Y >= h - 1) continue; const a = fx - X, b = fy - Y; let q = 0, ok = true; for (const [u, v, k] of [[0, 0, (1 - a) * (1 - b)], [1, 0, a * (1 - b)], [0, 1, (1 - a) * b], [1, 1, a * b]]) { const j = (Y + v) * w + X + u; if (Math.abs(g0[j * 4 + 3] - pz) > .01 * pz) { ok = false; break; } q += k * e0[j]; } if (!ok) continue; const d = e1[i] - q; let edge = 0; for (const [u, v] of [[-4, 0], [4, 0], [0, -4], [0, 4], [-2, -2], [2, 2], [-2, 2], [2, -2]]) { const X2 = x + u, Y2 = y + v; if (X2 < 0 || Y2 < 0 || X2 >= w || Y2 >= h) continue; const j = (Y2 * w + X2) * 4; if (Math.abs(1 / g1[j + 3] - 1 / z) * z > .03 || g1[j] * g1[i * 4] + g1[j + 1] * g1[i * 4 + 1] + g1[j + 2] * g1[i * 4 + 2] < .9) edge = 2; } S[edge] += d * d; S[edge + 1]++; } return S; },
};
// The camera move used for the shimmer test: a slow sideways and forward drift, about 1.5 pixels a frame.
window.moved = (c, f) => { const d = Math.hypot(...c.p.map((v, i) => v - c.t[i])), k = f * d * .0022; const dir = c.t.map((v, i) => (v - c.p[i]) / d), side = [-dir[2], 0, dir[0]]; const o = side.map((v, i) => v * k + dir[i] * k * .6); return { p: c.p.map((v, i) => v + o[i]), t: c.t.map((v, i) => v + o[i]), f: c.f }; };
window.Lab = Lab;
})();
