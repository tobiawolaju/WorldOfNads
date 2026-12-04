extends CharacterBody3D

## Simple player-style controller for degen.tscn.
##
## Listens to the same input actions as player.gd:
##   move_forward / move_back / move_left / move_right
##   jump
##   slide
##
## It only reads those actions while a player is riding it, so it stands still
## on its own. Walk up and press Action to RIDE; press Action again to EXIT.
## Jump on the ground makes degen jump, jump in the air jumps the player off.
## Pressing slide while degen is idle toggles the crouch pose; moving or
## jumping stands it up. This also works when nobody is riding.
##
## It only uses the degen's idle, running, runningslide, runningjump, climb and
## crouch clips.
## It has its own capsule and gravity, so it stands on the floor normally.

const SPEED: float = 5.0
const ACCELERATION: float = 25.0
const FRICTION: float = 22.0
const GRAVITY: float = 18.0
const JUMP_VELOCITY: float = 6.0
const SLIDE_DURATION: float = 0.8
const SLIDE_SPEED_MULTIPLIER: float = 1.7
const DEADZONE: float = 0.12

const CLIMB_SPEED: float = 2.6
const CLIMB_STICK_SPEED: float = 1.2
const CLIMB_JUMP_AWAY_SPEED: float = 4.5
const CLIMB_VAULT_SPEED: float = 3.0
const CLIMB_PUSH_TIME: float = 0.18
const CLIMB_REATTACH_COOLDOWN: float = 0.5
const CLIMB_MESH_YAW_OFFSET: float = PI

## How often degen checks the storm zone. Mirrors StormDamageComponent.
const STORM_CHECK_INTERVAL: float = 0.1

## Slower than the player's 0.18s health tween: degen's larger body reads as a
## gradual burn instead of snapping to the new damage level.
const HEALTH_DISSOLVE_TWEEN: float = 0.8

@export_group("Input")
## Allow degen to read input: rider movement/jump/slide, plus the idle crouch
## toggle while unridden. Unridden degen still ignores movement and jump input.
@export var input_enabled: bool = true
## Move relative to the local player's camera, like player.gd. If false, uses world axes.
@export var use_player_camera: bool = true
@export var gamepad_index: int = 0

@export_group("Ride")
## Group the player scans for rideables.
@export var ride_group: StringName = &"rideable"
## How close the player must be for the RIDE prompt.
@export var ride_radius: float = 2.0
## Bone marker the rider is parked on.
@export var ride_marker_path: NodePath = ^"Skeleton3D/BoneAttachment3D/ride"
## World-space offset from the marker to the rider's origin. The marker sits on
## the hip bone, so this is only fine-tuning.
@export var ride_rider_offset: Vector3 = Vector3.ZERO
## World-space height of the camera pivot above degen's origin.
@export var ride_camera_height: float = 1.5
## Camera distance while riding. Lower values zoom in on the rider.
@export var ride_camera_distance: float = 1.5
## Add 180 if the player model faces backwards while riding.
@export var rider_yaw_offset_degrees: float = 0.0
@export var rider_face_speed: float = 60.0
## Scale applied to the rider while mounted on degen. 1.0 keeps original size.
@export var ride_scale: float = 1.0
## World-space offset where the player is placed when they get off.
@export var exit_offset: Vector3 = Vector3(0.8, 0.4, -0.8)

@export_group("Follow")
## When not ridden, follow the local player if they are farther than follow_radius.
@export var follow_enabled: bool = true
@export var follow_radius: float = 8.0
## Stop this close to the player and stay idle.
@export var follow_stop_distance: float = 2.5
@export var follow_speed: float = 4.5

@export_group("Movement")
@export var face_speed: float = 60.0
## Add 180 here if the model walks backwards.
@export var face_yaw_offset_degrees: float = 0.0
@export var floor_max_angle_degrees: float = 50.0

@export_group("Health")
## Health pool. Kept in sync with the player's pool by default.
@export var max_health: float = HealthComponent.MAX
## Degen dies once health reaches this fraction of max_health (5% by default).
@export_range(0.0, 1.0, 0.01) var death_health_fraction: float = 0.05
## Seconds the death burn takes. Longer than the player's burn so the
## disintegration is readable; the corpse stays gone until the player respawns.
@export var death_dissolve_duration: float = 2.5
## Matches HealthComponent: no regen until this long after the last hit.
@export var health_regen_delay: float = HealthComponent.REGEN_DELAY
## Matches HealthComponent: health per second once the delay has elapsed.
@export var health_regen_rate: float = HealthComponent.REGEN_RATE

@export_group("Animation")
@export var idle_animation: StringName = &"idle"
@export var run_animation: StringName = &"running"
@export var slide_animation: StringName = &"runningslide"
@export var jump_animation: StringName = &"runningjump"
@export var climb_animation: StringName = &"climb"
@export var crouch_animation: StringName = &"crouch"
## The run clip plays at 1x when degen moves at this speed.
@export var run_animation_reference_speed: float = 5.0
@export var max_run_animation_speed_scale: float = 1.5
@export var fall_respawn_y: float = -30.0

@onready var _anim_player: AnimationPlayer = $AnimationPlayer
@onready var _collision_shape: CollisionShape3D = $CollisionShape3D
@onready var _area_collision_shape: CollisionShape3D = get_node_or_null("Area3D/CollisionShape3D") as CollisionShape3D
@onready var _hit_confetti: GPUParticles3D = get_node_or_null("HitConfetti") as GPUParticles3D
@onready var _health_label: Label3D = get_node_or_null("Label3D") as Label3D

var _current_anim: StringName = &""
var _warned_missing: Dictionary = {}
var _prev_jump_joy: bool = false

## The player currently riding degen, if any.
var rider: Node3D = null
var _rider_original_scale: Vector3 = Vector3.ONE
var _follow_target: Node3D = null
var _is_following: bool = false
var _docked_van: Node3D = null
var _docked_in_seat: bool = false
# Climbable surfaces detect bodies with is_local == true and begin_climb().
var is_local: bool = false

var _is_sliding: bool = false
var _slide_timer: float = 0.0
var _slide_direction: Vector3 = Vector3.ZERO
var _is_crouching: bool = false

var _is_climbing: bool = false
var _climb_moving: bool = false
var _climb_surface: Node3D = null
var _climb_normal: Vector3 = Vector3.ZERO
var _climb_push_timer: float = 0.0
var _climb_reattach_cooldown: float = 0.0

var _collision_shapes: Array[CollisionShape3D] = []
var _collision_shape_defaults: Array[Dictionary] = []
var _collision_crouched: bool = false
var _spawn_transform: Transform3D

## Current health. Damage also drives the dissolve shader, so the body visibly
## erodes before the 5% death threshold.
var health: float = 0.0
var _is_dead: bool = false
## Delays regen after a hit, exactly like the player's HealthComponent.
var _health_regen_timer: float = 0.0
## Storm zone check/accumulator, mirroring StormDamageComponent.
var _storm_check_timer: float = 0.0
var _storm_damage_accumulator: float = 0.0
## Last percentage shown on the name plate, so the label only changes on a hit.
var _last_health_pct: int = -1
## Tracks the local player's death so degen only revives after they respawn.
var _player_was_dead: bool = false


func _ready() -> void:
	_spawn_transform = global_transform
	# Degen collides with the world but not the player (player mask is 1).
	# Layer 4 keeps climbable triggers able to detect it.
	collision_layer = 4
	collision_mask = 1
	floor_max_angle = deg_to_rad(floor_max_angle_degrees)
	floor_snap_length = 0.35
	_init_collision_shapes()
	_lift_above_collision_bottom()
	_play_animation(idle_animation)
	health = max_health
	_update_health_label()
	add_to_group(&"los_target")
	DeathDissolve.prewarm(self)
	if not ride_group.is_empty():
		add_to_group(ride_group)


func _physics_process(delta: float) -> void:
	if _is_dead:
		_check_player_respawn()
		return
	_tick_health_regen(delta)
	_update_health_label()
	# Same health-driven burn as the player: erosion begins well above the death
	# threshold and deepens as health falls, so damage is visible long before 5%.
	_sync_health_dissolve()
	_respawn_if_fallen()
	# The player can leave through their own exit_vehicle() (death, respawn,
	# match end). Drop the stale rider so degen stops reading input on its own.
	if rider != null and not is_instance_valid(rider):
		rider = null
	elif rider != null and rider.get("riding_vehicle") != self:
		rider.scale = _rider_original_scale
		rider = null
	var ridden := has_rider()
	_climb_reattach_cooldown = maxf(0.0, _climb_reattach_cooldown - delta)
	_climb_push_timer = maxf(0.0, _climb_push_timer - delta)

	if not ridden and _is_sliding:
		_stop_slide()

	var input_dir := Vector2.ZERO
	var move_direction := Vector3.ZERO
	var jump_now := false
	var slide_now := false

	if ridden:
		_is_following = false
		_follow_target = null
		# A mount that was docked in a van is no longer docked once ridden.
		_docked_van = null
		_docked_in_seat = false
		if input_enabled:
			input_dir = _read_move_input()
			move_direction = _move_direction_from_input(input_dir)
			var jump_joy := Input.is_joy_button_pressed(gamepad_index, JOY_BUTTON_A)
			jump_now = Input.is_action_just_pressed("jump") or (jump_joy and not _prev_jump_joy)
			_prev_jump_joy = jump_joy
			slide_now = Input.is_action_just_pressed("slide")
	else:
		_prev_jump_joy = false
		_update_follow_target()
		var player_vehicle: Node3D = null
		var dock_target: Node3D = null
		if _follow_target != null and is_instance_valid(_follow_target):
			player_vehicle = _follow_target.get("riding_vehicle") as Node3D
			if player_vehicle != null and is_instance_valid(player_vehicle):
				dock_target = player_vehicle.get_node_or_null("ride2") as Node3D

		# Player exited a van we were docked to: snap to exit2.
		if _docked_van != null and is_instance_valid(_docked_van):
			var still_in_same_van := player_vehicle == _docked_van and dock_target != null
			if not still_in_same_van:
				var exit_marker := _docked_van.get_node_or_null("exit2") as Node3D
				if exit_marker != null:
					global_position = exit_marker.global_position
					velocity = Vector3.ZERO
					_set_upright_yaw(exit_marker.global_rotation.y)
				_docked_van = null
				_docked_in_seat = false
				_is_following = false
				if _is_climbing:
					end_climb(_climb_surface, false)

		# Player in van with ride2: snap degen to ride2 (no fancy movement).
		if dock_target != null:
			_docked_van = player_vehicle
			_docked_in_seat = true
			_storm_damage_accumulator = 0.0
			_is_following = false
			if _is_climbing:
				end_climb(_climb_surface, false)
			global_position = dock_target.global_position
			global_rotation = dock_target.global_rotation
			velocity = Vector3.ZERO
			is_local = true
			_apply_collision_crouch(true)
			_update_animation()
			_follow_rider(delta)
			return

		# Normal follow when not docked.
		_docked_in_seat = false
		if follow_enabled and _follow_target != null and is_instance_valid(_follow_target):
			var to_target: Vector3 = _follow_target.global_position - global_position
			to_target.y = 0.0
			var dist := to_target.length()
			if dist > follow_radius:
				_is_following = true
			elif dist <= follow_stop_distance:
				_is_following = false
		else:
			_is_following = false

		if _is_climbing:
			input_dir = Vector2(0.0, 1.0) if _is_following else Vector2.ZERO
		elif _is_following and _follow_target != null and is_instance_valid(_follow_target):
			var to_target: Vector3 = _follow_target.global_position - global_position
			to_target.y = 0.0
			var dist := to_target.length()
			if dist > follow_stop_distance:
				move_direction = to_target / maxf(dist, 0.001)
			else:
				_is_following = false
				move_direction = Vector3.ZERO
		else:
			move_direction = Vector3.ZERO

		if input_enabled:
			slide_now = Input.is_action_just_pressed("slide")

	_tick_storm_damage(delta)
	if _is_dead:
		return
	is_local = ridden or _is_following or _is_climbing

	if not ridden and not _is_following and _is_climbing:
		end_climb(_climb_surface, false)

	if _is_climbing:
		_physics_process_climb(delta, input_dir, jump_now)
		_follow_rider(delta)
		_update_animation()
		return

	# On the ground, jump makes degen jump. In the air, jump means "jump off".
	if ridden and jump_now and not is_on_floor():
		exit_ride(true)
		ridden = false
		input_dir = Vector2.ZERO
		move_direction = Vector3.ZERO
		jump_now = false
		slide_now = false

	if not is_on_floor():
		velocity.y -= GRAVITY * delta
	else:
		if jump_now:
			velocity.y = JUMP_VELOCITY
			_stop_slide()
		else:
			velocity.y = 0.0

	# Crouching is an idle pose. Moving, jumping or leaving the floor stands degen
	# back up so the run/jump clips can take over immediately.
	if _is_crouching and (not is_on_floor() or jump_now or move_direction.length_squared() > 0.01):
		_is_crouching = false

	if slide_now and not jump_now and is_on_floor() and not _is_sliding:
		if ridden and move_direction.length_squared() > 0.01:
			_start_slide(move_direction)
		elif move_direction.length_squared() <= 0.01:
			# Stationary slide press toggles the crouch pose. Unridden degen only
			# crouches when it is idle, not while following the player.
			_is_crouching = not _is_crouching

	var move_speed := SPEED if ridden else follow_speed
	if is_on_floor():
		var target := move_direction * move_speed
		var weight := ACCELERATION if move_direction.length_squared() > 0.0 else FRICTION
		velocity.x = move_toward(velocity.x, target.x, weight * delta)
		velocity.z = move_toward(velocity.z, target.z, weight * delta)
	else:
		# Same air behaviour as player.gd: full control, no air acceleration.
		# During climb-push-off, preserve the outward velocity briefly.
		if _climb_push_timer <= 0.0:
			velocity.x = move_direction.x * move_speed
			velocity.z = move_direction.z * move_speed

	if _is_sliding:
		_slide_timer = maxf(0.0, _slide_timer - delta)
		var slide_speed := SPEED * SLIDE_SPEED_MULTIPLIER
		velocity.x = _slide_direction.x * slide_speed
		velocity.z = _slide_direction.z * slide_speed
		if _slide_timer <= 0.0 or not is_on_floor():
			_stop_slide()

	_apply_collision_crouch((_is_sliding or _is_crouching or _docked_in_seat) and not _is_climbing)
	move_and_slide()
	_face_movement(delta, move_direction)
	_follow_rider(delta)
	_update_animation()


## If the scene was placed with its origin on the floor, the capsule may start
## buried because its centre sits below the origin. Lift the body so the capsule
## bottom is at the original origin, then let gravity settle it on the real floor.
func _respawn_if_fallen() -> void:
	if global_position.y < fall_respawn_y:
		_respawn_degen()


func _respawn_degen() -> void:
	if _is_climbing:
		end_climb(_climb_surface, false)
	_stop_slide()
	_is_crouching = false
	_is_following = false
	_docked_van = null
	_docked_in_seat = false
	velocity = Vector3.ZERO
	global_transform = _spawn_transform
	_apply_collision_crouch(false)
	if has_rider():
		_snap_rider()
	_update_animation()


# --- HEALTH -----------------------------------------------------------------
## Applies damage, updates the health readout, and dies once health reaches the
## low-health threshold. The dissolve starts only on death, so the body stays
## whole while degen is alive.
func take_damage(amount: float, source: Node = null, is_bullet: bool = false) -> void:
	if _is_dead or amount <= 0.0:
		return
	# Friendly fire from the rider's own gun/melee is filtered where the shot is
	# resolved (Bullet.resolve_los_damage / player._melee_strike). Do not filter
	# on `source == rider` here: environmental damage can share the player as its
	# source, and it must still hurt the mount when it is aimed at the mount.
	health = maxf(0.0, health - amount)
	_health_regen_timer = health_regen_delay
	_update_health_label()
	_sync_health_dissolve()
	if is_bullet:
		_play_hit_confetti()
	if health <= max_health * death_health_fraction:
		_die()


## Mirrors HealthComponent.tick(): wait after a hit, then heal at the same rate
## as the player. Without this the mount feels far squishier than the rider even
## though both pools are the same size.
func _tick_health_regen(delta: float) -> void:
	_health_regen_timer = maxf(0.0, _health_regen_timer - delta)
	if _health_regen_timer <= 0.0 and health < max_health:
		health = minf(max_health, health + health_regen_rate * delta)


## Mirrors the player's health-driven burn. World-space noise keeps degen's
## separate body and eye meshes eroding together instead of the body vanishing
## first.
func _sync_health_dissolve() -> void:
	DeathDissolve.sync_health(self, health, max_health,
		DeathDissolve.HEALTH_DISSOLVE_START,
		DeathDissolve.HEALTH_DISSOLVE_MAX,
		HEALTH_DISSOLVE_TWEEN,
		true)


## Storm damage runs independently of the player: degen burns outside the eye
## whether it is ridden or following. Docked-in-van degen is sheltered.
func _tick_storm_damage(delta: float) -> void:
	_storm_check_timer += delta
	if _storm_check_timer < STORM_CHECK_INTERVAL:
		return
	_storm_check_timer = 0.0
	if _docked_in_seat:
		_storm_damage_accumulator = 0.0
		return
	var tree := get_tree()
	if tree == null:
		return
	var storm_eye := tree.get_first_node_in_group(&"storm_eye")
	if storm_eye == null:
		_storm_damage_accumulator = 0.0
		return
	var radius := 0.0
	if storm_eye.has_method("get_storm_radius"):
		radius = float(storm_eye.call("get_storm_radius"))
	elif storm_eye.get("cylinder_radius") != null:
		radius = float(storm_eye.get("cylinder_radius"))
	var center := Vector2.ZERO
	if storm_eye.has_method("get_storm_center"):
		center = Vector2(storm_eye.call("get_storm_center"))
	elif storm_eye is Node3D:
		var eye_3d := storm_eye as Node3D
		center = Vector2(eye_3d.global_position.x, eye_3d.global_position.z)
	var dps := 0.0
	if storm_eye.has_method("get_damage_per_second"):
		dps = float(storm_eye.call("get_damage_per_second"))
	elif storm_eye.get("damage_per_second") != null:
		dps = float(storm_eye.get("damage_per_second"))
	if dps <= 0.0:
		_storm_damage_accumulator = 0.0
		return
	var pos_2d := Vector2(global_position.x, global_position.z)
	if pos_2d.distance_to(center) <= radius:
		_storm_damage_accumulator = 0.0
		return
	_storm_damage_accumulator += dps * STORM_CHECK_INTERVAL
	if _storm_damage_accumulator < 1.0:
		return
	var dmg := int(_storm_damage_accumulator)
	_storm_damage_accumulator -= float(dmg)
	take_damage(float(dmg), null)


## Keeps the name plate readable as a health readout; degen has no HUD bar.
func _update_health_label() -> void:
	if _health_label == null:
		return
	if _is_dead:
		_health_label.visible = false
		return
	_health_label.visible = true
	var pct := 0
	if max_health > 0.0:
		pct = int(round(health / max_health * 100.0))
	if pct == _last_health_pct:
		return
	_last_health_pct = pct
	_health_label.text = "DEGEN %d%%" % pct
	if pct <= 25:
		_health_label.modulate = Color(1.0, 0.45, 0.45, 1.0)
	else:
		_health_label.modulate = Color.WHITE


func _die() -> void:
	if _is_dead:
		return
	_is_dead = true
	health = 0.0
	_storm_damage_accumulator = 0.0
	_update_health_label()
	_player_was_dead = _is_local_player_dead()
	# Drop the rider before the body starts burning, so they are not parked on a
	# dying mount and their collision is restored.
	if has_rider():
		exit_ride(false)
	else:
		# Stale ride state: the player still points at degen but degen lost its
		# rider reference. Detach them so a dead mount cannot keep them parked.
		var player := _local_player_node()
		if player != null and "riding_vehicle" in player and player.get("riding_vehicle") == self:
			player.scale = _rider_original_scale
			player.global_position = get_exit_position()
			if player.has_method("exit_vehicle"):
				player.call("exit_vehicle")
	_is_following = false
	_is_crouching = false
	_docked_van = null
	_docked_in_seat = false
	_stop_slide()
	if _is_climbing:
		end_climb(_climb_surface, false)
	is_local = false
	velocity = Vector3.ZERO
	velocity.y = 0.0
	collision_layer = 0
	collision_mask = 0
	remove_from_group(&"los_target")
	DeathDissolve.begin(self, death_dissolve_duration, Tween.EASE_IN_OUT, true)


## Brings degen back only after the local player has died and respawned. The
## corpse stays invisible and unrideable until then.
func _revive_degen() -> void:
	_is_dead = false
	health = max_health
	_health_regen_timer = 0.0
	_storm_check_timer = 0.0
	_storm_damage_accumulator = 0.0
	DeathDissolve.restore(self)
	_update_health_label()
	collision_layer = 4
	collision_mask = 1
	if not is_in_group(&"los_target"):
		add_to_group(&"los_target")
	_respawn_degen()


func _check_player_respawn() -> void:
	if not _is_dead:
		return
	var player := _local_player_node()
	if player == null:
		return
	var dead := _is_node_dead(player)
	if dead:
		_player_was_dead = true
	elif _player_was_dead:
		_player_was_dead = false
		_revive_degen()


func _is_local_player_dead() -> bool:
	var player := _local_player_node()
	return player != null and _is_node_dead(player)


func _is_node_dead(node: Node) -> bool:
	if node == null or not is_instance_valid(node):
		return false
	if node.has_method("is_dead"):
		return bool(node.call("is_dead"))
	if "_is_dead" in node:
		return bool(node.get("_is_dead"))
	return false


func _local_player_node() -> Node3D:
	var local := get_tree().get_first_node_in_group(&"local_player") as Node3D
	if local != null and is_instance_valid(local):
		return local
	for node in get_tree().get_nodes_in_group(&"players"):
		if node is Node3D and is_instance_valid(node) and "is_local" in node and node.get("is_local") == true:
			return node as Node3D
	return null


func is_dead() -> bool:
	return _is_dead


func get_health() -> float:
	return health


func get_max_health() -> float:
	return max_health


## Where aim-assist/LOS shots aim on degen. Uses the collision capsule centre so
## the hit volume follows the scaled model instead of a fixed metre offset.
func get_los_center() -> Vector3:
	if _collision_shape != null and is_instance_valid(_collision_shape):
		return _collision_shape.global_position
	return global_position + Vector3.UP


## Marks degen as a non-player LOS target so killing it does not count as a kill.
func is_degen() -> bool:
	return true


func _play_hit_confetti() -> void:
	if _hit_confetti == null or not is_instance_valid(_hit_confetti):
		return
	_hit_confetti.emitting = false
	_hit_confetti.restart()
	_hit_confetti.emitting = true


func _init_collision_shapes() -> void:
	_collision_shapes.clear()
	_collision_shape_defaults.clear()
	_collision_crouched = false
	for shape_node in [_collision_shape, _area_collision_shape]:
		if shape_node == null or not is_instance_valid(shape_node):
			continue
		if shape_node.shape == null:
			continue
		# Duplicate so runtime resizing does not mutate a shared resource.
		shape_node.shape = shape_node.shape.duplicate()
		var entry := {
			"node": shape_node,
			"position": shape_node.position,
			"shape": shape_node.shape,
		}
		var shape: Shape3D = shape_node.shape
		if shape is CapsuleShape3D:
			var capsule := shape as CapsuleShape3D
			entry["type"] = "capsule"
			entry["height"] = capsule.height
			entry["radius"] = capsule.radius
		elif shape is SphereShape3D:
			var sphere := shape as SphereShape3D
			entry["type"] = "sphere"
			entry["radius"] = sphere.radius
		elif shape is BoxShape3D:
			var box := shape as BoxShape3D
			entry["type"] = "box"
			entry["size"] = box.size
		else:
			entry["type"] = "unknown"
		_collision_shapes.append(shape_node)
		_collision_shape_defaults.append(entry)


func _apply_collision_crouch(active: bool) -> void:
	if active == _collision_crouched:
		return
	_collision_crouched = active
	for entry in _collision_shape_defaults:
		var shape_node := entry.get("node") as CollisionShape3D
		if shape_node == null or not is_instance_valid(shape_node):
			continue
		var shape: Shape3D = shape_node.shape
		if shape == null:
			continue
		var base_pos: Vector3 = entry.get("position", shape_node.position)
		var shape_type := String(entry.get("type", "unknown"))
		if not active:
			shape_node.position = base_pos
			if shape_type == "capsule" and shape is CapsuleShape3D:
				var capsule := shape as CapsuleShape3D
				capsule.height = float(entry.get("height", capsule.height))
				capsule.radius = float(entry.get("radius", capsule.radius))
			elif shape_type == "sphere" and shape is SphereShape3D:
				var sphere := shape as SphereShape3D
				sphere.radius = float(entry.get("radius", sphere.radius))
			elif shape_type == "box" and shape is BoxShape3D:
				var box := shape as BoxShape3D
				box.size = entry.get("size", box.size)
			continue

		# Halve the shape and shift it down so the bottom stays planted.
		if shape_type == "capsule" and shape is CapsuleShape3D:
			var capsule := shape as CapsuleShape3D
			var height := float(entry.get("height", capsule.height))
			var radius := float(entry.get("radius", capsule.radius))
			capsule.height = height * 0.5
			capsule.radius = radius * 0.5
			shape_node.position = base_pos - Vector3(0.0, height * 0.25 + radius * 0.5, 0.0)
		elif shape_type == "sphere" and shape is SphereShape3D:
			var sphere := shape as SphereShape3D
			var radius := float(entry.get("radius", sphere.radius))
			sphere.radius = radius * 0.5
			shape_node.position = base_pos - Vector3(0.0, radius * 0.5, 0.0)
		elif shape_type == "box" and shape is BoxShape3D:
			var box := shape as BoxShape3D
			var size: Vector3 = entry.get("size", box.size)
			box.size = size * 0.5
			shape_node.position = base_pos - Vector3(0.0, size.y * 0.25, 0.0)


func _lift_above_collision_bottom() -> void:
	if _collision_shape == null or _collision_shape.shape == null:
		return
	var capsule := _collision_shape.shape as CapsuleShape3D
	if capsule == null:
		return
	var scale_y := global_transform.basis.get_scale().y
	var bottom := (_collision_shape.position.y - capsule.height * 0.5) * scale_y
	if bottom < 0.0:
		global_position.y -= bottom


# --- RIDING -----------------------------------------------------------------
## Marker the rider is parked on while on degen's back.
func get_ride_marker() -> Marker3D:
	return get_node_or_null(ride_marker_path) as Marker3D


## True while somebody is riding degen.
func has_rider() -> bool:
	return rider != null and is_instance_valid(rider)


## Degen uses the CHOG button for mount/dismount, not the Action button.
func is_chog_ride() -> bool:
	return true


## True when this player may climb on.
func can_ride(player: Node3D) -> bool:
	if _is_dead or has_rider() or player == null or not is_instance_valid(player):
		return false
	return player.global_position.distance_to(global_position) <= ride_radius


## Park the player on the ride marker and hand them over to degen.
func ride(player: Node3D) -> bool:
	if not can_ride(player):
		return false
	if player.has_method("enter_vehicle"):
		player.call("enter_vehicle", self)
		if player.get("riding_vehicle") != self:
			return false
	rider = player
	_rider_original_scale = player.scale
	var s := maxf(ride_scale, 0.01)
	player.scale = Vector3.ONE * s
	_stop_slide()
	velocity.x = 0.0
	velocity.z = 0.0
	_snap_rider()
	return true


## Put the rider back beside degen and hand control back to them.
func exit_ride(jump_off: bool = false) -> void:
	if not has_rider():
		return
	if _is_climbing:
		end_climb(_climb_surface, false)
	var player := rider
	rider = null
	_stop_slide()
	velocity.x = 0.0
	velocity.z = 0.0
	if player == null or not is_instance_valid(player):
		return
	player.scale = _rider_original_scale
	player.global_position = get_exit_position()
	if player.has_method("exit_vehicle"):
		player.call("exit_vehicle")
	if jump_off:
		_jump_player_off(player)


## Where the player sits while riding, in world space.
func get_ride_position() -> Vector3:
	var marker := get_ride_marker()
	var base := global_position
	if marker != null and is_instance_valid(marker):
		base = marker.global_position
	return base + _rotate_world_offset(ride_rider_offset)


## Camera pivot used by player.gd while riding. Keep this on the body instead
## of the animated hip marker so the view does not bob with the run clip.
func get_ride_camera_target() -> Vector3:
	return global_position + Vector3.UP * ride_camera_height


## Camera distance used by player.gd while riding. Degen sits closer than the van.
func get_ride_camera_distance() -> float:
	return maxf(ride_camera_distance, 0.1)


## Where the player is placed when they get off.
func get_exit_position() -> Vector3:
	return global_position + _rotate_world_offset(exit_offset)


func _rotate_world_offset(offset: Vector3) -> Vector3:
	var basis := global_transform.basis
	var x := basis.x.normalized()
	var y := basis.y.normalized()
	var z := basis.z.normalized()
	return x * offset.x + y * offset.y + z * offset.z


func _snap_rider() -> void:
	if not has_rider():
		return
	var rider_node := rider as Node3D
	if rider_node == null:
		return
	var target_yaw := global_rotation.y + deg_to_rad(rider_yaw_offset_degrees)
	var basis := rider_node.global_transform.basis.rotated(
		Vector3.UP, angle_difference(rider_node.global_rotation.y, target_yaw)
	)
	rider_node.global_transform = Transform3D(basis, get_ride_position())


func _follow_rider(delta: float) -> void:
	if not has_rider():
		return
	var rider_node := rider as Node3D
	if rider_node == null:
		return
	var target_yaw := global_rotation.y + deg_to_rad(rider_yaw_offset_degrees)
	var weight := 1.0 - exp(-rider_face_speed * delta)
	var current_yaw := rider_node.global_rotation.y
	var delta_yaw := angle_difference(current_yaw, target_yaw) * weight
	var basis := rider_node.global_transform.basis.rotated(Vector3.UP, delta_yaw)
	rider_node.global_transform = Transform3D(basis, get_ride_position())


func _jump_player_off(player: Node3D) -> void:
	if player.has_method("request_jump"):
		player.call("request_jump")
	# request_jump() arms a buffered jump; that is what makes this work when the
	# player still counts as grounded. Clear the stale request so it does not
	# fire again when they land.
	player.set("_jump_requested", false)
	var body := player as CharacterBody3D
	if body != null:
		body.velocity.y = JUMP_VELOCITY
	player.set("velocity_y", JUMP_VELOCITY)


# --- CLIMBING ---------------------------------------------------------------
## Climbable surfaces call this when degen enters their trigger. Auto-climb
## when ridden or auto-following the player.
func offer_climb(surface: Node3D, normal: Vector3 = Vector3.ZERO) -> void:
	if surface == null or _is_climbing or (not has_rider() and not _is_following):
		return
	if _is_player_surface(surface):
		return
	if _climb_reattach_cooldown > 0.0:
		return
	begin_climb(surface, normal)


func clear_climb_offer(_surface: Node3D = null) -> void:
	# Auto-climb means there is no stored offer to clear.
	pass


func has_climb_offer() -> bool:
	return false


func begin_climb(surface: Node3D, normal: Vector3 = Vector3.ZERO) -> void:
	if (not has_rider() and not _is_following) or surface == null or _is_climbing:
		return
	if _is_player_surface(surface):
		return
	if _climb_reattach_cooldown > 0.0:
		return
	var resolved := _resolve_climb_normal(surface, normal)
	if resolved.length_squared() < 0.0001:
		return
	_is_climbing = true
	_climb_surface = surface
	_climb_normal = resolved
	velocity = Vector3.ZERO
	_stop_slide()
	_face_climb_wall()


func end_climb(surface: Node3D = null, jump_off: bool = false, vault: bool = false) -> void:
	if not _is_climbing:
		return
	if surface != null and surface != _climb_surface:
		return
	_is_climbing = false
	_climb_moving = false
	_climb_surface = null
	_climb_reattach_cooldown = CLIMB_REATTACH_COOLDOWN
	var normal := _climb_normal
	_climb_normal = Vector3.ZERO
	_set_upright_yaw(global_rotation.y)
	if jump_off:
		velocity = normal * CLIMB_JUMP_AWAY_SPEED
		velocity.y = JUMP_VELOCITY
		_climb_push_timer = CLIMB_PUSH_TIME
	elif vault:
		velocity.x = -normal.x * CLIMB_VAULT_SPEED
		velocity.z = -normal.z * CLIMB_VAULT_SPEED
		velocity.y = 0.0
		_climb_push_timer = CLIMB_PUSH_TIME
	else:
		velocity.y = 0.0


func _physics_process_climb(delta: float, input_dir: Vector2, jump_now: bool) -> void:
	if jump_now:
		end_climb(_climb_surface, true)
		return
	if _climb_surface == null or not is_instance_valid(_climb_surface):
		end_climb(null, false)
		return

	_climb_moving = input_dir.length_squared() > 0.01
	var normal := _climb_normal
	# Keep normal fresh so facing auto-corrects like the player does while climbing.
	if _climb_surface != null and is_instance_valid(_climb_surface):
		if _climb_surface.has_method("face_normal_for"):
			var probed: Vector3 = _climb_surface.call("face_normal_for", self)
			probed.y = 0.0
			if probed.length_squared() > 0.0001:
				normal = probed.normalized()
				_climb_normal = normal
		elif _climb_surface.get_node_or_null("ClimbActor") != null or _climb_surface is CharacterBody3D:
			var live := global_position - _climb_surface.global_position
			live.y = 0.0
			if live.length_squared() > 0.0001:
				normal = live.normalized()
				_climb_normal = normal
	if normal.length_squared() < 0.0001:
		end_climb(_climb_surface, false)
		return

	var right := Vector3.UP.cross(normal)
	if right.length_squared() < 0.0001:
		right = Vector3.RIGHT
	right = right.normalized()

	# Forward/back climbs up and down the face, strafe shuffles along it,
	# and constant stick speed hugs the wall.
	var horizontal := right * (input_dir.x * CLIMB_SPEED) - normal * CLIMB_STICK_SPEED
	velocity.x = horizontal.x
	velocity.z = horizontal.z
	velocity.y = input_dir.y * CLIMB_SPEED

	_apply_collision_crouch(false)
	move_and_slide()
	_face_climb_wall()


func _is_player_surface(surface: Node3D) -> bool:
	if surface == null:
		return false
	if surface == self:
		return false
	if surface.has_method("is_remote_player"):
		return true
	# Local/remote player.gd entities have enter_vehicle and a player_id; degen does not.
	if surface.has_method("enter_vehicle") and str(surface.get("player_id")) != "":
		return true
	if surface.is_in_group("players") or surface.is_in_group("remote_players"):
		return true
	# Lobby bots/characters use a ClimbableActor child named "ClimbActor".
	if surface.get_node_or_null("ClimbActor") != null:
		return true
	for child in surface.get_children():
		if child.has_method("set_climb_enabled") and child.has_method("_try_attach"):
			return true
	return false


func _resolve_climb_normal(surface: Node3D, normal: Vector3) -> Vector3:
	normal.y = 0.0
	if normal.length_squared() > 0.0001:
		return normal.normalized()
	if surface.has_method("face_normal_for"):
		var probed: Vector3 = surface.call("face_normal_for", self)
		probed.y = 0.0
		if probed.length_squared() > 0.0001:
			return probed.normalized()
	var fallback := global_position - surface.global_position
	fallback.y = 0.0
	if fallback.length_squared() > 0.0001:
		return fallback.normalized()
	return Vector3.ZERO


func _face_climb_wall() -> void:
	if _climb_normal.length_squared() < 0.0001:
		return
	# Match player.gd: snap facing to the wall with the climb clip offset.
	var target_yaw := atan2(-_climb_normal.x, -_climb_normal.z) + CLIMB_MESH_YAW_OFFSET
	var delta_yaw := angle_difference(global_rotation.y, target_yaw)
	var basis := global_transform.basis.rotated(Vector3.UP, delta_yaw)
	global_transform = Transform3D(basis, global_position)


func _update_follow_target() -> void:
	if not follow_enabled or has_rider():
		_follow_target = null
		_is_following = false
		return
	if _follow_target != null and is_instance_valid(_follow_target) and _follow_target.get("is_local") == true:
		return
	_follow_target = null
	var local := get_tree().get_first_node_in_group(&"local_player") as Node3D
	if local != null and is_instance_valid(local):
		_follow_target = local
		return
	for node in get_tree().get_nodes_in_group(&"players"):
		if node is Node3D and is_instance_valid(node) and node.get("is_local") == true:
			_follow_target = node as Node3D
			return
	for node in get_tree().get_nodes_in_group(&"player"):
		if node is Node3D and is_instance_valid(node) and node.get("is_local") == true:
			_follow_target = node as Node3D
			return


func _read_move_input() -> Vector2:
	var input_dir := Vector2.ZERO
	input_dir.y += Input.get_action_strength("move_forward")
	input_dir.y -= Input.get_action_strength("move_back")
	input_dir.x -= Input.get_action_strength("move_left")
	input_dir.x += Input.get_action_strength("move_right")

	var lx := Input.get_joy_axis(gamepad_index, JOY_AXIS_LEFT_X)
	var ly := Input.get_joy_axis(gamepad_index, JOY_AXIS_LEFT_Y)
	if absf(lx) > DEADZONE:
		input_dir.x += lx
	if absf(ly) > DEADZONE:
		input_dir.y -= ly

	var strength := minf(input_dir.length(), 1.0)
	if strength > 0.0:
		input_dir = input_dir.normalized() * strength
	return input_dir


func _move_direction_from_input(input_dir: Vector2) -> Vector3:
	if input_dir.length_squared() < 0.0001:
		return Vector3.ZERO

	var move_basis := Basis(Vector3.UP, _camera_yaw())
	var forward := -move_basis.z
	var right := move_basis.x
	forward.y = 0.0
	right.y = 0.0
	forward = forward.normalized()
	right = right.normalized()

	var direction := forward * input_dir.y + right * input_dir.x
	if direction.length_squared() > 1.0:
		direction = direction.normalized()
	return direction


func _camera_yaw() -> float:
	if not use_player_camera:
		return 0.0

	var player := get_tree().get_first_node_in_group("local_player")
	if player == null:
		return 0.0

	# player.gd uses Basis(Vector3.UP, cam_rot_y), so mirror that directly.
	var value = player.get("cam_rot_y")
	if typeof(value) == TYPE_FLOAT:
		return float(value)

	var camera := player.get("camera") as Camera3D
	if camera != null:
		var forward := -camera.global_transform.basis.z
		forward.y = 0.0
		if forward.length_squared() > 0.0001:
			return atan2(-forward.x, -forward.z)
	return 0.0


func _start_slide(direction: Vector3) -> void:
	_is_crouching = false
	_is_sliding = true
	_slide_timer = SLIDE_DURATION
	_slide_direction = direction.normalized()


func _stop_slide() -> void:
	_is_crouching = false
	_is_sliding = false
	_slide_timer = 0.0
	_slide_direction = Vector3.ZERO


func _set_upright_yaw(yaw: float) -> void:
	var s := global_transform.basis.get_scale()
	global_transform.basis = Basis(Vector3.UP, yaw).scaled(s)


func _face_movement(delta: float, move_direction: Vector3) -> void:
	if _is_climbing:
		return
	var direction := move_direction
	if _is_sliding:
		direction = _slide_direction
	if direction.length_squared() < 0.0001:
		direction = Vector3(velocity.x, 0.0, velocity.z)
	if direction.length_squared() < 0.0001:
		return

	var target_yaw := atan2(direction.x, direction.z) + deg_to_rad(face_yaw_offset_degrees)
	var weight := 1.0 - exp(-face_speed * delta)
	var current_yaw := global_rotation.y
	var delta_yaw := angle_difference(current_yaw, target_yaw) * weight
	# Keep degen upright (yaw only) while preserving scene scale.
	_set_upright_yaw(current_yaw + delta_yaw)


func _update_animation() -> void:
	if _docked_in_seat:
		var anim := crouch_animation if _anim_player.has_animation(crouch_animation) else idle_animation
		_play_animation(_resolve_animation(anim))
		_anim_player.speed_scale = 1.0
		return
	if _is_climbing:
		var anim := climb_animation if _anim_player.has_animation(climb_animation) else idle_animation
		_play_animation(_resolve_animation(anim))
		_anim_player.speed_scale = 1.0 if _climb_moving else 0.0
		return
	var horizontal_speed := Vector2(velocity.x, velocity.z).length()
	var desired := idle_animation

	if _is_crouching:
		desired = crouch_animation
	elif _is_sliding:
		desired = slide_animation
	elif not is_on_floor():
		desired = jump_animation
	elif horizontal_speed > 0.1:
		desired = run_animation

	_play_animation(_resolve_animation(desired))

	if _current_anim == run_animation:
		var reference := maxf(run_animation_reference_speed, 0.01)
		_anim_player.speed_scale = clampf(horizontal_speed / reference, 0.5, max_run_animation_speed_scale)
	else:
		_anim_player.speed_scale = 1.0


func _resolve_animation(anim_name: StringName) -> StringName:
	if _anim_player.has_animation(anim_name):
		return anim_name
	if anim_name != &"" and not _warned_missing.has(anim_name):
		_warned_missing[anim_name] = true
		push_warning("Degen controller: missing animation '%s'" % anim_name)
	if _anim_player.has_animation(idle_animation):
		return idle_animation
	return &""


func _play_animation(anim_name: StringName) -> void:
	if anim_name == &"" or anim_name == _current_anim:
		return
	if not _anim_player.has_animation(anim_name):
		return
	_current_anim = anim_name
	_anim_player.play(anim_name, 0.12)
