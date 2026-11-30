extends SceneTree

## Flies the camera along a path with one AO mode. Render each mode, then put them side by side.
##
## Real time, recorded with ffmpeg (started by this script when the camera starts moving, so
## every mode's recording starts at the same point of the path):
##   godot --path . -s <this script> -- <scene> <settings.json> <mode> <seconds> <out.mp4>
## <mode> is one of rig.gd's MODES; add ":ao" to show the AO term only (e.g. xegtao_high:ao).
## ffmpeg must be on PATH, or set XEGTAO_FFMPEG to its full path. The game runs fullscreen
## on a 1920x1080 screen and ffmpeg records that screen (ddagrab). Don't touch the computer meanwhile.
##
## Frame-exact, with Godot's Movie Maker (slower, but every mode gets identical frames):
##   godot --path . --write-movie <out>.avi --fixed-fps 60 --resolution 1920x1080 \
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
	var record_to: String = args[4] if args.size() > 4 else ""
	if not record_to.is_empty():
		# Fullscreen, so the taskbar and other windows can't end up in the recording.
		DisplayServer.window_set_mode(DisplayServer.WINDOW_MODE_FULLSCREEN)
		DisplayServer.window_set_title("xegtao-capture")
		DisplayServer.window_set_vsync_mode(DisplayServer.VSYNC_ENABLED)  # no tearing in the recording
	_rig = load(here.path_join("rig.gd")).new()
	if not await _rig.setup(root, args[0], settings):
		quit(1)
		return
	# "<mode>:ao" shows only the AO term (Godot's SSAO debug view, or XeGTAO's).
	var ao_only: bool = mode_name.ends_with(":ao")
	mode_name = mode_name.trim_suffix(":ao")
	if mode_name != "check":
		_rig.apply_mode(mode_name, ao_only)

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

	if not record_to.is_empty():
		await _run_recorded(pos, look, fov, seconds, record_to)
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


## Real time: the camera's place on the path comes from the clock, so a slow frame
## doesn't stretch the video. Starts ffmpeg as the camera starts moving.
func _run_recorded(pos: Array[Vector3], look: Array[Vector3], fov: float, seconds: float, out_file: String) -> void:
	_rig.place_camera(_at(pos, 0.0), _at(look, 0.0), fov)
	var settle_until: int = Time.get_ticks_msec() + 3000  # scene start-up, shaders, exposure
	while Time.get_ticks_msec() < settle_until:
		await process_frame
	var ffmpeg: String = OS.get_environment("XEGTAO_FFMPEG")
	if ffmpeg.is_empty():
		ffmpeg = "ffmpeg"
	# Desktop Duplication (ddagrab) sees what Vulkan presents; window capture (gdigrab
	# title=...) only sees the window's first GDI frame. The window sits at the screen's
	# top-left, so that 1920x1080 region is the game.
	var win_pos: Vector2i = DisplayServer.window_get_position() - DisplayServer.screen_get_position()
	var grab: String = "ddagrab=output_idx=0:framerate=60:draw_mouse=0:video_size=1920x1080:offset_x=%d:offset_y=%d" % [win_pos.x, win_pos.y]
	var pid: int = OS.create_process(ffmpeg, [
		"-y", "-loglevel", "error", "-f", "lavfi", "-i", grab, "-t", str(seconds + 2.0),
		"-c:v", "h264_nvenc", "-preset", "p7", "-cq", "18",
		ProjectSettings.globalize_path(out_file)])
	if pid <= 0:
		push_error("Could not start ffmpeg (%s)" % ffmpeg)
		return
	# Hold still while ffmpeg starts (its start-up time varies). The first moving frame is
	# the sync point: cut every mode's recording there (see compare/make_video.py).
	await create_timer(1.5).timeout
	var start: int = Time.get_ticks_msec()
	while true:
		var elapsed: float = float(Time.get_ticks_msec() - start) / 1000.0
		if elapsed > seconds + 0.5:
			break
		var t: float = _ease(int(elapsed * FPS), int(seconds * FPS))
		_rig.place_camera(_at(pos, t), _at(look, t), fov)
		await process_frame
	# ffmpeg stops by itself after -t seconds; give it time to finish the file.
	while OS.is_process_running(pid):
		await create_timer(0.2).timeout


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
