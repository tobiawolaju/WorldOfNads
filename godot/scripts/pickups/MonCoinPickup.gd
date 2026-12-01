extends Area3D
class_name MonCoinPickup
## A physical MON coin dropped by an eliminated/leaving player.
##
## The server owns the drop: it sends `mon_drops` snapshots with the coin id,
## position and amount, validates every claim against range, and removes the coin
## atomically when it is collected. This node is only the visual + the proximity
## trigger; it never credits a balance locally.
##
## Auto-pick is intentional: walking over a coin sends one `mon_pickup_request`
## per cooldown. If the server rejects it (out of range, already claimed), the
## next snapshot either moves/removes the coin or the next request retries.

const MON_MICRO_PER_MON: int = 1_000_000
const DEFAULT_PICKUP_RADIUS: float = 2.0
const REQUEST_COOLDOWN_SEC: float = 0.35

@export var drop_id: String = ""
@export var amount_micro: int = 0
@export var pickup_radius: float = DEFAULT_PICKUP_RADIUS
@export var spin_speed: float = 2.4

var player_manager: Node = null
var _request_cooldown: float = 0.0
var _mesh: MeshInstance3D = null
var _label: Label3D = null


func _ready() -> void:
	add_to_group("mon_drops")
	_mesh = get_node_or_null("Mesh") as MeshInstance3D
	_label = get_node_or_null("Label3D") as Label3D
	_refresh_label()
	if player_manager == null:
		player_manager = get_tree().get_first_node_in_group("player_manager")


## Called by PlayerManager immediately after instancing the scene.
func setup(id: String, amount: int) -> void:
	drop_id = id
	amount_micro = maxi(0, amount)
	if _label == null:
		_label = get_node_or_null("Label3D") as Label3D
	_refresh_label()


func _refresh_label() -> void:
	if _label == null:
		return
	_label.text = "%.2f MON" % (float(amount_micro) / float(MON_MICRO_PER_MON))


func _process(delta: float) -> void:
	if _mesh != null and is_instance_valid(_mesh):
		_mesh.rotate_y(delta * spin_speed)

	if drop_id == "" or player_manager == null or not is_instance_valid(player_manager):
		return
	if not player_manager.is_match_running():
		return
	var local_player: Node3D = player_manager.players.get(player_manager.player_id) as Node3D
	if local_player == null or not is_instance_valid(local_player):
		return
	if local_player.global_position.distance_to(global_position) > pickup_radius:
		return

	_request_cooldown -= delta
	if _request_cooldown > 0.0:
		return
	_request_cooldown = REQUEST_COOLDOWN_SEC
	player_manager.request_mon_pickup(drop_id)
