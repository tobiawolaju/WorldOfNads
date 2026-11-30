extends Node

## Minimal audio hub.
##
## Centralizes SFX/UI/music playback and satisfies FX3D's optional Audio
## autoload contract:
##   - play_at(id, world_position, opts)
##   - play_on(id, node, opts) -> Node
##
## Sound IDs map to paths in SOUND_PATHS. Missing files are ignored with a
## single warning, so gameplay can wire calls before assets are imported.

const MAX_2D_VOICES := 16
const MAX_3D_VOICES := 24
# Temporary: set all sounds to same volume for audibility testing.
const UNIFORM_VOLUME_DB := 0.0

# Extend this map as you add files under res://assets/audio/.
const SOUND_PATHS := {
	# UI
	"ui_click": "res://assets/audio/sfx/ui/click.ogg",
	"ui_confirm": "res://assets/audio/sfx/ui/confirm.ogg",
	"ui_cancel": "res://assets/audio/sfx/ui/cancel.ogg",
	"ui_countdown_tick": "res://assets/audio/sfx/ui/countdown_tick.ogg",
	"ui_countdown_go": "res://assets/audio/sfx/ui/countdown_go.ogg",

	# Player
	"jump": "res://assets/audio/sfx/player/jump.ogg",
	"land": "res://assets/audio/sfx/player/land.ogg",
	"slide": "res://assets/audio/sfx/player/slide.ogg",
	"hurt": "res://assets/audio/sfx/player/hurt.ogg",
	"death": "res://assets/audio/sfx/player/death.ogg",
	"footstep_01": "res://assets/audio/sfx/player/footstep_01.ogg",
	"footstep_02": "res://assets/audio/sfx/player/footstep_02.ogg",
	"footstep_03": "res://assets/audio/sfx/player/footstep_03.ogg",
	"footstep_04": "res://assets/audio/sfx/player/footstep_04.ogg",
	"fall_loop": "res://assets/audio/sfx/player/fall_loop.ogg",

	# Combat
	"pistol_fire": "res://assets/audio/sfx/combat/pistol_fire.ogg",
	"ak_fire": "res://assets/audio/sfx/combat/ak_fire.ogg",
	"rpg_fire": "res://assets/audio/sfx/combat/rpg_fire.ogg",
	"rpg_explode": "res://assets/audio/sfx/combat/rpg_explode.ogg",
	"knife_swing": "res://assets/audio/sfx/combat/knife_swing.ogg",
	"hit_marker": "res://assets/audio/sfx/combat/hit_marker.ogg",

	# Pickups / powerups
	"pickup_collect": "res://assets/audio/sfx/pickup/pickup_collect.ogg",
	"powerup_activate": "res://assets/audio/sfx/pickup/powerup_activate.ogg",
	"smog_drop": "res://assets/audio/sfx/pickup/smog_drop.ogg",
	"leap": "res://assets/audio/sfx/pickup/leap.ogg",
	"twin_spawn": "res://assets/audio/sfx/pickup/twin_spawn.ogg",
	"chicken_pickup": "res://assets/audio/sfx/pickup/chicken_pickup.ogg",
	"lootbox_pickup": "res://assets/audio/sfx/pickup/lootbox_pickup.ogg",

	# World
	"storm_enter": "res://assets/audio/sfx/world/storm_enter.ogg",
	"match_start": "res://assets/audio/sfx/world/match_start.ogg",
	"match_end": "res://assets/audio/sfx/world/match_end.ogg",

	# Music (can also be played via play_music with a direct path)
	"music_lobby": "res://assets/audio/lobbysong.mp3",
}

var _streams: Dictionary = {}
var _missing: Dictionary = {}
var _pool_2d: Array[AudioStreamPlayer] = []
var _pool_3d: Array[AudioStreamPlayer3D] = []
var _music: AudioStreamPlayer = null


func _ready() -> void:
	_music = AudioStreamPlayer.new()
	_music.name = "MusicPlayer"
	_music.bus = _bus_name("Music")
	add_child(_music)


func play_ui(id_or_path: String, opts: Dictionary = {}) -> AudioStreamPlayer:
	opts = opts.duplicate()
	opts["bus"] = String(opts.get("bus", "UI"))
	return play_sfx(id_or_path, opts)


func play_sfx(id_or_path: String, opts: Dictionary = {}) -> AudioStreamPlayer:
	var stream := _resolve_stream(id_or_path)
	if stream == null:
		return null
	var player := _get_2d_player()
	if player == null:
		return null
	_configure_2d(player, stream, opts, String(opts.get("bus", "SFX")))
	player.play()
	return player


func play_music(id_or_path: String, opts: Dictionary = {}) -> AudioStreamPlayer:
	var stream := _resolve_stream(id_or_path)
	if stream == null:
		return null
	_music.stop()
	_music.stream = stream
	_music.bus = _bus_name(String(opts.get("bus", "Music")))
	_music.volume_db = UNIFORM_VOLUME_DB
	_music.pitch_scale = float(opts.get("pitch_scale", 1.0))
	_music.play()
	return _music


func stop_music(fade_sec: float = 0.0) -> void:
	if _music == null:
		return
	if fade_sec > 0.0 and _music.playing:
		var tween := create_tween()
		tween.tween_property(_music, "volume_db", -40.0, fade_sec)
		tween.finished.connect(func():
			_music.stop()
			_music.volume_db = 0.0
		)
	else:
		_music.stop()
		_music.volume_db = 0.0


# FX3D contract: one-shot 3D sound at world position.
func play_at(id: String, world_position: Vector3, opts: Dictionary = {}) -> AudioStreamPlayer3D:
	var stream := _resolve_stream(id)
	if stream == null:
		return null
	var player := _get_3d_player()
	if player == null:
		return null
	_configure_3d(player, stream, opts)
	if not player.is_inside_tree():
		add_child(player)
	if player.get_parent() != self:
		player.reparent(self)
	player.global_position = world_position
	player.play()
	return player


# FX3D contract: attached/looping 3D sound. Returns the player so callers can
# stop it. If the target node exits, the player is released.
func play_on(id: String, node: Node3D, opts: Dictionary = {}) -> AudioStreamPlayer3D:
	if node == null or not is_instance_valid(node):
		return null
	var stream := _resolve_stream(id)
	if stream == null:
		return null
	var player := AudioStreamPlayer3D.new()
	_configure_3d(player, stream, opts)
	player.name = "AttachedSFX_" + String(id)
	node.add_child(player)
	player.play()
	player.finished.connect(func(): _release_attached(player))
	node.tree_exiting.connect(func(): _release_attached(player))
	return player


func has_sound(id_or_path: String) -> bool:
	return _resolve_path(id_or_path) != ""


func _resolve_stream(id_or_path: String) -> AudioStream:
	var path := _resolve_path(id_or_path)
	if path == "":
		return null
	if _streams.has(path):
		return _streams[path] as AudioStream
	if _missing.has(path):
		return null
	var resolved := path
	if not ResourceLoader.exists(resolved):
		# Allow .ogg/.wav placeholders interchangeably.
		if resolved.ends_with(".ogg"):
			var wav_path := resolved.substr(0, resolved.length() - 4) + ".wav"
			if ResourceLoader.exists(wav_path):
				resolved = wav_path
		elif resolved.ends_with(".wav"):
			var ogg_path := resolved.substr(0, resolved.length() - 4) + ".ogg"
			if ResourceLoader.exists(ogg_path):
				resolved = ogg_path
	if not ResourceLoader.exists(resolved):
		_missing[path] = true
		push_warning("Audio: missing sound '%s'" % path)
		return null
	var stream := load(resolved)
	if stream is AudioStream:
		_streams[path] = stream
		return stream
	_missing[path] = true
	push_warning("Audio: '%s' is not an AudioStream" % resolved)
	return null


func _resolve_path(id_or_path: String) -> String:
	var key := String(id_or_path).strip_edges()
	if key == "":
		return ""
	if SOUND_PATHS.has(key):
		return String(SOUND_PATHS[key])
	if key.begins_with("res://") or key.begins_with("user://"):
		return key
	return ""


func _get_2d_player() -> AudioStreamPlayer:
	for p in _pool_2d:
		if is_instance_valid(p) and not p.playing:
			return p
	if _pool_2d.size() < MAX_2D_VOICES:
		var p := AudioStreamPlayer.new()
		p.finished.connect(func(): _on_2d_finished(p))
		add_child(p)
		_pool_2d.append(p)
		return p
	# Voice steal: reuse the oldest pooled player.
	var stolen := _pool_2d[0]
	_pool_2d.remove_at(0)
	_pool_2d.append(stolen)
	stolen.stop()
	return stolen


func _get_3d_player() -> AudioStreamPlayer3D:
	for p in _pool_3d:
		if is_instance_valid(p) and not p.playing and p.get_parent() == self:
			return p
	if _pool_3d.size() < MAX_3D_VOICES:
		var p := AudioStreamPlayer3D.new()
		p.finished.connect(func(): _on_3d_finished(p))
		add_child(p)
		_pool_3d.append(p)
		return p
	var stolen := _pool_3d[0]
	_pool_3d.remove_at(0)
	_pool_3d.append(stolen)
	stolen.stop()
	if stolen.get_parent() != self:
		stolen.reparent(self)
	return stolen


func _configure_2d(player: AudioStreamPlayer, stream: AudioStream, opts: Dictionary, bus: String) -> void:
	player.stream = stream
	player.bus = _bus_name(bus)
	player.volume_db = UNIFORM_VOLUME_DB
	player.pitch_scale = float(opts.get("pitch_scale", 1.0))


func _configure_3d(player: AudioStreamPlayer3D, stream: AudioStream, opts: Dictionary) -> void:
	player.stream = stream
	player.bus = _bus_name(String(opts.get("bus", "SFX")))
	player.volume_db = UNIFORM_VOLUME_DB
	player.pitch_scale = float(opts.get("pitch_scale", 1.0))
	player.unit_size = float(opts.get("unit_size", 10.0))
	player.max_distance = float(opts.get("max_distance", 60.0))
	player.attenuation_model = int(opts.get("attenuation_model", AudioStreamPlayer3D.ATTENUATION_INVERSE_DISTANCE))


func _bus_name(requested: String) -> String:
	var idx := AudioServer.get_bus_index(requested)
	if idx == -1:
		return "Master"
	return requested


func _on_2d_finished(_player: AudioStreamPlayer) -> void:
	pass


func _on_3d_finished(player: AudioStreamPlayer3D) -> void:
	if is_instance_valid(player) and player.get_parent() != self and player.get_parent() != null:
		player.reparent(self)


func _release_attached(player: AudioStreamPlayer3D) -> void:
	if player == null or not is_instance_valid(player):
		return
	if player.playing:
		player.stop()
	player.queue_free()
