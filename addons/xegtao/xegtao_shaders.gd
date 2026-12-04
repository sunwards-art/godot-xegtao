@tool
class_name XeGTAOShaders
extends RefCounted

## Port of Intel XeGTAO (https://github.com/GameTechDev/XeGTAO, Source/), MIT licence,
## Copyright (C) 2016-2021 Intel Corporation. Godot port and changes: Copyright (c) 2026
## Sunwards, MIT licence. See LICENSE and LICENSE-XEGTAO.
##
## GLSL 450 compute & raster shader sources implementing Intel XeGTAO
## (https://github.com/GameTechDev/XeGTAO/tree/master/Source)
## adapted for Godot 4.7 Forward+ and Forward Mobile (Vulkan / Metal), Reverse-Z
## depth (2D and MSAA 2DMS), perspective & orthographic projections, and optional
## half-resolution AO with depth-aware bilateral upsampling.

const COMMON_HEADER: String = """#version 450

#define XE_GTAO_PI          3.14159265358979323846
#define XE_GTAO_PI_HALF     1.57079632679489661923
#define XE_GTAO_DEPTH_MIPS  5
#define XE_GTAO_OCCLUSION_TERM_SCALE 1.5

layout(set = 0, binding = 0, std140) uniform GTAOConsts {
	vec4 viewport_info;       // xy = AOResSize, zw = 1.0 / AOResSize
	vec4 depth_unpack;        // x = depthLinearizeMul, y = depthLinearizeAdd, z = zNear, w = zFar
	vec4 ndc_to_view_mul_add; // xy = NDCToViewMul, zw = NDCToViewAdd
	vec4 ndc_pixel_and_flags; // xy = NDCToViewMul_x_PixelSize (AORes), z = isOrtho (0/1), w = NoiseIndex
	vec4 radius_params;       // x = EffectRadius, y = EffectFalloffRange, z = RadiusMultiplier, w = FinalValuePower
	vec4 tune_params;         // x = DenoiseBlurBeta, y = SampleDistributionPower, z = ThinOccluderCompensation, w = DepthMIPSamplingOffset
	vec4 scale_params;        // x = MinScreenRadiusPx, y = MaxEffectRadius, z = AOIntensity, w = MultiBounceStrength
	vec4 quality_params;      // x = sliceCount, y = stepsPerSlice, z = hasNormalTexture (0/1), w = debugAOOnly
	vec4 fog_params;          // x = fogEnabled (0/1), y = fogBegin, z = fogEnd, w = unused
	vec4 accum_params;        // x = MaxScreenRadiusPx, y = accumFrame, z = accumEnabled (0/1), w = maxAccumFrames
	vec4 full_viewport_info;  // xy = FullResSize, z = baseDepthMip (0 or 1), w = isHalfRes (0/1)
	vec4 reproj_params;       // x = cameraStill (0/1), y = reprojection depth tolerance (relative), zw = sign of prevProj x.x / y.y
	mat4 reproj_view;         // this frame's view space -> last frame's view space (Godot convention, -Z forward)
	mat4 prev_proj;           // last frame's projection
	vec4 motion_params;       // x = hasVelocity (0/1), y = motionAccumFrames, z = history clamp margin (< 0: off), w = velocity sign
} u_consts;

float XeGTAO_ScreenSpaceToViewSpaceDepth(float raw_depth) {
	float z_near = u_consts.depth_unpack.z;
	float z_far = u_consts.depth_unpack.w;
	if (raw_depth <= 1e-6) {
		return z_far * 2.0;
	}
	if (u_consts.ndc_pixel_and_flags.z > 0.5) {
		return mix(z_far, z_near, raw_depth);
	}
	return u_consts.depth_unpack.x / (u_consts.depth_unpack.y + raw_depth);
}

vec3 XeGTAO_ComputeViewspacePosition(vec2 screen_uv, float viewspace_depth) {
	vec2 xy = u_consts.ndc_to_view_mul_add.xy * screen_uv + u_consts.ndc_to_view_mul_add.zw;
	if (u_consts.ndc_pixel_and_flags.z < 0.5) {
		xy *= viewspace_depth;
	}
	return vec3(xy, viewspace_depth);
}

float XeGTAO_LocalBaseRadius(float viewspace_depth) {
	float base_r = u_consts.radius_params.x;
	float min_px = u_consts.scale_params.x;
	float max_r = u_consts.scale_params.y;
	float px_size_x = abs(u_consts.ndc_pixel_and_flags.x);
	if (u_consts.ndc_pixel_and_flags.z < 0.5) {
		px_size_x *= viewspace_depth;
	}
	float r = clamp(max(base_r, min_px * px_size_x), base_r, max_r);
	float max_px = u_consts.accum_params.x;
	if (max_px > 0.0) {
		float max_world_from_px = (max_px * px_size_x) / max(0.01, u_consts.radius_params.z);
		r = min(r, max_world_from_px);
	}
	return max(1e-4, r);
}
"""


static func build_prefilter_glsl(depth_is_msaa: bool) -> String:
	var sampler_decl: String = "layout(set = 0, binding = 1) uniform sampler2DMS u_raw_depth;" if depth_is_msaa else "layout(set = 0, binding = 1) uniform sampler2D u_raw_depth;"
	return COMMON_HEADER + """
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

""" + sampler_decl + """
layout(r32f, set = 0, binding = 2) uniform writeonly image2D u_out_depth0;
layout(r32f, set = 0, binding = 3) uniform writeonly image2D u_out_depth1;
layout(r32f, set = 0, binding = 4) uniform writeonly image2D u_out_depth2;
layout(r32f, set = 0, binding = 5) uniform writeonly image2D u_out_depth3;
layout(r32f, set = 0, binding = 6) uniform writeonly image2D u_out_depth4;

shared float g_scratchDepths[8][8];

float XeGTAO_DepthMIPFilter(float d0, float d1, float d2, float d3) {
	float max_depth = max(max(d0, d1), max(d2, d3));
	float depth_range_scale = 0.75;
	float local_base_r = XeGTAO_LocalBaseRadius(max_depth);
	float effect_radius = depth_range_scale * local_base_r * u_consts.radius_params.z;
	float falloff_range = max(1e-4, u_consts.radius_params.y * effect_radius);
	float falloff_from = effect_radius * (1.0 - u_consts.radius_params.y);
	float falloff_mul = -1.0 / falloff_range;
	float falloff_add = falloff_from / falloff_range + 1.0;

	float w0 = clamp((max_depth - d0) * falloff_mul + falloff_add, 0.0, 1.0);
	float w1 = clamp((max_depth - d1) * falloff_mul + falloff_add, 0.0, 1.0);
	float w2 = clamp((max_depth - d2) * falloff_mul + falloff_add, 0.0, 1.0);
	float w3 = clamp((max_depth - d3) * falloff_mul + falloff_add, 0.0, 1.0);

	float w_sum = w0 + w1 + w2 + w3;
	if (w_sum <= 1e-6) {
		return max_depth;
	}
	return (w0 * d0 + w1 * d1 + w2 * d2 + w3 * d3) / w_sum;
}

void store_mip0(ivec2 coord, ivec2 mip_size, float val) {
	if (coord.x < mip_size.x && coord.y < mip_size.y) {
		imageStore(u_out_depth0, coord, vec4(val, 0.0, 0.0, 0.0));
	}
}

void main() {
	ivec2 base_coord = ivec2(gl_GlobalInvocationID.xy);
	ivec2 group_thread = ivec2(gl_LocalInvocationID.xy);
	ivec2 pix_coord = base_coord * 2;
	ivec2 vp_size = ivec2(u_consts.full_viewport_info.xy + 0.5);
	ivec2 max_coord = max(vp_size - ivec2(1), ivec2(0));

	float r0 = texelFetch(u_raw_depth, clamp(pix_coord + ivec2(0, 0), ivec2(0), max_coord), 0).r;
	float r1 = texelFetch(u_raw_depth, clamp(pix_coord + ivec2(1, 0), ivec2(0), max_coord), 0).r;
	float r2 = texelFetch(u_raw_depth, clamp(pix_coord + ivec2(0, 1), ivec2(0), max_coord), 0).r;
	float r3 = texelFetch(u_raw_depth, clamp(pix_coord + ivec2(1, 1), ivec2(0), max_coord), 0).r;

	float d0 = XeGTAO_ScreenSpaceToViewSpaceDepth(r0);
	float d1 = XeGTAO_ScreenSpaceToViewSpaceDepth(r1);
	float d2 = XeGTAO_ScreenSpaceToViewSpaceDepth(r2);
	float d3 = XeGTAO_ScreenSpaceToViewSpaceDepth(r3);

	ivec2 size0 = imageSize(u_out_depth0);
	store_mip0(pix_coord + ivec2(0, 0), size0, d0);
	store_mip0(pix_coord + ivec2(1, 0), size0, d1);
	store_mip0(pix_coord + ivec2(0, 1), size0, d2);
	store_mip0(pix_coord + ivec2(1, 1), size0, d3);

	float dm1 = XeGTAO_DepthMIPFilter(d0, d1, d2, d3);
	ivec2 size1 = imageSize(u_out_depth1);
	if (base_coord.x < size1.x && base_coord.y < size1.y) {
		imageStore(u_out_depth1, base_coord, vec4(dm1, 0.0, 0.0, 0.0));
	}
	g_scratchDepths[group_thread.x][group_thread.y] = dm1;

	barrier();

	if ((group_thread.x & 1) == 0 && (group_thread.y & 1) == 0) {
		float tl = g_scratchDepths[group_thread.x + 0][group_thread.y + 0];
		float tr = g_scratchDepths[group_thread.x + 1][group_thread.y + 0];
		float bl = g_scratchDepths[group_thread.x + 0][group_thread.y + 1];
		float br = g_scratchDepths[group_thread.x + 1][group_thread.y + 1];
		float dm2 = XeGTAO_DepthMIPFilter(tl, tr, bl, br);
		ivec2 c2 = base_coord / 2;
		ivec2 size2 = imageSize(u_out_depth2);
		if (c2.x < size2.x && c2.y < size2.y) {
			imageStore(u_out_depth2, c2, vec4(dm2, 0.0, 0.0, 0.0));
		}
		g_scratchDepths[group_thread.x][group_thread.y] = dm2;
	}

	barrier();

	if ((group_thread.x & 3) == 0 && (group_thread.y & 3) == 0) {
		float tl = g_scratchDepths[group_thread.x + 0][group_thread.y + 0];
		float tr = g_scratchDepths[group_thread.x + 2][group_thread.y + 0];
		float bl = g_scratchDepths[group_thread.x + 0][group_thread.y + 2];
		float br = g_scratchDepths[group_thread.x + 2][group_thread.y + 2];
		float dm3 = XeGTAO_DepthMIPFilter(tl, tr, bl, br);
		ivec2 c3 = base_coord / 4;
		ivec2 size3 = imageSize(u_out_depth3);
		if (c3.x < size3.x && c3.y < size3.y) {
			imageStore(u_out_depth3, c3, vec4(dm3, 0.0, 0.0, 0.0));
		}
		g_scratchDepths[group_thread.x][group_thread.y] = dm3;
	}

	barrier();

	if ((group_thread.x & 7) == 0 && (group_thread.y & 7) == 0) {
		float tl = g_scratchDepths[group_thread.x + 0][group_thread.y + 0];
		float tr = g_scratchDepths[group_thread.x + 4][group_thread.y + 0];
		float bl = g_scratchDepths[group_thread.x + 0][group_thread.y + 4];
		float br = g_scratchDepths[group_thread.x + 4][group_thread.y + 4];
		float dm4 = XeGTAO_DepthMIPFilter(tl, tr, bl, br);
		ivec2 c4 = base_coord / 8;
		ivec2 size4 = imageSize(u_out_depth4);
		if (c4.x < size4.x && c4.y < size4.y) {
			imageStore(u_out_depth4, c4, vec4(dm4, 0.0, 0.0, 0.0));
		}
	}
}
"""


static func build_main_pass_glsl(use_r8: bool) -> String:
	var fmt_q: String = "r8" if use_r8 else "rgba8"
	return COMMON_HEADER + """
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 1) uniform sampler2D u_working_depth;
layout(set = 0, binding = 2) uniform sampler2D u_normal_roughness;
layout(""" + fmt_q + """, set = 0, binding = 3) uniform writeonly image2D u_out_ao;
layout(""" + fmt_q + """, set = 0, binding = 4) uniform writeonly image2D u_out_edges;

#define XE_HILBERT_WIDTH 64u

uint XeGTAO_HilbertIndex(uint pos_x, uint pos_y) {
	uint index = 0u;
	for (uint cur_level = XE_HILBERT_WIDTH / 2u; cur_level > 0u; cur_level /= 2u) {
		uint region_x = ((pos_x & cur_level) > 0u) ? 1u : 0u;
		uint region_y = ((pos_y & cur_level) > 0u) ? 1u : 0u;
		index += cur_level * cur_level * ((3u * region_x) ^ region_y);
		if (region_y == 0u) {
			if (region_x == 1u) {
				pos_x = (XE_HILBERT_WIDTH - 1u) - pos_x;
				pos_y = (XE_HILBERT_WIDTH - 1u) - pos_y;
			}
			uint temp = pos_x;
			pos_x = pos_y;
			pos_y = temp;
		}
	}
	return index;
}

vec2 XeGTAO_SpatioTemporalNoise(uvec2 pix_coord, uint temporal_index) {
	uint index = XeGTAO_HilbertIndex(pix_coord.x & 63u, pix_coord.y & 63u);
	index += 288u * (temporal_index % 64u);
	return fract(0.5 + float(index) * vec2(0.75487766624669276005, 0.5698402909980532659114));
}

vec4 XeGTAO_CalculateEdges(float center_z, float left_z, float right_z, float top_z, float bottom_z) {
	vec4 edges_lrtb = vec4(left_z, right_z, top_z, bottom_z) - center_z;
	float slope_lr = (edges_lrtb.y - edges_lrtb.x) * 0.5;
	float slope_tb = (edges_lrtb.w - edges_lrtb.z) * 0.5;
	vec4 edges_slope_adj = edges_lrtb + vec4(slope_lr, -slope_lr, slope_tb, -slope_tb);
	edges_lrtb = min(abs(edges_lrtb), abs(edges_slope_adj));

	float px_world = abs(u_consts.ndc_pixel_and_flags.x) * ((u_consts.ndc_pixel_and_flags.z < 0.5) ? center_z : 1.0);
	float edge_scale = max(1e-4, px_world * 9.0);

	return clamp(1.25 - edges_lrtb / edge_scale, 0.0, 1.0);
}

float XeGTAO_PackEdges(vec4 edges_lrtb) {
	edges_lrtb = round(clamp(edges_lrtb, 0.0, 1.0) * 2.9);
	return dot(edges_lrtb, vec4(64.0 / 255.0, 16.0 / 255.0, 4.0 / 255.0, 1.0 / 255.0));
}

vec3 XeGTAO_CalculateNormal(vec4 edges_lrtb, vec3 c_pos, vec3 l_pos, vec3 r_pos, vec3 t_pos, vec3 b_pos) {
	vec4 accepted = clamp(vec4(
		edges_lrtb.x * edges_lrtb.z,
		edges_lrtb.z * edges_lrtb.y,
		edges_lrtb.y * edges_lrtb.w,
		edges_lrtb.w * edges_lrtb.x
	) + 0.01, 0.0, 1.0);

	vec3 dl = normalize(l_pos - c_pos);
	vec3 dr = normalize(r_pos - c_pos);
	vec3 dt = normalize(t_pos - c_pos);
	vec3 db = normalize(b_pos - c_pos);

	vec3 n = accepted.x * cross(dl, dt)
		+ accepted.y * cross(dt, dr)
		+ accepted.z * cross(dr, db)
		+ accepted.w * cross(db, dl);
	float len2 = dot(n, n);
	return (len2 > 1e-8) ? (n * inversesqrt(len2)) : vec3(0.0, 0.0, -1.0);
}

float XeGTAO_FastACos(float in_x) {
	float x = abs(in_x);
	float res = -0.156583 * x + XE_GTAO_PI_HALF;
	res *= sqrt(max(0.0, 1.0 - x));
	return (in_x >= 0.0) ? res : (XE_GTAO_PI - res);
}

void main() {
	ivec2 pix_coord = ivec2(gl_GlobalInvocationID.xy);
	ivec2 vp_size = ivec2(u_consts.viewport_info.xy + 0.5);
	if (pix_coord.x >= vp_size.x || pix_coord.y >= vp_size.y) {
		return;
	}

	int base_mip = int(u_consts.full_viewport_info.z + 0.5);
	float viewspace_z = texelFetch(u_working_depth, pix_coord, base_mip).r;
	if (viewspace_z > u_consts.depth_unpack.w * 1.5) {
		imageStore(u_out_ao, pix_coord, vec4(1.0 / XE_GTAO_OCCLUSION_TERM_SCALE, 0.0, 0.0, 1.0));
		imageStore(u_out_edges, pix_coord, vec4(0.0));
		return;
	}

	ivec2 max_coord = vp_size - ivec2(1);
	vec2 px_size = u_consts.viewport_info.zw;
	vec2 normalized_screen_pos = (vec2(pix_coord) + 0.5) * px_size;

	float pix_lz = texelFetch(u_working_depth, clamp(pix_coord + ivec2(-1, 0), ivec2(0), max_coord), base_mip).r;
	float pix_rz = texelFetch(u_working_depth, clamp(pix_coord + ivec2( 1, 0), ivec2(0), max_coord), base_mip).r;
	float pix_tz = texelFetch(u_working_depth, clamp(pix_coord + ivec2( 0,-1), ivec2(0), max_coord), base_mip).r;
	float pix_bz = texelFetch(u_working_depth, clamp(pix_coord + ivec2( 0, 1), ivec2(0), max_coord), base_mip).r;

	vec4 edges_lrtb = XeGTAO_CalculateEdges(viewspace_z, pix_lz, pix_rz, pix_tz, pix_bz);
	imageStore(u_out_edges, pix_coord, vec4(XeGTAO_PackEdges(edges_lrtb), 0.0, 0.0, 1.0));

	vec3 viewspace_normal;
	bool got_normal = false;
	if (u_consts.quality_params.z > 0.5 && base_mip == 0) {
		vec3 raw_n = texelFetch(u_normal_roughness, pix_coord, 0).xyz * 2.0 - 1.0;
		float n_len2 = dot(raw_n, raw_n);
		if (n_len2 > 1e-4) {
			viewspace_normal = raw_n * inversesqrt(n_len2);
			// Godot Forward+ viewspace normal has +Z toward camera; XeGTAO uses -Z toward camera.
			viewspace_normal.z = -viewspace_normal.z;
			got_normal = true;
		}
	}
	if (!got_normal) {
		vec3 c_pos = XeGTAO_ComputeViewspacePosition(normalized_screen_pos, viewspace_z);
		vec3 l_pos = XeGTAO_ComputeViewspacePosition(normalized_screen_pos + vec2(-1.0,  0.0) * px_size, pix_lz);
		vec3 r_pos = XeGTAO_ComputeViewspacePosition(normalized_screen_pos + vec2( 1.0,  0.0) * px_size, pix_rz);
		vec3 t_pos = XeGTAO_ComputeViewspacePosition(normalized_screen_pos + vec2( 0.0, -1.0) * px_size, pix_tz);
		vec3 b_pos = XeGTAO_ComputeViewspacePosition(normalized_screen_pos + vec2( 0.0,  1.0) * px_size, pix_bz);
		viewspace_normal = XeGTAO_CalculateNormal(edges_lrtb, c_pos, l_pos, r_pos, t_pos, b_pos);
	}

	float z_nudge = (u_consts.ndc_pixel_and_flags.z > 0.5)
		? max(abs(u_consts.ndc_to_view_mul_add.y) * 1e-5, 1e-4)
		: max(viewspace_z * 1e-5, 1e-4);
	viewspace_z -= z_nudge;

	vec3 pix_center_pos = XeGTAO_ComputeViewspacePosition(normalized_screen_pos, viewspace_z);
	vec3 view_vec = (u_consts.ndc_pixel_and_flags.z > 0.5)
		? vec3(0.0, 0.0, -1.0)
		: normalize(-pix_center_pos);

	float local_base_radius = XeGTAO_LocalBaseRadius(viewspace_z);
	float effect_radius = local_base_radius * u_consts.radius_params.z;
	float sample_dist_power = u_consts.tune_params.y;
	float thin_occluder_comp = u_consts.tune_params.z;
	float falloff_range = max(1e-4, u_consts.radius_params.y * effect_radius);
	float falloff_from = effect_radius * (1.0 - u_consts.radius_params.y);
	float falloff_mul = -1.0 / falloff_range;
	float falloff_add = falloff_from / falloff_range + 1.0;

	vec2 local_noise = XeGTAO_SpatioTemporalNoise(uvec2(pix_coord), uint(max(0.0, u_consts.ndc_pixel_and_flags.w)));
	float noise_slice = local_noise.x;
	float noise_sample = local_noise.y;

	float px_size_x = abs(u_consts.ndc_pixel_and_flags.x);
	if (u_consts.ndc_pixel_and_flags.z < 0.5) {
		px_size_x *= viewspace_z;
	}
	float screenspace_radius = effect_radius / max(1e-6, px_size_x);

	float visibility = clamp((10.0 - screenspace_radius) / 100.0, 0.0, 1.0) * 0.5;
	const float pixel_too_close_threshold = 1.3;
	float min_s = pixel_too_close_threshold / max(1.0, screenspace_radius);

	float slice_count = max(1.0, u_consts.quality_params.x);
	float steps_per_slice = max(1.0, u_consts.quality_params.y);
	int i_slices = int(slice_count + 0.5);
	int i_steps = int(steps_per_slice + 0.5);
	if (screenspace_radius < 12.0) {
		i_steps = min(i_steps, 2);
		steps_per_slice = float(i_steps);
	}
	vec2 uv_min = px_size * 0.5;
	vec2 uv_max = 1.0 - px_size * 0.5;
	float max_mip_rel = min(3.0, float(XE_GTAO_DEPTH_MIPS - 1) - float(base_mip));

	for (int s_idx = 0; s_idx < i_slices; s_idx++) {
		float slice = float(s_idx);
		float slice_k = (slice + noise_slice) / slice_count;
		float phi = slice_k * XE_GTAO_PI;
		float cos_phi = cos(phi);
		float sin_phi = sin(phi);
		vec2 omega = vec2(cos_phi, -sin_phi) * screenspace_radius;

		vec3 direction_vec = vec3(cos_phi, sin_phi, 0.0);
		vec3 ortho_direction_vec = direction_vec - dot(direction_vec, view_vec) * view_vec;
		vec3 axis_vec = normalize(cross(ortho_direction_vec, view_vec));

		vec3 projected_normal_vec = viewspace_normal - axis_vec * dot(viewspace_normal, axis_vec);
		float proj_norm_len = length(projected_normal_vec);
		float sign_norm = (dot(ortho_direction_vec, projected_normal_vec) >= 0.0) ? 1.0 : -1.0;
		float cos_norm = clamp(dot(projected_normal_vec, view_vec) / max(1e-6, proj_norm_len), 0.0, 1.0);
		float n = sign_norm * XeGTAO_FastACos(cos_norm);

		float low_horizon_cos0 = cos(n + XE_GTAO_PI_HALF);
		float low_horizon_cos1 = cos(n - XE_GTAO_PI_HALF);

		float horizon_cos0 = low_horizon_cos0;
		float horizon_cos1 = low_horizon_cos1;

		for (int st_idx = 0; st_idx < i_steps; st_idx++) {
			float step_f = float(st_idx);
			float step_base_noise = (slice + step_f * steps_per_slice) * 0.6180339887498948482;
			float step_noise = fract(noise_sample + step_base_noise);

			float s = (step_f + step_noise) / steps_per_slice;
			s = pow(s, sample_dist_power);
			s += min_s;

			vec2 sample_offset = s * omega;
			float sample_offset_len = length(sample_offset);
			float mip_level = clamp(log2(max(1.0, sample_offset_len)) - u_consts.tune_params.w, 0.0, max_mip_rel) + float(base_mip);
			sample_offset = round(sample_offset) * px_size;

			vec2 uv0 = clamp(normalized_screen_pos + sample_offset, uv_min, uv_max);
			float sz0 = textureLod(u_working_depth, uv0, mip_level).r;
			vec3 sample_pos0 = XeGTAO_ComputeViewspacePosition(uv0, sz0);

			vec2 uv1 = clamp(normalized_screen_pos - sample_offset, uv_min, uv_max);
			float sz1 = textureLod(u_working_depth, uv1, mip_level).r;
			vec3 sample_pos1 = XeGTAO_ComputeViewspacePosition(uv1, sz1);

			vec3 sample_delta0 = sample_pos0 - pix_center_pos;
			vec3 sample_delta1 = sample_pos1 - pix_center_pos;
			float sample_dist0 = max(1e-6, length(sample_delta0));
			float sample_dist1 = max(1e-6, length(sample_delta1));

			vec3 sample_horizon_vec0 = sample_delta0 / sample_dist0;
			vec3 sample_horizon_vec1 = sample_delta1 / sample_dist1;

			float falloff_base0 = length(vec3(sample_delta0.x, sample_delta0.y, sample_delta0.z * (1.0 + thin_occluder_comp)));
			float falloff_base1 = length(vec3(sample_delta1.x, sample_delta1.y, sample_delta1.z * (1.0 + thin_occluder_comp)));
			float weight0 = clamp(falloff_base0 * falloff_mul + falloff_add, 0.0, 1.0);
			float weight1 = clamp(falloff_base1 * falloff_mul + falloff_add, 0.0, 1.0);

			float shc0 = dot(sample_horizon_vec0, view_vec);
			float shc1 = dot(sample_horizon_vec1, view_vec);

			shc0 = mix(low_horizon_cos0, shc0, weight0);
			shc1 = mix(low_horizon_cos1, shc1, weight1);

			horizon_cos0 = max(horizon_cos0, shc0);
			horizon_cos1 = max(horizon_cos1, shc1);
		}

		proj_norm_len = mix(proj_norm_len, 1.0, 0.05);

		float h0 = -XeGTAO_FastACos(clamp(horizon_cos1, -1.0, 1.0));
		float h1 =  XeGTAO_FastACos(clamp(horizon_cos0, -1.0, 1.0));

		h0 = n + clamp(h0 - n, -XE_GTAO_PI_HALF, XE_GTAO_PI_HALF);
		h1 = n + clamp(h1 - n, -XE_GTAO_PI_HALF, XE_GTAO_PI_HALF);

		float iarc0 = (cos_norm + 2.0 * h0 * sin(n) - cos(2.0 * h0 - n)) * 0.25;
		float iarc1 = (cos_norm + 2.0 * h1 * sin(n) - cos(2.0 * h1 - n)) * 0.25;
		visibility += proj_norm_len * (iarc0 + iarc1);
	}

	visibility /= slice_count;
	visibility = pow(max(visibility, 0.0), u_consts.radius_params.w);
	visibility = max(0.03, visibility);

	float packed_vis = clamp(visibility / XE_GTAO_OCCLUSION_TERM_SCALE, 0.0, 1.0);
	imageStore(u_out_ao, pix_coord, vec4(packed_vis, 0.0, 0.0, 1.0));
}
"""


static func build_denoise_glsl(use_r8: bool) -> String:
	var fmt_q: String = "r8" if use_r8 else "rgba8"
	return COMMON_HEADER + """
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 1) uniform sampler2D u_source_ao;
layout(set = 0, binding = 2) uniform sampler2D u_source_edges;
layout(""" + fmt_q + """, set = 0, binding = 3) uniform writeonly image2D u_out_ao;

layout(push_constant, std430) uniform DenoisePush {
	int final_apply;
	int pad0;
	int pad1;
	int pad2;
} u_push;

vec4 XeGTAO_UnpackEdges(float packed_val) {
	uint p = uint(packed_val * 255.5);
	vec4 edges;
	edges.x = float((p >> 6u) & 3u) / 3.0;
	edges.y = float((p >> 4u) & 3u) / 3.0;
	edges.z = float((p >> 2u) & 3u) / 3.0;
	edges.w = float((p >> 0u) & 3u) / 3.0;
	return clamp(edges, 0.0, 1.0);
}

void main() {
	ivec2 pix_coord_base = ivec2(gl_GlobalInvocationID.xy) * ivec2(2, 1);
	ivec2 vp_size = ivec2(u_consts.viewport_info.xy + 0.5);
	if (pix_coord_base.x >= vp_size.x || pix_coord_base.y >= vp_size.y) {
		return;
	}
	ivec2 max_coord = vp_size - ivec2(1);

	bool final_apply = (u_push.final_apply != 0);
	float blur_amount = final_apply ? u_consts.tune_params.x : (u_consts.tune_params.x / 5.0);
	const float diag_weight = 0.85 * 0.5;

	for (int side = 0; side < 2; side++) {
		ivec2 pc = pix_coord_base + ivec2(side, 0);
		if (pc.x >= vp_size.x || pc.y >= vp_size.y) {
			continue;
		}

		vec4 edges_c = XeGTAO_UnpackEdges(texelFetch(u_source_edges, pc, 0).r);
		vec4 edges_l = XeGTAO_UnpackEdges(texelFetch(u_source_edges, clamp(pc + ivec2(-1,  0), ivec2(0), max_coord), 0).r);
		vec4 edges_r = XeGTAO_UnpackEdges(texelFetch(u_source_edges, clamp(pc + ivec2( 1,  0), ivec2(0), max_coord), 0).r);
		vec4 edges_t = XeGTAO_UnpackEdges(texelFetch(u_source_edges, clamp(pc + ivec2( 0, -1), ivec2(0), max_coord), 0).r);
		vec4 edges_b = XeGTAO_UnpackEdges(texelFetch(u_source_edges, clamp(pc + ivec2( 0,  1), ivec2(0), max_coord), 0).r);

		edges_c *= vec4(edges_l.y, edges_r.x, edges_t.w, edges_b.z);

		const float leak_threshold = 2.5;
		const float leak_strength = 0.5;
		float edginess = (clamp(4.0 - leak_threshold - dot(edges_c, vec4(1.0)), 0.0, 4.0) / (4.0 - leak_threshold)) * leak_strength;
		edges_c = clamp(edges_c + edginess, 0.0, 1.0);

		float weight_tl = diag_weight * (edges_c.x * edges_l.z + edges_c.z * edges_t.x);
		float weight_tr = diag_weight * (edges_c.z * edges_t.y + edges_c.y * edges_r.z);
		float weight_bl = diag_weight * (edges_c.w * edges_b.x + edges_c.x * edges_l.w);
		float weight_br = diag_weight * (edges_c.y * edges_r.w + edges_c.w * edges_b.y);

		float ao_c  = texelFetch(u_source_ao, pc, 0).r;
		float ao_l  = texelFetch(u_source_ao, clamp(pc + ivec2(-1,  0), ivec2(0), max_coord), 0).r;
		float ao_r  = texelFetch(u_source_ao, clamp(pc + ivec2( 1,  0), ivec2(0), max_coord), 0).r;
		float ao_t  = texelFetch(u_source_ao, clamp(pc + ivec2( 0, -1), ivec2(0), max_coord), 0).r;
		float ao_b  = texelFetch(u_source_ao, clamp(pc + ivec2( 0,  1), ivec2(0), max_coord), 0).r;
		float ao_tl = texelFetch(u_source_ao, clamp(pc + ivec2(-1, -1), ivec2(0), max_coord), 0).r;
		float ao_tr = texelFetch(u_source_ao, clamp(pc + ivec2( 1, -1), ivec2(0), max_coord), 0).r;
		float ao_bl = texelFetch(u_source_ao, clamp(pc + ivec2(-1,  1), ivec2(0), max_coord), 0).r;
		float ao_br = texelFetch(u_source_ao, clamp(pc + ivec2( 1,  1), ivec2(0), max_coord), 0).r;

		float sum_weight = blur_amount;
		float sum = ao_c * sum_weight;

		sum += ao_l  * edges_c.x; sum_weight += edges_c.x;
		sum += ao_r  * edges_c.y; sum_weight += edges_c.y;
		sum += ao_t  * edges_c.z; sum_weight += edges_c.z;
		sum += ao_b  * edges_c.w; sum_weight += edges_c.w;
		sum += ao_tl * weight_tl; sum_weight += weight_tl;
		sum += ao_tr * weight_tr; sum_weight += weight_tr;
		sum += ao_bl * weight_bl; sum_weight += weight_bl;
		sum += ao_br * weight_br; sum_weight += weight_br;

		float out_val = sum / max(1e-6, sum_weight);
		if (final_apply) {
			out_val *= XE_GTAO_OCCLUSION_TERM_SCALE;
		}
		imageStore(u_out_ao, pc, vec4(clamp(out_val, 0.0, 1.0), 0.0, 0.0, 1.0));
	}
}
"""


const ACCUM_GLSL: String = COMMON_HEADER + """
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(set = 0, binding = 1) uniform sampler2D u_working_depth;
layout(set = 0, binding = 2) uniform sampler2D u_final_ao;
layout(rgba16f, set = 0, binding = 3) uniform writeonly image2D u_history_out;
layout(set = 0, binding = 4) uniform sampler2D u_history_in;
layout(set = 0, binding = 5) uniform sampler2D u_velocity;  // Godot motion vectors (full res), when available

// Temporal accumulation with reprojection. History texels are (ao, viewZ, sampleCount, finalAO).
// Each pixel's view-space position is moved into last frame's view and the history is read
// there (bilinear, per-tap depth check), so the average carries on while the camera moves.
// Where the depth disagrees (newly visible surfaces) the history is dropped.
// Moving objects: where Godot's motion vectors disagree with the camera-only reprojection,
// the pixel belongs to a moving object; its history is read where the object was last frame
// and averaged over fewer frames. Moving objects also change the AO of static surfaces around
// them (contact shadows that appear or leave), so history far outside this frame's 3x3 AO
// range is clamped to it and its sample count cut, which removes shadow trails.
void main() {
	ivec2 pix_coord = ivec2(gl_GlobalInvocationID.xy);
	ivec2 vp_size = ivec2(u_consts.viewport_info.xy + 0.5);
	if (pix_coord.x >= vp_size.x || pix_coord.y >= vp_size.y) {
		return;
	}

	int base_mip = int(u_consts.full_viewport_info.z + 0.5);
	float view_z = texelFetch(u_working_depth, pix_coord, base_mip).r;
	if (view_z > u_consts.depth_unpack.w * 1.5) {
		imageStore(u_history_out, pix_coord, vec4(1.0, view_z, 0.0, 1.0));
		return;
	}

	float ao = clamp(texelFetch(u_final_ao, pix_coord, 0).r, 0.03, 1.0);
	float count_out = 1.0;
	float n_min = ao;
	float n_max = ao;
	for (int k = 0; k < 9; k++) {
		ivec2 c = clamp(pix_coord + ivec2(k % 3 - 1, k / 3 - 1), ivec2(0), vp_size - 1);
		float v = clamp(texelFetch(u_final_ao, c, 0).r, 0.03, 1.0);
		n_min = min(n_min, v);
		n_max = max(n_max, v);
	}

	if (u_consts.accum_params.z > 0.5 && u_consts.accum_params.y > 0.5) {
		float max_accum = max(1.0, u_consts.accum_params.w);
		vec2 uv = (vec2(pix_coord) + 0.5) * u_consts.viewport_info.zw;
		vec3 vp = XeGTAO_ComputeViewspacePosition(uv, view_z);   // +Z forward
		vec4 pv = u_consts.reproj_view * vec4(vp.x, vp.y, -vp.z, 1.0);
		float prev_z = -pv.z;
		vec4 pc = u_consts.prev_proj * pv;
		if (pc.w > 1e-6 && prev_z > 0.0) {
			vec2 pndc = pc.xy / pc.w;
			// Godot's projection can be y-flipped (Vulkan); follow its signs, as the depth
			// reconstruction above assumes +x right and +y up on screen.
			vec2 puv = vec2(0.5 + 0.5 * pndc.x * u_consts.reproj_params.z, 0.5 - 0.5 * pndc.y * u_consts.reproj_params.w);
			float tol = max(1e-3, prev_z * u_consts.reproj_params.y);
			bool moving = false;
			if (u_consts.motion_params.x > 0.5) {
				ivec2 full_size = ivec2(u_consts.full_viewport_info.xy + 0.5);
				ivec2 full_pix = u_consts.full_viewport_info.w > 0.5 ? pix_coord * 2 : pix_coord;
				full_pix = clamp(full_pix, ivec2(0), full_size - 1);
				vec2 vuv = uv + u_consts.motion_params.w * texelFetch(u_velocity, full_pix, 0).xy;
				// Static surfaces: the motion vector matches the camera reprojection (up to TAA
				// jitter and precision). More than half a pixel apart: the object itself moved.
				if (length((vuv - puv) * u_consts.viewport_info.xy) > 0.5) {
					moving = true;
					puv = vuv;
					// Its depth last frame is unknown (it may have moved toward the camera).
					tol = max(tol, prev_z * 0.1);
				}
			}
			vec2 f = puv * u_consts.viewport_info.xy - 0.5;
			ivec2 c0 = ivec2(floor(f));
			vec2 fr = f - vec2(c0);
			float w_sum = 0.0;
			float ao_sum = 0.0;
			float count_sum = 0.0;
			for (int j = 0; j < 4; j++) {
				ivec2 o = ivec2(j & 1, j >> 1);
				ivec2 c = c0 + o;
				if (c.x < 0 || c.y < 0 || c.x >= vp_size.x || c.y >= vp_size.y) {
					continue;
				}
				vec4 h = texelFetch(u_history_in, c, 0);
				if (h.b < 0.5 || abs(h.g - prev_z) > tol) {
					continue;
				}
				float w = (o.x == 1 ? fr.x : 1.0 - fr.x) * (o.y == 1 ? fr.y : 1.0 - fr.y);
				w_sum += w;
				ao_sum += w * h.r;
				count_sum += w * h.b;
			}
			if (w_sum > 1e-3) {
				float prev_ao = ao_sum / w_sum;
				float prev_count = count_sum / w_sum;
				float motion_cap = clamp(u_consts.motion_params.y, 1.0, max_accum);
				if (moving) {
					prev_count = min(prev_count, motion_cap - 1.0);
				}
				float margin = u_consts.motion_params.z;
				if (margin < 0.0) {  // clamping off
					n_min = 0.0;
					n_max = 1.0;
					margin = 1.0;
				}
				bool in_range = prev_ao >= n_min && prev_ao <= n_max;
				if (prev_ao < n_min - margin || prev_ao > n_max + margin) {
					// The AO here changed a lot (a moving object's shadow came or went): drop
					// most of the history so the new value shows within a few frames.
					prev_count = min(prev_count, max(1.0, motion_cap * 0.5));
				}
				// Clamp to this frame's local range; small leftovers fade instead of staying.
				prev_ao = clamp(prev_ao, n_min, n_max);
				if (in_range && !moving && u_consts.reproj_params.x > 0.5 && prev_count >= max_accum - 0.01) {
					// Converged and the camera is still: keep the result, don't add more noise.
					ao = prev_ao;
					count_out = prev_count;
				} else {
					count_out = min(prev_count + 1.0, max_accum);
					ao = mix(prev_ao, ao, 1.0 / count_out);
				}
			}
		}
	}

	float shaped_ao = clamp(mix(1.0, ao, clamp(u_consts.scale_params.z, 0.0, 2.0)), 0.03, 1.0);
	if (u_consts.quality_params.w < 0.5 && u_consts.fog_params.x > 0.5) {
		float fog_f = clamp((view_z - u_consts.fog_params.y) / max(1e-3, u_consts.fog_params.z - u_consts.fog_params.y), 0.0, 1.0);
		shaped_ao = mix(shaped_ao, 1.0, fog_f);
	}

	imageStore(u_history_out, pix_coord, vec4(ao, view_z, count_out, shaped_ao));
}
"""


const APPLY_COMMON: String = COMMON_HEADER + """
float XeGTAO_SampleHistoryAO(ivec2 full_pix, float full_view_z, sampler2D hist_tex) {
	if (u_consts.full_viewport_info.w < 0.5) {
		return clamp(texelFetch(hist_tex, full_pix, 0).a, 0.03, 1.0);
	}
	ivec2 ao_size = ivec2(u_consts.viewport_info.xy + 0.5);
	ivec2 max_ao = max(ao_size - ivec2(1), ivec2(0));
	vec2 hf = (vec2(full_pix) + 0.5) * 0.5 - 0.5;
	ivec2 c00 = clamp(ivec2(floor(hf)), ivec2(0), max_ao);
	vec2 f = clamp(hf - floor(hf), vec2(0.0), vec2(1.0));
	ivec2 c10 = clamp(c00 + ivec2(1, 0), ivec2(0), max_ao);
	ivec2 c01 = clamp(c00 + ivec2(0, 1), ivec2(0), max_ao);
	ivec2 c11 = clamp(c00 + ivec2(1, 1), ivec2(0), max_ao);

	vec4 s00 = texelFetch(hist_tex, c00, 0);
	vec4 s10 = texelFetch(hist_tex, c10, 0);
	vec4 s01 = texelFetch(hist_tex, c01, 0);
	vec4 s11 = texelFetch(hist_tex, c11, 0);

	float inv_z = 1.0 / max(0.05, full_view_z);
	float dz00 = abs(full_view_z - s00.g) * inv_z;
	float dz10 = abs(full_view_z - s10.g) * inv_z;
	float dz01 = abs(full_view_z - s01.g) * inv_z;
	float dz11 = abs(full_view_z - s11.g) * inv_z;

	float w00 = ((1.0 - f.x) * (1.0 - f.y)) / (1e-4 + dz00 * dz00 * 180.0);
	float w10 = (f.x * (1.0 - f.y)) / (1e-4 + dz10 * dz10 * 180.0);
	float w01 = ((1.0 - f.x) * f.y) / (1e-4 + dz01 * dz01 * 180.0);
	float w11 = (f.x * f.y) / (1e-4 + dz11 * dz11 * 180.0);

	float w_sum = w00 + w10 + w01 + w11;
	return clamp((s00.a * w00 + s10.a * w10 + s01.a * w01 + s11.a * w11) / max(1e-6, w_sum), 0.03, 1.0);
}
"""


const APPLY_COMPUTE_GLSL: String = APPLY_COMMON + """
layout(local_size_x = 8, local_size_y = 8, local_size_z = 1) in;

layout(rgba16f, set = 0, binding = 1) uniform image2D u_color_image;
layout(set = 0, binding = 2) uniform sampler2D u_working_depth;
layout(set = 0, binding = 3) uniform sampler2D u_history_ao;

void main() {
	ivec2 full_pix = ivec2(gl_GlobalInvocationID.xy);
	ivec2 full_size = ivec2(u_consts.full_viewport_info.xy + 0.5);
	if (full_pix.x >= full_size.x || full_pix.y >= full_size.y) {
		return;
	}

	float full_view_z = texelFetch(u_working_depth, full_pix, 0).r;
	if (full_view_z > u_consts.depth_unpack.w * 1.5) {
		return;
	}

	float ao = XeGTAO_SampleHistoryAO(full_pix, full_view_z, u_history_ao);

	if (u_consts.quality_params.w > 0.5) {
		imageStore(u_color_image, full_pix, vec4(vec3(ao), 1.0));
		return;
	}

	vec4 color = imageLoad(u_color_image, full_pix);

	// Jimenez et al. 2016 Multi-Bounce GTAO color approximation.
	vec3 albedo = clamp(color.rgb / max(1.0, max(color.r, max(color.g, color.b))), 0.0, 1.0);
	vec3 a =  2.0404 * albedo - 0.3324;
	vec3 b = -4.7951 * albedo + 0.6417;
	vec3 c =  2.7552 * albedo + 0.6903;
	vec3 mb_ao = max(vec3(ao), ((ao * a + b) * ao + c) * ao);
	vec3 final_ao = mix(vec3(ao), mb_ao, clamp(u_consts.scale_params.w, 0.0, 1.0));

	// Gentle direct-sun / highlight preservation in linear HDR space.
	float lum = dot(color.rgb, vec3(0.2126, 0.7152, 0.0722));
	float highlight_keep = smoothstep(0.65, 2.2, lum) * 0.30;
	final_ao = mix(final_ao, vec3(1.0), highlight_keep);

	color.rgb *= final_ao;
	imageStore(u_color_image, full_pix, color);
}
"""


const APPLY_RASTER_VERT_GLSL: String = """#version 450

void main() {
	vec2 pos = vec2((gl_VertexIndex == 1) ? 3.0 : -1.0, (gl_VertexIndex == 2) ? 3.0 : -1.0);
	gl_Position = vec4(pos, 0.0, 1.0);
}
"""


const APPLY_RASTER_FRAG_GLSL: String = APPLY_COMMON + """
layout(location = 0) out vec4 out_color;

layout(set = 0, binding = 1) uniform sampler2D u_working_depth;
layout(set = 0, binding = 2) uniform sampler2D u_history_ao;

void main() {
	ivec2 full_pix = ivec2(gl_FragCoord.xy);
	ivec2 full_size = ivec2(u_consts.full_viewport_info.xy + 0.5);
	if (full_pix.x >= full_size.x || full_pix.y >= full_size.y) {
		out_color = vec4(1.0);
		return;
	}

	float full_view_z = texelFetch(u_working_depth, full_pix, 0).r;
	if (full_view_z > u_consts.depth_unpack.w * 1.5) {
		out_color = vec4(1.0);
		return;
	}

	float ao = XeGTAO_SampleHistoryAO(full_pix, full_view_z, u_history_ao);
	out_color = vec4(vec3(ao), 1.0);
}
"""
