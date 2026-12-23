// Turns the shader sources that ship in this repository (and CORTAO's reference headers) into
// lab/generated.js, so the page runs the real code. Usage: node lab/build.mjs [path/to/CORTAO]
import fs from 'fs'; import path from 'path'; import { fileURLToPath } from 'url';
const here = path.dirname(fileURLToPath(import.meta.url)), repo = path.join(here, '..');
const out = {};
const between = (s, a, b) => { const i = s.indexOf(a); if (i < 0) throw Error('missing ' + a); const j = s.indexOf(b, i + a.length); return s.slice(i + a.length, j); };
// --- XeGTAO port
const xe = fs.readFileSync(path.join(repo, 'addons/xegtao/xegtao_shaders.gd'), 'utf8');
const hdr = between(xe, 'const COMMON_HEADER: String = """', '"""').replace('#version 450', '').replace('layout(set = 0, binding = 0, std140)', 'layout(std140)');
const body = (from, to = '"""') => { const s = xe.slice(xe.indexOf(from)); return between(s, 'COMMON_HEADER + """', to); };
const es = s => s.replace(/layout\(local_size[^;]*;/g, '').replace(/layout\([^)]*\) uniform (sampler2D\w*) (\w+);/g, 'uniform $1 $2;').replace(/layout\([^)]*\) uniform writeonly image2D (\w+);/g, '')
  .replace(/ivec2\(gl_GlobalInvocationID\.xy\)/g, 'ivec2(gl_FragCoord.xy)');
out.xe_mip = hdr + 'uniform sampler2D u_src; uniform int u_lod; layout(location=0) out vec4 o;\n' + 'float XeGTAO_DepthMIPFilter' + between(xe, 'float XeGTAO_DepthMIPFilter', 'void store_mip0') +
  `void main(){ ivec2 c=ivec2(gl_FragCoord.xy)*2; ivec2 m=textureSize(u_src,u_lod)-1;
  #define T(x,y) texelFetch(u_src,min(c+ivec2(x,y),m),u_lod).r
  o=vec4(XeGTAO_DepthMIPFilter(T(0,0),T(1,0),T(0,1),T(1,1)),0,0,1); }`;
let main = xe.slice(xe.indexOf('static func build_main_pass_glsl')); main = main.slice(main.indexOf('""" + fmt_q', 0)); // skip the layout with formats
main = main.slice(main.indexOf('#define XE_HILBERT_WIDTH'), main.indexOf('\n"""\n\n'));
out.xe_main = hdr + 'uniform sampler2D u_working_depth; uniform sampler2D u_normal_roughness; layout(location=0) out vec4 o_ao; layout(location=1) out vec4 o_edges;\n' +
  es(main).replace(/imageStore\(u_out_ao, pix_coord, /g, 'o_ao = (').replace(/imageStore\(u_out_edges, pix_coord, /g, 'o_edges = (');
let den = xe.slice(xe.indexOf('static func build_denoise_glsl')); den = den.slice(den.indexOf('vec4 XeGTAO_UnpackEdges'), den.indexOf('\n"""\n\n'));
out.xe_denoise = hdr + 'uniform sampler2D u_source_ao; uniform sampler2D u_source_edges; uniform int u_final; layout(location=0) out vec4 o_ao;\n' +
  es(den).replace('* ivec2(2, 1)', '').replace('side < 2', 'side < 1').replace('u_push.final_apply', 'u_final').replace(/imageStore\(u_out_ao, pc, /g, 'o_ao = (');
let acc = body('const ACCUM_GLSL');
out.xe_accum = hdr + 'layout(location=0) out vec4 o_hist;\n' + es(acc).replace(/imageStore\(u_history_out, pix_coord, /g, 'o_hist = (');
// --- DiscAO
const da = fs.readFileSync(path.join(repo, 'addons/disc_ao/disc_ao_shaders.gd'), 'utf8');
for (const m of da.matchAll(/const (CORE_\w+): String = """([\s\S]*?)"""/g)) out[m[1]] = m[2];
// --- CORTAO
const cdir = process.argv[2] || path.join(here, 'third_party/cortao');
const inc = f => fs.readFileSync(path.join(cdir, 'src/shaders', f), 'utf8').replace('#include "CORTAOBase.h"', () => fs.readFileSync(path.join(cdir, 'src/shaders/CORTAOBase.h'), 'utf8'))
  .replace(/^\/\*?[^\n]*MIT License[\s\S]*?SOFTWARE\.\n/m, '');
const ctx = '#define fma(a,b,c) ((a)*(b)+(c))\n#define CORTAO_GLSL 1\n#define CORTAO_PERSPECTIVE_PROJECTION 1\n';
// GLSL ES 3.00 has no implicit int -> uint / float conversion; make them explicit, nothing else changes.
const fix = s => s.replace(/(params\.depthOffset|params\.normalErrorMul|cortao_half\(2\.0\)|weight\[i\])\.xxxx/g, 'cortao_half4($1)').replace('cortao_uint numBits = cortao_bitCount(rayBits)', 'int numBits = cortao_bitCount(rayBits)').replace(/cortao_ushort2\(bitsPerComponent, bitsPerComponent\*2\)/g, 'cortao_ushort2(bitsPerComponent, bitsPerComponent*2u)')
  .replace(/#define cortao_unpack16\(x\) cortao_ushort2\(x & 0xFFFFu, x >> 16u\)/g, '#define cortao_unpack16(x) uvec2((x) & 0xFFFFu, (x) >> 16u)')
  .replace(/cortao_ushort bits = cortao_ushort\((16|32)\)/g, 'int bits = $1').replace(/cortao_uint\(CORTAO_PACKED_NORMAL_BITS/g, 'cortao_uint(CORTAO_PACKED_NORMAL_BITS')
  .replace(/cortao_short2\(bits - cortao_ushort2\(bitsPerComponent, bitsPerComponent\*2u\)\)/g, 'ivec2(bits - int(bitsPerComponent), bits - 2 * int(bitsPerComponent))')
  .replace(/cortao_short2\(bits - bitsPerComponent, bits - bitsPerComponent\)/g, 'ivec2(bits - int(bitsPerComponent))')
  .replace(/i < CORTAO_SAMPLE_COUNT/g, 'i < uint(CORTAO_SAMPLE_COUNT)').replace(/cortao_uint i = 0; i < CORTAO_RAY_COUNT; i\+\+/g, 'cortao_uint i = 0u; i < uint(CORTAO_RAY_COUNT); i++')
  .replace(/cortao_half4x4\(\s*0, 0/g, m => m).replace(/cortao_uint sampleCount = (\d)/g, 'cortao_uint sampleCount = $1u').replace(/cortao_int2\(cortao_short2/g, 'cortao_int2(cortao_short2');
if (fs.existsSync(cdir)) { out.co_main = ctx + '#define CORTAO_OCCLUDER_LOOKUP_TABLE 1\n' + fix(inc('CORTAOMainPass.h')); out.co_filter = ctx + fix(inc('CORTAOFilterPass.h')); out.co_prepass = ctx + fix(inc('CORTAOPrepass.h')); }
fs.writeFileSync(path.join(here, 'generated.js'), '// Generated by lab/build.mjs from the shader sources. Do not edit.\nwindow.LAB_SRC = ' + JSON.stringify(out, null, 1) + ';\n');
console.log(Object.entries(out).map(([k, v]) => k + ':' + v.length).join(' '));
