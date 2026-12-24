extends SceneTree

## Checks DiscAO inside Godot, on the scenes of the WebGL lab:
##   truth  the engine's AO against the lab's ray-traced AO (needs the lab's images, see below)
##   ghost  after a camera cut and after an object jumps, the very first frame must equal a settled one
##   trail  with history_frames on, the same and a sliding ball may only differ by the margin
##   off    intensity 0 and a disabled effect must leave the picture exactly as it is without AO
##   slot   switching between DiscAO and Godot's SSAO must not disturb either
##   ortho  moving an orthographic camera back must not change the picture
##   edges  MSAA 4x edges against a supersampled render (information only)
##
## Run windowed, not --headless:
##   node lab/run.mjs --size 960x540 --images --out <truth_dir>     (once, for "truth")
##   godot --path . -s res://compare/disc_ao_test.gd -- <truth_dir> <out_dir>

const SIZE := Vector2i(960, 540)
const RADIUS: float = 0.85

var env: Environment
var xe: XeGTAOCompositorEffect
var disc: DiscAOCompositorEffect
var camera: Camera3D
var world: Node3D
var out_dir: String
var failures: int = 0


func _initialize() -> void:
	_run.call_deferred()


func _frames(n: int) -> void:
	for i: int in n:
		await process_frame
	await RenderingServer.frame_post_draw


func _build(prims: Array) -> void:
	if world != null:
		world.free()
	world = Node3D.new()
	root.add_child(world)
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(0.8, 0.8, 0.8)
	for p: Array in prims:
		var mi := MeshInstance3D.new()
		match int(p[0]):
			0:
				var m := BoxMesh.new()
				m.size = Vector3(p[4], p[5], p[6]) * 2.0
				mi.mesh = m
			1:
				var m := SphereMesh.new()
				m.radius = p[4]
				m.height = p[4] * 2.0
				m.radial_segments = 96
				m.rings = 48
				mi.mesh = m
			2:
				var m := CylinderMesh.new()
				m.top_radius = p[4]
				m.bottom_radius = p[4]
				m.height = p[5] * 2.0
				m.radial_segments = 96
				mi.mesh = m
		mi.material_override = material
		mi.position = Vector3(p[1], p[2], p[3])
		mi.rotation_degrees = Vector3(p[7], p[8], p[9])
		world.add_child(mi)


func _look(c: Dictionary) -> void:
	camera.projection = Camera3D.PROJECTION_PERSPECTIVE
	camera.fov = c["f"]
	camera.position = Vector3(c["p"][0], c["p"][1], c["p"][2])
	camera.look_at(Vector3(c["t"][0], c["t"][1], c["t"][2]))


func _mode(m: String, ao_only: bool) -> void:
	disc.enabled = m.begins_with("disc")
	disc.half_resolution = m.contains("half")
	disc.intensity = 1.0
	disc.history_frames = 8 if m.contains("history") else 0
	xe.enabled = m.begins_with("xegtao")
	# XeGTAO limits its radius in pixels. Scaled to this window, so it looks as it does at 1080p;
	# "free" lifts the limits up to DiscAO's own, which is XeGTAO's best case (shown for information, it is not how it ships).
	xe.min_screen_radius_px = 0.0 if m.contains("free") else 48.0 * SIZE.y / 1080.0
	xe.max_screen_radius_px = (432.0 if m.contains("free") else 144.0) * SIZE.y / 1080.0
	xe.reset_accumulation()
	root.debug_draw = Viewport.DEBUG_DRAW_SSAO if ao_only and disc.enabled else Viewport.DEBUG_DRAW_DISABLED


func _shot() -> PackedFloat32Array:
	var img: Image
	if xe.enabled:
		img = xe.get_last_ao_image()
	else:
		img = root.get_texture().get_image()
		img.convert(Image.FORMAT_RGB8)
	return _floats(img)


func _floats(img: Image) -> PackedFloat32Array:
	var step: int = 1 if img.get_format() in [Image.FORMAT_R8, Image.FORMAT_L8] else 3
	var d: PackedByteArray = img.get_data()
	var f := PackedFloat32Array()
	f.resize(img.get_width() * img.get_height())
	for i: int in f.size():
		f[i] = d[i * step] / 255.0
	return f


func _save(f: PackedFloat32Array, name: String, size: Vector2i = SIZE) -> void:
	var b := PackedByteArray()
	b.resize(f.size())
	for i: int in f.size():
		b[i] = roundi(clampf(f[i], 0.0, 1.0) * 255.0)
	Image.create_from_data(size.x, size.y, false, Image.FORMAT_L8, b).save_png(out_dir.path_join(name + ".png"))


func _rmse(a: PackedFloat32Array, b: PackedFloat32Array) -> float:
	var s: float = 0.0
	for i: int in a.size():
		s += (a[i] - b[i]) * (a[i] - b[i])
	return sqrt(s / a.size())


func _worst(a: PackedFloat32Array, b: PackedFloat32Array) -> float:
	var m: float = 0.0
	for i: int in a.size():
		m = maxf(m, absf(a[i] - b[i]))
	return m


func _share(a: PackedFloat32Array, b: PackedFloat32Array, limit: float) -> float:
	var n: int = 0
	for i: int in a.size():
		n += int(absf(a[i] - b[i]) > limit)
	return float(n) / a.size()


func _check(name: String, ok: bool, detail: String) -> void:
	print("%s  %-34s %s" % ["PASS" if ok else "FAIL", name, detail])
	if not ok:
		failures += 1


func _run() -> void:
	var args: PackedStringArray = OS.get_cmdline_user_args()
	var truth_dir: String = args[0] if args.size() > 0 else ""
	out_dir = ProjectSettings.globalize_path(args[1] if args.size() > 1 else "res://compare/out/disc_ao_test")
	DirAccess.make_dir_recursive_absolute(out_dir)
	DisplayServer.window_set_size(SIZE)
	root.size = SIZE
	root.msaa_3d = Viewport.MSAA_DISABLED

	env = Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color.WHITE
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color.WHITE
	xe = XeGTAOCompositorEffect.new()
	disc = DiscAOCompositorEffect.new()
	disc.radius = RADIUS
	var we := WorldEnvironment.new()
	we.environment = env
	we.compositor = Compositor.new()
	we.compositor.compositor_effects = [xe, disc]
	root.add_child(we)
	camera = Camera3D.new()
	camera.near = 0.05
	camera.far = 500.0
	root.add_child(camera)
	var scenes: Dictionary = JSON.parse_string(FileAccess.get_file_as_string("res://lab/scenes.json"))

	# ---- truth
	if not truth_dir.is_empty():
		print("error against ray tracing, RMSE x1000")
		for s: String in scenes:
			_build(scenes[s]["prims"])
			for c: int in scenes[s]["cams"].size():
				var file: String = truth_dir.path_join("%s%d__truth.png" % [s, c])
				if not FileAccess.file_exists(file):
					continue
				var timg: Image = Image.load_from_file(file)
				if timg.get_size() != SIZE:
					continue
				timg.convert(Image.FORMAT_L8)
				var truth: PackedFloat32Array = _floats(timg)
				_look(scenes[s]["cams"][c])
				var row: Dictionary = {}
				for m: String in ["xegtao", "xegtao_free", "disc", "disc_half"]:
					_mode(m, true)
					await _frames(40 if m.begins_with("xegtao") else 4)
					var f: PackedFloat32Array = _shot()
					_save(f, "%s%d__%s" % [s, c, m])
					row[m] = _rmse(f, truth) * 1000.0
				_check("%s%d" % [s, c], row["disc"] < row["xegtao"], "xegtao %.1f   without pixel limits %.1f   disc %.1f   disc half-res %.1f" % [row["xegtao"], row["xegtao_free"], row["disc"], row["disc_half"]])

	# ---- ghosting
	_build(scenes["room"]["prims"])
	var cams: Array = scenes["room"]["cams"]
	for m: String in ["disc", "disc_half", "xegtao"]:
		_mode(m, true)
		_look(cams[1])
		await _frames(20)
		_look(cams[2])
		await _frames(1)
		var first: PackedFloat32Array = _shot()
		await _frames(20)
		var cut: float = _worst(first, _shot())
		var ball: Node3D = world.get_child(world.get_child_count() - 3)
		ball.position.x += 0.6
		await _frames(1)
		first = _shot()
		await _frames(20)
		var jump: float = _worst(first, _shot())
		ball.position.x -= 0.6
		if m == "xegtao":
			print("info  %-34s first frame after cut off by %.3f, after jump %.3f" % ["xegtao, for comparison", cut, jump])
		else:
			_check(m + ": no ghosting", cut == 0.0 and jump == 0.0, "largest difference after cut %.4f, after jump %.4f" % [cut, jump])

	# ---- what history_frames may leave behind
	_mode("disc_history", true)
	_look(cams[1])
	await _frames(20)
	_look(cams[2])
	await _frames(1)
	var got: PackedFloat32Array = _shot()
	_mode("disc", true)
	await _frames(2)
	_check("history: camera cut", _share(got, _shot(), 0.05) < 0.001, "off by > 0.05 in the first frame: %.3f%%" % (_share(got, _shot(), 0.05) * 100.0))
	var slider: Node3D = world.get_child(world.get_child_count() - 3)
	var home: float = slider.position.x
	_mode("disc_history", true)
	await _frames(12)
	slider.position.x = home + 0.6
	await _frames(1)
	got = _shot()
	await _frames(12)
	var late: PackedFloat32Array = _shot()
	_mode("disc", true)
	await _frames(2)
	var alone: PackedFloat32Array = _shot()
	_check("history: object jumps", _share(got, alone, 0.05) < 0.001 and _worst(late, alone) < 0.02, "off by > 0.05 in the first frame: %.3f%%, worst 12 frames later: %.3f" % [_share(got, alone, 0.05) * 100.0, _worst(late, alone)])
	_mode("disc_history", true)
	for i: int in 24:
		slider.position.x = home + 0.6 - i * 0.025
		await _frames(1)
	got = _shot()
	_mode("disc", true)
	await _frames(2)
	alone = _shot()
	_save(got, "slide_history")
	_save(alone, "slide_single")
	_check("history: object slides", _share(got, alone, 0.05) < 0.001, "off by > 0.05: %.3f%%, RMSE x1000 %.1f" % [_share(got, alone, 0.05) * 100.0, _rmse(got, alone) * 1000.0])
	slider.position.x = home

	# ---- off
	_mode("none", false)
	await _frames(4)
	var plain: PackedFloat32Array = _shot()
	_mode("disc", false)
	await _frames(4)
	var with_ao: PackedFloat32Array = _shot()
	disc.intensity = 0.0
	await _frames(4)
	var zero: float = _worst(plain, _shot())
	_mode("none", false)
	await _frames(4)
	_check("off leaves no trace", zero == 0.0 and _worst(plain, _shot()) == 0.0 and _worst(plain, with_ao) > 0.2, "intensity 0: %.4f, disabled: %.4f, AO changes lit image by %.2f" % [zero, _worst(plain, _shot()), _worst(plain, with_ao)])

	# ---- sharing the engine's SSAO slot: switch between DiscAO and Godot's SSAO
	env.ssao_enabled = true
	await _frames(6)
	var ssao: PackedFloat32Array = _shot()
	env.ssao_enabled = false
	_mode("disc", false)
	await _frames(4)
	env.ssao_enabled = false
	_mode("none", false)
	env.ssao_enabled = true
	await _frames(6)
	# Godot 4.7.1's SSAO never writes the last pixel column (it stays black, or keeps DiscAO's values).
	var after: PackedFloat32Array = _shot()
	for y: int in SIZE.y:
		after[y * SIZE.x + SIZE.x - 1] = ssao[y * SIZE.x + SIZE.x - 1]
	var ssao_again: float = _worst(ssao, after)
	env.ssao_enabled = false
	_mode("disc", false)
	await _frames(4)
	var disc_again: float = _worst(with_ao, _shot())
	_check("switching with Godot's SSAO", ssao_again == 0.0 and disc_again == 0.0 and _worst(ssao, plain) > 0.05, "SSAO after DiscAO differs by %.4f, DiscAO after SSAO by %.4f" % [ssao_again, disc_again])

	# ---- ortho: only the camera's distance changes, so the picture must not
	var near_shot := PackedFloat32Array()
	for m: String in ["disc", "disc_half"]:
		for d: float in [8.0, 300.0, 3000.0]:
			_mode(m, true)
			_look(cams[2])
			camera.far = 5000.0
			camera.position = Vector3(-2.5, 0.4, 2.4) + camera.basis.z * d
			camera.projection = Camera3D.PROJECTION_ORTHOGONAL
			camera.size = 4.0
			await _frames(4)
			var ortho: PackedFloat32Array = _shot()
			_save(ortho, "ortho_%s_%d" % [m, d])
			if d == 8.0:
				near_shot = ortho
			else:
				_check("ortho %s, camera %d m away" % [m, d], _rmse(ortho, near_shot) < 0.01, "RMSE x1000 to 8 m away: %.1f" % (_rmse(ortho, near_shot) * 1000.0))
	camera.far = 500.0

	# ---- MSAA edges in the lit picture
	_look(cams[1])
	root.scaling_3d_mode = Viewport.SCALING_3D_MODE_BILINEAR
	for m: String in ["none", "disc", "disc_half"]:
		_mode(m, false)
		root.msaa_3d = Viewport.MSAA_4X
		root.scaling_3d_scale = 1.0
		await _frames(4)
		var ms: PackedFloat32Array = _shot()
		_save(ms, "edges_%s_msaa" % m)
		root.scaling_3d_scale = 2.0
		await _frames(4)
		var ss: PackedFloat32Array = _shot()
		_save(ss, "edges_%s_ss" % m)
		root.scaling_3d_scale = 1.0
		print("info  %-34s RMSE x1000 between MSAA and 2x2 supersampled MSAA: %.1f, worst %.2f" % ["edges, " + m, _rmse(ms, ss) * 1000.0, _worst(ms, ss)])
	print("%d failed" % failures)
	quit(1 if failures > 0 else 0)
