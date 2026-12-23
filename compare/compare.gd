extends SceneTree

## Renders the same views with no AO, Godot's SSAO and XeGTAO, and saves screenshots,
## AO-only images and GPU frame times.
##
## Run windowed (it needs the GPU), not with --headless:
##   godot --path . -s <this script> -- <scene> <views.json> <out_dir> [width] [height] [modes]
## [modes] is an optional comma-separated subset of rig.gd's MODES, e.g. no_ao,xegtao_high.
## views.json holds rig.gd's settings plus
##   "views": [{"name": "...", "pos": [x, y, z], "look_at": [x, y, z], "fov": 60}]
## With no arguments it renders the demo room into compare/out/demo.

var WARMUP_FRAMES: int = int(OS.get_environment("WARMUP")) if OS.has_environment("WARMUP") else 40
var TIMED_FRAMES: int = int(OS.get_environment("TIMED")) if OS.has_environment("TIMED") else 120

var _rig: RefCounted


func _initialize() -> void:
	_run.call_deferred()


func _frames(n: int) -> void:
	for i: int in range(n):
		await process_frame


func _run() -> void:
	var here: String = (get_script() as Script).resource_path.get_base_dir()
	var args: PackedStringArray = OS.get_cmdline_user_args()
	var scene_path: String = args[0] if args.size() > 0 else "res://demo/demo_room.tscn"
	var views_path: String = args[1] if args.size() > 1 else here.path_join("views_demo.json")
	var out_dir: String = args[2] if args.size() > 2 else here.path_join("out/demo")
	var width: int = int(args[3]) if args.size() > 3 else 1920
	var height: int = int(args[4]) if args.size() > 4 else 1080
	var only: PackedStringArray = args[5].split(",") if args.size() > 5 else PackedStringArray()
	out_dir = ProjectSettings.globalize_path(out_dir)
	DirAccess.make_dir_recursive_absolute(out_dir)

	DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_WINDOWED)
	DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_DISABLED)
	DisplayServer.window_set_size(Vector2i(width, height))
	root.size = Vector2i(width, height)

	var views: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(views_path))
	_rig = load(here.path_join("rig.gd")).new()
	if not await _rig.setup(root, scene_path, views):
		quit(1)
		return

	var vp_rid: RID = root.get_viewport_rid()
	RenderingServer.viewport_set_measure_render_time(vp_rid, true)

	var report: Array = []
	for view: Dictionary in views["views"]:
		var p: Array = view["pos"]
		var t: Array = view["look_at"]
		_rig.place_camera(Vector3(p[0], p[1], p[2]), Vector3(t[0], t[1], t[2]), float(view.get("fov", 60.0)))
		for mode_name: String in _rig.MODES:
			if not only.is_empty() and not only.has(mode_name):
				continue
			var name: String = "%s__%s" % [view["name"], mode_name]
			_rig.apply_mode(mode_name)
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
			var mode: Dictionary = _rig.MODES[mode_name]
			if mode.has("xegtao"):
				var ao: Image = _rig.xegtao_ao_image(width, height)
				if ao != null:
					ao.save_png(out_dir.path_join(name + "__ao.png"))
			elif mode.has("ssao") or mode.has("disc"):
				_rig.apply_mode(mode_name, true)
				await _frames(WARMUP_FRAMES)
				root.get_texture().get_image().save_png(out_dir.path_join(name + "__ao.png"))
			print("%-40s gpu %6.2f ms   cpu %6.2f ms   accum %d" % [name, gpu_ms, cpu_ms, _rig.effect.get_accum_frame()])
			report.append({"view": view["name"], "mode": mode_name, "gpu_ms": gpu_ms, "cpu_ms": cpu_ms})

	var info: Dictionary = {
		"gpu": RenderingServer.get_video_adapter_name(),
		"driver": RenderingServer.get_video_adapter_api_version(),
		"godot": Engine.get_version_info()["string"],
		"resolution": [width, height],
		"render_scale": root.scaling_3d_scale,
		"msaa_3d": root.msaa_3d,
		"taa": root.use_taa,
		"timed_frames": TIMED_FRAMES,
		"results": report,
	}
	var f := FileAccess.open(out_dir.path_join("timings.json"), FileAccess.WRITE)
	f.store_string(JSON.stringify(info, "  "))
	f.close()
	print("Saved to %s" % out_dir)
	quit(0)
