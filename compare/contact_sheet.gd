extends SceneTree

## Renders thumbnails from a grid of candidate cameras so good comparison views can be
## picked by eye. Saves numbered contact sheets and candidates.json (index -> pos, look_at).
## Run windowed:
##   godot --path . -s <this script> -- <scene> <settings.json> <out_dir> [grid] [eye_height]
## settings.json uses rig.gd's settings; candidates use XeGTAO High. eye_height is
## measured from the bottom of the scene's bounds, or from "candidate_area": {"center": [x, z],
## "size": [sx, sz], "ground_y": y} when given, which also limits the grid to that area.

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
	var here: String = (get_script() as Script).resource_path.get_base_dir()
	var args: PackedStringArray = OS.get_cmdline_user_args()
	var settings: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[1]))
	var out_dir: String = ProjectSettings.globalize_path(args[2])
	var grid: int = int(args[3]) if args.size() > 3 else 4
	var eye_height: float = float(args[4]) if args.size() > 4 else 1.6
	DirAccess.make_dir_recursive_absolute(out_dir)
	DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_WINDOWED)
	DisplayServer.window_set_size(THUMB)
	root.size = THUMB

	var rig: RefCounted = load(here.path_join("rig.gd")).new()
	if not await rig.setup(root, args[0], settings):
		quit(1)
		return
	rig.apply_mode("xegtao_high")
	rig.effect.max_accum_frames = 8

	var bounds := _bounds(rig.scene)
	print("bounds %s .. %s" % [bounds.position, bounds.end])
	if settings.has("candidate_area"):
		var area: Dictionary = settings["candidate_area"]
		var c: Array = area["center"]
		var sz: Array = area["size"]
		bounds = AABB(Vector3(c[0] - sz[0] * 0.5, float(area.get("ground_y", 0.0)), c[1] - sz[1] * 0.5),
			Vector3(sz[0], 1.0, sz[1]))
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
		rig.place_camera(Vector3(c["pos"][0], c["pos"][1], c["pos"][2]),
			Vector3(c["look_at"][0], c["look_at"][1], c["look_at"][2]))
		await _frames(12)
		var img: Image = root.get_texture().get_image()
		img.convert(Image.FORMAT_RGB8)
		img.resize(THUMB.x, THUMB.y)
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
