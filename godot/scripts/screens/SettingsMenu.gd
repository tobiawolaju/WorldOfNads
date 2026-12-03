extends CanvasLayer

## Shared settings popup used by the dashboard and the in-match pause menu.
##
## Keeping this as its own scene means both entry points render and persist the
## same audio controls instead of drifting apart.

signal closed

@onready var dim: ColorRect = get_node_or_null("Dim") as ColorRect
@onready var panel: ColorRect = get_node_or_null("Panel") as ColorRect
@onready var master_slider: HSlider = get_node_or_null("Panel/Box/MasterRow/MasterSlider") as HSlider
@onready var music_slider: HSlider = get_node_or_null("Panel/Box/MusicRow/MusicSlider") as HSlider
@onready var sfx_slider: HSlider = get_node_or_null("Panel/Box/SfxRow/SfxSlider") as HSlider
@onready var mute_button: Button = get_node_or_null("Panel/Box/MuteButton") as Button
@onready var back_button: Button = get_node_or_null("Panel/Box/BackButton") as Button

var _paused_by_me := false


func _ready() -> void:
	layer = 120
	process_mode = Node.PROCESS_MODE_ALWAYS
	visible = false
	if dim != null:
		dim.gui_input.connect(_on_dim_gui_input)
	if mute_button != null:
		mute_button.pressed.connect(_on_mute_pressed)
	if back_button != null:
		back_button.pressed.connect(_on_back_pressed)
	if master_slider != null:
		master_slider.value_changed.connect(_on_master_changed)
		master_slider.drag_ended.connect(_on_slider_drag_ended)
	if music_slider != null:
		music_slider.value_changed.connect(_on_music_changed)
		music_slider.drag_ended.connect(_on_slider_drag_ended)
	if sfx_slider != null:
		sfx_slider.value_changed.connect(_on_sfx_changed)
		sfx_slider.drag_ended.connect(_on_slider_drag_ended)
	_refresh_audio_ui()


## `pause_tree` is false when the caller already paused (the pause menu), so
## closing the popup does not accidentally resume the game underneath.
func open(pause_tree: bool = true) -> void:
	if visible:
		return
	visible = true
	_refresh_audio_ui()
	if pause_tree and not get_tree().paused:
		get_tree().paused = true
		_paused_by_me = true
	if master_slider != null:
		master_slider.grab_focus()
	_play_open_anim()


func close() -> void:
	if not visible:
		return
	_save_settings()
	visible = false
	if _paused_by_me:
		get_tree().paused = false
		_paused_by_me = false
	closed.emit()


func _unhandled_input(event: InputEvent) -> void:
	if not visible:
		return
	if not event.is_action_pressed("ui_cancel"):
		return
	close()
	get_viewport().set_input_as_handled()


func _on_back_pressed() -> void:
	close()


func _on_dim_gui_input(event: InputEvent) -> void:
	if event is InputEventMouseButton and event.button_index == MOUSE_BUTTON_LEFT and event.pressed:
		close()


func _on_mute_pressed() -> void:
	var settings := _game_settings()
	if settings != null:
		settings.call("toggle_muted")
	else:
		var master := AudioServer.get_bus_index("Master")
		if master >= 0:
			AudioServer.set_bus_mute(master, not AudioServer.is_bus_mute(master))
	_refresh_audio_ui()
	_save_settings()


func _on_master_changed(value: float) -> void:
	var settings := _game_settings()
	if settings != null:
		settings.call("set_master", value / 100.0, false)


func _on_music_changed(value: float) -> void:
	var settings := _game_settings()
	if settings != null:
		settings.call("set_music", value / 100.0, false)


func _on_sfx_changed(value: float) -> void:
	var settings := _game_settings()
	if settings != null:
		settings.call("set_sfx", value / 100.0, false)


func _on_slider_drag_ended(_value_changed: bool) -> void:
	_save_settings()


func _refresh_audio_ui() -> void:
	var settings := _game_settings()
	if settings != null:
		if master_slider != null:
			master_slider.set_value_no_signal(float(settings.get("master_volume")) * 100.0)
		if music_slider != null:
			music_slider.set_value_no_signal(float(settings.get("music_volume")) * 100.0)
		if sfx_slider != null:
			sfx_slider.set_value_no_signal(float(settings.get("sfx_volume")) * 100.0)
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


func _play_open_anim() -> void:
	if panel == null:
		return
	panel.pivot_offset = panel.size * 0.5
	panel.modulate.a = 0.0
	panel.scale = Vector2(0.94, 0.94)
	var tween := create_tween()
	tween.set_pause_mode(Tween.TWEEN_PAUSE_PROCESS)
	tween.set_parallel(true)
	tween.tween_property(panel, "modulate:a", 1.0, 0.16).set_trans(Tween.TRANS_SINE).set_ease(Tween.EASE_OUT)
	tween.tween_property(panel, "scale", Vector2.ONE, 0.26).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
