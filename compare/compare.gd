extends SceneTree

## Renders the same views with no AO, Godot's SSAO and XeGTAO, and saves
## screenshots, AO-only images and GPU frame times.
##
## Run windowed (it needs the GPU), not with --headless:
##   godot --path . -s res://compare/compare.gd -- <scene.tscn|.glb|.fbx> <views.json> <out_dir> [width] [height] [modes]
## [modes] is an optional comma-separated subset of the mode names below, e.g. no_ao,xegtao_high
##
## views.json: {"sun": [pitch_deg, yaw_deg], "sun_energy": 1.0, "sky_hdri": "res://...hdr",
##              "sky_energy": 1.0, "exposure": 1.0, "ambient_energy": 1.0, "scene_scale": 1.0, "scene_rotation": [x_deg, y_deg, z_deg],
##              "scene_light_scale": 1.0, "scene_light_range": 0.0, "scene_light_shadows": false,
##              "views": [{"name": "...", "pos": [x, y, z], "look_at": [x, y, z], "fov": 60}]}
## Everything but "views" is optional. Positions are after scene_scale and scene_rotation.
## With no arguments it renders the demo room into compare/out/demo.

const WARMUP_FRAMES: int = 30
const TIMED_FRAMES: int = 120

## name, Godot SSAO on, XeGTAO on, XeGTAO quality, XeGTAO half-res, Godot SSAO quality,
## XeGTAO frames accumulated (1 = what you see while the camera moves, without TAA)
const MODES: Array = [
	["no_ao", false, false, 0, false, 0, 1],
	["godot_ssao_medium", true, false, 0, false, RenderingServer.ENV_SSAO_QUALITY_MEDIUM, 1],
	["godot_ssao_ultra", true, false, 0, false, RenderingServer.ENV_SSAO_QUALITY_ULTRA, 1],
	["xegtao_high", false, true, 2, false, 0, 32],
	["xegtao_high_moving", false, true, 2, false, 0, 1],
	["xegtao_ultra", false, true, 3, false, 0, 32],
	["xegtao_high_halfres", false, true, 2, true, 0, 32],
]

var _env: Environment
var _effect: XeGTAOCompositorEffect
var _camera: Camera3D
var _sun: DirectionalLight3D


func _initialize() -> void:
	_run.call_deferred()


func _frames(n: int) -> void:
	for i: int in range(n):
		await process_frame


func _run() -> void:
	var args: PackedStringArray = OS.get_cmdline_user_args()
	var scene_path: String = args[0] if args.size() > 0 else "res://demo/demo_room.tscn"
	var views_path: String = args[1] if args.size() > 1 else "res://compare/views_demo.json"
	var out_dir: String = args[2] if args.size() > 2 else "res://compare/out/demo"
	var width: int = int(args[3]) if args.size() > 3 else 1920
	var height: int = int(args[4]) if args.size() > 4 else 1080
	var only: PackedStringArray = args[5].split(",") if args.size() > 5 else PackedStringArray()
	out_dir = ProjectSettings.globalize_path(out_dir)
	DirAccess.make_dir_recursive_absolute(out_dir)

	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	DisplayServer.window_set_size(Vector2i(width, height))
	root.size = Vector2i(width, height)

	var views: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(views_path))
	var packed: PackedScene = load(scene_path)
	if packed == null:
		push_error("Could not load scene: %s" % scene_path)
		quit(1)
		return
	var scene := packed.instantiate() as Node3D
	var rot: Array = views.get("scene_rotation", [0.0, 0.0, 0.0])
	scene.rotation_degrees = Vector3(rot[0], rot[1], rot[2])
	scene.scale = Vector3.ONE * float(views.get("scene_scale", 1.0))
	root.add_child(scene)
	_adjust_scene_lights(scene, views)
	_build_rig(views)

	var vp_rid: RID = root.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(vp_rid, true)

	var report: Array = []
	for view: Dictionary in views["views"]:
		var p: Array = view["pos"]
		var t: Array = view["look_at"]
		_camera.fov = float(view.get("fov", 60.0))
		_camera.position = Vector3(p[0], p[1], p[2])
		_camera.look_at(Vector3(t[0], t[1], t[2]), Vector3.UP)
		for mode: Array in MODES:
			if not only.is_empty() and not only.has(mode[0]):
				continue
			var name: String = "%s__%s" % [view["name"], mode[0]]
			_apply_mode(mode, false)
			await _frames(WARMUP_FRAMES)
			var gpu_ms: float = 0.0
			var cpu_ms: float = 0.0
			for i: int in range(TIMED_FRAMES):
				await process_frame
				gpu_ms += RenderingServer.viewport_get_measured_render_time_gpu(vp_rid)
				cpu_ms += RenderingServer.viewport_get_measured_render_time_cpu(vp_rid)
			gpu_ms /= float(TIMED_FRAMES)
			cpu_ms /= float(TIMED_FRAMES)
			root.get_texture().get_image().save_png(out_dir.path_join(name + ".png"))
			if mode[2]:
				# The raw AO buffer, untouched by tonemapping (the debug view goes through it).
				var ao: Image = _effect.get_last_ao_image()
				if ao != null:
					# Same bytes as greyscale: saving R8 gives red-only RGB, and convert() would weight it.
					ao = Image.create_from_data(ao.get_width(), ao.get_height(), false, Image.FORMAT_L8, ao.get_data())
					ao.resize(width, height, Image.INTERPOLATE_BILINEAR)
					ao.save_png(out_dir.path_join(name + "__ao.png"))
			elif mode[1]:
				_apply_mode(mode, true)
				await _frames(WARMUP_FRAMES)
				root.get_texture().get_image().save_png(out_dir.path_join(name + "__ao.png"))
			print("%-40s gpu %6.2f ms   cpu %6.2f ms" % [name, gpu_ms, cpu_ms])
			report.append({"view": view["name"], "mode": mode[0], "gpu_ms": gpu_ms, "cpu_ms": cpu_ms})

	var info: Dictionary = {
		"gpu": RenderingServer.get_video_adapter_name(),
		"driver": RenderingServer.get_video_adapter_api_version(),
		"godot": Engine.get_version_info()["string"],
		"resolution": [width, height],
		"msaa_3d": ProjectSettings.get_setting("rendering/anti_aliasing/quality/msaa_3d"),
		"timed_frames": TIMED_FRAMES,
		"results": report,
	}
	var f := FileAccess.open(out_dir.path_join("timings.json"), FileAccess.WRITE)
	f.store_string(JSON.stringify(info, "  "))
	f.close()
	print("Saved to %s" % out_dir)
	quit(0)


func _build_rig(views: Dictionary) -> void:
	var sky := Sky.new()
	var hdri_path: String = views.get("sky_hdri", "")
	if hdri_path.is_empty():
		sky.sky_material = ProceduralSkyMaterial.new()
	else:
		var pano := PanoramaSkyMaterial.new()
		pano.panorama = load(hdri_path)
		pano.energy_multiplier = float(views.get("sky_energy", 1.0))
		sky.sky_material = pano
	_env = Environment.new()
	_env.background_mode = Environment.BG_SKY
	_env.sky = sky
	_env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	_env.tonemap_mode = Environment.TONE_MAPPER_AGX
	_env.tonemap_exposure = float(views.get("exposure", 1.0))
	_env.ambient_light_energy = float(views.get("ambient_energy", 1.0))
	var world_env := WorldEnvironment.new()
	world_env.environment = _env
	_effect = XeGTAOCompositorEffect.new()
	var compositor := Compositor.new()
	compositor.compositor_effects = [_effect]
	world_env.compositor = compositor
	root.add_child(world_env)

	_sun = DirectionalLight3D.new()
	var sun_angles: Array = views.get("sun", [-50.0, -35.0])
	_sun.rotation_degrees = Vector3(float(sun_angles[0]), float(sun_angles[1]), 0.0)
	_sun.light_energy = float(views.get("sun_energy", 1.0))
	_sun.shadow_enabled = true
	root.add_child(_sun)

	_camera = Camera3D.new()
	_camera.far = 2000.0
	root.add_child(_camera)
	_camera.make_current()


func _apply_mode(mode: Array, ao_only: bool) -> void:
	_env.ssao_enabled = mode[1]
	if mode[1]:
		RenderingServer.environment_set_ssao_quality(mode[5], false, 0.5, 2, 50.0, 300.0)
	_effect.enabled = mode[2]
	_effect.quality_level = mode[3]
	_effect.half_res_ao = mode[4]
	_effect.max_accum_frames = mode[6]
	_effect.debug_ao_only = ao_only and mode[2]
	root.debug_draw = Viewport.DEBUG_DRAW_SSAO if (ao_only and mode[1]) else Viewport.DEBUG_DRAW_DISABLED
	_effect.reset_accumulation()


## Imported scenes often carry lights in another renderer's units (the Bistro's are for
## Falcor). scene_light_scale multiplies their energy (0 hides them), scene_light_range
## caps omni/spot ranges, scene_light_shadows turns their shadows on.
func _adjust_scene_lights(node: Node, settings: Dictionary) -> void:
	var scale_e: float = float(settings.get("scene_light_scale", 1.0))
	var max_range: float = float(settings.get("scene_light_range", 0.0))
	var shadows: bool = bool(settings.get("scene_light_shadows", false))
	var stack: Array[Node] = [node]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		stack.append_array(n.get_children())
		if n is Light3D:
			var l := n as Light3D
			l.visible = scale_e > 0.0
			l.light_energy *= scale_e
			l.shadow_enabled = shadows or l.shadow_enabled
			if max_range > 0.0 and l is OmniLight3D:
				(l as OmniLight3D).omni_range = minf((l as OmniLight3D).omni_range, max_range)
			elif max_range > 0.0 and l is SpotLight3D:
				(l as SpotLight3D).spot_range = minf((l as SpotLight3D).spot_range, max_range)
