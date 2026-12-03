# PlayerManager.gd
extends Node3D
class_name PlayerManager

static var instance: PlayerManager

# --- SERVER URLS ---
const LIVE_URL: String = "wss://worldofnads.onrender.com"
# Realtime room server used while connecting to "live". Points at the Rust room
# server (Render) so the migration can be tested against production clients.
# Set this back to LIVE_URL to talk to the Node room server instead.
const ROOM_URL: String = "wss://wons-room-server.onrender.com"
## There is no local server any more: the beta runs against the remote servers
## only, so the client never silently drops into an offline room.
const DEFAULT_SKIN_NAME: String = "s-default"
const SKIN_SCENE_PATH: String = "res://scenes/skin.tscn"
const FX3D_SCRIPT: GDScript = preload("res://scripts/fx/fx3d.gd")
const FX3D_SCENE: PackedScene = preload("res://scenes/fx3d.tscn")

static var _skin_applier: SkinApplier = SkinApplier.new()
const SKIN_NAME_ALIASES: Dictionary = {
	"s-default": "s-default",
	"s-default-unshaded": "s-default-unshaded",
}

@export var player_scene: PackedScene 
@export var myplayerswpanpoint: Marker3D
@export var countdown_label_path: NodePath
@export var world_environment_path: NodePath = NodePath("WorldEnvironment")
@export var camera_block_path: NodePath = NodePath("CAMERABlock")

# --- NETWORK & STATE VARIABLES ---
var ws: WebSocketPeer = WebSocketPeer.new()
var connected: bool = false
var player_id: String = ""
var _use_unsafe_tls: bool = false # debug fallback for native WSS issues (e.g. Godot 4.8 beta mbedTLS)


func _prepare_ws_peer() -> void:
	# Keep default handshake behavior (matches Events stream which connects fine in editor).
	if ws == null:
		return
	if ws.get("handshake_headers") != null:
		ws.handshake_headers = PackedStringArray()


# A WebSocketPeer that has already closed cannot reliably be reused for another
# connect_to_url() (Godot returns ERR_FAILED). Reconnect paths therefore always
# start from a fresh peer instead of trying to revive the dead one.
func _reset_ws_peer() -> void:
	if ws != null and ws.get_ready_state() != WebSocketPeer.STATE_CLOSED:
		ws.close()
	ws = WebSocketPeer.new()
	_prepare_ws_peer()


func _tls_client_options():
	if _use_unsafe_tls:
		push_warning("[Net] Using TLSOptions.client_unsafe() (debug fallback)")
		return TLSOptions.client_unsafe()
	return null
var players: Dictionary = {}
var is_local: bool = false
var root: Node = null
const CHICKEN_HOLD_DISTANCE: float = 0.9
const CHICKEN_HOLD_HEIGHT: float = 1.0
const POS_SCALE: float = 100.0
const ROT_SCALE: float = 1000.0
const ANIM_ID_TO_NAME: Dictionary = {
	0: "idle",
	1: "running",
	2: "runningjump",
	3: "falling",
	4: "runningslide",
	5: "climb"
}
# Interpolation buffer. Delay sits slightly BELOW the server's per-player update
# interval so render_time routinely reaches the newest snapshot; the gap is then
# bridged by velocity extrapolation (REMOTE_MAX_EXTRAPOLATE_MS) instead of a
# freeze-and-teleport. Keeps remote motion smooth even while packets are late.
const REMOTE_INTERP_BACKTIME_MS: float = 80.0
const REMOTE_MIN_INTERP_BACKTIME_MS: float = 40.0
const REMOTE_MAX_INTERP_BACKTIME_MS: float = 180.0
const REMOTE_MAX_EXTRAPOLATE_MS: float = 100.0
# Remote avatars are carried forward (extrapolated) from the last two snapshots.
# When a burst of deltas lands in the same frame the gap between them collapses
# to ~1 ms, which inflates the derived velocity ~50x; a single late packet then
# flings the avatar across the map. Floor the interval and clamp the velocity so
# that can never happen.
const REMOTE_MIN_SNAPSHOT_DT_MS: float = 16.0
const REMOTE_MAX_EXTRAP_SPEED: float = 14.0
const REMOTE_ANIMATION_LOD_DISTANCE: float = 18.0
const REMOTE_ANIMATION_LOD_DISTANCE_SQ: float = REMOTE_ANIMATION_LOD_DISTANCE * REMOTE_ANIMATION_LOD_DISTANCE
const REMOTE_MESH_LOD_DISTANCE: float = 32.0
const REMOTE_MESH_LOD_DISTANCE_SQ: float = REMOTE_MESH_LOD_DISTANCE * REMOTE_MESH_LOD_DISTANCE
const REMOTE_CULL_DISTANCE_SQ: float = 70.0 * 70.0
const REMOTE_PLAYER_SCRIPT := preload("res://scripts/player/RemotePlayer.gd")
const CLIMBABLE_ACTOR_SCRIPT := preload("res://scripts/environment/ClimbableActor.gd")

# --- CHICKEN AUTHORITY STATE ---
var chicken_node: RigidBody3D = null
var chicken_is_held: bool = false
var chicken_holder_id: String = ""
var events_bridge: Node = null
var _last_chicken_is_held: bool = false
var _last_chicken_holder_id: String = ""

# --- MON DROP STATE ---
# Server-owned physical MON coins. The server sends the full current set in
# `mon_drops` whenever it changes; the client mirrors it and despawns coins that
# are no longer in the snapshot (collected by anyone).
var mon_drop_nodes: Dictionary = {}
const MON_COIN_SCENE: PackedScene = preload("res://scenes/pickup3.tscn")

# --- SERVER-AUTHORITATIVE ITEM STATE (power-ups p1, p2, p3, p5; weapons w1..w5) ---
# The power-ups share the chicken protocol: the server owns each item's
# spawn spot and who holds it. These mirror the last snapshot so the per-frame
# pass can hide carried power-ups and seat released ones. p4 is retired: it was
# the HOOK power-up.
const POWER_UP_ITEM_IDS: Array[String] = ["p1", "p2", "p3", "p5"]
## Weapons ride the same protocol. Each id always spawns as the same weapon kind
## (see LocalPickup2.SERVER_WEAPON_KINDS), so the server only has to send a spot
## and a holder; every client builds the right model from the id.
const WEAPON_ITEM_IDS: Array[String] = ["w1", "w2", "w3", "w4", "w5"]
## Scene used to build extra power-up copies (`p1#2`, ...). The authored p1/p2/p3/p5
## nodes remain the first copy of each family.
const POWER_UP_SCENE: PackedScene = preload("res://scenes/pickup.tscn")
## How far (on the HORIZONTAL plane) a server item spot must move before the local
## copy is re-seated. The server's y is a flat placeholder below the terrain, so
## once physics has dropped an item onto the ground its y no longer matches the
## server; comparing y would re-bury the item on every heartbeat.
const ITEM_RESEAT_RADIUS: float = 0.5
var item_nodes: Dictionary = {}       # item id -> Node3D
var item_is_held: Dictionary = {}     # item id -> bool (server state)
var item_holder: Dictionary = {}      # item id -> holder player id
var item_local_held: String = ""      # item id the LOCAL player is carrying (or "")
## weapon item id -> the remote player node showing that weapon in hand. Kept so
## the hand mesh can be cleared when the server releases the weapon, without
## walking every player on every snapshot.
var _remote_weapon_holders: Dictionary = {}
var _remote_lod_timer: float = 0.0
const REMOTE_LOD_INTERVAL: float = 0.15 # Check distance 6 times per second
var _storm_env_node: Node = null
var local_username: String = ""
# Hand-off from the screens that lead into a match (dshbord -> lobby -> here).
# Written before _ready() by SceneTransition.change_scene(); empty falls back to
# ?skin= on the URL, which is how the frontend's /play page enters the game.
@export var selected_match_id: String = ""
@export var selected_skin_id: String = ""
# Which match (if any) this session belongs to. A non-empty value is sent to the
# Rust room server as `?room=`, so a special match gets its own isolated room;
# empty keeps the previous behaviour of joining the shared default room.
var local_match_id: String = ""
var local_skin_name: String = DEFAULT_SKIN_NAME
var local_display_name: String = "player"
var _skin_cycle_index: int = -1
var player_display_names: Dictionary = {}
var player_skin_names: Dictionary = {}
var remote_snapshots: Dictionary = {}
## Last weapon-action seq replayed per remote player, so a repeated snapshot never
## restarts a clip (see accepts_remote_action).
var remote_action_seq: Dictionary = {}
var countdown_label: Label = null

# --- OBJECT POOLING ---
var _remote_player_pool: Array[Node3D] = []
const POOL_SIZE: int = 12

func _init_player_pool():
	for i in range(POOL_SIZE):
		var dummy_node = _instantiate_remote_player_for_skin(DEFAULT_SKIN_NAME)
		dummy_node.visible = false
		dummy_node.process_mode = PROCESS_MODE_DISABLED
		dummy_node.name = "PooledPlayer_%d" % i
		add_child(dummy_node)
		_remote_player_pool.append(dummy_node)

func _get_player_from_pool() -> Node3D:
	for p in _remote_player_pool:
		if p.process_mode == PROCESS_MODE_DISABLED:
			p.process_mode = PROCESS_MODE_INHERIT
			return p
	# Cap growth: recycle the first non-local inactive player instead of allocating
	for p in _remote_player_pool:
		var pid := ""
		for id in players:
			if players[id] == p:
				pid = id
				break
		if pid != "" and pid != player_id:
			players.erase(pid)
			remote_snapshots.erase(pid)
			remote_action_seq.erase(pid)
			p.visible = true
			p.process_mode = PROCESS_MODE_INHERIT
			return p
	var new_p = _instantiate_remote_player_for_skin(DEFAULT_SKIN_NAME)
	add_child(new_p)
	_remote_player_pool.append(new_p)
	return new_p

func _return_player_to_pool(player: Node3D):
	player.visible = false
	player.process_mode = PROCESS_MODE_DISABLED
	player.global_position = Vector3(0, -100, 0)
	if player.has_method("set_mesh_lod_enabled"):
		player.set_mesh_lod_enabled(true)
	if player.has_method("set_animation_lod_enabled"):
		player.set_animation_lod_enabled(true)
	if player.has_method("cache_animation_state"):
		player.cache_animation_state("idle")
	# Drop the previous occupant's weapon/action so a recycled node cannot show
	# (or finish) someone else's clip.
	if player.has_method("reset_remote_state"):
		player.call("reset_remote_state")
var world_environment: WorldEnvironment = null
var camera_block: Node3D = null
var _world_env_duplicated: bool = false
var match_duration_seconds: float = 180.0
var match_time_left: float = 180.0
var match_is_running: bool = false
var min_players_to_start: int = 0
var max_players: int = 0
var connected_player_count: int = 0
var start_countdown_sec: int = 0
var _match_clock_anchor_ms: float = 0.0
var _match_clock_anchor_time_left: float = 180.0


# --- XP & LEVEL VARIABLES ---
static var local_base_xp: int = 0
static var session_earned_xp: float = 0.0

# --- MATCH REWARDS ---
# Rewards are computed on the SERVER now (proximity to the chicken -> XP,
# carrying MON -> the local balance) and pushed down via "reward_update". The
# client only displays what the server sends, so there is no local accrual to
# double-count.
var session_earned_mon: float = 0.0
## Last `cm` (micro-MON) seen for the local player. The snapshot carries it at
## 20 Hz; only a change is worth repainting the HUD.
var _last_local_carried_micro: int = -1
# Nearest uncollected MON coin to the local player (micro-MON). Only refreshed
# periodically and on drop sync, so it does not walk the drop list every frame.
var _nearby_mon_micro: int = 0
var _nearby_mon_timer: float = 0.0
const NEARBY_MON_REFRESH_INTERVAL: float = 0.5
## What the room's prize pool held the last time the server reported it. Zero is
## the honest answer for a room with no escrow behind it (the shared practice
## lobby), which is what lets the result screen say so instead of implying that
## MON is on its way.
var session_pool_mon: float = 0.0

# --- POSSESSION TRACKING (HUD) ---
# Server-authoritative possession time per player. The local player's comes from
# reward_update; every player's comes from the `ps` field on their state entry,
# which is what lets the feed count down someone else's hold.
var player_possession_time: Dictionary = {}  # player_id -> seconds
var local_possession_time: float = 0.0
var victory_target_seconds: int = 60
# Last thing pushed to the feed's pinned countdown row, so the push can be skipped
# when nothing visible changed (it runs on every state packet).
var _countdown_holder_id: String = ""
var _countdown_seconds: int = -1

# --- CONNECTION ---
## The client only talks to the remote room server now: there is no local
## fallback, so a failed connection retries the remote server instead of
## quietly joining an offline room.
var connection_attempted: bool = false

var _ui_update_timer: float = 0.0
const UI_UPDATE_INTERVAL: float = 0.2

# The remote-hold visual pass only needs to run when a hold actually changed, so
# a dirty flag triggers it immediately plus a slow sweep catches a holder who
# despawned between events — instead of rebuilding the pass every frame.
var _item_hold_dirty: bool = true
var _item_hold_sweep_timer: float = 0.0
const ITEM_HOLD_SWEEP_INTERVAL: float = 1.0
var _last_countdown_text: String = ""

const API_BASE: String = "https://worldofnads.onrender.com"

func _ready():
	instance = self
	add_to_group("player_manager")
	FX3D_SCRIPT.ensure(null, FX3D_SCENE)
	_resolve_local_username()
	_resolve_local_skin_name()
	_resolve_local_match_id()
	_pre_seed_from_session_storage()
	_update_debug_skin()
	_fetch_skin_data()
	_fetch_skin_index()
	_init_player_pool()
	_attempt_connection()
	_cache_chicken_node()
	_resolve_events_bridge()
	_resolve_ui_nodes()
	_update_match_ui()

func _show_json_on(label_method: String, json_data) -> void:
	var json_str = JSON.stringify(json_data, "  ", false) if json_data else "{}"
	var events_node = get_tree().get_first_node_in_group("events_bridge")
	if events_node != null and events_node.has_method(label_method):
		events_node.call(label_method, json_str)

func _update_debug_skin() -> void:
	var data = SkinApplier.get_skin_data(local_skin_name)
	_show_json_on("set_debug_text", data)

func _update_debug2_cache() -> void:
	var cache = SkinApplier._api_cache.duplicate(true)
	_show_json_on("set_debug2_text", cache)

func _cycle_skin() -> void:
	var keys := SkinApplier._api_cache.keys()
	if keys.is_empty():
		return
	_skin_cycle_index = (_skin_cycle_index + 1) % keys.size()
	var chosen := str(keys[_skin_cycle_index])
	print("[CYCLE] Applying skin #%d: '%s'" % [_skin_cycle_index, chosen])
	local_skin_name = chosen
	_update_debug_skin()
	var p = players.get(player_id)
	if p != null:
		_skin_applier.apply_skin(p, chosen)

func _fetch_skin_data() -> void:
	var http := HTTPRequest.new()
	add_child(http)
	http.request_completed.connect(_on_skin_data_fetched.bind(http))
	http.request("%s/api/skins" % API_BASE)

func _on_skin_data_fetched(result: int, response_code: int, _headers: PackedStringArray, body: PackedByteArray, http: HTTPRequest) -> void:
	if http != null and is_instance_valid(http):
		http.queue_free()
	if result != HTTPRequest.RESULT_SUCCESS or response_code != 200:
		return
	var parsed = JSON.parse_string(body.get_string_from_utf8())
	if parsed is Dictionary and parsed.get("ok") == true:
		var skins_array = parsed.get("skins")
		if skins_array is Array:
			SkinApplier.seed_from_api(skins_array)
			_update_debug2_cache()
			_update_debug_skin()
			_reapply_skins()

func _fetch_skin_index() -> void:
	var http := HTTPRequest.new()
	add_child(http)
	http.request_completed.connect(_on_skin_index_fetched.bind(http))
	http.request("%s/api/skin-combos" % API_BASE)


func _on_skin_index_fetched(result: int, response_code: int, _headers: PackedStringArray, body: PackedByteArray, http: HTTPRequest) -> void:
	if http != null and is_instance_valid(http):
		http.queue_free()
	if result != HTTPRequest.RESULT_SUCCESS or response_code != 200:
		return
	var parsed: Variant = JSON.parse_string(body.get_string_from_utf8())
	if parsed is Dictionary and parsed.get("ok") == true:
		SkinApplier.seed_index_from_api(parsed)
		_reapply_skins()


func _reapply_skins() -> void:
	var count := 0
	for id in players:
		var p = players.get(id)
		if p == null or not (p is Node3D):
			continue
		var node: Node3D = p
		var skin_name = player_skin_names.get(id, DEFAULT_SKIN_NAME)
		if id == player_id:
			_skin_applier.apply_skin(node, skin_name)
		else:
			_update_remote_player_skin(node, skin_name)
		count += 1
	if count > 0:
		_update_debug_skin()

func _attempt_connection():
	var base_url = ROOM_URL
	var url_to_try = _build_ws_url_with_username(base_url)

	print("[Net] Attempting to connect to room server: %s" % url_to_try)
	_reset_ws_peer()
	var tls = _tls_client_options() if (base_url.begins_with("wss://") or base_url.begins_with("https://")) else null
	var err = ws.connect_to_url(url_to_try, tls) if tls != null else ws.connect_to_url(url_to_try)

	if err != OK:
		push_error("Failed to initiate connection: %s url=%s" % [err, url_to_try])
		# No local server to fall back to: retry the remote room server.
		_start_reconnection()
	else:
		connection_attempted = true

var _last_real_delta_ms: float = 0.0
var _msg_process_timer: float = 0.0
const MSG_PROCESS_INTERVAL: float = 0.033
const MAX_PACKETS_PER_FRAME: int = 30
var _cleanup_timer: float = 0.0
const CLEANUP_INTERVAL: float = 5.0
var _received_ids_cache: Dictionary = {}
var _cached_skin_scene: PackedScene = null
var _cached_local_player: Node3D = null

# --- RECONNECTION ---
var _reconnecting: bool = false
var _reconnect_phase: String = ""
var _reconnect_attempts: int = 0
var _reconnect_timer: float = 0.0
var _reconnect_delay: float = 1.0
var _reconnect_dot_timer: float = 0.0
var _reconnect_dots: int = 0
var _reconnect_countdown: int = 0
var _subtitle_label: Label = null
var _subtitle_bg: ColorRect = null
var _subtitle_hide_timer: SceneTreeTimer = null
var _reconnect_target_url: String = ""
var _last_server_position: Vector3 = Vector3.ZERO
## True once _last_server_position holds a real spot from this session, so a
## reconnect never mistakes the default (0,0,0) for "where I was".
var _has_last_server_position: bool = false
## Whether the reconnect in flight follows a finished round. A mid-match
## reconnect keeps the player where they were; a new round starts on the bus.
var _reconnect_after_round: bool = false
const RECONNECT_DOT_INTERVAL: float = 0.5
const RECONNECT_MAX_DELAY: float = 8.0
const RECONNECT_INITIAL_DELAY: float = 1.0
const RECONNECT_GRACE_TIME: float = 0.5
const RECONNECT_COUNTDOWN_STEPS: int = 3
const RECONNECT_MAX_ATTEMPTS: int = 12 # stop looping forever (editor/android/offline)
var _waiting_for_connect: bool = false
# Set when the server tells us the round ended. The server also sends a WebSocket
# close frame, but an HTTP edge proxy can swallow that, so the round end is also
# announced as an ordinary data frame. We close our side so the round ends cleanly.
var _round_finished: bool = false

# Liveness watchdog: the server only broadcasts while a match runs, so if we are
# in a match and hear nothing for this long the link has silently died. A silent
# network drop leaves WebSocketPeer reporting OPEN, which never reaches the
# STATE_CLOSED branch, so the client would sit in a ghost session forever.
var _last_rx_ms: float = 0.0
const LIVENESS_TIMEOUT_MS: float = 5000.0

# Local player node kept alive across a reconnect. Freeing it (the old behaviour)
# destroyed the only object driving the camera, so the view froze and the player
# vanished mid-match. We now reuse this node instead of respawning it.
var _preserved_local_node: Node3D = null
var _preserved_local_id: String = ""

func _input(event: InputEvent):
	if event is InputEventKey and event.keycode == KEY_T and event.pressed and not event.echo:
		_cycle_skin()

func _process(_delta: float):
	var now_ms := float(Time.get_ticks_msec())
	if _last_real_delta_ms == 0.0:
		_last_real_delta_ms = now_ms
	
	var real_delta := (now_ms - _last_real_delta_ms) / 1000.0
	_last_real_delta_ms = now_ms

	if match_is_running:
		if _match_clock_anchor_ms == 0.0:
			_match_clock_anchor_ms = now_ms
			_match_clock_anchor_time_left = match_time_left
		match_time_left = maxf(0.0, _match_clock_anchor_time_left - ((now_ms - _match_clock_anchor_ms) / 1000.0))
		if events_bridge == null or not is_instance_valid(events_bridge):
			_resolve_events_bridge()
		_update_match_ui()
	else:
		_ui_update_timer += real_delta
		if _ui_update_timer >= UI_UPDATE_INTERVAL:
			_ui_update_timer = 0.0
			if events_bridge == null or not is_instance_valid(events_bridge):
				_resolve_events_bridge()
			_update_match_ui()

	# Seat shared items: hide power-ups a remote player is carrying and weld an
	# objective item onto a remote holder's back so it is visible to everyone.
	# Driven by a dirty flag (plus a slow sweep that catches despawned holders)
	# rather than rebuilt every frame.
	_item_hold_sweep_timer += real_delta
	if _item_hold_dirty or _item_hold_sweep_timer >= ITEM_HOLD_SWEEP_INTERVAL:
		_item_hold_dirty = false
		_item_hold_sweep_timer = 0.0
		_update_item_hold_visuals()

	_nearby_mon_timer += real_delta
	if _nearby_mon_timer >= NEARBY_MON_REFRESH_INTERVAL:
		_nearby_mon_timer = 0.0
		_refresh_nearby_mon_display()

	if not connection_attempted and not _reconnecting:
		_apply_remote_interpolation()
		return

	_cleanup_timer += real_delta
	if _cleanup_timer >= CLEANUP_INTERVAL:
		_cleanup_timer = 0.0
		_cleanup_stale_remote_players(now_ms)

	_update_reconnection(real_delta)

	_msg_process_timer += real_delta
	if _msg_process_timer < MSG_PROCESS_INTERVAL:
		_apply_remote_interpolation()
		return
	_msg_process_timer = 0.0

	ws.poll()
	var state = ws.get_ready_state()

	if state == WebSocketPeer.STATE_OPEN and not connected:
		_on_reconnect_success()
		var server_type := "ROOM"
		print("✅ Connected to %s server!" % server_type)

	elif state == WebSocketPeer.STATE_CLOSED:
		if connected:
			var round_over := _round_finished
			_round_finished = false
			if round_over:
				# Expected teardown at the end of a round: reconnect for the next one.
				print("🔄 Round over, reconnecting for the next round.")
			else:
				print("[Net] Disconnected from server. close_code=%d reason=%s" % [ws.get_close_code(), ws.get_close_reason()])
			connected = false
			connection_attempted = false
			_start_reconnection(round_over)
		elif _reconnecting and connection_attempted:
			print("[Net] Reconnection attempt failed. close_code=%d reason=%s" % [ws.get_close_code(), ws.get_close_reason()])
			connection_attempted = false
		elif not _reconnecting:
			print("[Net] Live server connection failed. close_code=%d reason=%s" % [ws.get_close_code(), ws.get_close_reason()])
			_start_reconnection()

	if connected:
		_receive_messages()
	_check_server_liveness(now_ms)
	_apply_remote_interpolation()

func _check_server_liveness(now_ms: float) -> void:
	# Only meaningful while a match is live, since that's the only time the
	# server pushes state at ~20 Hz. A longer silence means the link died.
	if not connected or _reconnecting or not match_is_running:
		return
	if _last_rx_ms <= 0.0:
		_last_rx_ms = now_ms
		return
	if now_ms - _last_rx_ms > LIVENESS_TIMEOUT_MS:
		_force_reconnect_now()

func _force_reconnect_now() -> void:
	if _reconnecting:
		return
	print("[Net] No server traffic for %.0fs; forcing reconnect." % (LIVENESS_TIMEOUT_MS / 1000.0))
	# A half-open WebSocketPeer (link dropped but the peer still reports OPEN)
	# cannot be reused for connect_to_url, so discard it and open a fresh one.
	if ws != null:
		ws.close()
	ws = WebSocketPeer.new()
	_prepare_ws_peer()
	connected = false
	connection_attempted = false
	_last_rx_ms = 0.0
	_start_reconnection()

# --- RECONNECTION ---
func _start_reconnection(round_over: bool = false):
	if _reconnecting:
		return
	_reconnecting = true
	_reconnect_after_round = round_over
	_reconnect_phase = "grace"
	_reconnect_attempts = 0
	_reconnect_delay = RECONNECT_INITIAL_DELAY
	_reconnect_timer = RECONNECT_GRACE_TIME
	_reconnect_dots = 0
	_reconnect_dot_timer = 0.0
	_reconnect_countdown = 0
	_reconnect_target_url = ROOM_URL
	_resolve_subtitle_label()
	if round_over:
		_update_subtitle_text("Round over! Connecting to the next round...")
	else:
		_update_subtitle_text("Disconnected! Check your internet.")
	print("🔄 Auto-reconnect started")

func _update_reconnection(real_delta: float):
	if not _reconnecting:
		return

	_reconnect_timer -= real_delta

	if _reconnect_phase == "grace":
		if _reconnect_timer <= 0.0:
			_reconnect_phase = "countdown"
			_reconnect_countdown = RECONNECT_COUNTDOWN_STEPS
			_reconnect_timer = 1.0
			_update_subtitle_text("Reconnecting in %d..." % _reconnect_countdown)
		return

	if _reconnect_phase == "countdown":
		if _reconnect_timer <= 0.0:
			_reconnect_countdown -= 1
			if _reconnect_countdown <= 0:
				_reconnect_phase = "connecting"
				_reconnect_timer = _reconnect_delay
				return
			_reconnect_timer = 1.0
			_update_subtitle_text("Reconnecting in %d..." % _reconnect_countdown)
		return

	if _reconnect_phase == "connecting":
		_reconnect_dot_timer += real_delta
		if _reconnect_dot_timer >= RECONNECT_DOT_INTERVAL:
			_reconnect_dot_timer = 0.0
			_reconnect_dots = (_reconnect_dots + 1) % 4
			var status := "Reconnecting"
			for _i in range(_reconnect_dots):
				status += "."
			status += " (%d)" % (_reconnect_attempts + 1)
			_update_subtitle_text(status)

		if _reconnect_timer <= 0.0:
			_reconnect_timer = _reconnect_delay
			_reconnect_delay = minf(_reconnect_delay * 1.5, RECONNECT_MAX_DELAY)
			_reconnect_attempts += 1
			_attempt_reconnection()

func _attempt_reconnection():
	if not _reconnecting:
		return
	if _reconnect_attempts >= RECONNECT_MAX_ATTEMPTS:
		_give_up_reconnection()
		return
	var cur_state = ws.get_ready_state()
	if cur_state == WebSocketPeer.STATE_OPEN or cur_state == WebSocketPeer.STATE_CONNECTING:
		return
	if _reconnect_target_url == "":
		_reconnect_target_url = ROOM_URL
	# After a few failures, try without resume id; later try unsafe TLS (debug fallback).
	if not _use_unsafe_tls and _reconnect_attempts >= 5:
		_use_unsafe_tls = true
		print("[Net] Enabling unsafe TLS fallback for WSS reconnect attempts")
	var include_resume := _reconnect_attempts < 3
	var url = _build_ws_url_with_username(_reconnect_target_url, include_resume)
	if not include_resume:
		print("[Net] Retrying without resume id")
	# The previous socket is closed at this point; a closed WebSocketPeer refuses
	# a new connect_to_url(), so open a fresh one for every attempt.
	_reset_ws_peer()
	var tls = _tls_client_options() if _reconnect_target_url.begins_with("wss://") else null
	var err = ws.connect_to_url(url, tls) if tls != null else ws.connect_to_url(url)
	if err != OK:
		push_error("Reconnection attempt failed: %s url=%s" % [err, url])
	else:
		connection_attempted = true
		print("[Net] Reconnection attempt %d: %s" % [_reconnect_attempts, url])


func _give_up_reconnection() -> void:
	if not _reconnecting:
		return
	_reconnecting = false
	connected = false
	connection_attempted = false
	_resolve_subtitle_label()
	_update_subtitle_text("Offline (server unavailable).")
	print("[Net] Gave up reconnecting after %d attempts." % RECONNECT_MAX_ATTEMPTS)

func _on_reconnect_success():
	connected = true
	_last_rx_ms = float(Time.get_ticks_msec())
	var was_reconnecting := _reconnecting
	_reconnecting = false
	_reconnect_attempts = 0
	_set_subtitle_visible(false)

	if was_reconnecting:
		print("✅ Reconnected to server!")
		_update_subtitle_text("Connected!")
		_clear_players_for_reconnect()
		_waiting_for_connect = true
		print("⏳ Waiting for 'connect' message from server...")

func _clear_players_for_reconnect():
	var old_id := player_id
	# The server drops anything we were carrying when the socket closed, so our
	# local hold is stale. Forget it; the post-reconnect snapshots re-seat items.
	if item_local_held != "":
		_release_local_item_hold(item_local_held)
	for id in players:
		var p = players[id]
		if p.is_local:
			# Keep the local node (and the camera it drives) alive. Only the
			# remote avatars are recycled; the local player keeps rendering and
			# stays controllable while the socket is down.
			_preserved_local_node = p
			_preserved_local_id = id
			_last_server_position = p.global_position
			_has_last_server_position = true
			p.visible = true
		else:
			_return_player_to_pool(p)
	players.clear()
	player_display_names.clear()
	player_skin_names.clear()
	remote_snapshots.clear()
	for drop_id in mon_drop_nodes.keys().duplicate():
		_despawn_mon_drop(drop_id)
	mon_drop_nodes.clear()
	_nearby_mon_micro = 0
	# Re-register the preserved node under its old key so local lookups
	# (get_local_player_node / minimap / HUD) keep working during the outage.
	if _preserved_local_node != null and is_instance_valid(_preserved_local_node):
		players[_preserved_local_id] = _preserved_local_node
		player_id = _preserved_local_id
		_cached_local_player = _preserved_local_node
	else:
		_preserved_local_node = null
		_cached_local_player = null
		player_id = ""
	events_bridge = null
	_resolve_events_bridge()
	print("🗑️ Cleared remote players for reconnect (kept local %s)" % old_id)

# Reuse the local player node preserved through a reconnect instead of spawning a
# fresh one, so the camera never stops following and the avatar never blinks out.
# The server may hand out a new id, so the node is re-keyed. Returns true when an
# existing node was adopted.
func _adopt_preserved_local_player(new_id: String, _skin_name: String) -> bool:
	if _preserved_local_node == null or not is_instance_valid(_preserved_local_node):
		_preserved_local_node = null
		return false
	var p := _preserved_local_node
	_preserved_local_node = null
	# Drop stale keys (the server may issue a different id) before re-keying.
	for existing_id in players.keys():
		if players[existing_id] == p:
			players.erase(existing_id)
	players[new_id] = p
	p.name = "Player_%s" % new_id
	p.player_id = new_id
	p.display_name = _get_player_display_name(new_id)
	p.is_local = true
	p.root = self
	p.visible = true
	if not p.is_in_group("local_player"):
		p.add_to_group("local_player")
	_cached_local_player = p
	_preserved_local_id = ""
	print("♻️ Reused local player node across reconnect (id %s)" % new_id)
	return true

func _resync_after_reconnect():
	if player_id == "":
		return
	var local_node: Node3D = _get_local_player_node()
	if local_node == null:
		return
	# A network blip must not throw away the spot the player held through the
	# outage: the preserved local node (and its camera) stayed alive the whole
	# time. Only a reconnect that follows a finished round starts back on the
	# bus; otherwise put the player at their last reported position, which also
	# covers the case where the node had to be respawned.
	var starts_new_round := _reconnect_after_round
	_reconnect_after_round = false
	if starts_new_round:
		var bus_node = get_tree().get_first_node_in_group("bus")
		if bus_node:
			local_node.global_position = bus_node.global_position + Vector3(0, 2, 0)
		else:
			local_node.global_position = get_local_spawn_position()
	elif _has_last_server_position:
		local_node.global_position = _last_server_position
	else:
		local_node.global_position = get_local_spawn_position()
	local_node.visible = true
	var payload = {
		"type": "update_state",
		"qx": int(round(local_node.global_position.x * POS_SCALE)),
		"qy": int(round(local_node.global_position.y * POS_SCALE)),
		"qz": int(round(local_node.global_position.z * POS_SCALE)),
		"qrot": int(round(local_node.rotation.y * ROT_SCALE))
	}
	ws.send(MsgPack.pack(payload))
	ws.send(MsgPack.pack({"type": "request_full_state"}))
	_update_subtitle_text("Back on the bus!" if starts_new_round else "Reconnected!")
	await get_tree().create_timer(2.0).timeout
	_set_subtitle_visible(false)

func _resolve_subtitle_label():
	if _subtitle_label != null and is_instance_valid(_subtitle_label):
		return
	var hud := get_tree().root.find_child("Hud", true, false)
	if hud == null:
		return
	var candidate := hud.get_node_or_null("CanvasLayer/BoxContainer/Node2/subtitle")
	if candidate is Label:
		_subtitle_label = candidate
		_subtitle_label.visible = false
	var bg := hud.get_node_or_null("CanvasLayer/BoxContainer/Node2/ColorRect")
	if bg is ColorRect:
		_subtitle_bg = bg
		_subtitle_bg.visible = false

func _update_subtitle_text(text: String):
	_resolve_subtitle_label()
	if _subtitle_label == null:
		return
	_set_subtitle_visible(true)
	_subtitle_label.text = text
	# Auto-hide after 3 seconds if no new text arrives.
	if _subtitle_hide_timer != null and _subtitle_hide_timer.time_left > 0:
		# Can't cancel a SceneTreeTimer, so just disconnect the old one.
		if _subtitle_hide_timer.is_connected("timeout", _on_subtitle_hide_timeout):
			_subtitle_hide_timer.disconnect("timeout", _on_subtitle_hide_timeout)
	_subtitle_hide_timer = get_tree().create_timer(3.0)
	_subtitle_hide_timer.connect("timeout", _on_subtitle_hide_timeout)

func _on_subtitle_hide_timeout():
	_set_subtitle_visible(false)

func _set_subtitle_visible(is_visible: bool):
	if _subtitle_label == null:
		return
	_subtitle_label.visible = is_visible
	if _subtitle_bg != null:
		_subtitle_bg.visible = is_visible

func _receive_messages():
	var packets_processed := 0
	while ws.get_available_packet_count() > 0 and packets_processed < MAX_PACKETS_PER_FRAME:
		packets_processed += 1
		_last_rx_ms = float(Time.get_ticks_msec())
		var raw_packet = ws.get_packet()
		if raw_packet.is_empty():
			continue

		var data = MsgPack.unpack(raw_packet)

		if typeof(data) != TYPE_DICTIONARY:
			continue

		match data.get("type"):
			"connect":
				player_id = data["id"]
				# Remembered so a rejoin of this room resumes this player instead
				# of opening a second one (see RESUME_STORE_KEY above).
				_remember_player_id(player_id)
				local_display_name = _resolve_server_username(data, player_id)
				local_skin_name = _resolve_server_skin(data, player_id, local_skin_name)
				_update_debug_skin()
				local_base_xp = int(data.get("xp", 0))
				session_earned_xp = 0.0
				session_earned_mon = 0.0
				session_pool_mon = 0.0
				
				player_display_names[player_id] = local_display_name
				player_skin_names[player_id] = local_skin_name
				print("My player ID:", player_id, "username:", local_display_name, "XP:", local_base_xp)
				print("My player skin:", local_skin_name)
				_resolve_ui_nodes()
				if camera_block != null:
					camera_block.visible = false
				if not _adopt_preserved_local_player(player_id, local_skin_name):
					_spawn_player(player_id, true, local_skin_name)
				_set_local_username(local_display_name)
				_set_local_player_id(player_id)
				_emit_player_event(
					"player_joined",
					"%s joined the game" % local_display_name,
					{"playerId": player_id}
				)
				if _waiting_for_connect:
					_waiting_for_connect = false
					print("✅ Received connect after reconnect, resyncing...")
					call_deferred("_resync_after_reconnect")

			"round_finished":
				# The server ended the round. It also sends a WebSocket close frame
				# with the reason "round_finished", but a proxy between us and the
				# server can swallow that frame, so the round end is announced as
				# ordinary data as well. Closing our side ends the round cleanly.
				_round_finished = true
				print("🏁 Round finished; closing the game socket.")
				ws.close()
			"event":
				# Live visual replication (fx/powerup) also arrives on the game
				# socket so it is not lost when /events is disconnected or on a
				# different room. Events.gd dedupes by event id.
				if data.has("event") and typeof(data["event"]) == TYPE_DICTIONARY:
					var ev: Dictionary = data["event"]
					var ev_type := str(ev.get("eventType", ""))
					if ev_type == "fx" or ev_type == "powerup":
						var bridge = events_bridge
						if bridge == null or not is_instance_valid(bridge):
							bridge = get_tree().get_first_node_in_group("events_bridge")
						if bridge != null and bridge.has_method("handle_replicated_event"):
							bridge.call("handle_replicated_event", ev)
			"state":
				if data.has("players"):
					_update_world_state(data["players"], true, false)
				if data.has("chicken"):
					_update_chicken_state(data["chicken"], false)
				if data.has("mon_drops"):
					_update_mon_drops(data["mon_drops"], true)
				if data.has("items"):
					_update_item_states(data["items"], true)
				if data.has("match") and typeof(data["match"]) == TYPE_DICTIONARY:
					_update_match_state(data["match"], false)
			"state_full":
				var quantized_full := bool(data.get("q", 0)) or bool(data.get("quantized", false))
				if data.has("players"):
					_update_world_state(data["players"], true, quantized_full)
				if data.has("chicken"):
					_update_chicken_state(data["chicken"], quantized_full, true)
				if data.has("mon_drops"):
					_update_mon_drops(data["mon_drops"], true)
				if data.has("items"):
					_update_item_states(data["items"], true)
				if data.has("match") and typeof(data["match"]) == TYPE_DICTIONARY:
					_update_match_state(data["match"], quantized_full)
			"state_delta":
				var quantized_delta := bool(data.get("q", 0)) or bool(data.get("quantized", false))
				if data.has("players"):
					_update_world_state(data["players"], false, quantized_delta)
				if data.has("removed") and typeof(data["removed"]) == TYPE_ARRAY:
					_remove_disconnected_players(data["removed"])
				if data.has("chicken"):
					_update_chicken_state(data["chicken"], quantized_delta)
				if data.has("mon_drops"):
					_update_mon_drops(data["mon_drops"], true)
				if data.has("items"):
					_update_item_states(data["items"], true)
				if data.has("match") and typeof(data["match"]) == TYPE_DICTIONARY:
					_update_match_state(data["match"], quantized_delta)
			"reward_update":
				var earned_xp := int(data.get("xp", 0))
				var earned_mon := float(data.get("mon", 0.0))
				var pool_total := float(data.get("pool", 0.0))
				var possession_time := int(data.get("possessionTime", 0))
				var victory_target := int(data.get("victoryTarget", 60))
				session_earned_xp = float(earned_xp)
				session_earned_mon = earned_mon
				session_pool_mon = pool_total
				local_possession_time = float(possession_time)
				victory_target_seconds = victory_target
				_push_mon_display(earned_xp)
				# reward_update is the once-a-second heartbeat: it carries the local
				# possession time and the victory target the countdown needs.
				_push_chicken_countdown()


func _push_mon_display(earned_xp: int = -1) -> void:
	var events_node = events_bridge
	if events_node == null or not is_instance_valid(events_node):
		events_node = get_tree().get_first_node_in_group("events_bridge")
	if events_node == null:
		return
	if earned_xp >= 0 and events_node.has_method("update_xp_display"):
		events_node.call("update_xp_display", earned_xp)
	if events_node.has_method("update_mon_display"):
		events_node.call("update_mon_display", session_earned_mon, session_pool_mon, _nearby_mon_micro)


# --- CLIENT-SIDE REWARDS ---
# Removed: reward accrual lives on the server now. The HUD is driven purely by
# the server's "reward_update" messages (see the message handler above).


# --- WORLD STATE UPDATE ---
func _decode_pos(p_state: Dictionary, key: String, quantized: bool) -> float:
	if quantized:
		return float(p_state.get(key, 0)) / POS_SCALE
	return float(p_state.get(key, 0.0))

func _decode_rot(p_state: Dictionary, key: String, quantized: bool) -> float:
	if quantized:
		return float(p_state.get(key, 0)) / ROT_SCALE
	return float(p_state.get(key, 0.0))

func _remove_disconnected_players(removed_ids: Array) -> void:
	for item in removed_ids:
		var removed_id := str(item)
		if removed_id != "" and removed_id != player_id:
			_remove_player(removed_id)

## True when a snapshot carries a weapon action this remote has not played yet:
## a real kind and a strictly newer counter. Extracted so the action selftest can
## cover the decision without a live PlayerManager (which needs a room and a WS).
static func accepts_remote_action(last_seq: int, act_seq: int, act: int) -> bool:
	return act != 0 and act_seq > last_seq

func _update_world_state(players_state, is_full := true, quantized := false):
	if _waiting_for_connect:
		return
	_received_ids_cache.clear()
	var received_ids := _received_ids_cache
	var now_ms := float(Time.get_ticks_msec())

	for p_state in players_state:
		if typeof(p_state) != TYPE_DICTIONARY:
			continue
		var id = str(p_state.get("id", ""))
		if id == "":
			continue
		received_ids[id] = true
		# Whole seconds of chicken possession. Broadcast for every player (not just
		# the holder) so the feed and the chicken label can count down "wins in N"
		# for whoever is carrying it. Absent on the legacy Node server: stays 0.
		player_possession_time[id] = int(p_state.get("ps", player_possession_time.get(id, 0)))
		var resolved_name = _resolve_server_username(p_state, id)
		var previous_skin := str(player_skin_names.get(id, "")).strip_edges()
		var resolved_skin = _resolve_server_skin(p_state, id, player_skin_names.get(id, DEFAULT_SKIN_NAME))
		var skin_changed := previous_skin != "" and previous_skin != resolved_skin
		player_display_names[id] = resolved_name
		player_skin_names[id] = resolved_skin

		if id == player_id:
			local_skin_name = resolved_skin
			if players.has(id):
				var local_node = players[id]
				local_node.display_name = resolved_name
				if skin_changed:
					_skin_applier.apply_skin(local_node, resolved_skin)
				if local_node.has_method("set_server_slow_remaining_ms"):
					local_node.call("set_server_slow_remaining_ms", float(p_state.get("sl", 0)))
			# Carried MON is authoritative on the server; mirror it so the HUD
			# updates immediately on a pickup/drop instead of waiting for the
			# once-a-second reward heartbeat.
			var carried_micro := int(p_state.get("cm", -1))
			if carried_micro >= 0 and carried_micro != _last_local_carried_micro:
				_last_local_carried_micro = carried_micro
				session_earned_mon = float(carried_micro) / 1_000_000.0
				_push_mon_display()
			continue

		var server_pos = Vector3(
			_decode_pos(p_state, "x", quantized),
			_decode_pos(p_state, "y", quantized),
			_decode_pos(p_state, "z", quantized)
		)
		var server_rot_y = _decode_rot(p_state, "r" if quantized else "rotationY", quantized)
		var anim_id = int(p_state.get("a", p_state.get("anim_id", 0)))
		var server_anim = str(ANIM_ID_TO_NAME.get(anim_id, "idle"))

		# Spawn if new
		if not players.has(id):
			_spawn_player(id, false, resolved_skin)
			players[id].global_position = server_pos  # FIX: spawn at correct position

		var node = players[id]
		node.display_name = resolved_name
		if skin_changed:
			_update_remote_player_skin(node, resolved_skin)

		# Weapon actions are events, not states: the shooter stamps a monotonic
		# seq into update_state and the server forwards (act, aseq). Only a seq
		# this remote has not played yet replays the clip, so the ~20 Hz snapshot
		# stream does not restart the animation every tick. A new player seeds the
		# baseline instead of replaying whatever they last did before we joined.
		var act := int(p_state.get("act", 0))
		var act_seq := int(p_state.get("aseq", 0))
		var last_act_seq := int(remote_action_seq.get(id, act_seq))
		remote_action_seq[id] = act_seq
		if accepts_remote_action(last_act_seq, act_seq, act) and node.has_method("play_action"):
			# A forwarded shot resolves the cylinder LOS against the local player so
			# remote fire is testable here (the server does not own damage yet).
			if act == 1: # shoot (RemotePlayer.ACTION_SHOOT)
				_resolve_remote_shot_los(node)
			node.call("play_action", act)

		# 🚗 Vehicle sync (passenger is locked to its seat; not interpolated).
		if p_state.has("vehicle") and p_state["vehicle"] != null:
			_sync_vehicle_player(node, p_state)
		else:
			# _push_remote_snapshot is the ONLY writer of the interpolation buffer.
			# Writing it here too double-shifted prev/curr to the same value, which
			# silently killed interpolation — remote players snapped at the raw
			# server update rate instead of lerping smoothly.
			_push_remote_snapshot(id, server_pos, server_rot_y, server_anim, now_ms)

		# Visibility (NO RETURN)
		node.visible = node.global_position.y <= 100

	# Remove disconnected players only on full snapshots. Collected first:
	# _remove_player() erases from `players`, and erasing while iterating the
	# same dictionary skips entries, so a leaver could survive an entire snapshot.
	if is_full:
		var departed: Array[String] = []
		for id in players:
			if id != player_id and not received_ids.has(id):
				departed.append(id)
		for id in departed:
			_remove_player(id)

	# Possession ticks once a second, so this is where the countdown row picks up
	# its new value; the push itself is a no-op when nothing it shows changed.
	_push_chicken_countdown()


# --- CHICKEN SYNC ---
func _cache_chicken_node() -> void:
	if chicken_node != null and is_instance_valid(chicken_node):
		return
	var pickup_nodes = get_tree().get_nodes_in_group("pickup_items")
	for node in pickup_nodes:
		if node is RigidBody3D and node.name == "Chicken":
			chicken_node = node
			return
	chicken_node = get_tree().root.find_child("Chicken", true, false) as RigidBody3D

func _update_chicken_state(chicken_state: Dictionary, _quantized := false, _snap := false) -> void:
	# The server owns the chicken's spot and who holds it. While it is carried the
	# holder's back drives the visual (see _update_item_hold_visuals / LocalPickup),
	# otherwise the authoritative position below is applied. Positions are always
	# quantized by the server.
	chicken_is_held = bool(chicken_state.get("h", chicken_state.get("isHeld", false)))
	chicken_holder_id = str(chicken_state.get("o", chicken_state.get("holderId", "")))
	var has_pos := chicken_state.has("x")
	var pos := Vector3(
		_decode_pos(chicken_state, "x", true),
		_decode_pos(chicken_state, "y", true),
		_decode_pos(chicken_state, "z", true)
	)
	_set_item_server_state("Chicken", chicken_is_held, chicken_holder_id, pos, has_pos)
	_handle_chicken_state_event(chicken_is_held, chicken_holder_id)
	_push_chicken_countdown()

func is_local_player_holding_chicken() -> bool:
	return chicken_is_held and chicken_holder_id == player_id

func get_chicken_node() -> RigidBody3D:
	_cache_chicken_node()
	return chicken_node


# --- CHICKEN COUNTDOWN (feed row) ---
# What the countdown row should read right now, independent of any node lookup:
# the holder's display name and the whole seconds they still need. `seconds` is -1
# when nobody is carrying the chicken, which is the feed row's "hide" signal.
func chicken_countdown_state() -> Dictionary:
	var holder_id := chicken_holder_id if chicken_is_held else ""
	if holder_id == "":
		return {"name": "", "seconds": -1}
	var holder_name := str(player_display_names.get(holder_id, "")).strip_edges()
	if holder_name == "":
		# The server names players on full snapshots only; until one lands, the id
		# prefix keeps the row readable instead of blank.
		holder_name = holder_id.substr(0, 8)
	var held := int(player_possession_time.get(holder_id, 0))
	return {"name": holder_name, "seconds": maxi(0, victory_target_seconds - held)}


# Pushes the countdown to the events feed. Possession is credited once a second,
# so the visible value changes once a second too; the guard keeps the 20 Hz state
# packets from re-rendering the row for nothing.
func _push_chicken_countdown() -> void:
	var state := chicken_countdown_state()
	var holder_id := chicken_holder_id if chicken_is_held else ""
	var seconds_left := int(state["seconds"])
	if holder_id == _countdown_holder_id and seconds_left == _countdown_seconds:
		return
	var events_node = events_bridge
	if events_node == null or not is_instance_valid(events_node):
		events_node = get_tree().get_first_node_in_group("events_bridge")
	if events_node == null or not events_node.has_method("update_chicken_countdown"):
		# No feed in this scene: leave the cache alone so the first push after one
		# appears still goes out.
		return
	_countdown_holder_id = holder_id
	_countdown_seconds = seconds_left
	events_node.call("update_chicken_countdown", str(state["name"]), seconds_left)

func _get_player_node_by_id(id: String) -> Node3D:
	if id == "":
		return null
	if players.has(id):
		return players[id]
	return null

func _build_hold_target_for_player(player_node: Node3D) -> Vector3:
	var forward = -player_node.global_transform.basis.z
	forward.y = 0.0
	if forward.length_squared() < 0.0001:
		forward = Vector3.FORWARD
	else:
		forward = forward.normalized()
	var target_pos = player_node.global_position + (forward * CHICKEN_HOLD_DISTANCE)
	target_pos.y += CHICKEN_HOLD_HEIGHT
	return target_pos

func build_local_chicken_payload(player_pos: Vector3, view_forward: Vector3, visual_rot_y: float):
	if not is_local_player_holding_chicken():
		return null
	var forward = view_forward
	forward.y = 0.0
	if forward.length_squared() < 0.0001:
		forward = Vector3.FORWARD
	else:
		forward = forward.normalized()
	var target_pos = player_pos + (forward * CHICKEN_HOLD_DISTANCE)
	target_pos.y += CHICKEN_HOLD_HEIGHT
	return {
		"x": target_pos.x,
		"y": target_pos.y,
		"z": target_pos.z,
		"rotation_y": visual_rot_y
	}


# --- MON DROP SYNC ---
# The server sends the complete current set of coins whenever it changes. The
# client mirrors it: missing ids are spawned, existing ids are moved/relabelled,
# and ids that disappeared were collected (by us or anyone else) and are freed.
func _update_mon_drops(drops_state, _quantized := true) -> void:
	if typeof(drops_state) != TYPE_ARRAY:
		return
	var seen: Dictionary = {}
	for entry in drops_state:
		if typeof(entry) != TYPE_DICTIONARY:
			continue
		var drop_id := str(entry.get("i", ""))
		if drop_id == "":
			continue
		var amount_micro := int(entry.get("m", 0))
		if amount_micro <= 0:
			continue
		seen[drop_id] = true
		var pos := Vector3(
			_decode_pos(entry, "x", true),
			_decode_pos(entry, "y", true),
			_decode_pos(entry, "z", true)
		)
		var coin: Node3D = mon_drop_nodes.get(drop_id) as Node3D
		if coin == null or not is_instance_valid(coin):
			coin = _spawn_mon_drop(drop_id, amount_micro, pos)
			if coin == null:
				continue
		else:
			coin.global_position = pos
			if coin.has_method("setup"):
				coin.call("setup", drop_id, amount_micro)
	for drop_id in mon_drop_nodes.keys():
		if not seen.has(drop_id):
			_despawn_mon_drop(drop_id)
	_refresh_nearby_mon_display()


func _spawn_mon_drop(drop_id: String, amount_micro: int, pos: Vector3) -> Node3D:
	if MON_COIN_SCENE == null:
		return null
	var coin := MON_COIN_SCENE.instantiate() as Node3D
	if coin == null:
		return null
	coin.name = "MonDrop_%s" % drop_id
	var parent := get_parent()
	if parent == null:
		parent = self
	parent.add_child(coin)
	coin.global_position = pos
	if coin.has_method("setup"):
		coin.call("setup", drop_id, amount_micro)
	# The scene always exposes this property; set() is harmless for a custom
	# coin scene that does not.
	coin.set("player_manager", self)
	mon_drop_nodes[drop_id] = coin
	return coin


func _despawn_mon_drop(drop_id: String) -> void:
	var coin = mon_drop_nodes.get(drop_id)
	mon_drop_nodes.erase(drop_id)
	if coin != null and is_instance_valid(coin):
		coin.queue_free()


func _refresh_nearby_mon_display() -> void:
	var nearest_micro := 0
	var nearest_dist := 999999.0
	var local: Node3D = players.get(player_id) as Node3D
	if local != null and is_instance_valid(local):
		var lp := local.global_position
		for drop_id in mon_drop_nodes.keys():
			var coin = mon_drop_nodes.get(drop_id)
			if coin == null or not is_instance_valid(coin):
				continue
			var d := lp.distance_to(coin.global_position)
			if d < nearest_dist:
				nearest_dist = d
				nearest_micro = int(coin.get("amount_micro"))
	# Only surface a "nearby" value when a coin is actually close enough to be
	# relevant; the full on-ground pool is already shown separately.
	if nearest_dist > 20.0:
		nearest_micro = 0
	if nearest_micro != _nearby_mon_micro:
		_nearby_mon_micro = nearest_micro
		_push_mon_display()


# Sent when the local player walks over a coin. The server validates range and
# removes the coin atomically, then broadcasts the new `mon_drops` set.
func request_mon_pickup(drop_id: String) -> void:
	if drop_id == "" or player_id == "" or ws == null:
		return
	if ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	ws.send(MsgPack.pack({"type": "mon_pickup_request", "drop_id": drop_id}))


# Called by a local pickup right after it is grabbed or released. The hold is
# recorded optimistically here so the HUD and minimap react instantly, then the
# server is told so it can mirror the claim to everyone else.
func notify_item_held(item_id: String) -> void:
	item_local_held = item_id
	item_is_held[item_id] = true
	item_holder[item_id] = player_id
	_item_hold_dirty = true
	if item_id == "Chicken":
		chicken_is_held = true
		chicken_holder_id = player_id
		_handle_chicken_state_event(chicken_is_held, chicken_holder_id)
	_send_item_hold_message("pickup_request", item_id)


func notify_item_dropped(item_id: String) -> void:
	if item_local_held == item_id:
		item_local_held = ""
	item_is_held[item_id] = false
	item_holder[item_id] = ""
	_item_hold_dirty = true
	if item_id == "Chicken":
		chicken_is_held = false
		chicken_holder_id = ""
		_handle_chicken_state_event(chicken_is_held, chicken_holder_id)
	_send_item_hold_message("drop_request", item_id)


# The local player USED a carried power-up. The server picks its new spot and
# broadcasts it back; locally it just hides until that arrives.
func notify_item_used(item_id: String) -> void:
	if item_local_held == item_id:
		item_local_held = ""
	item_is_held[item_id] = false
	item_holder[item_id] = ""
	_item_hold_dirty = true
	_send_item_hold_message("use_request", item_id)


func _send_item_hold_message(msg_type: String, item_id: String) -> void:
	if player_id == "" or ws == null:
		return
	if ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	ws.send(MsgPack.pack({"type": msg_type, "item_id": item_id}))


# --- SERVER-AUTHORITATIVE ITEM APPLICATION ---

func _is_objective_item_id(item_id: String) -> bool:
	return item_id == "Chicken"


## Extra copies carry a `#N` suffix (`w1#2`), so look at the family base id.
func _base_item_id(item_id: String) -> String:
	return item_id.get_slice("#", 0)


func _is_known_item_id(item_id: String) -> bool:
	var base := _base_item_id(item_id)
	return _is_objective_item_id(item_id) \
		or POWER_UP_ITEM_IDS.has(base) \
		or WEAPON_ITEM_IDS.has(base)


# Resolves (and caches) the world node for an item id. Only the local scene's own
# copies are resolved — every client has its own copy of every item.
func _get_item_node(item_id: String) -> Node3D:
	var cached = item_nodes.get(item_id)
	if cached != null and is_instance_valid(cached):
		return cached
	var found: Node3D = null
	for node in get_tree().get_nodes_in_group("local_pickup_items"):
		if node is Node3D and String(node.name) == item_id:
			found = node
			break
	if found == null:
		found = get_tree().root.find_child(item_id, true, false) as Node3D
	if found != null:
		item_nodes[item_id] = found
	return found


# Makes sure a local copy of a server-spawned weapon exists before its first
# snapshot is applied. A scene that already places a weapon of that kind (the
# authored WeaponSword / WeaponAK47 / ... nodes) is ADOPTED: it is renamed to the
# server id, so it becomes the authoritative copy instead of leaving a second,
# local-only weapon of the same kind next to it. Anything else is instantiated
# from pickup2.tscn, which is what a map without hand-placed weapons gets.
func _ensure_weapon_node(item_id: String) -> Node3D:
	var existing := _get_item_node(item_id)
	if existing != null:
		return existing
	var kind := LocalPickup2.kind_for_server_id(item_id)
	if kind == LocalPickup2.WeaponKind.NONE:
		return null
	var weapon := _adopt_weapon_of_kind(kind)
	if weapon == null:
		var scene := load("res://scenes/pickup2.tscn") as PackedScene
		if scene == null:
			return null
		weapon = scene.instantiate() as Node3D
		if weapon == null:
			return null
		weapon.set("weapon_kind", kind)
		var parent := get_parent()
		if parent == null:
			return null
		parent.add_child(weapon)
	weapon.name = item_id
	# Hidden until the snapshot below seats it (a held weapon is never drawn on the
	# ground). _set_item_server_state forces the seat for a hidden copy, so a free
	# weapon always reappears at the server's spot.
	weapon.visible = false
	item_nodes[item_id] = weapon
	return weapon


# Makes sure a local copy of a server-spawned power-up exists. The first copy of
# each family is the authored p1/p2/p3/p5 node; extra copies (`p1#2`, ...) are
# instantiated from pickup.tscn and given the same power_up_mode as their base id.
func _ensure_power_up_node(item_id: String) -> Node3D:
	var existing := _get_item_node(item_id)
	if existing != null:
		return existing
	var base := _base_item_id(item_id)
	if not POWER_UP_ITEM_IDS.has(base):
		return null
	var mode := LocalPickup.mode_for_server_id(base)
	if mode == LocalPickup.PowerUpMode.NONE:
		return null
	var pickup := POWER_UP_SCENE.instantiate() as Node3D
	if pickup == null:
		return null
	pickup.set("power_up_mode", mode)
	var parent := get_parent()
	if parent == null:
		pickup.queue_free()
		return null
	pickup.name = item_id
	pickup.visible = false
	parent.add_child(pickup)
	item_nodes[item_id] = pickup
	return pickup


# A hand-placed weapon of this kind that no server id has claimed yet.
func _adopt_weapon_of_kind(kind: int) -> Node3D:
	for node in get_tree().get_nodes_in_group(LocalPickup2.GROUP):
		if not (node is Node3D) or not is_instance_valid(node):
			continue
		if WEAPON_ITEM_IDS.has(_base_item_id(String(node.name))):
			continue
		if int(node.get("weapon_kind")) == kind:
			return node
	return null


# Applies the server's hold/position state for one item. When held, the per-frame
# pass (remote holder) or LocalPickup (local holder) drives the visual; when free
# the authoritative spot is seated.
func _set_item_server_state(item_id: String, held: bool, holder: String, server_pos: Vector3, has_pos: bool) -> void:
	if not _is_known_item_id(item_id):
		return
	var was_held := bool(item_is_held.get(item_id, false))
	var was_holder := str(item_holder.get(item_id, ""))
	item_is_held[item_id] = held
	item_holder[item_id] = holder
	if was_held != held or was_holder != holder:
		_item_hold_dirty = true
	if held:
		if holder != player_id and item_local_held == item_id:
			# Snatched off us: drop the local claim without echoing to the server.
			_release_local_item_hold(item_id)
		return
	# Free: clear any stale remote-hold flag before seating, so a just-released
	# item is grabbable again even if its spot did not move.
	var node := _get_item_node(item_id)
	if node != null and is_instance_valid(node) and node.has_method("set_remote_held"):
		node.call("set_remote_held", false)
	# A released weapon also has to leave the hand it was shown in.
	var stale_holder = _remote_weapon_holders.get(item_id)
	if stale_holder != null:
		_remote_weapon_holders.erase(item_id)
		if is_instance_valid(stale_holder) and stale_holder.has_method("show_remote_weapon"):
			stale_holder.call("show_remote_weapon", LocalPickup2.WeaponKind.NONE)
	if has_pos:
		# Force the seat when the item was just released, or when our copy is still
		# hidden (e.g. a used power-up the server re-rolled to a nearby spot), so it
		# always reappears instead of staying invisible.
		var hidden := node != null and is_instance_valid(node) and not node.visible
		_apply_item_spawn(item_id, server_pos, was_held or hidden)


func _update_item_states(items_state, quantized := true) -> void:
	if typeof(items_state) != TYPE_ARRAY:
		return
	var present_ids := {}
	for entry in items_state:
		if typeof(entry) != TYPE_DICTIONARY:
			continue
		var item_id := str(entry.get("i", entry.get("id", "")))
		if item_id == "":
			continue
		present_ids[item_id] = true
		var held := int(entry.get("h", entry.get("isHeld", 0))) != 0
		var holder := str(entry.get("o", entry.get("holderId", "")))
		var pos := Vector3(
			_decode_pos(entry, "x", quantized),
			_decode_pos(entry, "y", quantized),
			_decode_pos(entry, "z", quantized)
		)
		# Server-spawned items may not have a local node yet: build (or adopt) it
		# before the first spot/hold is applied. The first copy reuses the authored
		# node; extra copies get their own `#N` node.
		var base := _base_item_id(item_id)
		if WEAPON_ITEM_IDS.has(base) and _ensure_weapon_node(item_id) == null:
			continue
		if POWER_UP_ITEM_IDS.has(base) and _ensure_power_up_node(item_id) == null:
			continue
		_set_item_server_state(item_id, held, holder, pos, true)
	# Counts can be set to 0 in the backend spawn config. Hide authored/local
	# copies that the server no longer lists so they cannot be grabbed as ghosts.
	_hide_unconfigured_item_nodes(present_ids)


# Hides known power-up/weapon nodes the server did not include in this snapshot.
# This only runs when a snapshot contains an `items` array (the server's source of
# truth). Dynamic `#N` copies are freed; authored first copies are hidden and
# marked as not awaiting a spawn, so a count of 0 removes them from the arena.
func _hide_unconfigured_item_nodes(present_ids: Dictionary) -> void:
	for node in get_tree().get_nodes_in_group(LocalPickup.GROUP):
		if not (node is Node3D) or not is_instance_valid(node):
			continue
		var item_id := String(node.name)
		if present_ids.has(item_id):
			continue
		var base := _base_item_id(item_id)
		var is_server_item := POWER_UP_ITEM_IDS.has(base) or WEAPON_ITEM_IDS.has(base)
		if not is_server_item:
			continue
		if _is_objective_item_id(item_id):
			continue
		item_is_held[item_id] = false
		item_holder[item_id] = ""
		if node.has_method("set_remote_held"):
			node.call("set_remote_held", false)
		node.visible = false
		if node is RigidBody3D:
			(node as RigidBody3D).freeze = true
		if item_id.contains("#"):
			if item_local_held == item_id:
				_release_local_item_hold(item_id)
			item_nodes.erase(item_id)
			node.remove_from_group(LocalPickup.GROUP)
			node.queue_free()
		else:
			if node.get("_awaiting_server_spawn") != null:
				node.set("_awaiting_server_spawn", true)


func _apply_item_spawn(item_id: String, pos: Vector3, force := false) -> void:
	if item_local_held == item_id:
		return
	var node := _get_item_node(item_id)
	if node == null or not is_instance_valid(node):
		return
	# Already at the server's spot? Leave it alone so nothing jitters. Compare on
	# the HORIZONTAL plane only: the server's y is a flat placeholder below the
	# terrain, so a dropped item's y never matches and a full 3D compare would
	# re-seat (re-bury) it on every heartbeat.
	var dx := node.global_position.x - pos.x
	var dz := node.global_position.z - pos.z
	if not force and (dx * dx + dz * dz) < ITEM_RESEAT_RADIUS * ITEM_RESEAT_RADIUS:
		return
	if node.has_method("apply_server_spawn"):
		node.call("apply_server_spawn", pos)
	elif node is RigidBody3D:
		var body := node as RigidBody3D
		body.freeze = true
		body.freeze_mode = RigidBody3D.FREEZE_MODE_STATIC
		body.global_position = pos
		body.linear_velocity = Vector3.ZERO
		body.angular_velocity = Vector3.ZERO
		body.freeze = false


func _release_local_item_hold(item_id: String) -> void:
	if item_local_held == item_id:
		item_local_held = ""
	var local := players.get(player_id) as Node3D
	if local != null and local.has_method("release_item_if_holding"):
		local.call("release_item_if_holding", item_id)


# Per-frame visual pass for items carried by OTHER players: power-ups are hidden,
# the chicken rides the holder's back and a weapon shows in the holder's hand. The
# local holder is left alone — its own pickup drives the local copy.
func _update_item_hold_visuals() -> void:
	for item_id in item_is_held.keys():
		if not bool(item_is_held[item_id]):
			continue
		var holder := str(item_holder.get(item_id, ""))
		if holder == "" or holder == player_id:
			continue
		var node := _get_item_node(item_id)
		if node == null or not is_instance_valid(node):
			continue
		var is_objective := _is_objective_item_id(item_id)
		var pnode := _get_player_node_by_id(holder)
		if WEAPON_ITEM_IDS.has(_base_item_id(item_id)):
			# The ground model is hidden while carried and the HOLDER shows the hand
			# mesh instead, so everyone sees who is armed with what. Remote player
			# copies are plain skin.tscn instances, so the mesh toggles the same way
			# it does on the local player.
			if node.has_method("set_remote_held"):
				node.call("set_remote_held", true)
			node.visible = false
			if pnode != null and is_instance_valid(pnode) and pnode.has_method("show_remote_weapon"):
				pnode.call("show_remote_weapon", LocalPickup2.kind_for_server_id(item_id))
				_remote_weapon_holders[item_id] = pnode
			continue
		if is_objective and pnode != null and is_instance_valid(pnode):
			# Hand the holder over instead of posing the item from the holder's
			# origin: LocalPickup then follows the holder's own back attachment
			# (`Skeleton3D/Back/offset`), so every client sees the item in the same
			# spot, moving with the animation. The old feet-relative offset is what
			# made a carried item look like it floated above its holder.
			if node.has_method("set_remote_held"):
				node.call("set_remote_held", true, pnode)
			node.visible = true
		else:
			if node.has_method("set_remote_held"):
				node.call("set_remote_held", true)
			node.visible = false


# --- VEHICLE SYNC ---
func _sync_vehicle_player(player_node: Node3D, p_state):
	var vehicle_name = p_state["vehicle"]
	var seat_index = int(p_state.get("seat", 0))

	var vehicle = get_node_or_null("/root/World/%s" % vehicle_name)
	if vehicle == null:
		return

	var seats = vehicle.get_node_or_null("Seats")
	if seats == null:
		return

	var seat = seats.get_child(seat_index)
	if seat == null:
		return

	if player_node.get_parent() != vehicle:
		player_node.get_parent().remove_child(player_node)
		vehicle.add_child(player_node)

	player_node.global_position = seat.global_position
	player_node.global_rotation = seat.global_rotation


# --- SPAWN ---
func _spawn_player(id: String, p_is_local := false, skin_name: String = DEFAULT_SKIN_NAME):
	_update_debug_skin()
	var player: Node3D
	if p_is_local:
		player = _instantiate_player_scene_for_skin(skin_name)
		add_child(player)
		player.add_to_group("local_player")
		_skin_applier.apply_skin(player, skin_name)
	else:
		player = _get_player_from_pool()
		_update_remote_player_skin(player, skin_name)
		player.visible = true

	player.name = "Player_%s" % id
	player.player_id = id
	player.display_name = _get_player_display_name(id)
	player.is_local = p_is_local
	player.root = self

	if p_is_local and myplayerswpanpoint:
		player.global_position = myplayerswpanpoint.global_position
		print("🧍 Local player spawned at spawn point:", id)
		player._spawn_flash()
	else:
		# Temporary safe height until first state update
		player.global_position = Vector3(0, 2, 0)
		print("👤 Remote player spawned:", id)

	players[id] = player

const _KEPT_NODE_NAMES: Array[String] = ["animator", "AnimationTree", "Label3D"]

func _update_remote_player_skin(player: Node3D, skin_name: String):
	var scene := _get_skin_scene(skin_name)
	if scene == null: return
	
	# Track current skin to avoid redundant swaps
	var current_skin: String = player.get_meta("current_skin", "")
	if current_skin == skin_name:
		return
	player.set_meta("current_skin", skin_name)
	
	# Strip old visuals — keep animation infrastructure alive so @onready
	# references in RemotePlayer.gd don't go stale.
	var kept := {}
	for kept_name in _KEPT_NODE_NAMES:
		var child = player.get_node_or_null(kept_name)
		if child != null:
			player.remove_child(child)
			kept[kept_name] = child
	for child in player.get_children():
		player.remove_child(child)
		child.queue_free()
	for kept_name in _KEPT_NODE_NAMES:
		var child = kept.get(kept_name)
		if child != null:
			player.add_child(child)
	
	# Add new visuals
	var source = scene.instantiate()
	_strip_physics_nodes(source)
	_skin_applier.apply_skin(source, skin_name)
	for child in source.get_children():
		if child.name in _KEPT_NODE_NAMES:
			child.queue_free()
			continue
		source.remove_child(child)
		child.owner = null
		player.add_child(child)
	# Record applied skin on the player so TWIN decoys can match
	_skin_applier.apply_skin(player, skin_name)
	player.set_meta(SkinApplier.APPLIED_SKIN_META, skin_name)
	source.queue_free()

	# The new Skeleton3D starts visible; re-apply LOD so a distant player
	# doesn't pop its mesh back in until the next LOD tick.
	if player.has_method("refresh_mesh_lod"):
		player.refresh_mesh_lod()

func get_local_spawn_position() -> Vector3:
	if myplayerswpanpoint:
		return myplayerswpanpoint.global_position
	return Vector3(0, 2, 0)

func _instantiate_player_scene_for_skin(skin_name: String) -> Node3D:
	var scene := _get_skin_scene(skin_name)
	if scene != null:
		var player := scene.instantiate()
		_skin_applier.apply_skin(player, skin_name)
		return player
	if player_scene != null:
		return player_scene.instantiate()
	push_error("No player scene available for skin '%s'." % skin_name)
	return Node3D.new()

func _instantiate_remote_player_for_skin(skin_name: String) -> Node3D:
	var source: Node = null
	var scene := _get_skin_scene(skin_name)
	if scene != null:
		source = scene.instantiate()
	elif player_scene != null:
		source = player_scene.instantiate()
	else:
		push_error("No remote player scene available for skin '%s'." % skin_name)
		return Node3D.new()

	return _convert_scene_to_remote_player(source)

func _convert_scene_to_remote_player(source: Node) -> Node3D:
	var remote_player: Node3D = REMOTE_PLAYER_SCRIPT.new()
	remote_player.name = source.name

	_strip_physics_nodes(source)

	for child in source.get_children():
		source.remove_child(child)
		child.owner = null
		remote_player.add_child(child)

	# Horde FX: let local player climb on other players (perf-gated by LOD).
	var climb: Area3D = CLIMBABLE_ACTOR_SCRIPT.new()
	climb.name = "ClimbActor"
	climb.monitoring = false
	remote_player.add_child(climb)
	if climb.has_method("set_climb_enabled"):
		climb.call("set_climb_enabled", false)

	source.queue_free()
	return remote_player

func _strip_physics_nodes(node: Node) -> void:
	for child in node.get_children():
		if child is CollisionObject3D or child is CollisionShape3D or child is Area3D or child is RayCast3D:
			node.remove_child(child)
			child.queue_free()
			continue
		_strip_physics_nodes(child)


# --- REMOVE ---
func _remove_player(id: String):
	if players.has(id):
		var p = players[id]
		if p.is_local:
			p.queue_free()
		else:
			_return_player_to_pool(p)
		players.erase(id)
		player_display_names.erase(id)
		player_skin_names.erase(id)
		if id == player_id:
			_cached_local_player = null
	remote_snapshots.erase(id)
	remote_action_seq.erase(id)

func _cleanup_stale_remote_players(now_ms: float) -> void:
	var stale := PackedStringArray()
	for id in players:
		if id == player_id:
			continue
		var node: Node3D = players.get(id) as Node3D
		if node == null:
			stale.append(id)
			continue
		# Vehicle passengers are locked to a seat and have no interpolation buffer;
		# full snapshots keep them alive, so lack of a buffer is not staleness.
		if node.get_parent() != self:
			continue
		var snap = remote_snapshots.get(id)
		if snap == null:
			stale.append(id)
			continue
		var last_t := float(snap.get("curr_t", 0.0))
		if now_ms - last_t > 10000.0:
			stale.append(id)
	for id in stale:
		_remove_player(id)

func _push_remote_snapshot(id: String, pos: Vector3, rot_y: float, anim: String, now_ms: float) -> void:
	var snap = remote_snapshots.get(id, null)
	if snap == null:
		remote_snapshots[id] = {
			"prev_pos": pos,
			"curr_pos": pos,
			"prev_rot": rot_y,
			"curr_rot": rot_y,
			"prev_t": now_ms,
			"curr_t": now_ms,
			"interp_delay_ms": REMOTE_INTERP_BACKTIME_MS,
			"prev_vel": Vector3.ZERO,
			"curr_vel": Vector3.ZERO,
			"rot_vel": 0.0,
			"anim": anim
		}
		return

	snap["prev_pos"] = snap["curr_pos"]
	snap["curr_pos"] = pos
	snap["prev_rot"] = snap["curr_rot"]
	snap["curr_rot"] = rot_y
	snap["prev_t"] = snap["curr_t"]
	snap["curr_t"] = now_ms
	# Floor at one frame: a burst of deltas delivered in the same frame would
	# otherwise yield a ~1 ms interval, inflating the derived velocity ~50x and
	# (through extrapolation) teleporting the avatar on the next late packet.
	var pos_dt := maxf(REMOTE_MIN_SNAPSHOT_DT_MS, snap["curr_t"] - snap["prev_t"])
	var prev_interp_delay := float(snap.get("interp_delay_ms", REMOTE_INTERP_BACKTIME_MS))
	# Delay slightly UNDER the observed interval: render_time crosses curr_t each
	# cycle and the leftover gap is bridged by extrapolation (see
	# _apply_remote_interpolation), so dropped/late packets don't freeze-then-jump.
	var target_interp_delay := clampf(pos_dt * 0.9, REMOTE_MIN_INTERP_BACKTIME_MS, REMOTE_MAX_INTERP_BACKTIME_MS)
	snap["interp_delay_ms"] = lerpf(prev_interp_delay, target_interp_delay, 0.35)
	snap["prev_vel"] = snap.get("curr_vel", Vector3.ZERO)
	var from_pos: Vector3 = snap["prev_pos"]
	var to_pos: Vector3 = snap["curr_pos"]
	var vel: Vector3 = (to_pos - from_pos) / (pos_dt / 1000.0)
	if vel.length() > REMOTE_MAX_EXTRAP_SPEED:
		vel = vel.normalized() * REMOTE_MAX_EXTRAP_SPEED
	snap["curr_vel"] = vel
	snap["rot_vel"] = angle_difference(snap["curr_rot"], snap["prev_rot"]) / (pos_dt / 1000.0)
	snap["anim"] = anim
	remote_snapshots[id] = snap

func _smoothstep01(t: float) -> float:
	var clamped := clampf(t, 0.0, 1.0)
	return clamped * clamped * (3.0 - 2.0 * clamped)

func _hermite_vec3(p0: Vector3, p1: Vector3, m0: Vector3, m1: Vector3, t: float, dt_seconds: float) -> Vector3:
	var tt := clampf(t, 0.0, 1.0)
	var tt2 := tt * tt
	var tt3 := tt2 * tt
	var h00 := 2.0 * tt3 - 3.0 * tt2 + 1.0
	var h10 := tt3 - 2.0 * tt2 + tt
	var h01 := -2.0 * tt3 + 3.0 * tt2
	var h11 := tt3 - tt2
	return (p0 * h00) + (m0 * (dt_seconds * h10)) + (p1 * h01) + (m1 * (dt_seconds * h11))

func _apply_remote_interpolation() -> void:
	var delta := get_process_delta_time()
	_remote_lod_timer += delta
	var do_lod_check := false
	if _remote_lod_timer >= REMOTE_LOD_INTERVAL:
		_remote_lod_timer = 0.0
		do_lod_check = true

	var now_ms := float(Time.get_ticks_msec())
	if players.size() <= 1:
		return
	var local_player_node: Node3D = _get_local_player_node()
	var local_pos := local_player_node.global_position if local_player_node else Vector3.ZERO

	for id in players:
		if id == player_id:
			continue
		var node = players[id]
		if node == null:
			continue
		# Vehicle passengers are locked to their seat by _sync_vehicle_player and
		# are not part of the positional interpolation buffer.
		if node.get_parent() != self:
			continue
		if not remote_snapshots.has(id):
			continue

		var dist_sq := local_pos.distance_squared_to(node.global_position)

		# Aggressive Cull: Hide players very far away
		if do_lod_check:
			var is_near := dist_sq < REMOTE_CULL_DISTANCE_SQ
			node.visible = is_near
			var climb = node.get_node_or_null("ClimbActor")
			if climb != null and climb.has_method("set_climb_enabled"):
				climb.call("set_climb_enabled", is_near and dist_sq <= REMOTE_ANIMATION_LOD_DISTANCE_SQ)
			if not is_near:
				continue
		elif not node.visible:
			var climb = node.get_node_or_null("ClimbActor")
			if climb != null and climb.has_method("set_climb_enabled"):
				climb.call("set_climb_enabled", false)
			continue

		# "Hitman-style" CPU budget: when the skinned mesh is LOD-hidden (far but
		# not culled), update interpolation at half rate - the skeleton isn't drawn,
		# so stepping position/rotation less often is invisible but saves work.
		var anim_on_check := dist_sq <= REMOTE_ANIMATION_LOD_DISTANCE_SQ
		var mesh_on_check := dist_sq <= REMOTE_MESH_LOD_DISTANCE_SQ
		if not do_lod_check and not mesh_on_check and (Engine.get_process_frames() & 1) != 0:
			continue

		var snap: Dictionary = remote_snapshots[id]
		var render_time := now_ms - float(snap.get("interp_delay_ms", REMOTE_INTERP_BACKTIME_MS))
		var prev_t := float(snap.get("prev_t", render_time))
		var curr_t := float(snap.get("curr_t", prev_t))
		
		var dt := maxf(REMOTE_MIN_SNAPSHOT_DT_MS, curr_t - prev_t)
		var t := clampf((render_time - prev_t) / dt, 0.0, 1.0)
		
		# Simpler math for mobile: Use Lerp instead of Hermite for all players
		var prev_pos: Vector3 = snap.get("prev_pos", node.global_position)
		var curr_pos: Vector3 = snap.get("curr_pos", prev_pos)
		node.global_position = prev_pos.lerp(curr_pos, t)

		# Extrapolation: when the next snapshot hasn't arrived yet (jitter or packet
		# loss), keep drifting with the last known velocity instead of freezing and
		# later teleporting. Capped so we never run ahead of the latest data; the
		# next snapshot resumes the lerp seamlessly.
		var render_error_ms := render_time - curr_t
		if render_error_ms > 0.0:
			var extrap_sec := minf(render_error_ms / 1000.0, REMOTE_MAX_EXTRAPOLATE_MS / 1000.0)
			var pos_vel: Vector3 = snap.get("curr_vel", Vector3.ZERO)
			if pos_vel.length() > REMOTE_MAX_EXTRAP_SPEED:
				pos_vel = pos_vel.normalized() * REMOTE_MAX_EXTRAP_SPEED
			node.global_position = curr_pos + pos_vel * extrap_sec

		var prev_rot := float(snap.get("prev_rot", node.rotation.y))
		var curr_rot := float(snap.get("curr_rot", prev_rot))
		node.rotation.y = lerp_angle(prev_rot, curr_rot, t)

		if do_lod_check:
			var anim_state := str(snap.get("anim", "idle"))
			# Climbing needs its animation + facing offset to stay correct; parking
			# it to idle leaves the climb PI offset applied and faces the remote the
			# wrong way. Keep it animated regardless of distance.
			var force_animate := anim_state == "climb"
			var should_animate := force_animate or dist_sq <= REMOTE_ANIMATION_LOD_DISTANCE_SQ
			var should_mesh := dist_sq <= REMOTE_MESH_LOD_DISTANCE_SQ
			if node.has_method("set_animation_lod_enabled"):
				node.set_animation_lod_enabled(should_animate)
			if node.has_method("set_mesh_lod_enabled"):
				node.set_mesh_lod_enabled(should_mesh)
			if should_animate and node.has_method("set_animation_state"):
				node.set_animation_state(anim_state)
			elif node.has_method("cache_animation_state"):
				node.cache_animation_state(anim_state)

func _get_local_player_node() -> Node3D:
	if _cached_local_player != null and is_instance_valid(_cached_local_player):
		return _cached_local_player
	if player_id == "":
		return null
	if players.has(player_id):
		var player_node: Node3D = players[player_id]
		if player_node is Node3D:
			_cached_local_player = player_node
			return player_node
	_cached_local_player = null
	return null

func _resolve_events_bridge() -> void:
	events_bridge = get_tree().get_first_node_in_group("events_bridge")

func _resolve_ui_nodes() -> void:
	if countdown_label == null and countdown_label_path != NodePath():
		countdown_label = get_node_or_null(countdown_label_path)
	if world_environment == null and world_environment_path != NodePath():
		world_environment = get_node_or_null(world_environment_path)
	if camera_block == null and camera_block_path != NodePath():
		camera_block = get_node_or_null(camera_block_path)
	if world_environment != null and world_environment.environment and not _world_env_duplicated:
		world_environment.environment = world_environment.environment.duplicate()
		_world_env_duplicated = true

# Null-safe integer read for match/player state. MsgPack delivers JSON null
# (e.g. "max" is null while no active match caps players) and int(null) throws
# "Nonexistent 'int' constructor"; fall back to the default instead.
func _match_int(match_state: Dictionary, key: String, default: int) -> int:
	var v: Variant = match_state.get(key, default)
	if v is int:
		return v
	if v is float:
		return int(v)
	if v is bool:
		return 1 if v else 0
	return default

func _update_match_state(match_state: Dictionary, quantized := false) -> void:
	var now_ms := float(Time.get_ticks_msec())
	if quantized:
		match_duration_seconds = maxf(1.0, float(match_state.get("d", int(match_duration_seconds * 100.0))) / 100.0)
		match_time_left = clampf(float(match_state.get("t", int(match_time_left * 100.0))) / 100.0, 0.0, match_duration_seconds)
		match_is_running = bool(match_state.get("r", 0))
		var sr: int = match_state.get("sr", -1)
		if sr >= 0:
			_apply_storm_radius(float(sr) / 100.0)
		connected_player_count = maxi(0, _match_int(match_state, "pl", connected_player_count))
		min_players_to_start = maxi(0, _match_int(match_state, "min", min_players_to_start))
		max_players = maxi(0, _match_int(match_state, "max", max_players))
		start_countdown_sec = maxi(0, _match_int(match_state, "c", 0))
	else:
		match_duration_seconds = maxf(1.0, float(match_state.get("durationSeconds", match_duration_seconds)))
		match_time_left = clampf(float(match_state.get("timeLeft", match_time_left)), 0.0, match_duration_seconds)
		match_is_running = bool(match_state.get("isRunning", false))
		var sr: float = match_state.get("stormRadius", -1.0)
		if sr >= 0:
			_apply_storm_radius(sr)
		connected_player_count = maxi(0, _match_int(match_state, "playerCount", connected_player_count))
		min_players_to_start = maxi(0, _match_int(match_state, "minPlayersToStart", min_players_to_start))
		max_players = maxi(0, _match_int(match_state, "maxPlayers", max_players))
		start_countdown_sec = maxi(0, _match_int(match_state, "startCountdown", 0))

	if match_is_running:
		# Anchor the HUD clock to real time so it stays synced even if gameplay speed changes.
		_match_clock_anchor_ms = now_ms
		_match_clock_anchor_time_left = match_time_left
	else:
		_match_clock_anchor_ms = 0.0
		_match_clock_anchor_time_left = match_time_left
	_update_match_ui()

func is_match_running() -> bool:
	return match_is_running

## Seconds since the current match started, interpolated between server
## snapshots. Before the match it reads 0, which lets synced props (the bus)
## wait at a common origin and then move on one clock for every client.
func get_match_elapsed_seconds() -> float:
	if not match_is_running:
		return 0.0
	return clampf(match_duration_seconds - match_time_left, 0.0, match_duration_seconds)

func is_waiting_for_players() -> bool:
	return not match_is_running

func _update_match_ui() -> void:
	_resolve_ui_nodes()
	if countdown_label != null:
		var new_text: String
		if match_is_running:
			var whole_seconds := maxi(0, int(ceil(match_time_left)))
			var minutes = int(whole_seconds / 60.0)
			var seconds = whole_seconds % 60
			new_text = "%02d:%02d" % [minutes, seconds]
		else:
			# Pre-match lobby polish: show a live start countdown once enough
			# players are connected, otherwise how many more are needed. If the
			# server hasn't reported the live count yet (pre-/old build), fall back
			# to counting ourselves rather than printing a bogus "N more".
			if start_countdown_sec > 0:
				new_text = "Match starts in %d…" % start_countdown_sec
			elif min_players_to_start > 0:
				var count := connected_player_count
				if count <= 0 and connected and player_id != "":
					count = 1  # we can at least count ourselves
				var need := maxi(0, min_players_to_start - count)
				if count <= 0:
					new_text = "Waiting for players…"
				elif need > 0:
					var plural := "s" if need != 1 else ""
					new_text = "Waiting for %d more player%s…" % [need, plural]
				else:
					new_text = "Match starting…"
			else:
				new_text = "Waiting for players"
		if new_text != _last_countdown_text:
			_last_countdown_text = new_text
			countdown_label.text = new_text

	# Keep camera blocker hidden after joining the server.
	if camera_block != null and player_id != "":
		camera_block.visible = false



func _apply_storm_radius(radius: float) -> void:
	if _storm_env_node == null or not is_instance_valid(_storm_env_node):
		# The storm node is named "env" in gameplay.tscn; look it up by the group
		# StormEye registers itself in so a rename can't silently break this again.
		_storm_env_node = get_tree().get_first_node_in_group("storm_eye")
		if _storm_env_node == null:
			_storm_env_node = get_tree().root.find_child("env", true, false)
		if _storm_env_node == null:
			_storm_env_node = get_tree().root.find_child("enviroment", true, false)
	if _storm_env_node and _storm_env_node.has_method("set_storm_radius"):
		_storm_env_node.set_storm_radius(radius)

func _set_local_username(name_text: String) -> void:
	if events_bridge != null and is_instance_valid(events_bridge) and events_bridge.has_method("set_local_username"):
		events_bridge.set_local_username(name_text)

func _set_local_player_id(id_text: String) -> void:
	if events_bridge != null and is_instance_valid(events_bridge) and events_bridge.has_method("set_local_player_id"):
		events_bridge.set_local_player_id(id_text)

func send_xp_update(total_xp: int) -> void:
	if connected and ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
		ws.send(MsgPack.pack({
			"type": "update_xp",
			"xp": total_xp
		}))

func send_client_event(event_type: String, message: String, meta: Dictionary = {}) -> void:
	if connected and ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
		ws.send(MsgPack.pack({
			"type": "client_event",
			"eventType": event_type,
			"message": message,
			"meta": meta
		}))

static func send_xp_update_static(total_xp: int) -> void:
	if instance:
		instance.send_xp_update(total_xp)

func _show_local_event(message: String) -> void:
	if events_bridge != null and is_instance_valid(events_bridge) and events_bridge.has_method("show_local_event"):
		events_bridge.show_local_event(message)

func _emit_player_event(event_type: String, message: String, meta: Dictionary = {}) -> void:
	# The room republishes this event to every events stream, including ours.
	# Only fall back to a local line when the game socket cannot send or the
	# events stream is down, or the feed shows the same line twice.
	var stream_live := false
	if events_bridge != null and is_instance_valid(events_bridge) and events_bridge.has_method("is_stream_connected"):
		stream_live = bool(events_bridge.call("is_stream_connected"))
	var sending := ws.get_ready_state() == WebSocketPeer.STATE_OPEN
	if not sending or not stream_live:
		_show_local_event(message)
	if sending:
		ws.send(MsgPack.pack({
			"type": "client_event",
			"eventType": event_type,
			"message": message,
			"meta": meta
		}))

func _format_player_short_name(id: String) -> String:
	if id == "":
		return "player"
	return id.substr(0, 8)

func _get_player_display_name(id: String) -> String:
	var candidate = str(player_display_names.get(id, "")).strip_edges()
	if candidate != "":
		return candidate
	return _format_player_short_name(id)

func _resolve_local_username() -> void:
	# The entry URL is the hand-off channel on web: play.html forwards
	# ?username=<name> (or <token>:<name>) into the frame, which is what the room
	# socket sends. If that is missing - a bare build, a reload landing on a URL
	# without the parameter, or a screen that rewrote the address bar - fall back
	# to the signed-in account instead of joining as the server's `player-<id>`
	# placeholder.
	if OS.has_feature("web"):
		var raw_username = JavaScriptBridge.eval("new URLSearchParams(window.location.search).get('username') || ''")
		if typeof(raw_username) == TYPE_STRING:
			local_username = str(raw_username).strip_edges()
	if local_username == "" and is_instance_valid(AuthManager) and AuthManager.is_authenticated():
		local_username = AuthManager.get_username().strip_edges()

func _resolve_local_skin_name() -> void:
	if selected_skin_id.strip_edges() != "":
		local_skin_name = _normalize_skin_name(selected_skin_id)
		return
	if not OS.has_feature("web"):
		return
	var raw_skin = JavaScriptBridge.eval("new URLSearchParams(window.location.search).get('skin') || ''")
	if typeof(raw_skin) != TYPE_STRING:
		return
	var skin_name := str(raw_skin).strip_edges()
	if skin_name != "":
		local_skin_name = _normalize_skin_name(skin_name)

# Resolve the match this session plays. On web the match id rides on the frame URL
# (?match=...) for both entry paths — the React dashboard's /play?match=... and the
# in-app dashboard, which rewrites the address bar before handing off. Native builds
# have no URL to read, so they fall back to the lobby hand-off (`selected_match_id`).
func _resolve_local_match_id() -> void:
	if OS.has_feature("web"):
		var raw_match = JavaScriptBridge.eval("new URLSearchParams(window.location.search).get('match') || ''")
		if typeof(raw_match) == TYPE_STRING:
			var match_id := str(raw_match).strip_edges()
			if match_id == "default":
				local_match_id = ""
				return
			if match_id != "":
				local_match_id = match_id
				return
	var handoff_match := selected_match_id.strip_edges()
	if handoff_match == "default":
		local_match_id = ""
		return
	if handoff_match != "":
		local_match_id = handoff_match

func _pre_seed_from_session_storage() -> void:
	if not OS.has_feature("web"):
		return
	var raw = JavaScriptBridge.eval("sessionStorage.getItem('wons_skin_cache') || ''")
	if typeof(raw) != TYPE_STRING or raw.is_empty():
		return
	var parsed = JSON.parse_string(raw)
	if parsed is Array:
		SkinApplier.seed_from_api(parsed)
		_update_debug2_cache()
		_update_debug_skin()

func _get_skin_scene(_skin_name: String) -> PackedScene:
	if _cached_skin_scene == null:
		_cached_skin_scene = load(SKIN_SCENE_PATH) as PackedScene
	return _cached_skin_scene

func _resolve_server_skin(data: Dictionary, fallback_id: String, fallback_skin: String = DEFAULT_SKIN_NAME) -> String:
	for key in ["skin", "skinName", "skin_name", "skinId", "skin_id", "s"]:
		var candidate := str(data.get(key, "")).strip_edges()
		if candidate != "":
			return _normalize_skin_name(candidate)
	var cached := str(player_skin_names.get(fallback_id, "")).strip_edges()
	if cached != "":
		return _normalize_skin_name(cached)
	if fallback_skin != "":
		return _normalize_skin_name(fallback_skin)
	return DEFAULT_SKIN_NAME

func _normalize_skin_name(raw_skin: String) -> String:
	var key := str(raw_skin).strip_edges().to_lower()
	while key.find("  ") != -1:
		key = key.replace("  ", " ")
	if SKIN_NAME_ALIASES.has(key):
		return str(SKIN_NAME_ALIASES[key])
	return key if key != "" else DEFAULT_SKIN_NAME

# --- REJOIN AS THE SAME PLAYER -------------------------------------------
# The room server holds a disconnected player for its reconnect grace window so a
# client can come back as that player. Leaving a room and rejoining is that same
# case, but a fresh scene starts with no id: the rejoin used to open a second
# connection under a brand-new id, so the room kept the old player as a frozen
# ghost, counted two players, and started the match. Remembering the last id per
# room turns the rejoin into a resume. On the web the record lives in
# sessionStorage (per tab, so two tabs never fight over one player); native builds
# use user://, where there is only ever one window.
const RESUME_STORE_KEY: String = "wons_room_resume"
const RESUME_STORE_PATH: String = "user://room_resume.cfg"

func _resume_room_key() -> String:
	var key := local_match_id.strip_edges()
	return key if key != "" else "default"

# Stored as "<room>|<player id>". Room ids are sanitised server-side to
# [A-Za-z0-9_-], so the separator can never appear in the room half.
func _read_resume_record() -> String:
	if OS.has_feature("web"):
		var raw = JavaScriptBridge.eval("sessionStorage.getItem('%s') || ''" % RESUME_STORE_KEY)
		return str(raw) if typeof(raw) == TYPE_STRING else ""
	var cfg := ConfigFile.new()
	if cfg.load(RESUME_STORE_PATH) != OK:
		return ""
	return str(cfg.get_value("resume", "record", ""))

func _write_resume_record(record: String) -> void:
	if OS.has_feature("web"):
		JavaScriptBridge.eval(
			"sessionStorage.setItem('%s', %s)" % [RESUME_STORE_KEY, JSON.stringify(record)]
		)
		return
	var cfg := ConfigFile.new()
	cfg.load(RESUME_STORE_PATH)
	cfg.set_value("resume", "record", record)
	cfg.save(RESUME_STORE_PATH)

# The id to ask the server to resume, or "" when this room has no remembered
# player (first visit, a different room, or an id the server will refuse).
func _remembered_resume_id() -> String:
	var parts := _read_resume_record().split("|", true, 1)
	if parts.size() != 2 or parts[0] != _resume_room_key():
		return ""
	return parts[1].strip_edges()

func _remember_player_id(id: String) -> void:
	if id.strip_edges() == "":
		return
	_write_resume_record("%s|%s" % [_resume_room_key(), id])

# Godot's WebSocketPeer rejects "wss://host?query" with ERR_FAILED because the
# URL has no path; browsers implicitly use "/". Events worked because it uses
# "/events", while the game socket used the bare host - which is why gameplay
# stayed offline while the event feed looked live. Always give the URL a path.
func _ensure_ws_path(url: String) -> String:
	var scheme_end := url.find("://")
	if scheme_end == -1:
		return url
	var host_start := scheme_end + 3
	var query_pos := url.find("?", host_start)
	var path_end := query_pos if query_pos != -1 else url.length()
	var slash_pos := url.find("/", host_start)
	if slash_pos != -1 and slash_pos < path_end:
		return url
	if query_pos == -1:
		return url + "/"
	return url.substr(0, query_pos) + "/" + url.substr(query_pos)


func _build_ws_url_with_username(base_url: String, include_resume: bool = true) -> String:
	var url := _ensure_ws_path(base_url)
	var sep := "&" if url.find("?") != -1 else "?"
	if include_resume:
		var resume_id := player_id
		if resume_id == "":
			resume_id = _preserved_local_id
		if resume_id == "":
			resume_id = _remembered_resume_id()
		if resume_id != "":
			url += "%sresume=%s" % [sep, resume_id.uri_encode()]
			sep = "&"
	if local_username != "":
		url += "%susername=%s" % [sep, local_username.uri_encode()]
		sep = "&"
	if local_skin_name != "":
		url += "%sskin=%s" % [sep, local_skin_name.uri_encode()]
		sep = "&"
	# Route a special match into its own room on the Rust room server. The id is
	# URI-encoded here and sanitized server-side; with no match, no `room` is sent
	# and the client lands in the default room, exactly as before.
	if local_match_id != "":
		url += "%sroom=%s" % [sep, local_match_id.uri_encode()]
	return url

func _resolve_server_username(data: Dictionary, fallback_id: String) -> String:
	var candidate := str(data.get("u", data.get("username", ""))).strip_edges()
	if candidate != "":
		return candidate
	var cached := str(player_display_names.get(fallback_id, "")).strip_edges()
	if cached != "":
		return cached
	return _format_player_short_name(fallback_id)

func _handle_chicken_state_event(current_is_held: bool, current_holder_id: String) -> void:
	var local_name = _get_player_display_name(player_id)

	if current_is_held and current_holder_id == player_id:
		if _last_chicken_is_held and _last_chicken_holder_id != "" and _last_chicken_holder_id != player_id:
			# Took it off another player: name who lost it, so the feed reads
			# like a play call instead of a generic pickup.
			var prev_name = _get_player_display_name(_last_chicken_holder_id)
			_emit_player_event(
				"chicken_stolen",
				"%s stole the chicken from %s" % [local_name, prev_name],
				{"item": "chicken", "action": "steal", "from": _last_chicken_holder_id}
			)
		elif not _last_chicken_is_held:
			_emit_player_event(
				"chicken_picked",
				"%s picked the chicken" % local_name,
				{"item": "chicken", "action": "pick"}
			)

	if _last_chicken_is_held and _last_chicken_holder_id == player_id and not current_is_held:
		_emit_player_event(
			"chicken_dropped",
			"%s dropped the chicken" % local_name,
			{"item": "chicken", "action": "drop"}
		)

	_last_chicken_is_held = current_is_held
	_last_chicken_holder_id = current_holder_id

# --- REMOTE SHOT LOS (local testing) ---
# Mirrors the gun rows in player.gd WEAPON_FIRE_FX so a replayed remote shot can
# damage the local player through the same aim-assist cylinder + falloff.
const REMOTE_SHOT_LOS := {
	3: {"damage": 20.0, "aim_radius": 1.1, "los_range": 70.0, "falloff_start": 12.0, "falloff_end": 55.0, "falloff_min": 0.35}, # GLOCK
	2: {"damage": 34.0, "aim_radius": 1.0, "los_range": 90.0, "falloff_start": 18.0, "falloff_end": 75.0, "falloff_min": 0.3}, # AK47
	5: {"damage": 110.0, "aim_radius": 2.2, "los_range": 80.0, "falloff_start": 6.0, "falloff_end": 50.0, "falloff_min": 0.5}, # RPG
}

func _resolve_remote_shot_los(node: Node) -> void:
	if node == null or not is_instance_valid(node):
		return
	var kind := int(node.get("shown_weapon_kind")) if "shown_weapon_kind" in node else 0
	var cfg_v: Variant = REMOTE_SHOT_LOS.get(kind)
	if not (cfg_v is Dictionary):
		return
	var cfg: Dictionary = cfg_v
	if not node.has_method("get_shot_ray"):
		return
	var ray: Dictionary = node.call("get_shot_ray")
	if ray.is_empty():
		return
	var origin: Vector3 = ray.get("origin", Vector3.ZERO)
	var dir: Vector3 = ray.get("dir", Vector3.FORWARD)
	# Shooter is the remote node: the resolver excludes it and may hit the local
	# player (and, harmlessly for testing, other remotes inside the cylinder).
	Bullet.resolve_los_damage(node, origin, dir,
			float(cfg.get("damage", 0.0)),
			float(cfg.get("los_range", 60.0)),
			float(cfg.get("aim_radius", 0.6)),
			float(cfg.get("falloff_start", 10.0)),
			float(cfg.get("falloff_end", 50.0)),
			float(cfg.get("falloff_min", 0.35)))
