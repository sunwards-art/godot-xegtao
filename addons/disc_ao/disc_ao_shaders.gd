@tool
class_name DiscAOShaders
extends RefCounted

## GLSL for DiscAO. The CORE_* strings hold the algorithm and compile both as GLSL 450
## (Godot compute) and GLSL ES 3.00 (the WebGL test page in lab/), so what is measured
## there is what runs here. Occluder model: CORTAO, (c) 2026 Daniel Isheden, MIT,
## see LICENSE-CORTAO. The rest: (c) 2026 Sunwards, MIT.

## std140 size: 8 vec4, 4 uvec4, 16 vec4, 512 vec4.
const PARAMS_BYTES: int = 16 * (8 + 4 + 16 + 512)

const CORE_PARAMS: String = """
#define DAO_PATTERNS 16
layout(DAO_UBO_LAYOUT) uniform DiscAOParams {
	vec4 ao_res;      // AO size xy, 1 / size zw
	vec4 full_res;    // full size xy, z = full pixels per AO pixel (1 or 2), w = orthographic (0/1)
	vec4 unproj;      // view xy (at depth 1 if perspective) = uv * xy + zw
	vec4 depth_conv;  // perspective: z = 1 / (raw * x + y), orthographic: z = raw * x + y
	vec4 radius;      // x = world radius, y = max radius per unit of depth, z = normal bias per unit of depth, w = fade start (fraction of the radius)
	vec4 tune;        // x = mip bias, y = 1 / max slope compensation, z = backface threshold, w = occluder size scale
	vec4 filt;        // x = plane tolerance (pixels), y = how far AO may be averaged, as a fraction of the distance to its occluders, z = mean length of the solids behind what is seen, in radii
	vec4 shape;       // x = intensity, y = power, z = bounce albedo, w = AO-only view (0/1, Mobile path)
	uvec4 fade_mask[4]; // rays that still count at 16 distances between fade start and radius
	vec4 ray_turn[DAO_PATTERNS];       // xy = cos, sin of the ray set's turn
	vec4 disc[DAO_PATTERNS * 32];      // xy = sample position in the unit disc, z = occluder size, w = log2(ring radius)
} dao;
"""

const CORE_COMMON: String = """
vec3 dao_view_pos(vec2 uv, float z) {
	vec2 d = uv * dao.unproj.xy + dao.unproj.zw;
	return vec3(dao.full_res.w > 0.5 ? d : d * z, -z);
}

// World size of one AO pixel at depth z.
float dao_pixel_size(float z) {
	return abs(dao.unproj.x) * dao.ao_res.z * (dao.full_res.w > 0.5 ? 1.0 : z);
}

// Orthographic cameras may stand far from what they show, where floats get coarse compared to
// a pixel. Only differences in depth matter there, so depth is stored in 1/256 pixel steps
// that wrap around every 16384 pixels.
#define DAO_ORTHO_WRAP 16384.0

// Position of a pixel in the 4x4 pattern tile, in Bayer order: every 2x2 block already
// spreads its four patterns evenly over the disc.
int dao_pattern(ivec2 px) {
	int x = px.x & 3, y = px.y & 3;
	int a = x ^ y;
	return ((a & 1) << 3) | ((y & 1) << 2) | (a & 2) | ((y & 2) >> 1);
}

// 32 bits: linear depth as a float whose 10 lowest bits hold a sphere-mapped normal (CORTAO's
// packing), or the wrapped depth and the normal for orthographic cameras. 0 is the sky.
uint dao_pack(float z, vec3 n) {
	vec2 e = n.xy * inversesqrt(max(2.0 + 2.0 * n.z, 1e-6));
	ivec2 q = ivec2(round(clamp(e, -1.0, 1.0) * 15.0));
	uint d = floatBitsToUint(z) & ~1023u;
	if (dao.full_res.w > 0.5) {
		d = max(uint(max(z, 0.0) / dao_pixel_size(z) * 256.0) & 0x3FFFFFu, 1u) << 10u;
	}
	return d | (uint(q.x) & 31u) | ((uint(q.y) & 31u) << 5u);
}

float dao_unpack_depth(uint p) {
	return dao.full_res.w > 0.5 ? float(p >> 10u) * dao_pixel_size(0.0) / 256.0 : uintBitsToFloat(p & ~1023u);
}

float dao_unpack_depth_near(uint p, float z) { // z = depth of the centre pixel, resolves the wrap
	float d = dao_unpack_depth(p);
	if (dao.full_res.w > 0.5 && d > 0.0) {
		float wrap = DAO_ORTHO_WRAP * dao_pixel_size(0.0);
		d -= wrap * floor((d - z) / wrap + 0.5);
		d = d == 0.0 ? 1e-6 : d;
	}
	return d;
}

vec3 dao_unpack_normal(uint p) {
	ivec2 q = (ivec2(int(p), int(p)) << ivec2(27, 22)) >> 27;
	vec2 e = vec2(q) * (1.0 / 15.0);
	float z = max(1.0 - dot(e, e), 0.0);
	return vec3(e * (2.0 * sqrt(z)), 2.0 * z - 1.0);
}

// What travels between the passes, in 32 bits so that a filter tap is a single fetch:
// depth (16 bits), visibility (8), occluder reach (5), tile coverage (3). Depth counts in steps
// of 1/8 pixel (logarithmic in perspective, so a step is a pixel's size at any distance) and
// wraps around: only depths close to the centre pixel's matter. 0 is the sky.
uint dao_depth_key(float z) {
	float steps = 8.0 / dao_pixel_size(1.0);
	return z == 0.0 ? 0u : max(uint((dao.full_res.w > 0.5 ? z : log(z) + 24.0) * steps) & 0xFFFFu, 1u);
}

uint dao_encode(uint key, vec3 a) {
	uvec3 q = uvec3(clamp(a, 0.0, 1.0) * vec3(255.0, 31.0, 7.0) + 0.5);
	return key | (q.x << 16u) | (q.y << 24u) | (q.z << 29u);
}

vec3 dao_decode(uint p) { // visibility, reach, coverage
	return vec3(uvec3(p >> 16u, p >> 24u, p >> 29u) & uvec3(255u, 31u, 7u)) / vec3(255.0, 31.0, 7.0);
}

// Visibility and reach as stored. Sums of these are scaled once, by DAO_SCALE.
#define DAO_SCALE (1.0 / vec2(255.0, 31.0))
vec2 dao_decode_raw(uint p) {
	return vec2(uvec2(p >> 16u, p >> 24u) & uvec2(255u, 31u));
}

// Depth of p minus z, where key belongs to z.
float dao_depth_offset(uint p, uint key, float z) {
	float d = float((int(p - key) << 16) >> 16) * dao_pixel_size(1.0) * 0.125;
	return dao.full_res.w > 0.5 ? d : z * d * (1.0 + 0.5 * d);
}

bool dao_is_sky(uint p) {
	return (p & 0xFFFFu) == 0u;
}

void dao_basis(vec3 n, out vec3 t, out vec3 b) { // Frisvad; n.z > -1
	float a = 1.0 / max(1.0 + n.z, 1e-5);
	float c = n.x * n.y * a;
	t = vec3(n.x * n.x * a - 1.0, c, n.x);
	b = vec3(c, n.y * n.y * a - 1.0, n.y);
}
"""

## Needs: usampler2D u_packed (mips, nearest), usampler3D u_table (nearest), DAO_SAMPLES.
const CORE_TRACE: String = """
// Every 4x4 block turns its samples by a part of the step between two patterns, and its rays by
// any angle, so that 256 blocks make 4096 different patterns. xy = cos, sin for samples, zw for rays.
vec4 dao_block(ivec2 b) {
	float i = float(dao_pattern(b) + 16 * dao_pattern(b >> 2));
	vec2 a = (fract(vec2(0.7548777, 0.5698403) * i + 0.5) - 0.5) * vec2(6.2831853 / 16.0, 6.2831853);
	return vec4(cos(a.x), sin(a.x), cos(a.y), sin(a.y));
}

// Rays blocked by a disc in direction h (tangent space). spread = (radius / distance)^2, so the
// cosine of its angular radius is 1 / sqrt(1 + spread): exact at any distance, also at a contact.
// Of the rays, ended / 16 are left out, always the same ones first.
uint dao_disc(vec3 h, float spread, int ended) {
	if (h.z <= -0.99 || ended > 15) {
		return 0u;
	}
	vec3 cell = vec3(h.xy * inversesqrt(8.0 * h.z + 8.0) + 0.5, sqrt(1.0 - inversesqrt(1.0 + spread)));
	uint hit = texelFetch(u_table, min(ivec3(cell * vec3(24.0, 24.0, 16.0)), ivec3(23, 23, 15)), 0).r;
	return ended < 0 ? hit : hit & dao.fade_mask[(ended >> 2) & 3][ended & 3];
}

// Returns visibility (x) and the harmonic mean distance of what the rays hit, as a fraction of
// the radius (y): the distance over which AO can change (Ward's irradiance caching).
// n = normal the light is gathered around, g = normal of the surface itself. They differ with
// normal maps, smooth shading and foliage; only g can tell what lies above the surface.
vec2 dao_trace(ivec2 px, float z, vec3 n, vec3 g) {
	vec2 uv = (vec2(px) + 0.5) * dao.ao_res.zw;
	bool ortho = dao.full_res.w > 0.5;
	vec3 p = dao_view_pos(uv, z);
	vec3 v = ortho ? vec3(0.0, 0.0, 1.0) : normalize(-p);
	p += g * (dao.radius.z * (ortho ? 1.0 : z));

	float r = ortho ? dao.radius.x : min(dao.radius.x, z * dao.radius.y);
	// Radius of the camera-facing disc that covers the whole sampling sphere on screen.
	float disc_r = ortho ? r : r * z * inversesqrt(max(z * z - r * r, 1e-6 * z * z));
	float px_r = disc_r / dao_pixel_size(z);
	float lod_base = log2(max(px_r * inversesqrt(max(v.z, 0.1)), 1e-3)) + dao.tune.x;

	vec3 right, up;
	dao_basis(v, right, up);
	int pat = dao_pattern(px);
	vec4 block = dao_block(px >> 2);
	// Turning the axes once is the same as turning every sample.
	vec3 axis_x = (right * block.x + up * block.y) * disc_r;
	vec3 axis_y = (up * block.x - right * block.y) * disc_r;
	vec3 t, b;
	dao_basis(n, t, b);
	vec2 turn = dao.ray_turn[pat].xy;
	turn = vec2(turn.x * block.z - turn.y * block.w, turn.x * block.w + turn.y * block.z);
	mat3 to_tangent = mat3(turn.x * t + turn.y * b, turn.x * b - turn.y * t, n);

	float r2 = r * r;
	float inv_fade = 16.0 / max(1.0 - dao.radius.w, 1e-3);
	vec2 inv_unproj = 1.0 / dao.unproj.xy;
	float size = r * dao.tune.w;
	bool solids = dao.filt.z > 0.0;
	uint rays = 0u;
	float near = 0.0;
	for (int i = 0; i < DAO_SAMPLES; i++) {
		vec4 s = dao.disc[pat * 32 + i];
		vec3 q = p + axis_x * s.x + axis_y * s.y;
		vec2 suv = ((ortho ? q.xy : q.xy / -q.z) - dao.unproj.zw) * inv_unproj;
		if (suv != clamp(suv, vec2(0.0), vec2(0.9999999))) {
			continue;
		}
		uint pk = textureLod(u_packed, suv, max(lod_base + s.w, 0.0)).r;
		float sz = dao_unpack_depth_near(pk, z);
		vec3 d = dao_view_pos(suv, sz) - p;
		float l2 = dot(d, d);
		if (pk == 0u || l2 >= r2 || dot(d, g) <= 0.0) {
			continue;
		}
		float inv_l = inversesqrt(l2);
		vec3 dir = d * inv_l;
		vec3 sn = dao_unpack_normal(pk);
		float behind = dot(sn, dir); // > 0: this surface is seen from its back
		float area = size * s.z;
		area *= area;
		// A surface seen at an angle by the camera is larger than it looks (1 / cosine). Not where it
		// is seen from behind: that is an outline, and the shadow would become too wide.
		float slope = mix(1.0 / max(dot(sn, v), dao.tune.y), 1.0, clamp(behind * 4.0, 0.0, 1.0));
		float spread = area * slope * inv_l * inv_l; // squared tangent of the disc's angular radius
		if (behind < dao.tune.z) {
			// Push the occluder one radius into its surface, so flat ground does not shade itself.
			dir = normalize(dir - sn * min(sqrt(spread), 8.0));
		}
		float dist = 1.0 / (inv_l * r);
		uint hit = dao_disc(dir * to_tangent, spread, int((dist - dao.radius.w) * inv_fade));
		near += float(bitCount(hit & ~rays)) / max(dist, 0.01);
		rays |= hit;
		// Seen from behind: something solid lies between here and that surface, such as the hidden
		// underside of a ball on the floor. Light crossing solids of unknown size meets the end of
		// one after a random length; for a mean of L the share still inside after t is exp(-t / L).
		// Each ray draws its own length, so only that share of them is blocked further back. The disc
		// there is larger: solids bulge out behind their outline.
		if (behind > 0.0 && solids) {
			vec3 e = d - v * (2.5 * r * s.z);
			float e2 = dot(e, e);
			if (dot(e, g) > 0.0 && e2 < r2) {
				float inv_e = inversesqrt(e2);
				float far = 1.0 / (inv_e * r);
				int ended = int(16.0 - 16.0 * exp(-2.5 * s.z / dao.filt.z));
				uint more = dao_disc((e * inv_e) * to_tangent, 3.0 * area * inv_e * inv_e, max(ended, int((far - dao.radius.w) * inv_fade)));
				near += float(bitCount(more & ~rays)) / max(far, 0.01);
				rays |= more;
			}
		}
	}
	float count = float(bitCount(rays));
	return vec2(1.0 - count / 32.0, sqrt(32.0 / (near + 32.0 - count)));
}
"""

## Needs: usampler2D u_noisy (dao_encode values).
const CORE_FILTER: String = """
// The plane of the centre pixel's surface, prepared so that testing a neighbour is cheap:
// moving over the screen changes the distance to the plane by a constant amount per pixel.
vec3 dao_plane(vec3 p, float z, vec3 n) { // xy = change per pixel, z = change per unit of depth
	vec2 g = dao.unproj.xy * dao.ao_res.zw * n.xy;
	return dao.full_res.w > 0.5 ? vec3(g, -n.z) : vec3(g, dot(p, n) / z);
}

// How well a neighbour o pixels away and dz deeper fits that plane, 0..1.
float dao_same_surface(ivec2 o, float dz, float z, vec3 plane, float inv_tol) {
	float slide = dot(vec2(o), plane.xy);
	float d = dao.full_res.w > 0.5 ? slide + dz * plane.z : dz * (plane.z + slide) + z * slide;
	return clamp(1.5 - abs(d) * inv_tol, 0.0, 1.0);
}

// 5x5 window with half weights on its border: along each axis every one of the four pattern
// columns weighs the same (1/2 + 1/2, 1, 1, 1), so on a surface the 16 patterns average out
// completely, and unlike a 4x4 box the window is centred on the pixel.
vec3 dao_filter(ivec2 px, float z, vec3 n) {
	ivec2 hi = ivec2(dao.ao_res.xy) - 1;
	vec3 p = dao_view_pos((vec2(px) + 0.5) * dao.ao_res.zw, z);
	vec3 plane = dao_plane(p, z, n);
	float inv_tol = 1.0 / (dao.filt.x * dao_pixel_size(z));
	uint center = texelFetch(u_noisy, px, 0).r;
	uint key = center & 0xFFFFu;
	vec2 sum = dao_decode_raw(center);
	float w_sum = 1.0;
	bool ortho = dao.full_res.w > 0.5;
	float depth_step = dao_pixel_size(1.0) * 0.125;
	// dao_same_surface with everything that all 24 neighbours share taken out of the loop.
	plane *= inv_tol;
	for (int y = -2; y <= 2; y++) {
		float wy = y == -2 || y == 2 ? 0.5 : 1.0;
		for (int x = -2; x <= 2; x++) {
			ivec2 q = px + ivec2(x, y);
			ivec2 at = clamp(q, ivec2(0), hi);
			uint s = texelFetch(u_noisy, at, 0).r;
			float d = float((int(s - key) << 16) >> 16) * depth_step;
			float slide = float(x) * plane.x + float(y) * plane.y;
			d = ortho ? slide + d * plane.z : z * (d * (1.0 + 0.5 * d) * (plane.z + slide) + slide);
			float w = (x == -2 || x == 2 ? 0.5 * wy : wy) * clamp(1.5 - abs(d), 0.0, 1.0);
			w = at != q || dao_is_sky(s) || (x == 0 && y == 0) ? 0.0 : w;
			sum += w * dao_decode_raw(s);
			w_sum += w;
		}
	}
	return vec3(sum * DAO_SCALE / w_sum, w_sum / 16.0);
}

// Smoothing passes, the widest first so that the finer ones clean up after it. None of the steps is
// a multiple of 4, or they would keep what remains of the 4x4 pattern next to edges. How far AO may be averaged
// follows from how near the occluders are: over a wide open wall a long way, at a contact shadow
// or in a crease not at all. Both the centre and the other pixel have a say. Taps come in
// mirrored pairs of equal weight, which leaves gradients where they are, also next to edges.
vec3 dao_smooth(ivec2 px, float z, vec3 n, int spacing) {
	uint center = texelFetch(u_noisy, px, 0).r;
	uint key = center & 0xFFFFu;
	vec3 c = dao_decode(center);
	float px_size = dao_pixel_size(z);
	vec3 p = dao_view_pos((vec2(px) + 0.5) * dao.ao_res.zw, z);
	float r_px = (dao.full_res.w > 0.5 ? dao.radius.x : min(dao.radius.x, z * dao.radius.y)) / px_size;
	float inv_reach = 1.0 / (dao.filt.y * r_px); // y is the square root of the distance, see dao_trace
	float lonely = 1.0 - c.z; // an edge left the first pass with too few pixels: take what there is
	// Even the nearest tap lies too far away for occluders this near.
	if (float(spacing) * inv_reach > 2.0 * c.y * c.y && (spacing > 4 || lonely == 0.0)) {
		return c;
	}
	ivec2 hi = ivec2(dao.ao_res.xy) - 1;
	float inv_tol = 1.0 / (dao.filt.x * px_size);
	vec3 plane = dao_plane(p, z, n);
	// Offsets in pixel sizes: one pixel sideways, and one pixel size deeper along the view ray.
	vec2 side = sign(dao.unproj.xy);
	vec3 deeper = dao.full_res.w > 0.5 ? vec3(0.0, 0.0, -1.0) : p / z;
	float inv_px = 1.0 / px_size;
	vec2 sum = c.xy;
	float w_sum = 1.0;
	const ivec2 dirs[4] = ivec2[4](ivec2(1, 0), ivec2(0, 1), ivec2(1, 1), ivec2(1, -1));
	for (int i = 0; i < 4; i++) {
		vec2 w = vec2(i < 2 ? 1.0 : 0.5);
		vec2 v[2];
		for (int k = 0; k < 2; k++) {
			ivec2 o = dirs[i] * (k == 0 ? spacing : -spacing);
			ivec2 q = px + o;
			v[k] = vec2(0.0);
			if (any(lessThan(q, ivec2(0))) || any(greaterThan(q, hi))) {
				w[k] = 0.0;
				continue;
			}
			uint s = texelFetch(u_noisy, q, 0).r;
			float dz = dao_depth_offset(s, key, z);
			float same = dao_is_sky(s) ? 0.0 : dao_same_surface(o, dz, z, plane, inv_tol);
			if (same == 0.0) {
				w[k] = 0.0;
				continue;
			}
			vec3 a = dao_decode(s);
			v[k] = a.xy;
			float m = min(a.y, c.y);
			float far = length(vec3(vec2(o) * side, 0.0) + deeper * (dz * inv_px)) * inv_reach / max(m * m, 1e-3);
			w[k] *= same * max(clamp(2.0 - far, 0.0, 1.0), spacing > 4 ? 0.0 : lonely);
		}
		float both = min(w.x, w.y);
		w = mix(vec2(both), w, max(lonely, 0.5));
		sum += w.x * v[0] + w.y * v[1];
		w_sum += w.x + w.y;
	}
	return vec3(sum / w_sum, c.z);
}
"""


# ---------------------------------------------------------------- Godot compute passes

const HEADER: String = "#version 450\n#define DAO_UBO_LAYOUT set = 0, binding = 0, std140\n" + CORE_PARAMS + CORE_COMMON + OCT
const GROUP: String = "layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;\n"

## Reads the centre pixel: exact depth, and both normals from the pack pass.
const CENTER: String = """
layout(set = 0, binding = 1) uniform usampler2D u_packed;
layout(set = 0, binding = 2) uniform sampler2D u_normal;
bool dao_center(ivec2 px, out float z, out vec3 n, out vec3 g) {
	z = dao_unpack_depth(texelFetch(u_packed, px, 0).r);
	vec4 e = texelFetch(u_normal, px, 0);
	n = dao_oct_decode(e.zw);
	g = dao_oct_decode(e.xy);
	return z > 0.0;
}
"""

const OCT: String = """
vec2 dao_oct_encode(vec3 n) {
	n /= abs(n.x) + abs(n.y) + abs(n.z);
	return n.z >= 0.0 ? n.xy : (1.0 - abs(n.yx)) * vec2(n.x >= 0.0 ? 1.0 : -1.0, n.y >= 0.0 ? 1.0 : -1.0);
}

vec3 dao_oct_decode(vec2 e) {
	vec3 n = vec3(e, 1.0 - abs(e.x) - abs(e.y));
	float k = max(-n.z, 0.0);
	n.xy += vec2(n.x >= 0.0 ? -k : k, n.y >= 0.0 ? -k : k);
	return normalize(n);
}
"""


## CORTAO's occluder table, built once: bit j is set where a disc in direction (x, y) and of
## size z blocks ray j. The cell a ray falls in always blocks it, however small the disc.
const TABLE_GLSL: String = """#version 450
layout(local_size_x = 8, local_size_y = 8, local_size_z = 4) in;
layout(r32ui, set = 0, binding = 0) uniform writeonly uimage3D u_table;
void main() {
	vec3 cell = vec3(gl_GlobalInvocationID);
	vec2 e = (cell.xy + 0.5) / 24.0 * 2.0 - 1.0;
	float z = max(1.0 - dot(e, e), 0.0);
	vec3 dir = vec3(e * (2.0 * sqrt(z)), 2.0 * z - 1.0);
	float size = 1.41421356 * (cell.z + 0.5) / 16.0;
	uint bits = 0u;
	for (int i = 0; i < 32; i++) {
		float r = sqrt((float(i) + 0.5) / 32.0);
		float a = float(i) * 2.39996323;
		vec3 ray = vec3(cos(a) * r, sin(a) * r, sqrt(1.0 - r * r));
		vec2 own = floor((ray.xy * inversesqrt(8.0 * ray.z + 8.0) + 0.5) * 24.0);
		if ((z > 0.0 && dot(dir, ray) > 1.0 - 0.5 * size * size) || own == cell.xy) {
			bits |= 1u << i;
		}
	}
	imageStore(u_table, ivec3(cell), uvec4(bits, 0u, 0u, 0u));
}
"""


## Depth + normal -> packed pyramid, and per AO pixel the geometric normal (xy) and the one to
## gather light around (zw). Mips keep one real pixel out of four in a rotating pattern; averaging
## would invent surfaces that are not there.
##
## The geometric normal comes from depth. The normal buffer holds shading normals, which on foliage
## and normal maps have little to do with the surface: taken as geometry they make a surface
## occlude itself and keep the filter from recognising it, which shows as crawling noise.
## from_msaa: the Mobile renderer has no resolved depth. shading_normals: Forward+ has that buffer.
static func build_pack_glsl(from_msaa: bool, shading_normals: bool) -> String:
	return HEADER + GROUP + "layout(set = 0, binding = 1) uniform %s u_depth;\n" % ("sampler2DMS" if from_msaa else "sampler2D") \
		+ ("layout(set = 0, binding = 2) uniform sampler2D u_shading_normal;\n" if shading_normals else "") + """
layout(r32ui, set = 0, binding = 3) uniform writeonly uimage2D u_out[6];
layout(rgba16f, set = 0, binding = 9) uniform writeonly image2D u_out_normal;

// Cosine of how far light may be gathered away from the geometric normal (25 degrees): enough for
// smooth shading over flat triangles, not enough to look into the surface.
#define DAO_MAX_TILT 0.906
// Closer than this (3 degrees) both normals mean the same surface, and the shading normal is the
// more precise one: far away, depth is coarse compared to a pixel.
#define DAO_SAME 0.9986

float linear_depth(ivec2 px) {
	float raw = texelFetch(u_depth, clamp(px, ivec2(0), ivec2(dao.full_res.xy) - 1), 0).r;
	if (raw <= 0.0) {
		return 0.0; // sky
	}
	float d = raw * dao.depth_conv.x + dao.depth_conv.y;
	return dao.full_res.w > 0.5 ? d : 1.0 / d;
}

vec3 full_pos(ivec2 px, float z) {
	return dao_view_pos((vec2(px) + 0.5) / dao.full_res.xy, z);
}

// Buffer depth is linear over the screen on any plane, so two pixels in a row on this pixel's own
// surface point exactly at its depth. Of the two sides, the one that does so better is the surface;
// merely taking the nearer neighbour goes wrong where leaves cross or are thin.
float raw_depth(ivec2 px) {
	return texelFetch(u_depth, clamp(px, ivec2(0), ivec2(dao.full_res.xy) - 1), 0).r;
}

vec3 slope(ivec2 px, ivec2 dir, vec3 p) {
	float c = raw_depth(px), a1 = raw_depth(px - dir), b1 = raw_depth(px + dir);
	float ea = abs(2.0 * a1 - raw_depth(px - 2 * dir) - c), eb = abs(2.0 * b1 - raw_depth(px + 2 * dir) - c);
	// On a tie (one flat surface, or a thin one missed by both) the nearer neighbour.
	ea += 0.1 * abs(a1 - c);
	eb += 0.1 * abs(b1 - c);
	bool before = b1 <= 0.0 || (a1 > 0.0 && ea < eb);
	ivec2 q = before ? px - dir : px + dir;
	if (dao.full_res.w > 0.5) {
		// Far from an orthographic camera depths are too coarse to subtract; the buffer is finer.
		float dz = (before ? c - a1 : b1 - c) * dao.depth_conv.x;
		return vec3(vec2(dir) / dao.full_res.xy * dao.unproj.xy, -dz);
	}
	vec3 o = full_pos(q, linear_depth(q));
	return before ? p - o : o - p;
}

vec3 geometric_normal(ivec2 px, float z) {
	vec3 p = full_pos(px, z);
	vec3 n = normalize(cross(slope(px, ivec2(0, 1), p), slope(px, ivec2(1, 0), p)));
	return dot(n, p) > 0.0 && dao.full_res.w < 0.5 ? -n : n;
}

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(px, ivec2(dao.ao_res.xy)))) {
		return;
	}
	ivec2 full = px * int(dao.full_res.z);
	float z = linear_depth(full);
	vec3 g = z > 0.0 ? geometric_normal(full, z) : vec3(0.0, 0.0, 1.0);
	vec3 n = g;
""" + ("""	vec3 s = texelFetch(u_shading_normal, full, 0).xyz * 2.0 - 1.0;
	if (z > 0.0 && dot(s, s) > 0.01) {
		n = normalize(s);
		float c = dot(n, g);
		if (c > DAO_SAME) {
			g = n;
		} else if (c < DAO_MAX_TILT) {
			vec3 side = n - c * g;
			n = g * DAO_MAX_TILT + side * sqrt((1.0 - DAO_MAX_TILT * DAO_MAX_TILT) / max(dot(side, side), 1e-6));
			n = normalize(n);
		}
	}
""" if shading_normals else "") + """	imageStore(u_out_normal, px, vec4(dao_oct_encode(g), dao_oct_encode(n)));
	uint data = z > 0.0 ? dao_pack(z, g) : 0u;
	imageStore(u_out[0], px, uvec4(data, 0u, 0u, 0u));
	for (int mip = 1; mip < 6; mip++) {
		ivec2 next = px >> 1;
		if ((px & 1) != (next.yx & 1)) {
			return;
		}
		px = next;
		// Constant indices: dynamic indexing of image arrays is an optional feature.
		switch (mip) {
			case 1: imageStore(u_out[1], px, uvec4(data, 0u, 0u, 0u)); break;
			case 2: imageStore(u_out[2], px, uvec4(data, 0u, 0u, 0u)); break;
			case 3: imageStore(u_out[3], px, uvec4(data, 0u, 0u, 0u)); break;
			case 4: imageStore(u_out[4], px, uvec4(data, 0u, 0u, 0u)); break;
			case 5: imageStore(u_out[5], px, uvec4(data, 0u, 0u, 0u)); break;
		}
	}
}
"""


const TRACE_GLSL: String = HEADER + GROUP + CENTER + """
layout(constant_id = 0) const int DAO_SAMPLES = 16;
layout(set = 0, binding = 3) uniform usampler3D u_table;
layout(r32ui, set = 0, binding = 4) uniform writeonly uimage2D u_out;
""" + CORE_TRACE + """
void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(px, ivec2(dao.ao_res.xy)))) {
		return;
	}
	float z;
	vec3 n, g;
	vec2 r = dao_center(px, z, n, g) ? dao_trace(px, z, n, g) : vec2(1.0);
	imageStore(u_out, px, uvec4(dao_encode(dao_depth_key(z), vec3(r, 1.0)), 0u, 0u, 0u));
}
"""


const FILTER_GLSL: String = HEADER + GROUP + CENTER + """
layout(set = 0, binding = 3) uniform usampler2D u_noisy;
layout(r32ui, set = 0, binding = 4) uniform writeonly uimage2D u_out;
""" + CORE_FILTER + """
void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(px, ivec2(dao.ao_res.xy)))) {
		return;
	}
	float z;
	vec3 n, g;
	vec3 r = dao_center(px, z, n, g) ? dao_filter(px, z, g) : vec3(1.0);
	imageStore(u_out, px, uvec4(dao_encode(texelFetch(u_noisy, px, 0).r & 0xFFFFu, r), 0u, 0u, 0u));
}
"""


const SMOOTH_GLSL: String = HEADER + GROUP + CENTER + """
layout(constant_id = 0) const int DAO_SPACING = 2;
layout(set = 0, binding = 3) uniform usampler2D u_noisy;
layout(r32ui, set = 0, binding = 4) uniform writeonly uimage2D u_out;
""" + CORE_FILTER + """
void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(px, ivec2(dao.ao_res.xy)))) {
		return;
	}
	float z;
	vec3 n, g;
	vec3 r = dao_center(px, z, n, g) ? dao_smooth(px, z, g, DAO_SPACING) : vec3(1.0);
	imageStore(u_out, px, uvec4(dao_encode(texelFetch(u_noisy, px, 0).r & 0xFFFFu, r), 0u, 0u, 0u));
}
"""


## Optional: averages with earlier frames (history_frames). Every point is looked up where the camera
## saw it last frame, and dropped if another surface was there. Moving things have no motion
## vectors this early in the frame, so the history may differ from this frame's AO around the
## pixel by a small margin only: that bounds any trail, whatever moved.
const HISTORY_GLSL: String = HEADER + GROUP + CENTER + """
layout(set = 0, binding = 3) uniform usampler2D u_noisy;
layout(r32ui, set = 0, binding = 4) uniform writeonly uimage2D u_out;
layout(set = 0, binding = 5) uniform usampler2D u_history;                // x = depth, y = AO and number of frames
layout(rg32ui, set = 0, binding = 6) uniform writeonly uimage2D u_history_out;
layout(push_constant, std430) uniform Push {
	mat4 to_previous; // view space now -> clip space of the previous frame, y up
	vec4 depth_row;   // view space now -> distance from the previous camera
	vec4 tune;        // x = most frames to average, y = margin, z = there is a history (0/1)
} push;

void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	ivec2 size = ivec2(dao.ao_res.xy);
	if (any(greaterThanEqual(px, size))) {
		return;
	}
	uint center = texelFetch(u_noisy, px, 0).r;
	float z;
	vec3 n, g;
	if (!dao_center(px, z, n, g)) {
		imageStore(u_out, px, uvec4(center, 0u, 0u, 0u));
		imageStore(u_history_out, px, uvec4(0u));
		return;
	}
	vec3 a = dao_decode(center);
	float ao = a.x;
	float frames = 1.0;
	vec4 p = vec4(dao_view_pos((vec2(px) + 0.5) * dao.ao_res.zw, z), 1.0);
	vec4 clip = push.to_previous * p;
	if (push.tune.z > 0.5 && clip.w > 1e-6) {
		float was_z = dot(push.depth_row, p);
		vec2 at = (0.5 + vec2(0.5, -0.5) * clip.xy / clip.w) * dao.ao_res.xy - 0.5;
		// How much the depth of this surface changes over a pixel and a half.
		vec3 v = dao.full_res.w > 0.5 ? vec3(0.0, 0.0, 1.0) : normalize(-p.xyz);
		float tol = 1.5 * dao_pixel_size(z) / max(dot(g, v), 0.05) + 1e-3 * dao_pixel_size(1.0) * z;
		ivec2 base = ivec2(floor(at));
		vec2 f = at - vec2(base);
		vec2 sum = vec2(0.0);
		float w_sum = 0.0;
		for (int i = 0; i < 4; i++) {
			ivec2 o = ivec2(i & 1, i >> 1);
			ivec2 q = base + o;
			if (any(lessThan(q, ivec2(0))) || any(greaterThanEqual(q, size))) {
				continue;
			}
			uvec2 h = texelFetch(u_history, q, 0).xy;
			if (h.x == 0u || abs(uintBitsToFloat(h.x) - was_z) > tol) {
				continue;
			}
			vec2 k = mix(1.0 - f, f, vec2(o));
			sum += k.x * k.y * unpackHalf2x16(h.y);
			w_sum += k.x * k.y;
		}
		if (w_sum > 0.01) {
			vec2 was = sum / w_sum;
			float lo = ao, hi = ao;
			for (int i = 0; i < 9; i++) {
				uint s = texelFetch(u_noisy, clamp(px + ivec2(i % 3 - 1, i / 3 - 1), ivec2(0), size - 1), 0).r;
				if (!dao_is_sky(s) && abs(dao_depth_offset(s, center & 0xFFFFu, z)) < tol) {
					float b = dao_decode(s).x;
					lo = min(lo, b);
					hi = max(hi, b);
				}
			}
			// Next to edges the AO around the pixel spans a wide range that says little about this one.
			vec2 range = ao + 0.25 * (vec2(lo, hi) - ao) + vec2(-push.tune.y, push.tune.y);
			float kept = clamp(was.x, range.x, range.y);
			// Outside: the AO really changed here. Forget the past within a few frames.
			frames = min(kept == was.x ? was.y + 1.0 : 2.0, push.tune.x);
			ao = mix(kept, ao, 1.0 / frames);
		}
	}
	imageStore(u_out, px, uvec4(dao_encode(center & 0xFFFFu, vec3(ao, a.yz)), 0u, 0u, 0u));
	imageStore(u_history_out, px, uvec4(floatBitsToUint(z), packHalf2x16(vec2(ao, frames)), 0u, 0u));
}
"""


## Needs: usampler2D u_ao (dao_encode values), dao_depth_at(px, sample), DAO_DEPTH_SAMPLES.
const CORE_OUTPUT: String = """
// AO for one depth, from the AO pixels around a full-resolution pixel that lie closest to it.
float dao_ao_for_depth(ivec2 px, float z) {
	float scale = dao.full_res.z;
	vec2 at = (vec2(px) + 0.5) / scale - 0.5;
	ivec2 hi = ivec2(dao.ao_res.xy) - 1;
	ivec2 c = ivec2(round(at));
	float inv_tol = 1.0 / (2.0 * dao_pixel_size(z));
	uint key = dao_depth_key(z);
	float sum = 0.0;
	float w_sum = 0.0;
	for (int i = 0; i < 9; i++) {
		ivec2 q = clamp(c + ivec2(i % 3 - 1, i / 3 - 1), ivec2(0), hi);
		uint s = texelFetch(u_ao, q, 0).r;
		if (dao_is_sky(s)) {
			continue;
		}
		vec2 d = max(vec2(0.0), 1.0 - abs(vec2(q) - at) * 0.75);
		float e = dao_depth_offset(s, key, z) * inv_tol;
		float w = (d.x * d.y + 1e-3) / (0.05 + e * e);
		sum += w * dao_decode(s).x;
		w_sum += w;
	}
	return w_sum > 0.0 ? sum / w_sum : 1.0;
}

float dao_shape(float ao) {
	ao = pow(clamp(ao, 0.0, 1.0), dao.shape.y);
	float k = dao.shape.z; // light bounced back by the surroundings, fit by Jimenez et al. 2016
	float bounced = ((ao * (2.0404 * k - 0.3324) + (-4.7951 * k + 0.6417)) * ao + (2.7552 * k + 0.6903)) * ao;
	ao = k > 0.0 ? max(ao, bounced) : ao;
	return clamp(mix(1.0, ao, dao.shape.x), 0.0, 1.0);
}

// The engine keeps one AO value per pixel, but an MSAA edge pixel holds several surfaces.
// Averaging the AO of the surfaces its samples hit gives the edge the right blend.
float dao_output(ivec2 px) {
	float z0 = dao_depth_at(px, 0);
#if DAO_DEPTH_SAMPLES > 1
	float lo = z0, hi = z0;
	float zs[DAO_DEPTH_SAMPLES];
	zs[0] = z0;
	for (int i = 1; i < DAO_DEPTH_SAMPLES; i++) {
		zs[i] = dao_depth_at(px, i);
		lo = min(lo, zs[i]);
		hi = max(hi, zs[i]);
	}
	float px_world = abs(dao.unproj.x) / dao.full_res.x * (dao.full_res.w > 0.5 ? 1.0 : hi);
	if (lo <= 0.0 || hi - lo > 4.0 * px_world) {
		float sum = 0.0, count = 0.0;
		for (int i = 0; i < DAO_DEPTH_SAMPLES; i++) {
			if (zs[i] > 0.0) {
				sum += dao_ao_for_depth(px, zs[i]);
				count += 1.0;
			}
		}
		return count > 0.0 ? sum / count : 1.0;
	}
#endif
	if (z0 <= 0.0) {
		return 1.0;
	}
	return dao.full_res.z > 1.5 ? dao_ao_for_depth(px, z0) : dao_decode(texelFetch(u_ao, px, 0).r).x;
}
"""


## Writes the texture Godot's scene shader reads as SSAO.
static func build_output_glsl(depth_samples: int) -> String:
	return HEADER + GROUP + "#define DAO_DEPTH_SAMPLES %d\n" % depth_samples \
		+ "layout(set = 0, binding = 3) uniform %s u_depth;" % ("sampler2DMS" if depth_samples > 1 else "sampler2D") + """
layout(set = 0, binding = 2) uniform usampler2D u_ao;
layout(r8, set = 0, binding = 4) uniform writeonly image2D u_out;
""" + DEPTH_AT + CORE_OUTPUT + """
void main() {
	ivec2 px = ivec2(gl_GlobalInvocationID.xy);
	if (any(greaterThanEqual(px, ivec2(dao.full_res.xy)))) {
		return;
	}
	imageStore(u_out, px, vec4(dao_shape(dao_output(px)), 0.0, 0.0, 1.0));
}
"""


const DEPTH_AT: String = """
float dao_depth_at(ivec2 px, int i) {
	float raw = texelFetch(u_depth, px, i).r;
	if (raw <= 0.0) {
		return 0.0;
	}
	float d = raw * dao.depth_conv.x + dao.depth_conv.y;
	return dao.full_res.w > 0.5 ? d : 1.0 / d;
}
"""

const APPLY_VERT_GLSL: String = """#version 450
void main() {
	gl_Position = vec4(gl_VertexIndex == 1 ? 3.0 : -1.0, gl_VertexIndex == 2 ? 3.0 : -1.0, 0.0, 1.0);
}
"""


## Mobile: a multiply-blended full-screen triangle (its colour buffer cannot be written by compute).
static func build_apply_frag_glsl(depth_samples: int) -> String:
	return HEADER + "#define DAO_DEPTH_SAMPLES %d\n" % depth_samples \
		+ "layout(set = 0, binding = 3) uniform %s u_depth;" % ("sampler2DMS" if depth_samples > 1 else "sampler2D") + """
layout(set = 0, binding = 2) uniform usampler2D u_ao;
layout(location = 0) out vec4 o_color;
""" + DEPTH_AT + CORE_OUTPUT + """
void main() {
	o_color = vec4(vec3(dao_shape(dao_output(ivec2(gl_FragCoord.xy)))), 1.0);
}
"""
