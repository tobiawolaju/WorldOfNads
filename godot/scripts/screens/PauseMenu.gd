extends CanvasLayer

const MATCHES_SCENE_PATH := "res://scenes/dshbord.tscn"
const SETTINGS_SCENE_PATH := "res://scenes/settings_menu.tscn"

@onready var color_bg: ColorRect = get_node_or_null("ColorBG") as ColorRect
@onready var color_bg2: ColorRect = get_node_or_null("ColorBG2") as ColorRect
@onready var actions: VBoxContainer = get_node_or_null("ColorBG/Result/BoxContainer4/Control/Actions") as VBoxContainer
@onready var resume_button: Button = get_node_or_null("ColorBG/Result/BoxContainer4/Control/Actions/ResumeButton") as Button
@onready var settings_button: Button = get_node_or_null("ColorBG/Result/BoxContainer4/Control/Actions/SettingsButton") as Button
@onready var mute_button: Button = get_node_or_null("ColorBG/Result/BoxContainer4/Control/Actions/MuteButton") as Button
@onready var leave_button: Button = get_node_or_null("ColorBG/Result/BoxContainer4/Control/Actions/LeaveButton") as Button

var _base_color_bg_position := Vector2.ZERO
var _base_color_bg2_position := Vector2.ZERO
var _settings_menu: CanvasLayer = null


func _ready() -> void:
	layer = 100
	process_mode = Node.PROCESS_MODE_ALWAYS
	visible = false
	if color_bg != null:
		_base_color_bg_position = color_bg.position
	if color_bg2 != null:
		_base_color_bg2_position = color_bg2.position
	if resume_button != null:
		resume_button.pressed.connect(_on_resume_pressed)
	if settings_button != null:
		settings_button.pressed.connect(_on_settings_pressed)
	if mute_button != null:
		mute_button.pressed.connect(_on_mute_pressed)
	if leave_button != null:
		leave_button.pressed.connect(_on_leave_pressed)
	_setup_settings_menu()
	_set_actions_visible(true)
	_refresh_audio_ui()


func open() -> void:
	if visible:
		return
	visible = true
	_close_settings_menu()
	_set_actions_visible(true)
	_refresh_audio_ui()
	get_tree().paused = true
	_play_slide_in()
	if resume_button != null:
		resume_button.grab_focus()


func close() -> void:
	if not visible:
		return
	_close_settings_menu()
	visible = false
	get_tree().paused = false
	if resume_button != null:
		resume_button.release_focus()


func _unhandled_input(event: InputEvent) -> void:
	if not visible:
		return
	# The settings popup owns Escape while it is on screen.
	if _settings_menu != null and _settings_menu.visible:
		return
	if not event.is_action_pressed("ui_cancel"):
		return
	close()
	get_viewport().set_input_as_handled()


func _setup_settings_menu() -> void:
	var packed := load(SETTINGS_SCENE_PATH) as PackedScene
	if packed == null:
		push_error("PauseMenu: could not load %s" % SETTINGS_SCENE_PATH)
		if settings_button != null:
			settings_button.disabled = true
		return
	_settings_menu = packed.instantiate() as CanvasLayer
	if _settings_menu == null:
		push_error("PauseMenu: %s did not instantiate as CanvasLayer" % SETTINGS_SCENE_PATH)
		if settings_button != null:
			settings_button.disabled = true
		return
	add_child(_settings_menu)
	if _settings_menu.has_signal("closed"):
		_settings_menu.connect("closed", _on_settings_closed)


func _close_settings_menu() -> void:
	if _settings_menu != null and is_instance_valid(_settings_menu) and _settings_menu.visible:
		_settings_menu.call("close")


func _set_actions_visible(is_visible: bool) -> void:
	if actions != null:
		actions.visible = is_visible


func _on_resume_pressed() -> void:
	close()


func _on_settings_pressed() -> void:
	if _settings_menu == null or not is_instance_valid(_settings_menu):
		return
	if _settings_menu.visible:
		return
	_set_actions_visible(false)
	_settings_menu.call("open", false)


func _on_settings_closed() -> void:
	_set_actions_visible(true)
	_refresh_audio_ui()
	if settings_button != null:
		settings_button.grab_focus()


func _on_mute_pressed() -> void:
	var settings := _game_settings()
	if settings != null:
		settings.call("toggle_muted")
	else:
		var master := AudioServer.get_bus_index("Master")
		if master >= 0:
			AudioServer.set_bus_mute(master, not AudioServer.is_bus_mute(master))
	_refresh_audio_ui()


## Leaves the current match and drops the player into match selection so the
## retention loop is "leave -> pick the next match -> play", not a dead end.
## On web the React site is the dashboard, so the browser goes to its home page.
func _on_leave_pressed() -> void:
	_save_settings()
	get_tree().paused = false
	visible = false
	var game := get_node_or_null("/root/Game")
	if game != null and game.has_method("return_to_dashboard"):
		game.call("return_to_dashboard", MATCHES_SCENE_PATH)
		return
	var transition = game.get("transition_layer") if game != null else null
	if transition != null and transition.has_method("change_scene"):
		transition.call("change_scene", MATCHES_SCENE_PATH)
		return
	var err := get_tree().change_scene_to_file(MATCHES_SCENE_PATH)
	if err != OK:
		push_error("PauseMenu: Failed to load match selection: %s" % MATCHES_SCENE_PATH)


func _refresh_audio_ui() -> void:
	if mute_button != null:
		mute_button.text = "Unmute" if _is_muted() else "Mute"


func _is_muted() -> bool:
	var settings := _game_settings()
	if settings != null:
		return bool(settings.get("muted"))
	var master := AudioServer.get_bus_index("Master")
	return master >= 0 and AudioServer.is_bus_mute(master)


func _save_settings() -> void:
	var settings := _game_settings()
	if settings != null and settings.has_method("save_settings"):
		settings.call("save_settings")


func _game_settings() -> Node:
	return get_node_or_null("/root/GameSettings")


func _setup_slide_in_state() -> void:
	if color_bg != null:
		color_bg.modulate.a = 0.0
		color_bg.position = _base_color_bg_position + Vector2(get_viewport().get_visible_rect().size.x * 0.45, 0.0)
	if color_bg2 != null:
		color_bg2.modulate.a = 0.0
		color_bg2.position = _base_color_bg2_position + Vector2(get_viewport().get_visible_rect().size.x * 0.45, 0.0)


func _play_slide_in() -> void:
	_setup_slide_in_state()
	var tween := create_tween()
	tween.set_pause_mode(Tween.TWEEN_PAUSE_PROCESS)
	tween.set_parallel(true)
	if color_bg2 != null:
		tween.tween_property(color_bg2, "position", _base_color_bg2_position, 0.42).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT)
		tween.tween_property(color_bg2, "modulate:a", 1.0, 0.24).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT)
	if color_bg != null:
		tween.tween_property(color_bg, "position", _base_color_bg_position, 0.42).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT).set_delay(0.045)
		tween.tween_property(color_bg, "modulate:a", 1.0, 0.24).set_trans(Tween.TRANS_CUBIC).set_ease(Tween.EASE_OUT).set_delay(0.045)
