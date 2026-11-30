extends Node3D

@export_group("Circular Path")
@export var center: Vector3 = Vector3(0, 60, 0)
@export var radius: float = 25.0
@export var speed: float = -0.2
@export var rotation_offset_degrees: float = -90.0
## Use a shared wall-clock phase so every client renders the bus at the same
## point on the route. Local uptime made each client start at angle 0 when it
## loaded the scene, which desynced the bus and left remote riders floating.
@export var sync_to_match: bool = true

var _angle: float = 0.0
var _rotation_offset_rad: float = 0.0
var _match_manager: Node = null

func _ready() -> void:
	add_to_group("bus")
	_rotation_offset_rad = deg_to_rad(rotation_offset_degrees)
	_match_manager = _find_match_manager()
	_angle = _synced_angle() if _use_shared_clock() else 0.0
	_update_bus_transform(_angle)

func _process(delta: float) -> void:
	if _match_manager == null or not is_instance_valid(_match_manager):
		_match_manager = _find_match_manager()
	_angle = _synced_angle() if _use_shared_clock() else _angle + delta * speed
	_update_bus_transform(_angle)

func _find_match_manager() -> Node:
	var nodes := get_tree().get_nodes_in_group("player_manager")
	for n in nodes:
		if n != null and n.has_method("get_match_elapsed_seconds"):
			return n
	# Fallback: find any node exposing synced match elapsed time.
	return get_tree().root.find_child("PlayerManager", true, false)

func _use_shared_clock() -> bool:
	return sync_to_match and not is_zero_approx(speed)

func _synced_angle() -> float:
	# Prefer server-synced match elapsed time so all clients agree on bus phase
	# even when device wall clocks are skewed. Before match start, fall back to
	# wall clock so the bus keeps moving while waiting for players.
	if _match_manager != null and is_instance_valid(_match_manager) and _match_manager.has_method("get_match_elapsed_seconds"):
		var match_running := bool(_match_manager.get("match_is_running"))
		if match_running:
			var elapsed := float(_match_manager.call("get_match_elapsed_seconds"))
			return elapsed * speed
	# Fallback: wall-clock time (NTP-synced on most devices).
	var period := TAU / absf(speed)
	return fposmod(Time.get_unix_time_from_system(), period) * speed

func _update_bus_transform(angle: float) -> void:
	var x = cos(angle) * radius
	var z = sin(angle) * radius
	global_position = center + Vector3(x, 0, z)
	global_rotation.y = -angle + _rotation_offset_rad
