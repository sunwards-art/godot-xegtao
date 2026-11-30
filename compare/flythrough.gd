extends SceneTree

## Flies the camera along a path with one AO mode, for Godot's Movie Maker mode, so every
## mode renders exactly the same frames. Render each mode, then put them side by side.
##
##   godot --path . --write-movie <out_dir>/frame.png --fixed-fps 60 --resolution 1920x1080 \
##     -s <this script> -- <scene> <settings.json> <mode> [seconds]
## With <mode> "check" it renders nothing useful: it casts physics rays along the path and
## prints where the camera would pass through collision geometry.
##
## settings.json holds rig.gd's settings plus
##   "path": [{"pos": [x, y, z], "look_at": [x, y, z]}, ...]   at least two points
##   "fov": 60
## The camera follows a Catmull-Rom curve through the points, easing in and out.

const FPS: int = 60
## Held on the first pose so TAA, exposure and the scene's own start-up (the Bistro demo
## fades into its time of day) settle. Cut them from the video: ffmpeg -ss 2.
const SETTLE_FRAMES: int = 120

var _rig: RefCounted


func _initialize() -> void:
	_run.call_deferred()


func _run() -> void:
	var here: String = (get_script() as Script).resource_path.get_base_dir()
	var args: PackedStringArray = OS.get_cmdline_user_args()
	var settings: Dictionary = JSON.parse_string(FileAccess.get_file_as_string(args[1]))
	var mode_name: String = args[2]
	var seconds: float = float(args[3]) if args.size() > 3 else 20.0
	_rig = load(here.path_join("rig.gd")).new()
	if not await _rig.setup(root, args[0], settings):
		quit(1)
		return
	if mode_name != "check":
		_rig.apply_mode(mode_name)

	var path: Array = settings["path"]
	var pos: Array[Vector3] = []
	var look: Array[Vector3] = []
	for p: Dictionary in path:
		pos.append(Vector3(p["pos"][0], p["pos"][1], p["pos"][2]))
		look.append(Vector3(p["look_at"][0], p["look_at"][1], p["look_at"][2]))
	var fov: float = float(settings.get("fov", 60.0))
	var total: int = int(seconds * FPS)
	if mode_name == "check":
		await _check_path(pos, total)
		quit(0)
		return

	# Driven by frames actually drawn: a minimised window skips drawing, and the video
	# must still get every pose.
	var start: int = Engine.get_frames_drawn()
	while true:
		var f: int = Engine.get_frames_drawn() - start
		if f >= SETTLE_FRAMES + total:
			break
		var t: float = _ease(f - SETTLE_FRAMES, total)
		_rig.place_camera(_at(pos, t), _at(look, t), fov)
		await process_frame
	quit(0)


func _ease(frame: int, total: int) -> float:
	var t: float = clampf(float(frame) / float(total - 1), 0.0, 1.0)
	return t * t * (3.0 - 2.0 * t)  # ease in and out


func _at(points: Array[Vector3], t: float) -> Vector3:
	var seg_f: float = t * float(points.size() - 1)
	var seg: int = mini(int(seg_f), points.size() - 2)
	return _spline(points, seg, seg_f - float(seg))


func _check_path(pos: Array[Vector3], total: int) -> void:
	await physics_frame
	var space: PhysicsDirectSpaceState3D = root.world_3d.direct_space_state
	var prev: Vector3 = _at(pos, 0.0)
	var hits: int = 0
	for f: int in range(1, total):
		var p: Vector3 = _at(pos, _ease(f, total))
		var q := PhysicsRayQueryParameters3D.create(prev, p)
		var r: Dictionary = space.intersect_ray(q)
		if not r.is_empty():
			hits += 1
			print("frame %d (%.1f s): passes through %s at %s" % [f, float(f) / FPS, (r["collider"] as Node).name, r["position"]])
		prev = p
	print("path check: %d crossings" % hits)


## Catmull-Rom through points[seg] .. points[seg + 1], with the ends clamped.
func _spline(points: Array[Vector3], seg: int, u: float) -> Vector3:
	var p0: Vector3 = points[maxi(seg - 1, 0)]
	var p1: Vector3 = points[seg]
	var p2: Vector3 = points[seg + 1]
	var p3: Vector3 = points[mini(seg + 2, points.size() - 1)]
	return p1.cubic_interpolate(p2, p0, p3, u)
