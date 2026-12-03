extends Node

## Persisted player settings.
##
## Audio is the only category wired up so far: the pause menu drives the three
## sliders and the mute toggle here, and the values are applied to the audio
## buses immediately so changes are audible while dragging.

const SETTINGS_PATH := "user://settings.cfg"
const SECTION := "audio"

const MIN_LINEAR := 0.0001

var master_volume: float = 1.0
var music_volume: float = 1.0
var sfx_volume: float = 1.0
var muted: bool = false


func _ready() -> void:
	load_settings()
	apply_audio()


func load_settings() -> void:
	var cfg := ConfigFile.new()
	if cfg.load(SETTINGS_PATH) != OK:
		return
	master_volume = clampf(float(cfg.get_value(SECTION, "master", 1.0)), 0.0, 1.0)
	music_volume = clampf(float(cfg.get_value(SECTION, "music", 1.0)), 0.0, 1.0)
	sfx_volume = clampf(float(cfg.get_value(SECTION, "sfx", 1.0)), 0.0, 1.0)
	muted = bool(cfg.get_value(SECTION, "muted", false))


func save_settings() -> void:
	var cfg := ConfigFile.new()
	cfg.set_value(SECTION, "master", master_volume)
	cfg.set_value(SECTION, "music", music_volume)
	cfg.set_value(SECTION, "sfx", sfx_volume)
	cfg.set_value(SECTION, "muted", muted)
	var err := cfg.save(SETTINGS_PATH)
	if err != OK:
		push_warning("GameSettings: could not save %s (error %d)" % [SETTINGS_PATH, err])


func set_master(value: float, persist: bool = true) -> void:
	master_volume = clampf(value, 0.0, 1.0)
	apply_audio()
	if persist:
		save_settings()


func set_music(value: float, persist: bool = true) -> void:
	music_volume = clampf(value, 0.0, 1.0)
	apply_audio()
	if persist:
		save_settings()


func set_sfx(value: float, persist: bool = true) -> void:
	sfx_volume = clampf(value, 0.0, 1.0)
	apply_audio()
	if persist:
		save_settings()


func set_muted(value: bool, persist: bool = true) -> void:
	muted = bool(value)
	apply_audio()
	if persist:
		save_settings()


func toggle_muted() -> void:
	set_muted(not muted)


func apply_audio() -> void:
	_set_bus_linear("Master", master_volume)
	_set_bus_linear("Music", music_volume)
	# The UI bus is mixed with gameplay SFX so one slider controls both.
	_set_bus_linear("SFX", sfx_volume)
	_set_bus_linear("UI", sfx_volume)
	var master := AudioServer.get_bus_index("Master")
	if master >= 0:
		AudioServer.set_bus_mute(master, muted)


func _set_bus_linear(bus_name: String, linear: float) -> void:
	var idx := AudioServer.get_bus_index(bus_name)
	if idx < 0:
		return
	AudioServer.set_bus_volume_db(idx, linear_to_db(maxf(linear, MIN_LINEAR)))
