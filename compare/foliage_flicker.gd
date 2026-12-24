extends SceneTree

## Flicker of the AO on thin, two-sided foliage while the camera moves.
##
##   godot --path . -s res://compare/foliage_flicker.gd -- <out_dir> [frames] [modes] [normals]
##
## Saves the AO of every frame, the cameras and the triangles for compare/foliage_flicker.py,
## which ray traces the scene to follow surface points from frame to frame.
## Modes: xegtao, disc (ambient path), disc_final (on_final_image), each with optional
## "+property=value" parts that set properties of the effect.
## Normals: flat (as the triangles lie), bent (away from the middle of each plant and up, the
## usual trick for soft foliage shading) or bumpy (flat with a strong normal map).

const SIZE := Vector2i(960, 540)

var camera: Camera3D
var verts := PackedVector3Array()


func _initialize() -> void:
	_run.call_deferred()


func _tri(a: Vector3, b: Vector3, c: Vector3) -> void:
	verts.append_array([a, b, c])


func _build(rng: RandomNumberGenerator) -> void:
	_tri(Vector3(-12, 0, -12), Vector3(12, 0, -12), Vector3(12, 0, 12))
	_tri(Vector3(-12, 0, -12), Vector3(12, 0, 12), Vector3(-12, 0, 12))
	for i: int in 9: # conifers: skirts of long, thin, drooping leaves around a trunk
		var at := Vector3(rng.randf_range(-4.0, 4.0), 0.0, rng.randf_range(-4.0, 1.5))
		for k: int in 6:
			var a: float = k * TAU / 6.0
			var p := Vector3(cos(a), 0, sin(a)) * 0.09
			var q := Vector3(cos(a + TAU / 6.0), 0, sin(a + TAU / 6.0)) * 0.09
			_tri(at + p, at + q, at + q + Vector3.UP * 3.0)
			_tri(at + p, at + q + Vector3.UP * 3.0, at + p + Vector3.UP * 3.0)
		for ring: int in 6:
			var h: float = 0.6 + ring * 0.5
			var reach: float = 1.35 - ring * 0.19
			for k: int in 14:
				var a: float = (k + rng.randf()) * TAU / 14.0
				var dir := Vector3(cos(a), rng.randf_range(-0.55, -0.15), sin(a))
				var side := Vector3(-sin(a), rng.randf_range(-0.4, 0.4), cos(a)) * reach * 0.22
				var base: Vector3 = at + Vector3.UP * (h + 0.3)
				var mid: Vector3 = base + dir * reach * 0.6
				_tri(base, mid + side, base + dir * reach)
				_tri(base, base + dir * reach, mid - side)
	for i: int in 260: # broad leaves in clumps
		var c := Vector3(rng.randf_range(-4.5, 4.5), rng.randf_range(0.2, 2.6), rng.randf_range(-3.5, 2.0))
		var b := Basis.from_euler(Vector3(rng.randf(), rng.randf(), rng.randf()) * TAU)
		var s: float = rng.randf_range(0.08, 0.3)
		for k: int in 5:
			_tri(c, c + b * Vector3(cos(k * TAU / 5.0), 0, sin(k * TAU / 5.0)) * s, c + b * Vector3(cos((k + 1) * TAU / 5.0), 0, sin((k + 1) * TAU / 5.0)) * s)


func _run() -> void:
	var args: PackedStringArray = OS.get_cmdline_user_args()
	var out: String = args[0]
	var frames: int = int(args[1]) if args.size() > 1 else 12
	var modes: PackedStringArray = args[2].split(",") if args.size() > 2 else PackedStringArray(["xegtao", "disc", "disc_final"])
	DirAccess.make_dir_recursive_absolute(out)
	DisplayServer.window_set_size(SIZE)
	root.size = SIZE
	root.msaa_3d = Viewport.MSAA_4X
	var rng := RandomNumberGenerator.new()
	rng.seed = 7
	_build(rng)
	var normals: String = args[3] if args.size() > 3 else "flat"
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)
	for i: int in verts.size():
		var t: int = i - i % 3
		var n: Vector3 = (verts[t + 2] - verts[t]).cross(verts[t + 1] - verts[t]).normalized()
		if normals == "bent" and t >= 6:
			n = (verts[i] - Vector3(roundf(verts[t].x), 0.4, roundf(verts[t].z))).normalized()
		st.set_normal(n)
		st.set_tangent(Plane(n.cross(Vector3(0.36, 0.48, 0.8)).normalized(), 1.0))
		st.set_uv(Vector2(verts[i].x + verts[i].y * 0.7, verts[i].z + verts[i].y * 0.7) * 2.0)
		st.add_vertex(verts[i])
	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color.WHITE
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	if normals == "bumpy":
		var noise := NoiseTexture2D.new()
		noise.noise = FastNoiseLite.new()
		noise.noise.frequency = 0.03
		noise.seamless = true
		noise.as_normal_map = true
		noise.bump_strength = 12.0
		await noise.changed
		mat.normal_enabled = true
		mat.normal_texture = noise
	var mi := MeshInstance3D.new()
	mi.mesh = st.commit()
	mi.material_override = mat
	root.add_child(mi)
	FileAccess.open(out.path_join("tris.bin"), FileAccess.WRITE).store_buffer(verts.to_byte_array())

	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color.WHITE
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color.WHITE
	var we := WorldEnvironment.new()
	we.environment = env
	root.add_child(we)
	camera = Camera3D.new()
	camera.fov = 45.0
	root.add_child(camera)

	for mode: String in modes:
		var parts: PackedStringArray = mode.split("+")
		var disc: bool = parts[0].begins_with("disc")
		var fx: CompositorEffect = DiscAOCompositorEffect.new() if disc else XeGTAOCompositorEffect.new()
		if parts[0] == "disc_final":
			fx.on_final_image = true
		for i: int in range(1, parts.size()):
			fx.set(parts[i].get_slice("=", 0), str_to_var(parts[i].get_slice("=", 1)))
		fx.set("debug_ao_only", true)
		we.compositor = Compositor.new()
		we.compositor.compositor_effects = [fx]
		root.debug_draw = Viewport.DEBUG_DRAW_SSAO if parts[0] == "disc" else Viewport.DEBUG_DRAW_DISABLED
		for f: int in range(-10, frames):
			# A slow walk with a turn: about 2 pixels per frame, never a whole number of them.
			camera.position = Vector3(0.3 + f * 0.013, 1.5 + f * 0.0021, 6.5 - f * 0.011)
			camera.rotation = Vector3(-0.05, 0.02 - f * 0.0011, 0.0)
			await RenderingServer.frame_post_draw
			if f < 0:
				continue
			var img: Image = root.get_texture().get_image()
			img.convert(Image.FORMAT_L8)
			img.save_png(out.path_join("%s_%02d.png" % [mode.validate_filename(), f]))
			var p: Projection = camera.get_camera_projection()
			var o: Vector3 = camera.global_position
			var b: Basis = camera.global_basis
			var cam: Array = [p.x.x, absf(p.y.y), p.z.z, p.w.z, o.x, o.y, o.z, b.x.x, b.x.y, b.x.z, b.y.x, b.y.y, b.y.z, b.z.x, b.z.y, b.z.z]
			FileAccess.open(out.path_join("cam_%02d.json" % f), FileAccess.WRITE).store_string(JSON.stringify(cam, "", true, true))
	quit()
