extends SceneTree

## Moving-object test for XeGTAO's temporal accumulation (run windowed: it needs the GPU).
##
##   godot --path . -s compare/moving_objects.gd [-- --save]
##
## A box and a sphere slide over a floor next to a static wall. After they have moved for a
## while, the AO is compared with a reference: the same frame with the objects frozen,
## the history reset and the AO fully converged. Ghosts (shadow trails, smeared objects)
## show up as pixels that differ from the reference. Prints one RESULT line per setup:
##   mean   mean |AO - reference| over the image
##   ghost  share of pixels off by more than 0.10
## A still scene is also compared with and without history clamping, to show what the
## clamping costs when nothing moves.

const SIZE := Vector2i(960, 540)
const MOVE_FRAMES := 48
const CONVERGE_FRAMES := 40

const SETUPS: Array = [
	# name, use_motion_vectors, history_clamp_margin (< 0: clamping off), velocity_sign
	["before (no clamp, no motion vectors)", false, -1.0, 1.0],
	["clamp only", false, 0.08, 1.0],
	["clamp + motion vectors", true, 0.08, 1.0],
	["motion vectors, wrong sign", true, 0.08, -1.0],
]

var effect: XeGTAOCompositorEffect
var camera: Camera3D
var movers: Array[Node3D] = []
var save_images: bool = false


func _init() -> void:
	save_images = "--save" in OS.get_cmdline_user_args()
	_run.call_deferred()


func _run() -> void:
	root.size = SIZE
	_build_scene()
	for orbit: bool in [false, true]:
		for s: Array in SETUPS:
			var r: Dictionary = await _measure(s, orbit)
			print("RESULT %-36s camera %-6s mean %.4f  ghost %5.2f%%" % [s[0], "orbit" if orbit else "still", r.mean, r.ghost * 100.0])
	# Still scene: what clamping costs when nothing moves (both converged).
	var a: Image = await _converged_still(-1.0)
	var flicker_off: Dictionary = await _flicker()
	var b: Image = await _converged_still(0.08)
	var flicker_on: Dictionary = await _flicker()
	var d: Dictionary = _diff(b, a)
	print("RESULT still scene, clamp vs no clamp: mean %.4f  ghost %5.2f%%" % [d.mean, d.ghost * 100.0])
	print("RESULT still scene flicker (frame to frame): no clamp %.5f, clamp %.5f" % [flicker_off.mean, flicker_on.mean])
	quit()


func _build_scene() -> void:
	var world := Node3D.new()
	root.add_child(world)
	var env := Environment.new()
	env.background_mode = Environment.BG_COLOR
	env.background_color = Color(0.6, 0.7, 0.85)
	env.ambient_light_source = Environment.AMBIENT_SOURCE_COLOR
	env.ambient_light_color = Color.WHITE
	env.ambient_light_energy = 1.0
	var we := WorldEnvironment.new()
	we.environment = env
	world.add_child(we)

	camera = Camera3D.new()
	camera.compositor = Compositor.new()
	effect = XeGTAOCompositorEffect.new()
	effect.debug_ao_only = true
	camera.compositor.compositor_effects = [effect]
	world.add_child(camera)

	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.8, 0.8, 0.8)
	var floor_mesh := MeshInstance3D.new()
	var pm := PlaneMesh.new()
	pm.size = Vector2(30, 30)
	floor_mesh.mesh = pm
	floor_mesh.material_override = mat
	world.add_child(floor_mesh)
	var wall := MeshInstance3D.new()
	var wm := BoxMesh.new()
	wm.size = Vector3(10, 3, 0.3)
	wall.mesh = wm
	wall.material_override = mat
	wall.position = Vector3(0, 1.5, -3)
	world.add_child(wall)

	var box := MeshInstance3D.new()
	var bm := BoxMesh.new()
	bm.size = Vector3(1, 1, 1)
	box.mesh = bm
	box.material_override = mat
	world.add_child(box)
	var ball := MeshInstance3D.new()
	var sm := SphereMesh.new()
	sm.radius = 0.6
	sm.height = 1.2
	ball.mesh = sm
	ball.material_override = mat
	world.add_child(ball)
	movers = [box, ball]


func _place(t: float, orbit: bool) -> void:
	# t in frames. Box slides along the wall, ball moves across and toward the camera.
	movers[0].position = Vector3(-3.0 + t * 0.06, 0.5, -2.2)
	movers[1].position = Vector3(2.5 - t * 0.04, 0.6, -0.5 + t * 0.03)
	var yaw: float = deg_to_rad(t * 0.4) if orbit else 0.0
	var eye := Vector3(sin(yaw) * 7.0, 3.0, cos(yaw) * 7.0)
	camera.look_at_from_position(eye, Vector3(0, 0.6, -1.0))


func _frame() -> void:
	await RenderingServer.frame_post_draw


func _apply(s: Array) -> void:
	effect.use_motion_vectors = s[1]
	effect.history_clamp = s[2] >= 0.0
	effect.history_clamp_margin = maxf(0.0, s[2])
	effect.velocity_sign = s[3]


func _measure(s: Array, orbit: bool) -> Dictionary:
	_apply(s)
	_place(0.0, orbit)
	effect.reset_accumulation()
	for i: int in range(CONVERGE_FRAMES):
		await _frame()
	for i: int in range(1, MOVE_FRAMES + 1):
		_place(float(i), orbit)
		await _frame()
	var moving: Image = effect.get_last_ao_image()
	# Reference: same positions, nothing moving, fresh converged history.
	effect.reset_accumulation()
	for i: int in range(CONVERGE_FRAMES):
		await _frame()
	var ref: Image = effect.get_last_ao_image()
	if save_images:
		var tag: String = ("%s_%s" % [s[0], "orbit" if orbit else "still"]).validate_filename().replace(" ", "_")
		moving.save_png("res://compare/out/motion/obj_%s.png" % tag)
		ref.save_png("res://compare/out/motion/obj_%s_ref.png" % tag)
	return _diff(moving, ref)


func _converged_still(margin: float) -> Image:
	_apply(["", true, margin, 1.0])
	_place(0.0, false)
	effect.reset_accumulation()
	for i: int in range(CONVERGE_FRAMES):
		await _frame()
	return effect.get_last_ao_image()


## Mean change between consecutive frames once converged (camera and objects still).
func _flicker() -> Dictionary:
	var prev: Image = effect.get_last_ao_image()
	var total: float = 0.0
	for i: int in range(8):
		await _frame()
		var cur: Image = effect.get_last_ao_image()
		total += _diff(cur, prev).mean
		prev = cur
	return {"mean": total / 8.0}


func _diff(a: Image, b: Image) -> Dictionary:
	# Test helper over a 960x540 capture, not a hot path.
	var da: PackedByteArray = a.get_data()
	var db: PackedByteArray = b.get_data()
	var n: int = mini(da.size(), db.size())
	var total: float = 0.0
	var bad: int = 0
	for i: int in range(n):
		var d: int = absi(da[i] - db[i])
		total += d
		if d > 25:
			bad += 1
	return {"mean": total / maxf(1.0, n) / 255.0, "ghost": float(bad) / maxf(1.0, n)}
