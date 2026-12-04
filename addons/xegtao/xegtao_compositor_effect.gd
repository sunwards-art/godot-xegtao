@tool
class_name XeGTAOCompositorEffect
extends CompositorEffect

## Port of Intel XeGTAO (https://github.com/GameTechDev/XeGTAO, Source/), MIT licence,
## Copyright (C) 2016-2021 Intel Corporation. Godot port and changes: Copyright (c) 2026
## Sunwards, MIT licence. See LICENSE and LICENSE-XEGTAO.
##
## Intel XeGTAO (Ground Truth Ambient Occlusion) implemented as a Godot 4.7
## Forward+ & Forward Mobile CompositorEffect:
##   1. Depth prefilter -> 5-mip R32F viewspace depth pyramid (supports 2D & MSAA 2DMS)
##   2. Horizon-based main pass (Hilbert-R2 noise, full-res or half-res, R8 or RGBA8)
##   3. Edge-aware spatial denoise
##   4. Reprojected accumulation (camera + motion vectors), history clamp, shaping (RGBA16F)
##   5. Full-res composite with bilateral upsampling (compute on Forward+, raster multiply on Mobile)

const XeGTAOShadersScript := preload("res://addons/xegtao/xegtao_shaders.gd")
const DEPTH_MIP_LEVELS: int = 5
const GROUP_SIZE: int = 8
const UBO_BYTES: int = 336  # 12 vec4 + 2 mat4 + 1 vec4, see COMMON_HEADER
## Sign applied to Godot's velocity buffer to get last frame's UV (prev_uv = uv + sign * velocity).
var velocity_sign: float = 1.0

@export_range(0, 3, 1) var quality_level: int = 2 # 0: Low (1x2), 1: Medium (2x2), 2: High (3x4), 3: Ultra (9x3)
@export_range(0, 3, 1) var denoise_passes: int = 2 # 2 passes matches MSAA without TAA
@export var half_res_ao: bool = false # Half-res depth-bilateral AO (recommended for tablets/mobile)
@export var effect_radius: float = 0.85
@export var radius_multiplier: float = 1.457
@export var falloff_range: float = 0.615
@export var sample_distribution_power: float = 2.0
@export var thin_occluder_compensation: float = 0.12
@export var final_value_power: float = 2.0
@export var depth_mip_sampling_offset: float = 3.30
@export var min_screen_radius_px: float = 48.0
@export var max_screen_radius_px: float = 144.0
@export var interactive_max_screen_radius_px: float = 96.0
@export var max_effect_radius: float = 32.0
@export_range(1, 64, 1) var max_accum_frames: int = 32
## Frames averaged while the camera moves. History is reprojected, so moving shots stay
## clean too; fewer frames here means less lag on fast moves.
@export_range(1, 64, 1) var motion_accum_frames: int = 8
## Use Godot's motion vectors so moving objects keep clean AO (Forward+ only; costs a
## velocity buffer). Off: moving objects fall back to history clamping alone.
@export var use_motion_vectors: bool = true:
	set(value):
		use_motion_vectors = value
		needs_motion_vectors = value
## Clamp the history to this frame's local AO range, so shadows of moving objects don't
## leave trails. Off: the history is only checked against depth.
@export var history_clamp: bool = true
## How far (in AO units) the history may sit outside this frame's local AO range before it
## counts as stale and gets clamped. Lower clears moving shadows faster but lets more noise in.
@export_range(0.0, 0.5, 0.01) var history_clamp_margin: float = 0.08
@export var ao_intensity: float = 1.0
@export var multi_bounce_strength: float = 0.20
var fog_enabled: bool = false
var fog_begin: float = 12.0
var fog_end: float = 55.0
var interactive_mode: bool = false
var debug_ao_only: bool = false

var _rd: RenderingDevice = null
var _initialized: bool = false
var _init_failed: bool = false
var _use_r8_storage: bool = true

var _shader_prefilter: RID
var _pipe_prefilter: RID
var _shader_prefilter_ms: RID
var _pipe_prefilter_ms: RID
var _shader_main: RID
var _pipe_main: RID
var _shader_denoise: RID
var _pipe_denoise: RID
var _shader_accum: RID
var _pipe_accum: RID
var _shader_apply: RID
var _pipe_apply: RID
var _shader_apply_raster: RID
var _raster_pipes: Dictionary = {} # "fb_fmt_debug" -> RID

var _point_sampler: RID
var _ubo: RID

var _tex_size: Vector2i = Vector2i.ZERO
var _ao_size: Vector2i = Vector2i.ZERO
var _tex_half_res: bool = false
var _tex_depth: RID
var _tex_depth_mips: Array[RID] = []
var _tex_edges: RID
var _tex_ao_a: RID
var _tex_ao_b: RID
var _tex_ao_history: RID  # the one written this frame (applied, read back)
var _tex_ao_history_pair: Array[RID] = [RID(), RID()]
var _history_index: int = 0
var _history_valid: bool = false
var _frame_index: int = 0
var _last_ao_rid: RID
var _accum_frame: int = 0
var _reset_generation: int = 0
var _applied_reset_generation: int = -1
var _has_prev_cam: bool = false
var _prev_cam_xf: Transform3D = Transform3D.IDENTITY
var _prev_proj: Projection = Projection.IDENTITY


func _init() -> void:
	effect_callback_type = CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT
	access_resolved_color = true
	var is_mobile_renderer: bool = (RenderingServer.get_current_rendering_method() == "mobile")
	access_resolved_depth = not is_mobile_renderer
	needs_normal_roughness = not is_mobile_renderer
	needs_motion_vectors = use_motion_vectors and not is_mobile_renderer


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _rd != null:
		for mip_rid: RID in _tex_depth_mips:
			if mip_rid.is_valid():
				_rd.free_rid(mip_rid)
		_tex_depth_mips.clear()
		for rp: Variant in _raster_pipes.values():
			if rp is RID and (rp as RID).is_valid():
				_rd.free_rid(rp as RID)
		_raster_pipes.clear()
		for r: RID in [
			_tex_depth, _tex_edges, _tex_ao_a, _tex_ao_b, _tex_ao_history_pair[0], _tex_ao_history_pair[1],
			_pipe_prefilter, _shader_prefilter,
			_pipe_prefilter_ms, _shader_prefilter_ms,
			_pipe_main, _shader_main,
			_pipe_denoise, _shader_denoise,
			_pipe_accum, _shader_accum,
			_pipe_apply, _shader_apply,
			_shader_apply_raster,
			_point_sampler, _ubo,
		]:
			if r.is_valid():
				_rd.free_rid(r)
		_rd = null
		_initialized = false


func _cleanup_textures() -> void:
	if _rd == null:
		return
	for mip_rid: RID in _tex_depth_mips:
		if mip_rid.is_valid():
			_rd.free_rid(mip_rid)
	_tex_depth_mips.clear()
	for r: RID in [_tex_depth, _tex_edges, _tex_ao_a, _tex_ao_b, _tex_ao_history_pair[0], _tex_ao_history_pair[1]]:
		if r.is_valid():
			_rd.free_rid(r)
	_tex_depth = RID()
	_tex_edges = RID()
	_tex_ao_a = RID()
	_tex_ao_b = RID()
	_tex_ao_history = RID()
	_tex_ao_history_pair = [RID(), RID()]
	_history_valid = false
	_last_ao_rid = RID()
	_tex_size = Vector2i.ZERO
	_ao_size = Vector2i.ZERO
	_has_prev_cam = false
	_accum_frame = 0


func _cleanup_all() -> void:
	_cleanup_textures()
	if _rd == null:
		return
	for rp: Variant in _raster_pipes.values():
		if rp is RID and (rp as RID).is_valid():
			_rd.free_rid(rp as RID)
	_raster_pipes.clear()
	for r: RID in [
		_pipe_prefilter, _shader_prefilter,
		_pipe_prefilter_ms, _shader_prefilter_ms,
		_pipe_main, _shader_main,
		_pipe_denoise, _shader_denoise,
		_pipe_accum, _shader_accum,
		_pipe_apply, _shader_apply,
		_shader_apply_raster,
		_point_sampler, _ubo,
	]:
		if r.is_valid():
			_rd.free_rid(r)
	_pipe_prefilter = RID()
	_shader_prefilter = RID()
	_pipe_prefilter_ms = RID()
	_shader_prefilter_ms = RID()
	_pipe_main = RID()
	_shader_main = RID()
	_pipe_denoise = RID()
	_shader_denoise = RID()
	_pipe_accum = RID()
	_shader_accum = RID()
	_pipe_apply = RID()
	_shader_apply = RID()
	_shader_apply_raster = RID()
	_point_sampler = RID()
	_ubo = RID()
	_initialized = false


func _compile_compute(label: String, glsl_source: String) -> Array[RID]:
	var src := RDShaderSource.new()
	src.language = RenderingDevice.SHADER_LANGUAGE_GLSL
	src.set_stage_source(RenderingDevice.SHADER_STAGE_COMPUTE, glsl_source)
	var spirv: RDShaderSPIRV = _rd.shader_compile_spirv_from_source(src)
	var err: String = spirv.compile_error_compute
	if not err.is_empty():
		push_error("XeGTAO %s GLSL compile error:\n%s" % [label, err])
		return [RID(), RID()]
	var shader_rid: RID = _rd.shader_create_from_spirv(spirv, "XeGTAO_" + label)
	if not shader_rid.is_valid():
		push_error("XeGTAO %s failed to create shader from SPIR-V" % label)
		return [RID(), RID()]
	var pipe_rid: RID = _rd.compute_pipeline_create(shader_rid)
	if not pipe_rid.is_valid():
		_rd.free_rid(shader_rid)
		push_error("XeGTAO %s failed to create compute pipeline" % label)
		return [RID(), RID()]
	return [shader_rid, pipe_rid]


func _compile_raster(label: String, vert_glsl: String, frag_glsl: String) -> RID:
	var src := RDShaderSource.new()
	src.language = RenderingDevice.SHADER_LANGUAGE_GLSL
	src.set_stage_source(RenderingDevice.SHADER_STAGE_VERTEX, vert_glsl)
	src.set_stage_source(RenderingDevice.SHADER_STAGE_FRAGMENT, frag_glsl)
	var spirv: RDShaderSPIRV = _rd.shader_compile_spirv_from_source(src)
	if not spirv.compile_error_vertex.is_empty():
		push_error("XeGTAO %s vertex compile error:\n%s" % [label, spirv.compile_error_vertex])
		return RID()
	if not spirv.compile_error_fragment.is_empty():
		push_error("XeGTAO %s fragment compile error:\n%s" % [label, spirv.compile_error_fragment])
		return RID()
	var shader_rid: RID = _rd.shader_create_from_spirv(spirv, "XeGTAO_" + label)
	if not shader_rid.is_valid():
		push_error("XeGTAO %s failed to create raster shader from SPIR-V" % label)
	return shader_rid


func _get_or_create_raster_pipeline(fb_fmt: int, is_debug: bool) -> RID:
	var key: String = "%d_%d" % [fb_fmt, 1 if is_debug else 0]
	if _raster_pipes.has(key):
		return _raster_pipes[key] as RID
	var rast := RDPipelineRasterizationState.new()
	rast.cull_mode = RenderingDevice.POLYGON_CULL_DISABLED
	var ms := RDPipelineMultisampleState.new()
	var ds := RDPipelineDepthStencilState.new()
	var bs := RDPipelineColorBlendState.new()
	var att := RDPipelineColorBlendStateAttachment.new()
	att.write_r = true
	att.write_g = true
	att.write_b = true
	att.write_a = true
	if is_debug:
		att.enable_blend = false
	else:
		att.enable_blend = true
		att.src_color_blend_factor = RenderingDevice.BLEND_FACTOR_DST_COLOR
		att.dst_color_blend_factor = RenderingDevice.BLEND_FACTOR_ZERO
		att.color_blend_op = RenderingDevice.BLEND_OP_ADD
		att.src_alpha_blend_factor = RenderingDevice.BLEND_FACTOR_ZERO
		att.dst_alpha_blend_factor = RenderingDevice.BLEND_FACTOR_ONE
		att.alpha_blend_op = RenderingDevice.BLEND_OP_ADD
	bs.attachments = [att]
	var pipe: RID = _rd.render_pipeline_create(
		_shader_apply_raster,
		fb_fmt,
		RenderingDevice.INVALID_FORMAT_ID,
		RenderingDevice.RENDER_PRIMITIVE_TRIANGLES,
		rast,
		ms,
		ds,
		bs
	)
	if pipe.is_valid():
		_raster_pipes[key] = pipe
	return pipe


func _ensure_initialized() -> bool:
	if _initialized:
		return true
	if _init_failed:
		return false
	_rd = RenderingServer.get_rendering_device()
	if _rd == null:
		_init_failed = true
		if DisplayServer.get_name() != "headless":
			enabled = false
		return false

	_use_r8_storage = _rd.texture_is_format_supported_for_usage(
		RenderingDevice.DATA_FORMAT_R8_UNORM,
		RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT
	)

	var r_pref: Array[RID] = _compile_compute("PrefilterDepths", XeGTAOShadersScript.build_prefilter_glsl(false))
	var r_pref_ms: Array[RID] = _compile_compute("PrefilterDepthsMS", XeGTAOShadersScript.build_prefilter_glsl(true))
	var r_main: Array[RID] = _compile_compute("MainPass", XeGTAOShadersScript.build_main_pass_glsl(_use_r8_storage))
	var r_den: Array[RID] = _compile_compute("Denoise", XeGTAOShadersScript.build_denoise_glsl(_use_r8_storage))
	var r_acc: Array[RID] = _compile_compute("Accum", XeGTAOShadersScript.ACCUM_GLSL)
	var r_app: Array[RID] = _compile_compute("Apply", XeGTAOShadersScript.APPLY_COMPUTE_GLSL)
	var r_rast: RID = _compile_raster("ApplyRaster", XeGTAOShadersScript.APPLY_RASTER_VERT_GLSL, XeGTAOShadersScript.APPLY_RASTER_FRAG_GLSL)

	_shader_prefilter = r_pref[0]; _pipe_prefilter = r_pref[1]
	_shader_prefilter_ms = r_pref_ms[0]; _pipe_prefilter_ms = r_pref_ms[1]
	_shader_main = r_main[0]; _pipe_main = r_main[1]
	_shader_denoise = r_den[0]; _pipe_denoise = r_den[1]
	_shader_accum = r_acc[0]; _pipe_accum = r_acc[1]
	_shader_apply = r_app[0]; _pipe_apply = r_app[1]
	_shader_apply_raster = r_rast

	if not (
		_pipe_prefilter.is_valid()
		and _pipe_prefilter_ms.is_valid()
		and _pipe_main.is_valid()
		and _pipe_denoise.is_valid()
		and _pipe_accum.is_valid()
		and _pipe_apply.is_valid()
		and _shader_apply_raster.is_valid()
	):
		_init_failed = true
		_cleanup_all()
		return false

	var samp := RDSamplerState.new()
	samp.mag_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
	samp.min_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
	samp.mip_filter = RenderingDevice.SAMPLER_FILTER_NEAREST
	samp.repeat_u = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	samp.repeat_v = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	samp.repeat_w = RenderingDevice.SAMPLER_REPEAT_MODE_CLAMP_TO_EDGE
	samp.min_lod = 0.0
	samp.max_lod = 100.0
	_point_sampler = _rd.sampler_create(samp)

	var initial_ubo := PackedByteArray()
	initial_ubo.resize(UBO_BYTES)
	_ubo = _rd.uniform_buffer_create(UBO_BYTES, initial_ubo)

	_initialized = _point_sampler.is_valid() and _ubo.is_valid()
	if not _initialized:
		_init_failed = true
		_cleanup_all()
	return _initialized


func _ensure_textures(sz: Vector2i) -> bool:
	var ao_sz: Vector2i = Vector2i(maxi(1, sz.x >> 1), maxi(1, sz.y >> 1)) if half_res_ao else sz
	if _tex_size == sz and _ao_size == ao_sz and _tex_half_res == half_res_ao \
			and _tex_depth.is_valid() and _tex_edges.is_valid() and _tex_ao_a.is_valid() \
			and _tex_ao_b.is_valid() and _tex_ao_history.is_valid():
		return true
	_cleanup_textures()
	if sz.x <= 0 or sz.y <= 0:
		return false

	var depth_fmt := RDTextureFormat.new()
	depth_fmt.texture_type = RenderingDevice.TEXTURE_TYPE_2D
	depth_fmt.format = RenderingDevice.DATA_FORMAT_R32_SFLOAT
	depth_fmt.width = sz.x
	depth_fmt.height = sz.y
	depth_fmt.depth = 1
	depth_fmt.array_layers = 1
	depth_fmt.mipmaps = DEPTH_MIP_LEVELS
	depth_fmt.samples = RenderingDevice.TEXTURE_SAMPLES_1
	depth_fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	_tex_depth = _rd.texture_create(depth_fmt, RDTextureView.new())
	if not _tex_depth.is_valid():
		_cleanup_textures()
		return false

	for mip: int in range(DEPTH_MIP_LEVELS):
		var mip_rid: RID = _rd.texture_create_shared_from_slice(
			RDTextureView.new(),
			_tex_depth,
			0,
			mip,
			1,
			RenderingDevice.TEXTURE_SLICE_2D
		)
		if not mip_rid.is_valid():
			_cleanup_textures()
			return false
		_tex_depth_mips.append(mip_rid)

	var ao_fmt := RDTextureFormat.new()
	ao_fmt.texture_type = RenderingDevice.TEXTURE_TYPE_2D
	ao_fmt.format = RenderingDevice.DATA_FORMAT_R8_UNORM if _use_r8_storage else RenderingDevice.DATA_FORMAT_R8G8B8A8_UNORM
	ao_fmt.width = ao_sz.x
	ao_fmt.height = ao_sz.y
	ao_fmt.depth = 1
	ao_fmt.array_layers = 1
	ao_fmt.mipmaps = 1
	ao_fmt.samples = RenderingDevice.TEXTURE_SAMPLES_1
	ao_fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT

	_tex_edges = _rd.texture_create(ao_fmt, RDTextureView.new())
	_tex_ao_a = _rd.texture_create(ao_fmt, RDTextureView.new())
	_tex_ao_b = _rd.texture_create(ao_fmt, RDTextureView.new())

	var hist_fmt := RDTextureFormat.new()
	hist_fmt.texture_type = RenderingDevice.TEXTURE_TYPE_2D
	hist_fmt.format = RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT
	hist_fmt.width = ao_sz.x
	hist_fmt.height = ao_sz.y
	hist_fmt.depth = 1
	hist_fmt.array_layers = 1
	hist_fmt.mipmaps = 1
	hist_fmt.samples = RenderingDevice.TEXTURE_SAMPLES_1
	hist_fmt.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT | RenderingDevice.TEXTURE_USAGE_CAN_COPY_FROM_BIT
	_tex_ao_history_pair = [_rd.texture_create(hist_fmt, RDTextureView.new()), _rd.texture_create(hist_fmt, RDTextureView.new())]
	_tex_ao_history = _tex_ao_history_pair[0]
	_history_index = 0
	_history_valid = false

	if not (_tex_edges.is_valid() and _tex_ao_a.is_valid() and _tex_ao_b.is_valid()
			and _tex_ao_history_pair[0].is_valid() and _tex_ao_history_pair[1].is_valid()):
		_cleanup_textures()
		return false

	_tex_size = sz
	_ao_size = ao_sz
	_tex_half_res = half_res_ao
	_has_prev_cam = false
	_accum_frame = 0
	return true


func set_interactive_mode(active: bool) -> void:
	if interactive_mode == active:
		return
	interactive_mode = active
	reset_accumulation()


func reset_accumulation() -> void:
	_reset_generation += 1


## Call when objects moved but the camera did not, if you only redraw while
## needs_more_accumulation() is true. Keeps the history (it is reprojected and clamped)
## and asks for another full set of frames so the affected areas converge again.
func notify_scene_changed() -> void:
	_accum_frame = 0


func needs_more_accumulation() -> bool:
	return enabled and _initialized and (not interactive_mode) and max_accum_frames > 1 and (_applied_reset_generation != _reset_generation or _accum_frame < max_accum_frames)


func get_accum_frame() -> int:
	return _accum_frame


static func _proj_equal_approx(a: Projection, b: Projection) -> bool:
	return a.x.is_equal_approx(b.x) and a.y.is_equal_approx(b.y) and a.z.is_equal_approx(b.z) and a.w.is_equal_approx(b.w)


func _quality_slices_steps() -> Vector2:
	match clampi(quality_level, 0, 3):
		0:
			return Vector2(1.0, 2.0)
		1:
			return Vector2(2.0, 2.0)
		2:
			return Vector2(3.0, 4.0)
		_:
			return Vector2(9.0, 3.0)


func _update_ubo(sz: Vector2i, ao_sz: Vector2i, is_half: bool, proj: Projection, has_normal: bool, is_interactive: bool,
		history_valid: bool, accum_enabled: bool, accum_cap: int, camera_still: bool, reproj_view: Projection, prev_proj: Projection,
		has_velocity: bool) -> void:
	var inv_proj: Projection = proj.inverse()
	var is_ortho: bool = absf(proj.w.w) > 0.5

	var p_near: Vector4 = inv_proj * Vector4(0.0, 0.0, 1.0, 1.0)
	var p_far: Vector4 = inv_proj * Vector4(0.0, 0.0, 0.0, 1.0)
	var z_near: float = -p_near.z / p_near.w if absf(p_near.w) > 1e-8 else 0.05
	var z_far: float = -p_far.z / p_far.w if absf(p_far.w) > 1e-8 else 20000.0
	z_near = maxf(0.0001, absf(z_near))
	z_far = maxf(z_near + 0.01, absf(z_far))

	var depth_mul: float = (z_near * z_far) / (z_far - z_near)
	var depth_add: float = z_near / (z_far - z_near)

	var tan_half_x: float = 1.0 / maxf(1e-7, absf(proj.x.x))
	var tan_half_y: float = 1.0 / maxf(1e-7, absf(proj.y.y))
	var ndc_mul_x: float = tan_half_x * 2.0
	var ndc_mul_y: float = tan_half_y * -2.0
	var ndc_add_x: float = -tan_half_x
	var ndc_add_y: float = tan_half_y

	var ao_px_w: float = 1.0 / float(ao_sz.x)
	var ao_px_h: float = 1.0 / float(ao_sz.y)

	var denoise_beta: float = 0.8 if is_interactive else (1e4 if denoise_passes <= 0 else 1.2)
	var inter_ss: Vector2 = Vector2(1.0, 2.0) if quality_level <= 1 else Vector2(2.0, 2.0)
	var ss: Vector2 = inter_ss if is_interactive else _quality_slices_steps()
	var res_scale: float = 0.5 if is_half else 1.0
	var max_px: float = (interactive_max_screen_radius_px if is_interactive else max_screen_radius_px) * res_scale
	var min_px: float = min_screen_radius_px * res_scale
	var noise_index: float = 0.0 if is_interactive else float(_frame_index % 64)

	var f := PackedFloat32Array([
		# viewport_info (AO resolution)
		float(ao_sz.x), float(ao_sz.y), ao_px_w, ao_px_h,
		# depth_unpack
		depth_mul, depth_add, z_near, z_far,
		# ndc_to_view_mul_add
		ndc_mul_x, ndc_mul_y, ndc_add_x, ndc_add_y,
		# ndc_pixel_and_flags
		ndc_mul_x * ao_px_w, ndc_mul_y * ao_px_h, 1.0 if is_ortho else 0.0, noise_index,
		# radius_params
		maxf(0.01, effect_radius), clampf(falloff_range, 0.01, 0.99), clampf(radius_multiplier, 0.3, 3.0), clampf(final_value_power, 0.5, 5.0),
		# tune_params
		denoise_beta, clampf(sample_distribution_power, 1.0, 3.0), clampf(thin_occluder_compensation, 0.0, 0.7), clampf(depth_mip_sampling_offset, 0.0, 8.0),
		# scale_params
		maxf(0.0, min_px), maxf(effect_radius, max_effect_radius), clampf(ao_intensity, 0.0, 2.0), clampf(multi_bounce_strength, 0.0, 1.0),
		# quality_params
		ss.x, ss.y, 1.0 if has_normal else 0.0, 1.0 if debug_ao_only else 0.0,
		# fog_params
		1.0 if fog_enabled else 0.0, fog_begin, fog_end, 0.0,
		# accum_params
		maxf(0.0, max_px), 1.0 if history_valid else 0.0, 1.0 if accum_enabled else 0.0, float(maxi(1, accum_cap)),
		# full_viewport_info
		float(sz.x), float(sz.y), 1.0 if is_half else 0.0, 1.0 if is_half else 0.0,
		# reproj_params
		1.0 if camera_still else 0.0, 0.02, signf(prev_proj.x.x) if prev_proj.x.x != 0.0 else 1.0, signf(prev_proj.y.y) if prev_proj.y.y != 0.0 else 1.0,
	])
	for m: Projection in [reproj_view, prev_proj]:  # std140 mat4, column-major
		for col: Vector4 in [m.x, m.y, m.z, m.w]:
			f.append_array([col.x, col.y, col.z, col.w])
	# motion_params
	f.append_array([1.0 if has_velocity else 0.0, float(clampi(motion_accum_frames, 1, maxi(1, max_accum_frames))),
		maxf(0.0, history_clamp_margin) if history_clamp else -1.0, velocity_sign])
	var bytes: PackedByteArray = f.to_byte_array()
	_rd.buffer_update(_ubo, 0, bytes.size(), bytes)


func get_last_ao_image() -> Image:
	if _rd == null or _ao_size.x <= 0 or _ao_size.y <= 0:
		return null
	if _tex_ao_history.is_valid():
		# History texels are (raw AO, view Z, sample count, final AO) as half floats.
		# The final AO, what gets applied to the image, is the alpha channel.
		# Capture/debug helper: it loops over every AO texel, so don't call it per frame.
		var hdata: PackedByteArray = _rd.texture_get_data(_tex_ao_history, 0)
		var texels: int = _ao_size.x * _ao_size.y
		if hdata.size() >= texels * 8:
			var ao_bytes := PackedByteArray()
			ao_bytes.resize(texels)
			for i: int in range(texels):
				ao_bytes[i] = int(clampf(hdata.decode_half(i * 8 + 6), 0.0, 1.0) * 255.0 + 0.5)
			return Image.create_from_data(_ao_size.x, _ao_size.y, false, Image.FORMAT_R8, ao_bytes)
	if not _last_ao_rid.is_valid():
		return null
	var data: PackedByteArray = _rd.texture_get_data(_last_ao_rid, 0)
	if data.is_empty():
		return null
	var raw_fmt: int = Image.FORMAT_R8 if _use_r8_storage else Image.FORMAT_RGBA8
	var img := Image.create_from_data(_ao_size.x, _ao_size.y, false, raw_fmt as Image.Format, data)
	if img != null and not _use_r8_storage:
		img.convert(Image.FORMAT_R8)
	return img


func _u_uniform_buffer(binding: int, buf: RID) -> RDUniform:
	var u := RDUniform.new()
	u.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	u.binding = binding
	u.add_id(buf)
	return u


func _u_sampler_tex(binding: int, tex: RID) -> RDUniform:
	var u := RDUniform.new()
	u.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	u.binding = binding
	u.add_id(_point_sampler)
	u.add_id(tex)
	return u


func _u_image(binding: int, tex: RID) -> RDUniform:
	var u := RDUniform.new()
	u.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u.binding = binding
	u.add_id(tex)
	return u


func _render_callback(p_effect_callback_type: int, p_render_data: RenderData) -> void:
	if p_effect_callback_type != CompositorEffect.EFFECT_CALLBACK_TYPE_POST_TRANSPARENT:
		return
	if not _ensure_initialized():
		return
	var rsb := p_render_data.get_render_scene_buffers() as RenderSceneBuffersRD
	if rsb == null:
		return
	var sz: Vector2i = rsb.get_internal_size()
	if sz.x <= 0 or sz.y <= 0:
		return
	if not _ensure_textures(sz):
		return

	var rsd: RenderSceneData = p_render_data.get_render_scene_data()
	if rsd == null:
		return
	var view_count: int = rsb.get_view_count()
	var is_mobile_renderer: bool = (RenderingServer.get_current_rendering_method() == "mobile")
	var has_nr_tex: bool = (not is_mobile_renderer) and rsb.has_texture(&"forward_clustered", &"normal_roughness")

	var gx16: int = (sz.x + 15) / 16
	var gy16: int = (sz.y + 15) / 16
	var full_gx8: int = (sz.x + 7) / 8
	var full_gy8: int = (sz.y + 7) / 8
	var ao_gx8: int = (_ao_size.x + 7) / 8
	var ao_gy8: int = (_ao_size.y + 7) / 8
	var ao_gxd: int = (_ao_size.x + 15) / 16
	var ao_gyd: int = (_ao_size.y + 7) / 8

	var gen: int = _reset_generation
	var is_interactive: bool = interactive_mode
	var cam_xf: Transform3D = rsd.get_cam_transform()
	var cam_proj: Projection = rsd.get_cam_projection()
	var cam_changed: bool = (not _has_prev_cam) or (not cam_xf.is_equal_approx(_prev_cam_xf)) or (not _proj_equal_approx(cam_proj, _prev_proj))
	# The history survives camera moves (it is reprojected); only an explicit reset,
	# interactive mode or stereo views drop it. _accum_frame counts frames since the camera
	# last moved, for needs_more_accumulation().
	if is_interactive or gen != _applied_reset_generation or view_count > 1 or not _has_prev_cam:
		_history_valid = false
		_applied_reset_generation = gen
	if cam_changed or not _history_valid:
		_accum_frame = 0
	var accum_enabled: bool = (not is_interactive) and max_accum_frames > 1 and view_count == 1
	var accum_cap: int = maxi(1, max_accum_frames) if not cam_changed else clampi(motion_accum_frames, 1, maxi(1, max_accum_frames))
	var reproj_view := Projection(_prev_cam_xf.affine_inverse() * cam_xf) if _has_prev_cam else Projection.IDENTITY
	var prev_proj: Projection = _prev_proj if _has_prev_cam else cam_proj
	var hist_in: RID = _tex_ao_history_pair[_history_index]
	var hist_out: RID = _tex_ao_history_pair[1 - _history_index]

	for view: int in range(view_count):
		var color_tex: RID = rsb.get_color_layer(view, false)
		var depth_tex: RID = rsb.get_depth_layer(view, false)
		var depth_is_msaa: bool = false
		if is_mobile_renderer:
			var depth_ms: RID = rsb.get_depth_layer(view, true)
			if depth_ms.is_valid() and _rd.texture_get_format(depth_ms).samples != RenderingDevice.TEXTURE_SAMPLES_1:
				depth_tex = depth_ms
				depth_is_msaa = true
		if not (color_tex.is_valid() and depth_tex.is_valid()):
			continue

		var normal_tex := RID()
		if has_nr_tex and not _tex_half_res:
			normal_tex = rsb.get_texture_slice(&"forward_clustered", &"normal_roughness", view, 0, 1, 1)
		var use_normal: bool = normal_tex.is_valid()
		var bound_normal: RID = normal_tex if use_normal else _tex_edges

		var velocity_tex := RID()
		if use_motion_vectors and not is_mobile_renderer and view_count == 1:
			velocity_tex = rsb.get_velocity_texture(false)
			if velocity_tex.is_valid():
				var vfmt: RDTextureFormat = _rd.texture_get_format(velocity_tex)
				if vfmt.width != sz.x or vfmt.height != sz.y or vfmt.samples != RenderingDevice.TEXTURE_SAMPLES_1:
					velocity_tex = RID()
		var has_velocity: bool = velocity_tex.is_valid()

		var proj: Projection = rsd.get_view_projection(view) if view_count > 1 else cam_proj
		_update_ubo(sz, _ao_size, _tex_half_res, proj, use_normal, is_interactive,
			_history_valid, accum_enabled, accum_cap, not cam_changed, reproj_view, prev_proj, has_velocity)

		_rd.draw_command_begin_label("XeGTAO", Color(0.25, 0.72, 0.95, 1.0))

		# Pass 1: PrefilterDepths16x16 -> 5 viewspace depth MIPs (2D or MSAA 2DMS)
		var sh_pref: RID = _shader_prefilter_ms if depth_is_msaa else _shader_prefilter
		var pi_pref: RID = _pipe_prefilter_ms if depth_is_msaa else _pipe_prefilter
		var us_prefilter: RID = UniformSetCacheRD.get_cache(sh_pref, 0, [
			_u_uniform_buffer(0, _ubo),
			_u_sampler_tex(1, depth_tex),
			_u_image(2, _tex_depth_mips[0]),
			_u_image(3, _tex_depth_mips[1]),
			_u_image(4, _tex_depth_mips[2]),
			_u_image(5, _tex_depth_mips[3]),
			_u_image(6, _tex_depth_mips[4]),
		])
		var cl: int = _rd.compute_list_begin()
		_rd.compute_list_bind_compute_pipeline(cl, pi_pref)
		_rd.compute_list_bind_uniform_set(cl, us_prefilter, 0)
		_rd.compute_list_dispatch(cl, gx16, gy16, 1)
		_rd.compute_list_end()

		# Pass 2: MainPass (at full-res or half-res AO size) -> noisy AO term + packed depth edges
		var us_main: RID = UniformSetCacheRD.get_cache(_shader_main, 0, [
			_u_uniform_buffer(0, _ubo),
			_u_sampler_tex(1, _tex_depth),
			_u_sampler_tex(2, bound_normal),
			_u_image(3, _tex_ao_a),
			_u_image(4, _tex_edges),
		])
		cl = _rd.compute_list_begin()
		_rd.compute_list_bind_compute_pipeline(cl, _pipe_main)
		_rd.compute_list_bind_uniform_set(cl, us_main, 0)
		_rd.compute_list_dispatch(cl, ao_gx8, ao_gy8, 1)
		_rd.compute_list_end()

		# Pass 3: Edge-aware spatial denoise (ping-pong at AO size)
		var passes: int = 1 if is_interactive else maxi(1, denoise_passes)
		var src_ao: RID = _tex_ao_a
		var dst_ao: RID = _tex_ao_b
		for i: int in range(passes):
			var is_last: bool = (i == passes - 1)
			var push_ints := PackedInt32Array([1 if is_last else 0, 0, 0, 0])
			var push_bytes: PackedByteArray = push_ints.to_byte_array()
			var us_den: RID = UniformSetCacheRD.get_cache(_shader_denoise, 0, [
				_u_uniform_buffer(0, _ubo),
				_u_sampler_tex(1, src_ao),
				_u_sampler_tex(2, _tex_edges),
				_u_image(3, dst_ao),
			])
			cl = _rd.compute_list_begin()
			_rd.compute_list_bind_compute_pipeline(cl, _pipe_denoise)
			_rd.compute_list_bind_uniform_set(cl, us_den, 0)
			_rd.compute_list_set_push_constant(cl, push_bytes, push_bytes.size())
			_rd.compute_list_dispatch(cl, ao_gxd, ao_gyd, 1)
			_rd.compute_list_end()
			var tmp: RID = src_ao
			src_ao = dst_ao
			dst_ao = tmp

		_last_ao_rid = src_ao

		# Pass 4: Reprojected temporal accumulation & AO shaping at AO size (history ping-pong)
		var us_accum: RID = UniformSetCacheRD.get_cache(_shader_accum, 0, [
			_u_uniform_buffer(0, _ubo),
			_u_sampler_tex(1, _tex_depth),
			_u_sampler_tex(2, src_ao),
			_u_image(3, hist_out),
			_u_sampler_tex(4, hist_in),
			_u_sampler_tex(5, velocity_tex if has_velocity else _tex_edges),
		])
		cl = _rd.compute_list_begin()
		_rd.compute_list_bind_compute_pipeline(cl, _pipe_accum)
		_rd.compute_list_bind_uniform_set(cl, us_accum, 0)
		_rd.compute_list_dispatch(cl, ao_gx8, ao_gy8, 1)
		_rd.compute_list_end()

		# Pass 5: Full-res composite with bilateral upsample (compute if STORAGE_BIT, else raster multiply)
		var can_storage_color: bool = (_rd.texture_get_format(color_tex).usage_bits & RenderingDevice.TEXTURE_USAGE_STORAGE_BIT) != 0
		if can_storage_color:
			var us_apply: RID = UniformSetCacheRD.get_cache(_shader_apply, 0, [
				_u_uniform_buffer(0, _ubo),
				_u_image(1, color_tex),
				_u_sampler_tex(2, _tex_depth),
				_u_sampler_tex(3, hist_out),
			])
			cl = _rd.compute_list_begin()
			_rd.compute_list_bind_compute_pipeline(cl, _pipe_apply)
			_rd.compute_list_bind_uniform_set(cl, us_apply, 0)
			_rd.compute_list_dispatch(cl, full_gx8, full_gy8, 1)
			_rd.compute_list_end()
		else:
			var fb: RID = FramebufferCacheRD.get_cache_multipass([color_tex], [], 1)
			var fb_fmt: int = _rd.framebuffer_get_format(fb)
			var rpipe: RID = _get_or_create_raster_pipeline(fb_fmt, debug_ao_only)
			if rpipe.is_valid():
				var us_raster: RID = UniformSetCacheRD.get_cache(_shader_apply_raster, 0, [
					_u_uniform_buffer(0, _ubo),
					_u_sampler_tex(1, _tex_depth),
					_u_sampler_tex(2, hist_out),
				])
				var dl: int = _rd.draw_list_begin(fb, RenderingDevice.DRAW_DEFAULT_ALL)
				_rd.draw_list_bind_render_pipeline(dl, rpipe)
				_rd.draw_list_bind_uniform_set(dl, us_raster, 0)
				_rd.draw_list_draw(dl, false, 1, 3)
				_rd.draw_list_end()

		_rd.draw_command_end_label()

	_prev_cam_xf = cam_xf
	_prev_proj = cam_proj
	_has_prev_cam = true
	_tex_ao_history = _tex_ao_history_pair[1 - _history_index]
	_history_index = 1 - _history_index
	_history_valid = accum_enabled
	_frame_index += 1
	if accum_enabled and _accum_frame < max_accum_frames:
		_accum_frame += 1
