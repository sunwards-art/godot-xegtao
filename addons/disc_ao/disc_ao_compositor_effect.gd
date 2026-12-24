@tool
class_name DiscAOCompositorEffect
extends CompositorEffect

## DiscAO: ambient occlusion measured against ray tracing. Made for MSAA, needs no TAA. Every frame
## stands on its own; history_frames averages a few of them to calm what still flickers in motion.
##
## Forward+: runs before the opaque pass and hands its result to Godot as if it were the
## built-in SSAO, so it darkens ambient light only (see light_affect), comes before fog and
## leaves transparent objects alone. Keep SSAO *off* in the Environment.
## Mobile: that renderer has no SSAO input, so the result is multiplied into the final image.
##
## Based on CORTAO, (c) 2026 Daniel Isheden, MIT (LICENSE-CORTAO). The rest: (c) 2026
## Sunwards, MIT.

const Shaders := preload("res://addons/disc_ao/disc_ao_shaders.gd")
const CONTEXT: StringName = &"disc_ao"
const SSAO_CONTEXT: StringName = &"rb_ssao"  # Godot's own names, see ss_effects.h
const SSAO_FINAL: StringName = &"final"
const HISTORY: Array[StringName] = [&"history_a", &"history_b"]
const MIPS: int = 6
const GOLDEN_ANGLE: float = 2.39996322972865332

enum Quality { LOW, MEDIUM, HIGH, ULTRA }
const SAMPLES: Array[int] = [8, 10, 12, 16]
const SMOOTH_STEPS: Array[Array] = [[], [3], [7, 3], [12, 5, 2]] # pixels, by number of passes

## Multiply the AO into the finished picture (the Mobile path) instead of the ambient light only.
## Darkens sunlit and self-lit surfaces too, and the fog over them.
@export var on_final_image: bool = false:
	set(v):
		on_final_image = v
		_set_path(v or RenderingServer.get_current_rendering_method() == "mobile")
@export var quality: Quality = Quality.HIGH
## Compute AO on a quarter of the pixels and bring it back along the surfaces.
@export var half_resolution: bool = false
## How far away geometry still occludes, in metres.
@export_range(0.05, 16.0, 0.01, "or_greater") var radius: float = 0.85
@export_range(0.0, 2.0, 0.01) var intensity: float = 1.0
## Contrast. AO from the screen misses hidden occluders and comes out a little light; 1.3 makes
## up for that and is closest to ray tracing on average. Higher is darker.
@export_range(0.5, 4.0, 0.01) var power: float = 1.3
## How much AO also darkens lamps and sun. 0 is physically right, 1 is the stylised look.
## Forward+ only: on Mobile everything is darkened.
@export_range(0.0, 1.0, 0.01) var light_affect: float = 0.0
## Combine with the materials' own AO textures the way Environment.ssao_ao_channel_affect does.
@export_range(0.0, 1.0, 0.01) var ao_channel_affect: float = 0.0
## Average brightness of the scene's surfaces, for the light they bounce into the corners.
## 0 turns this off.
@export_range(0.0, 1.0, 0.01) var bounce_albedo: float = 0.0
## Let distant occluders fade out over the last part of the radius (0: hard limit).
@export_range(0.0, 1.0, 0.01) var fade: float = 0.0
## Average length of the solid parts of the scene behind what the camera sees, as a fraction of
## the radius. Darkens the ground under balls and other overhangs. 0 turns it off.
@export_range(0.0, 3.0, 0.01) var thickness: float = 0.6
## Smoothing passes. More passes reach further, but only where the occluders
## are far enough away: open walls get smooth, contact shadows stay sharp. Fewer is faster.
@export_range(0, 3, 1) var smoothing_passes: int = 3
## Average the AO of up to this many frames, following the camera, so it does not flicker while the
## camera moves. 0 uses this frame alone: nothing can ghost, but fine noise crawls in motion.
## Not used in stereo.
@export_range(0, 16, 1) var history_frames: int = 8

@export_group("Advanced")
## How far the averaged AO may lie outside this frame's AO around the pixel. Bounds the trails of
## moving objects; higher is calmer.
@export_range(0.0, 0.2, 0.005) var history_margin: float = 0.03
## Largest radius on screen, as a fraction of the screen height.
@export_range(0.05, 1.0, 0.01) var max_screen_radius: float = 0.4
@export_range(0.5, 2.0, 0.01) var occluder_size: float = 1.3
@export_range(1.0, 16.0, 0.1) var max_slope_compensation: float = 10.0
@export_range(-1.0, 1.0, 0.01) var backface_threshold: float = 0.5
@export_range(0.0, 8.0, 0.01) var normal_bias_pixels: float = 1.0
@export_range(-8.0, 0.0, 0.1) var mip_bias: float = -4.0

## Shows only the AO (Mobile path; on Forward+ use the viewport's SSAO debug view).
var debug_ao_only: bool = false

var _rd: RenderingDevice
var _mobile: bool
var _failed: bool = false
var _shaders: Dictionary[String, RID] = {}
var _pipelines: Dictionary[String, RID] = {}
var _sampler: RID
var _table: RID
var _ubo: RID
var _disc_samples: int = -1
var _disc_data := PackedFloat32Array()
var _fixed_data := PackedFloat32Array()
var _fade_data := PackedInt32Array()
var _enabled_envs: Array[RID] = []
var _mutex := Mutex.new()


func _init() -> void:
	_mobile = RenderingServer.get_current_rendering_method() == "mobile"
	_set_path(_mobile)
	_build_fixed_data()
	if not _mobile:
		RenderingServer.frame_post_draw.connect(_on_frame_post_draw)


func _set_path(on_image: bool) -> void:
	_mobile = on_image
	effect_callback_type = EFFECT_CALLBACK_TYPE_POST_TRANSPARENT if on_image else EFFECT_CALLBACK_TYPE_PRE_OPAQUE
	access_resolved_color = on_image
	access_resolved_depth = not on_image
	needs_normal_roughness = not on_image


func _notification(what: int) -> void:
	if what == NOTIFICATION_PREDELETE and _rd != null:
		for rid: RID in _pipelines.values() + _shaders.values() + [_sampler, _table, _ubo]:
			if rid.is_valid():
				_rd.free_rid(rid)


# ---------------------------------------------------------------- patterns

func _build_fixed_data() -> void:
	# Each of the 32 rays gets its own reach between the start of the fade and the radius, spread
	# by bit reversal so that any part of the hemisphere fades evenly.
	_fade_data.clear()
	for k: int in 16:
		var mask: int = 0
		for ray: int in 32:
			var rank: int = 0
			for b: int in 5:
				if ray & (1 << b):
					rank |= 16 >> b
			if (rank + 0.5) / 32.0 > (k + 0.5) / 16.0:
				mask |= 1 << ray
		_fade_data.append(mask)
	_fixed_data.clear()
	for p: int in 16:
		var a: float = (p * 5 % 16 + 0.5) / 16.0 * TAU
		_fixed_data.append_array([cos(a), sin(a), 0.0, 0.0])


## 16 patterns of n samples. Sample i of every pattern lies in the same ring, where the 16
## patterns form a lattice over angle and radius, so together they cover the disc evenly.
func _build_disc(n: int) -> void:
	_disc_samples = n
	_disc_data.resize(16 * 32 * 4)
	_disc_data.fill(0.0)
	for p: int in 16:
		for i: int in n:
			var r0: float = pow(float(i) / n, 1.5) # denser near the centre, for contact shadows
			var r1: float = pow(float(i + 1) / n, 1.5)
			var r: float = lerpf(r0, r1, ((p * 7 + i * 11) % 16 + 0.75) / 16.0)
			var a: float = i * GOLDEN_ANGLE + ((p + i * 5) % 16 + 0.5) / 16.0 * TAU
			var at: int = (p * 32 + i) * 4
			_disc_data[at] = cos(a) * r
			_disc_data[at + 1] = sin(a) * r
			_disc_data[at + 2] = sqrt(r1 * r1 - r0 * r0)
			_disc_data[at + 3] = log(r1) / log(2.0)


# ---------------------------------------------------------------- setup

func _shader(key: String, build: Callable, fragment: Callable = Callable()) -> RID:
	if _shaders.has(key):
		return _shaders[key]
	var src := RDShaderSource.new()
	if fragment.is_null():
		src.source_compute = build.call()
	else:
		src.source_vertex = build.call()
		src.source_fragment = fragment.call()
	var spirv: RDShaderSPIRV = _rd.shader_compile_spirv_from_source(src)
	var error: String = spirv.compile_error_compute + spirv.compile_error_vertex + spirv.compile_error_fragment
	var rid := RID()
	if error.is_empty():
		rid = _rd.shader_create_from_spirv(spirv, "DiscAO " + key)
	if not rid.is_valid():
		push_error("DiscAO: shader '%s' failed. %s" % [key, error])
		_failed = true
	else:
		_shaders[key] = rid
	return rid


func _pipeline(key: String, shader: RID, constant: int = 0) -> RID:
	var id: String = key + str(constant)
	if _pipelines.has(id) or not shader.is_valid():
		return _pipelines.get(id, RID())
	var constants: Array[RDPipelineSpecializationConstant] = []
	if constant > 0:
		var c := RDPipelineSpecializationConstant.new()
		c.constant_id = 0
		c.value = constant
		constants.append(c)
	var rid: RID = _rd.compute_pipeline_create(shader, constants)
	_pipelines[id] = rid
	return rid


func _initialize() -> bool:
	if _rd != null:
		return not _failed
	if _failed:
		return false
	_rd = RenderingServer.get_rendering_device()
	if _rd == null:
		_failed = true
		return false
	var s := RDSamplerState.new() # nearest, clamped
	s.max_lod = 100.0
	_sampler = _rd.sampler_create(s)
	var zeros := PackedByteArray()
	zeros.resize(Shaders.PARAMS_BYTES)
	_ubo = _rd.uniform_buffer_create(Shaders.PARAMS_BYTES, zeros)
	var f := RDTextureFormat.new()
	f.texture_type = RenderingDevice.TEXTURE_TYPE_3D
	f.format = RenderingDevice.DATA_FORMAT_R32_UINT
	f.width = 24
	f.height = 24
	f.depth = 16
	f.usage_bits = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	_table = _rd.texture_create(f, RDTextureView.new())
	_run("table", func() -> String: return Shaders.TABLE_GLSL, [_image(0, _table)], Vector3i(3, 3, 4))
	return not _failed


func _run(key: String, build: Callable, uniforms: Array[RDUniform], groups: Vector3i, constant: int = 0, push := PackedByteArray()) -> void:
	var shader: RID = _shader(key, build)
	var pipeline: RID = _pipeline(key, shader, constant)
	if not pipeline.is_valid():
		return
	var list: int = _rd.compute_list_begin()
	_rd.compute_list_bind_compute_pipeline(list, pipeline)
	_rd.compute_list_bind_uniform_set(list, UniformSetCacheRD.get_cache(shader, 0, uniforms), 0)
	if not push.is_empty():
		_rd.compute_list_set_push_constant(list, push, push.size())
	_rd.compute_list_dispatch(list, groups.x, groups.y, groups.z)
	_rd.compute_list_end()


func _buffer(binding: int) -> RDUniform:
	var u := RDUniform.new()
	u.uniform_type = RenderingDevice.UNIFORM_TYPE_UNIFORM_BUFFER
	u.binding = binding
	u.add_id(_ubo)
	return u


func _texture(binding: int, tex: RID) -> RDUniform:
	var u := RDUniform.new()
	u.uniform_type = RenderingDevice.UNIFORM_TYPE_SAMPLER_WITH_TEXTURE
	u.binding = binding
	u.add_id(_sampler)
	u.add_id(tex)
	return u


func _image(binding: int, tex: RID) -> RDUniform:
	var u := RDUniform.new()
	u.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	u.binding = binding
	u.add_id(tex)
	return u


# ---------------------------------------------------------------- parameters

func _update_params(size: Vector2i, ao_size: Vector2i, scale: int, proj: Projection) -> void:
	var ortho: bool = absf(proj.w.w) > 0.5
	var inv: Projection = proj.inverse()
	var near4: Vector4 = inv * Vector4(0.0, 0.0, 1.0, 1.0)  # reverse-Z
	var far4: Vector4 = inv * Vector4(0.0, 0.0, 0.0, 1.0)
	var near: float = -near4.z / near4.w
	var inv_far: float = -far4.w / far4.z
	# Off-centre projections keep their offset in z (perspective) or w (orthographic). The y
	# row may be flipped for Vulkan; row 0 of the image is the top either way.
	var fx: float = proj.x.x
	var fy: float = absf(proj.y.y)
	var ox: float = -proj.w.x if ortho else proj.z.x
	var oy: float = (-proj.w.y if ortho else proj.z.y) * signf(proj.y.y)
	var tan_y: float = 1.0 / fy
	var max_r: float = max_screen_radius * tan_y * 2.0
	var f := PackedFloat32Array([
		ao_size.x, ao_size.y, 1.0 / ao_size.x, 1.0 / ao_size.y,
		size.x, size.y, scale, 1.0 if ortho else 0.0,
		2.0 / fx, -2.0 / fy, (ox - 1.0) / fx, (oy + 1.0) / fy,
	])
	if ortho:
		var far: float = 1.0 / inv_far
		f.append_array([near - far, far, 0.0, 0.0])
	else:
		f.append_array([1.0 / near - inv_far, inv_far, 0.0, 0.0])
	f.append_array([
		minf(radius, max_r) if ortho else radius, max_r / sqrt(max_r * max_r + 1.0), 1.0 / fx / ao_size.x * normal_bias_pixels, 1.0 - fade,
		mip_bias, 1.0 / max_slope_compensation, backface_threshold,
		# Fewer discs leave more gaps between them. This keeps contacts equally dark at every quality.
		occluder_size * pow(12.0 / SAMPLES[quality], 0.28),
		1.2, 0.15, thickness, 0.0,
		intensity, power, bounce_albedo, 1.0 if debug_ao_only else 0.0,
	])
	var bytes: PackedByteArray = f.to_byte_array()
	bytes.append_array(_fade_data.to_byte_array())
	bytes.append_array(_fixed_data.to_byte_array())
	var n: int = SAMPLES[quality]
	if _disc_samples != n:
		_build_disc(n)
	bytes.append_array(_disc_data.to_byte_array())
	_rd.buffer_update(_ubo, 0, bytes.size(), bytes)


# ---------------------------------------------------------------- frame

func _render_callback(_type: int, data: RenderData) -> void:
	if not _initialize():
		return
	var buffers := data.get_render_scene_buffers() as RenderSceneBuffersRD
	var scene: RenderSceneData = data.get_render_scene_data()
	if buffers == null or scene == null:
		return
	var size: Vector2i = buffers.get_internal_size()
	if size.x < 8 or size.y < 8:
		return
	var env: RID = data.get_environment()
	if not _mobile and not env.is_valid():
		return # Godot ignores SSAO without an Environment
	var scale: int = 2 if half_resolution else 1
	var ao_size: Vector2i = size / scale
	var views: int = buffers.get_view_count()
	if buffers.has_texture(CONTEXT, &"packed"):
		var old: RDTextureFormat = buffers.get_texture_format(CONTEXT, &"packed")
		if old.width != ao_size.x or old.height != ao_size.y:
			buffers.clear_context(CONTEXT)

	var usage: int = RenderingDevice.TEXTURE_USAGE_SAMPLING_BIT | RenderingDevice.TEXTURE_USAGE_STORAGE_BIT
	var one: int = RenderingDevice.TEXTURE_SAMPLES_1
	buffers.create_texture(CONTEXT, &"packed", RenderingDevice.DATA_FORMAT_R32_UINT, usage, one, ao_size, views, MIPS, true, false)
	buffers.create_texture(CONTEXT, &"a", RenderingDevice.DATA_FORMAT_R32_UINT, usage, one, ao_size, views, 1, true, false)
	buffers.create_texture(CONTEXT, &"b", RenderingDevice.DATA_FORMAT_R32_UINT, usage, one, ao_size, views, 1, true, false)
	buffers.create_texture(CONTEXT, &"normal", RenderingDevice.DATA_FORMAT_R16G16B16A16_SFLOAT, usage, one, ao_size, views, 1, true, false)
	if not _mobile:
		if not buffers.has_texture(&"forward_clustered", &"normal_roughness"):
			return
		buffers.create_texture(SSAO_CONTEXT, SSAO_FINAL, RenderingDevice.DATA_FORMAT_R8_UNORM, usage, one, size, views, 1, true, false)

	if history_frames > 1 and views == 1:
		if not buffers.has_texture(CONTEXT, HISTORY[0]):
			buffers.set_meta(CONTEXT, [])
		for h: StringName in HISTORY:
			buffers.create_texture(CONTEXT, h, RenderingDevice.DATA_FORMAT_R32G32_UINT, usage, one, ao_size, views, 1, true, false)
	else:
		buffers.set_meta(CONTEXT, []) # what is there gets too old to use

	_rd.draw_command_begin_label("DiscAO", Color(0.3, 0.8, 0.6))
	for view: int in views:
		_render_view(buffers, scene, view, size, ao_size, scale)
	_rd.draw_command_end_label()

	if not _mobile and not _failed:
		# Godot decided before this callback whether to compute its own SSAO (no), and reads this
		# switch again when the opaque pass starts: from here on it uses the texture above.
		RenderingServer.environment_set_ssao(env, true, radius, 1.0, 1.0, 0.0, 0.0, 0.0, light_affect, ao_channel_affect)
		_mutex.lock()
		if not _enabled_envs.has(env):
			_enabled_envs.append(env)
		_mutex.unlock()


func _on_frame_post_draw() -> void:
	# Back to off, or Godot would compute its own SSAO next frame and overwrite ours.
	_mutex.lock()
	for env: RID in _enabled_envs:
		RenderingServer.environment_set_ssao(env, false, 1.0, 1.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0)
	_enabled_envs.clear()
	_mutex.unlock()


func _render_view(buffers: RenderSceneBuffersRD, scene: RenderSceneData, view: int, size: Vector2i, ao_size: Vector2i, scale: int) -> void:
	var views: int = buffers.get_view_count()
	_update_params(size, ao_size, scale, scene.get_view_projection(view) if views > 1 else scene.get_cam_projection())

	var depth: RID = buffers.get_depth_layer(view, false)
	var depth_ms: RID = buffers.get_depth_layer(view, true)
	var depth_samples: int = 1
	if depth_ms.is_valid():
		depth_samples = [1, 2, 4, 8, 16, 32, 64][_rd.texture_get_format(depth_ms).samples]
	if depth_samples == 1:
		depth_ms = depth

	var packed: RID = buffers.get_texture_slice(CONTEXT, &"packed", view, 0, 1, MIPS)
	var a: RID = buffers.get_texture_slice(CONTEXT, &"a", view, 0, 1, 1)
	var b: RID = buffers.get_texture_slice(CONTEXT, &"b", view, 0, 1, 1)
	var normal: RID = buffers.get_texture_slice(CONTEXT, &"normal", view, 0, 1, 1)
	var ao_groups := Vector3i((ao_size.x + 7) / 8, (ao_size.y + 7) / 8, 1)
	var full_groups := Vector3i((size.x + 7) / 8, (size.y + 7) / 8, 1)

	var mips := RDUniform.new()
	mips.uniform_type = RenderingDevice.UNIFORM_TYPE_IMAGE
	mips.binding = 3
	for m: int in MIPS:
		mips.add_id(buffers.get_texture_slice(CONTEXT, &"packed", view, m, 1, 1))
	var pack_ms: bool = _mobile and depth_samples > 1
	var pack_uniforms: Array[RDUniform] = [_buffer(0), _texture(1, depth_ms if pack_ms else depth), mips, _image(9, normal)]
	if not _mobile:
		pack_uniforms.append(_texture(2, buffers.get_texture_slice(&"forward_clustered", &"normal_roughness", view, 0, 1, 1)))
	_run("pack_ms" if pack_ms else ("pack_depth" if _mobile else "pack"), Shaders.build_pack_glsl.bind(pack_ms, not _mobile), pack_uniforms, ao_groups)
	_run("trace", func() -> String: return Shaders.TRACE_GLSL, [_buffer(0), _texture(1, packed), _texture(2, normal), _texture(3, _table), _image(4, a)], ao_groups, SAMPLES[quality])
	_run("filter", func() -> String: return Shaders.FILTER_GLSL, [_buffer(0), _texture(1, packed), _texture(2, normal), _texture(3, a), _image(4, b)], ao_groups)
	var source: RID = b
	var target: RID = a
	for i: int in smoothing_passes:
		_run("smooth", func() -> String: return Shaders.SMOOTH_GLSL, [_buffer(0), _texture(1, packed), _texture(2, normal), _texture(3, source), _image(4, target)], ao_groups, SMOOTH_STEPS[smoothing_passes][i])
		var swap: RID = source
		source = target
		target = swap
	if history_frames > 1 and views == 1:
		_average(buffers, scene, [_buffer(0), _texture(1, packed), _texture(2, normal), _texture(3, source), _image(4, target)], ao_groups)
		source = target
	if _failed:
		return
	if not _mobile:
		var final: RID = buffers.get_texture_slice(SSAO_CONTEXT, SSAO_FINAL, view, 0, 1, 1)
		_run("output%d" % depth_samples, Shaders.build_output_glsl.bind(depth_samples),
			[_buffer(0), _texture(2, source), _texture(3, depth_ms), _image(4, final)], full_groups)
	else:
		_multiply(buffers.get_color_layer(view, false), [_buffer(0), _texture(2, source), _texture(3, depth_ms)], depth_samples)


## The history and the camera it was seen from belong to the viewport, so they are kept there.
func _average(buffers: RenderSceneBuffersRD, scene: RenderSceneData, uniforms: Array[RDUniform], groups: Vector3i) -> void:
	var camera: Transform3D = scene.get_cam_transform()
	var proj: Projection = scene.get_cam_projection()
	var last: Array = buffers.get_meta(CONTEXT, [])
	var write: int = 0
	var move := Transform3D.IDENTITY # view space now -> view space of the previous frame
	var to_previous := Projection.IDENTITY
	if not last.is_empty():
		write = 1 - int(last[0])
		move = (last[1] as Transform3D).affine_inverse() * camera
		to_previous = (last[2] as Projection) * Projection(move)
	var flip: float = signf((last[2] as Projection).y.y) if not last.is_empty() else 1.0
	var f := PackedFloat32Array()
	for c: Vector4 in [to_previous.x, to_previous.y, to_previous.z, to_previous.w]:
		f.append_array([c.x, c.y * flip, c.z, c.w])
	f.append_array([-move.basis.x.z, -move.basis.y.z, -move.basis.z.z, -move.origin.z,
		history_frames, history_margin, 0.0 if last.is_empty() else 1.0, 0.0])
	uniforms.append(_texture(5, buffers.get_texture_slice(CONTEXT, HISTORY[1 - write], 0, 0, 1, 1)))
	uniforms.append(_image(6, buffers.get_texture_slice(CONTEXT, HISTORY[write], 0, 0, 1, 1)))
	_run("history", func() -> String: return Shaders.HISTORY_GLSL, uniforms, groups, 0, f.to_byte_array())
	buffers.set_meta(CONTEXT, [write, camera, proj])


func _multiply(color: RID, uniforms: Array[RDUniform], depth_samples: int) -> void:
	var shader: RID = _shader("apply%d" % depth_samples, func() -> String: return Shaders.APPLY_VERT_GLSL, Shaders.build_apply_frag_glsl.bind(depth_samples))
	if not shader.is_valid():
		return
	var fb: RID = FramebufferCacheRD.get_cache_multipass([color], [], 1)
	var format: int = _rd.framebuffer_get_format(fb)
	var id: String = "apply%d_%d_%s" % [depth_samples, format, debug_ao_only]
	if not _pipelines.has(id):
		var att := RDPipelineColorBlendStateAttachment.new()
		att.enable_blend = not debug_ao_only
		att.src_color_blend_factor = RenderingDevice.BLEND_FACTOR_DST_COLOR
		att.dst_color_blend_factor = RenderingDevice.BLEND_FACTOR_ZERO
		att.src_alpha_blend_factor = RenderingDevice.BLEND_FACTOR_ZERO
		att.dst_alpha_blend_factor = RenderingDevice.BLEND_FACTOR_ONE
		var blend := RDPipelineColorBlendState.new()
		blend.attachments = [att]
		_pipelines[id] = _rd.render_pipeline_create(shader, format, RenderingDevice.INVALID_FORMAT_ID, RenderingDevice.RENDER_PRIMITIVE_TRIANGLES,
			RDPipelineRasterizationState.new(), RDPipelineMultisampleState.new(), RDPipelineDepthStencilState.new(), blend)
	var list: int = _rd.draw_list_begin(fb, RenderingDevice.DRAW_DEFAULT_ALL)
	_rd.draw_list_bind_render_pipeline(list, _pipelines[id])
	_rd.draw_list_bind_uniform_set(list, UniformSetCacheRD.get_cache(shader, 0, uniforms), 0)
	_rd.draw_list_draw(list, false, 1, 3)
	_rd.draw_list_end()
