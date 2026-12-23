extends RefCounted

## Shared setup for the comparison scripts (compare.gd, contact_sheet.gd, flythrough.gd):
## loads a scene, builds or reuses its lighting, owns the camera and switches AO modes.
##
## Settings (a JSON file, all keys optional):
##   "use_scene_environment": true  keep the scene's own WorldEnvironment, lights and camera
##                                   exposure, hide its UI. The keys below then don't apply.
##   "sky_hdri", "sky_energy", "exposure", "ambient_energy", "sun": [pitch, yaw], "sun_energy"
##   "scene_scale", "scene_rotation": [x, y, z] (degrees)
##   "scene_light_scale", "scene_light_range", "scene_light_shadows"  for imported lights
##   "native_resolution": true (default)  render at full window resolution, no upscaling
##   "msaa_3d": 0, 2, 4 or 8 (samples)   "taa": true/false   override the project's AA
##   "screen_space_aa": "smaa" / "fxaa" / "none"
##   "supersample": 2.0   render at this scale and downsample (captures only: slow)
##   "alpha_to_coverage": true   let MSAA smooth alpha-tested surfaces (foliage) too
##   "roughness_limiter": [amount, limit]   Godot's screen-space roughness limiter, which
##       stops shiny silhouettes sparkling under MSAA (e.g. [0.25, 0.18]); [] turns it off
##   "env_overrides": {"ssr_enabled": false, ...}   any Environment properties

## AO modes. "accum" is how many frames XeGTAO averages while the camera is still;
## 1 is what you get while it moves (without TAA).
const MODES: Dictionary = {
	"no_ao": {},
	"godot_ssao_medium": {"ssao": RenderingServer.ENV_SSAO_QUALITY_MEDIUM},
	"godot_ssao_ultra": {"ssao": RenderingServer.ENV_SSAO_QUALITY_ULTRA},
	"xegtao_high": {"xegtao": 2, "accum": 32},
	"xegtao_high_moving": {"xegtao": 2, "accum": 1},
	"xegtao_ultra": {"xegtao": 3, "accum": 32},
	"xegtao_high_halfres": {"xegtao": 2, "accum": 32, "half": true},
	"disc_medium": {"disc": 1},
	"disc_high": {"disc": 2},
	"disc_ultra": {"disc": 3},
	"disc_high_smooth": {"disc": 2, "smooth": 2},
	"disc_high_halfres": {"disc": 2, "half": true},
}

var root: Window
var scene: Node
var env: Environment
var effect: XeGTAOCompositorEffect
var disc: DiscAOCompositorEffect
var camera: Camera3D
var settings: Dictionary


## Loads the scene and lighting. Call with await.
func setup(p_root: Window, scene_path: String, p_settings: Dictionary) -> bool:
	root = p_root
	settings = p_settings
	var packed: PackedScene = load(scene_path)
	if packed == null:
		push_error("Could not load scene: %s" % scene_path)
		return false
	scene = packed.instantiate()
	if scene is Node3D:
		var rot: Array = settings.get("scene_rotation", [0.0, 0.0, 0.0])
		(scene as Node3D).rotation_degrees = Vector3(rot[0], rot[1], rot[2])
		(scene as Node3D).scale = Vector3.ONE * float(settings.get("scene_scale", 1.0))
	# As the current scene, like a normal game start: scene scripts may use current_scene.
	root.get_tree().change_scene_to_node(scene)
	while not scene.is_inside_tree():
		await root.get_tree().process_frame
	_adjust_scene_lights()
	if bool(settings.get("alpha_to_coverage", false)):
		_alpha_to_coverage()
	if bool(settings.get("use_scene_environment", false)):
		# Let the scene's own scripts run first (the Bistro demo sets quality and resolution).
		for i: int in range(3):
			await root.get_tree().process_frame
		if not _use_scene_rig():
			return false
	else:
		_build_rig()
	var overrides: Dictionary = settings.get("env_overrides", {})
	for key: String in overrides:
		env.set(key, overrides[key])
	force_native_resolution()
	return true


## Alpha-tested materials (foliage, railings) alias under MSAA unless they use
## alpha to coverage.
func _alpha_to_coverage() -> void:
	var seen: Dictionary = {}
	var stack: Array[Node] = [scene]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		stack.append_array(n.get_children())
		if not (n is MeshInstance3D) or (n as MeshInstance3D).mesh == null:
			continue
		var mi := n as MeshInstance3D
		for s: int in range(mi.mesh.get_surface_count()):
			var mat: Material = mi.get_active_material(s)
			if mat is BaseMaterial3D and not seen.has(mat):
				seen[mat] = true
				var b := mat as BaseMaterial3D
				if b.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_SCISSOR or b.transparency == BaseMaterial3D.TRANSPARENCY_ALPHA_HASH:
					b.alpha_antialiasing_mode = BaseMaterial3D.ALPHA_ANTIALIASING_ALPHA_TO_COVERAGE


## Full window resolution, no upscaler. Scenes like the Bistro demo set their own scale.
func force_native_resolution() -> void:
	if not bool(settings.get("native_resolution", true)):
		return
	root.scaling_3d_mode = Viewport.SCALING_3D_MODE_BILINEAR
	root.scaling_3d_scale = float(settings.get("supersample", 1.0))
	if settings.has("screen_space_aa"):
		root.screen_space_aa = {"smaa": Viewport.SCREEN_SPACE_AA_SMAA, "fxaa": Viewport.SCREEN_SPACE_AA_FXAA}.get(
			String(settings["screen_space_aa"]), Viewport.SCREEN_SPACE_AA_DISABLED)
	if settings.has("msaa_3d"):
		var samples: int = int(settings["msaa_3d"])
		root.msaa_3d = {0: Viewport.MSAA_DISABLED, 2: Viewport.MSAA_2X, 4: Viewport.MSAA_4X, 8: Viewport.MSAA_8X}.get(samples, Viewport.MSAA_4X)
	if settings.has("taa"):
		root.use_taa = bool(settings["taa"])
	if settings.has("roughness_limiter"):
		var rl: Array = settings["roughness_limiter"]
		RenderingServer.screen_space_roughness_limiter_set_active(not rl.is_empty(),
			float(rl[0]) if rl.size() > 0 else 0.25, float(rl[1]) if rl.size() > 1 else 0.18)


func apply_mode(mode_name: String, ao_only: bool = false) -> void:
	var mode: Dictionary = MODES[mode_name]
	env.ssao_enabled = mode.has("ssao")
	if mode.has("ssao"):
		RenderingServer.environment_set_ssao_quality(mode["ssao"], false, 0.5, 2, 50.0, 300.0)
	effect.enabled = mode.has("xegtao")
	effect.quality_level = int(mode.get("xegtao", 2))
	effect.half_res_ao = bool(mode.get("half", false))
	effect.max_accum_frames = int(mode.get("accum", 32))
	disc.enabled = mode.has("disc")
	disc.quality = int(mode.get("disc", 2)) as DiscAOCompositorEffect.Quality
	disc.half_resolution = bool(mode.get("half", false))
	disc.smoothing_passes = int(mode.get("smooth", 1))
	disc.light_affect = float(settings.get("disc_light_affect", 0.0))
	effect.debug_ao_only = ao_only and mode.has("xegtao")
	root.debug_draw = Viewport.DEBUG_DRAW_SSAO if (ao_only and (mode.has("ssao") or mode.has("disc"))) else Viewport.DEBUG_DRAW_DISABLED
	_neutral_post(ao_only and mode.has("xegtao"))
	effect.reset_accumulation()
	force_native_resolution()


var _saved_post: Dictionary = {}


## XeGTAO's AO-only view is drawn before tonemapping, exposure and glow, which would grey
## it out. Godot's SSAO debug view skips them. To show both on the same 0..1 scale, the
## post-processing is made neutral while XeGTAO's AO is shown, and restored afterwards.
func _neutral_post(on: bool) -> void:
	if on and _saved_post.is_empty():
		_saved_post = {
			"tonemap_mode": env.tonemap_mode, "tonemap_exposure": env.tonemap_exposure,
			"tonemap_white": env.tonemap_white, "glow_enabled": env.glow_enabled,
			"adjustment_enabled": env.adjustment_enabled, "attributes": camera.attributes,
		}
		env.tonemap_mode = Environment.TONE_MAPPER_LINEAR
		env.tonemap_exposure = 1.0
		env.tonemap_white = 1.0
		env.glow_enabled = false
		env.adjustment_enabled = false
		camera.attributes = CameraAttributesPractical.new()  # no auto exposure, multiplier 1
	elif not on and not _saved_post.is_empty():
		for key: String in _saved_post:
			if key == "attributes":
				camera.attributes = _saved_post[key]
			else:
				env.set(key, _saved_post[key])
		_saved_post.clear()


func place_camera(pos: Vector3, look_at: Vector3, fov: float = 60.0) -> void:
	camera.fov = fov
	camera.position = pos
	if not pos.is_equal_approx(look_at):
		camera.look_at(look_at, Vector3.UP)


## The final XeGTAO term as a greyscale image the size of the window, or null.
func xegtao_ao_image(width: int, height: int) -> Image:
	var ao: Image = effect.get_last_ao_image()
	if ao == null:
		return null
	# Same bytes as greyscale: saving R8 gives red-only RGB, and convert() would weight it.
	ao = Image.create_from_data(ao.get_width(), ao.get_height(), false, Image.FORMAT_L8, ao.get_data())
	ao.resize(width, height, Image.INTERPOLATE_BILINEAR)
	return ao


func _use_scene_rig() -> bool:
	var world_env: WorldEnvironment = null
	var scene_cam: Camera3D = root.get_camera_3d()
	var stack: Array[Node] = [scene]
	while not stack.is_empty():
		var n: Node = stack.pop_back()
		stack.append_array(n.get_children())
		if n is WorldEnvironment and world_env == null:
			world_env = n as WorldEnvironment
		elif n is CanvasLayer:
			(n as CanvasLayer).visible = false
		elif n is Control and not (n.get_parent() is Control):
			(n as Control).visible = false  # top-level UI outside a CanvasLayer
	if world_env == null or world_env.environment == null:
		push_error("use_scene_environment: no WorldEnvironment in the scene")
		return false
	env = world_env.environment
	effect = XeGTAOCompositorEffect.new()
	disc = DiscAOCompositorEffect.new()
	disc.radius = effect.effect_radius
	if world_env.compositor == null:
		world_env.compositor = Compositor.new()
	var effects: Array[CompositorEffect] = world_env.compositor.compositor_effects
	effects.append(effect)
	effects.append(disc)
	world_env.compositor.compositor_effects = effects
	camera = Camera3D.new()
	camera.far = 2000.0
	if scene_cam != null:
		# Keep the scene's exposure, but no depth of field: demo cameras often auto-focus
		# from a player script, which isn't running here.
		if scene_cam.attributes != null:
			camera.attributes = scene_cam.attributes.duplicate()
			if camera.attributes is CameraAttributesPractical:
				var practical := camera.attributes as CameraAttributesPractical
				practical.dof_blur_far_enabled = false
				practical.dof_blur_near_enabled = false
		camera.far = scene_cam.far
		camera.near = scene_cam.near
		# Switch off whatever drives the scene's own camera (a player controller, say):
		# it would grab the mouse and move around.
		var driver: Node = scene_cam
		while driver.get_parent() != scene and driver.get_parent() != null:
			driver = driver.get_parent()
		driver.process_mode = Node.PROCESS_MODE_DISABLED
		if driver is Node3D:
			(driver as Node3D).visible = false  # e.g. a player model
	# Demo scenes play music and capture the mouse; a capture run needs neither.
	AudioServer.set_bus_mute(AudioServer.get_bus_index(&"Master"), true)
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	root.add_child(camera)
	camera.make_current()
	return true


func _build_rig() -> void:
	var sky := Sky.new()
	var hdri_path: String = settings.get("sky_hdri", "")
	if hdri_path.is_empty():
		sky.sky_material = ProceduralSkyMaterial.new()
	else:
		var pano := PanoramaSkyMaterial.new()
		pano.panorama = load(hdri_path)
		pano.energy_multiplier = float(settings.get("sky_energy", 1.0))
		sky.sky_material = pano
	env = Environment.new()
	env.background_mode = Environment.BG_SKY
	env.sky = sky
	env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	env.tonemap_mode = Environment.TONE_MAPPER_AGX
	env.tonemap_exposure = float(settings.get("exposure", 1.0))
	env.ambient_light_energy = float(settings.get("ambient_energy", 1.0))
	var world_env := WorldEnvironment.new()
	world_env.environment = env
	effect = XeGTAOCompositorEffect.new()
	disc = DiscAOCompositorEffect.new()
	disc.radius = effect.effect_radius
	var compositor := Compositor.new()
	compositor.compositor_effects = [effect, disc]
	world_env.compositor = compositor
	root.add_child(world_env)

	var sun := DirectionalLight3D.new()
	var sun_angles: Array = settings.get("sun", [-50.0, -35.0])
	sun.rotation_degrees = Vector3(float(sun_angles[0]), float(sun_angles[1]), 0.0)
	sun.light_energy = float(settings.get("sun_energy", 1.0))
	sun.shadow_enabled = true
	root.add_child(sun)

	camera = Camera3D.new()
	camera.far = 2000.0
	root.add_child(camera)
	camera.make_current()


## Imported scenes often carry lights in another renderer's units. scene_light_scale
## multiplies their energy (0 hides them), scene_light_range caps omni/spot ranges,
## scene_light_shadows turns their shadows on.
func _adjust_scene_lights() -> void:
	if not (settings.has("scene_light_scale") or settings.has("scene_light_range") or settings.has("scene_light_shadows")):
		return
	var scale_e: float = float(settings.get("scene_light_scale", 1.0))
	var max_range: float = float(settings.get("scene_light_range", 0.0))
	var shadows: bool = bool(settings.get("scene_light_shadows", false))
	var stack: Array[Node] = [scene]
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
