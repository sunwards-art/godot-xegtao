extends Node3D

## Demo for the DiscAO and XeGTAO compositor effects.
##
## Keys:
##   1  no ambient occlusion
##   2  Godot's built-in SSAO
##   3  XeGTAO
##   4  DiscAO
##   V  show the AO term only
##   Q  cycle quality (Low, Medium, High, Ultra)
##   H  toggle half resolution
##   Right mouse drag to orbit, mouse wheel to zoom.

enum Mode { NONE, GODOT_SSAO, XEGTAO, DISC_AO }

var _mode: int = Mode.DISC_AO
var _ao_only: bool = false
var _env: Environment
var _effect: XeGTAOCompositorEffect
var _disc: DiscAOCompositorEffect
var _camera: Camera3D
var _label: Label
var _yaw: float = 0.6
var _pitch: float = -0.35
var _distance: float = 14.0
var _target: Vector3 = Vector3(0.0, 1.5, 0.0)


func _ready() -> void:
	_build_environment()
	add_child(preload("res://demo/demo_room.tscn").instantiate())
	_build_ui()
	_apply_mode()


func _build_environment() -> void:
	var sky_mat := ProceduralSkyMaterial.new()
	var sky := Sky.new()
	sky.sky_material = sky_mat
	_env = Environment.new()
	_env.background_mode = Environment.BG_SKY
	_env.sky = sky
	_env.ambient_light_source = Environment.AMBIENT_SOURCE_SKY
	_env.tonemap_mode = Environment.TONE_MAPPER_AGX

	var world_env := WorldEnvironment.new()
	world_env.environment = _env
	_effect = XeGTAOCompositorEffect.new()
	_disc = DiscAOCompositorEffect.new()
	var compositor := Compositor.new()
	compositor.compositor_effects = [_effect, _disc]
	world_env.compositor = compositor
	add_child(world_env)

	var sun := DirectionalLight3D.new()
	sun.rotation_degrees = Vector3(-50.0, -35.0, 0.0)
	sun.shadow_enabled = true
	add_child(sun)

	_camera = Camera3D.new()
	_camera.fov = 60.0
	add_child(_camera)
	_update_camera()


func _build_ui() -> void:
	var layer := CanvasLayer.new()
	_label = Label.new()
	_label.position = Vector2(12.0, 10.0)
	_label.add_theme_color_override(&"font_color", Color.WHITE)
	_label.add_theme_color_override(&"font_outline_color", Color.BLACK)
	_label.add_theme_constant_override(&"outline_size", 4)
	layer.add_child(_label)
	add_child(layer)


func _apply_mode() -> void:
	_env.ssao_enabled = _mode == Mode.GODOT_SSAO
	_effect.enabled = _mode == Mode.XEGTAO
	_disc.enabled = _mode == Mode.DISC_AO
	_disc.debug_ao_only = _ao_only # Mobile renderer
	_effect.debug_ao_only = _ao_only and _mode == Mode.XEGTAO
	get_viewport().debug_draw = Viewport.DEBUG_DRAW_SSAO if (_ao_only and (_mode == Mode.GODOT_SSAO or _mode == Mode.DISC_AO)) else Viewport.DEBUG_DRAW_DISABLED
	_effect.reset_accumulation()
	var names: PackedStringArray = ["No AO", "Godot SSAO", "XeGTAO", "DiscAO"]
	var quality: PackedStringArray = ["Low", "Medium", "High", "Ultra"]
	var text: String = "[1/2/3/4] %s" % names[_mode]
	if _mode == Mode.XEGTAO:
		text += "   [Q] %s   [H] half-res %s" % [quality[_effect.quality_level], "on" if _effect.half_res_ao else "off"]
	elif _mode == Mode.DISC_AO:
		text += "   [Q] %s   [H] half-res %s" % [quality[_disc.quality], "on" if _disc.half_resolution else "off"]
	text += "   [V] AO only %s" % ("on" if _ao_only else "off")
	_label.text = text


func _unhandled_input(event: InputEvent) -> void:
	if event is InputEventKey and event.pressed and not event.echo:
		match (event as InputEventKey).keycode:
			KEY_1:
				_mode = Mode.NONE
			KEY_2:
				_mode = Mode.GODOT_SSAO
			KEY_3:
				_mode = Mode.XEGTAO
			KEY_4:
				_mode = Mode.DISC_AO
			KEY_V:
				_ao_only = not _ao_only
			KEY_Q:
				_effect.quality_level = (_effect.quality_level + 1) % 4
				_disc.quality = _effect.quality_level as DiscAOCompositorEffect.Quality
			KEY_H:
				_effect.half_res_ao = not _effect.half_res_ao
				_disc.half_resolution = _effect.half_res_ao
			_:
				return
		_apply_mode()
	elif event is InputEventMouseMotion and (event.button_mask & MOUSE_BUTTON_MASK_RIGHT) != 0:
		var motion: Vector2 = (event as InputEventMouseMotion).relative
		_yaw -= motion.x * 0.005
		_pitch = clampf(_pitch - motion.y * 0.005, -1.4, 0.2)
		_update_camera()
	elif event is InputEventMouseButton and event.pressed:
		var button: int = (event as InputEventMouseButton).button_index
		if button == MOUSE_BUTTON_WHEEL_UP:
			_distance = maxf(2.0, _distance * 0.9)
			_update_camera()
		elif button == MOUSE_BUTTON_WHEEL_DOWN:
			_distance = minf(60.0, _distance * 1.1)
			_update_camera()


func _update_camera() -> void:
	var offset := Vector3(sin(_yaw) * cos(_pitch), -sin(_pitch), cos(_yaw) * cos(_pitch)) * _distance
	_camera.position = _target + offset
	_camera.look_at(_target, Vector3.UP)
