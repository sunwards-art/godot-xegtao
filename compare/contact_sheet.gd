extends SceneTree

## Renders thumbnails from a grid of candidate cameras so good comparison views can be
## picked by eye. Saves numbered contact sheets and candidates.json (index -> pos, look_at).
## Run windowed:
##   godot --path . -s res://compare/contact_sheet.gd -- <scene> <settings.json> <out_dir> [grid] [eye_height]
## settings.json uses the same keys as compare.gd's views file; "views" is ignored.

const THUMB := Vector2i(480, 270)
const COLUMNS: int = 6
const ROWS: int = 5
const DIRECTIONS: int = 8


func _initialize() -> void:
	_run.call_deferred()


func _frames(n: int) -> void:
	for i: int in range(n):
		await process_frame


func _run() -> void:
	var args: PackedStringArray = OS.get_cmdline_user_args()
	var settings: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[1]))
	var out_dir: String = ProjectSettings.globalize_path(args[2])
	var grid: int = int(args[3]) if args.size() > 3 else 4
	var eye_height: float = float(args[4]) if args.size() > 4 else 1.6
	DirAccess.make_dir_recursive_absolute(out_dir)
	DisplayServer.window_set_size(THUMB)
	root.size = THUMB

	var scene := (load(args[0]) as PackedScene).instantiate() as Node3D
	var rot: Array = settings.get("scene_rotation", [0.0, 0.0, 0.0])
	scene.rotation_degrees = Vector3(rot[0], rot[1], rot[2])
	scene.scale = Vector3.ONE * float(settings.get("scene_scale", 1.0))
	root.add_child(scene)
	_adjust_scene_lights(scene, settings)

	var sky := Sky.new()
	var hdri: String = settings.get("sky_hdri", "")
	if hdri.is_empty():
		sky.sky_material = ProceduralSkyMaterial.new()
	else:
		var pano := PanoramaSkyMaterial.new()
		pano.panorama = load(hdri)
		pano.energy_multiplier = float(settings.get("sky_energy", 1.0))
		sky.sky_material = pano
	var env := Environment.new()
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.tonemap_mode = Environment.TONE_MAPPER_AGX
	env.tonemap_exposure = float(settings.get("exposure", 1.0))
	env.ambient_light_energy = float(settings.get("ambient_energy", 1.0))
	var world_env := WorldEnvironment.new()
	world_env.environment = env
	var compositor := Compositor.new()
	compositor.compositor_effects = [XeGTAOCompositorEffect.new()]
	world_env.compositor = compositor
	root.add_child(world_env)
	var sun := DirectionalLight3D.new()
	var sa: Array = settings.get("sun", [-50.0, -35.0])
	sun.rotation_degrees = Vector3(sa[0], sa[1], 0.0)
	sun.light_energy = float(settings.get("sun_energy", 1.0))
	sun.shadow_enabled = true
	root.add_child(sun)
	var cam := Camera3D.new()
	cam.fov = 60.0
	cam.far = 2000.0
	root.add_child(cam)
	cam.make_current()

	var bounds := _bounds(scene)
	print("bounds %s .. %s" % [bounds.position, bounds.end])
	var candidates: Array = []
	for gx: int in range(grid):
		for gz: int in range(grid):
			var fx: float = (float(gx) + 0.5) / float(grid)
			var fz: float = (float(gz) + 0.5) / float(grid)
			var pos := Vector3(lerpf(bounds.position.x, bounds.end.x, fx), bounds.position.y + eye_height,
				lerpf(bounds.position.z, bounds.end.z, fz))
			for d: int in range(DIRECTIONS):
				var ang: float = TAU * float(d) / float(DIRECTIONS)
				var look := pos + Vector3(sin(ang), -0.08, cos(ang)) * 5.0
				candidates.append({"pos": [pos.x, pos.y, pos.z], "look_at": [look.x, look.y, look.z]})

	var per_sheet: int = COLUMNS * ROWS
	var sheet: Image = null
	for i: int in range(candidates.size()):
		var c: Dictionary = candidates[i]
		cam.position = Vector3(c["pos"][0], c["pos"][1], c["pos"][2])
		cam.look_at(Vector3(c["look_at"][0], c["look_at"][1], c["look_at"][2]), Vector3.UP)
		await _frames(10)
		var img: Image = root.get_texture().get_image()
		img.convert(Image.FORMAT_RGB8)
		var slot: int = i % per_sheet
		if slot == 0:
			sheet = Image.create(THUMB.x * COLUMNS, THUMB.y * ROWS, false, Image.FORMAT_RGB8)
		sheet.blit_rect(img, Rect2i(Vector2i.ZERO, THUMB), Vector2i((slot % COLUMNS) * THUMB.x, (slot / COLUMNS) * THUMB.y))
		if slot == per_sheet - 1 or i == candidates.size() - 1:
			sheet.save_png(out_dir.path_join("sheet_%02d.png" % (i / per_sheet)))
	var f := FileAccess.open(out_dir.path_join("candidates.json"), FileAccess.WRITE)
	f.store_string(JSON.stringify(candidates, "  "))
	f.close()
	print("%d candidates, sheets in %s" % [candidates.size(), out_dir])
	quit()


func _bounds(node: Node) -> AABB:
	var result := AABB()
	var first: bool = true
	var stack: Array[Node] = [node]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		stack.append_array(n.get_children())
		if n is MeshInstance3D and (n as MeshInstance3D).mesh != null:
			var mi := n as MeshInstance3D
			var box: AABB = mi.global_transform * mi.mesh.get_aabb()
			result = box if first else result.merge(box)
			first = false
	return result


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
