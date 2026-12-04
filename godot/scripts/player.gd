extends CharacterBody3D


# -- CONSTANTS ---
const FX3D_SCRIPT: GDScript = preload("res://scripts/fx/fx3d.gd")
const FX3D_SCENE: PackedScene = preload("res://scenes/fx3d.tscn")
const GRAVITY: float = 18
const JUMP_VELOCITY: float = 6
const SPEED: float = 5.00
const DEADZONE: float = 0.12
const PICKUP_REQUEST_COOLDOWN_MS: int = 150
## How close the chicken must be before a pickup_request is even sent.
## Mirrors the server's PICKUP_RADIUS so every press we send is one the server
## will honour (its old 1.1 radius silently rejected grabs the client signalled
## as available from its 2.0 grab area — the "can't pick the chicken" feel).
## The server still validates distances authority-side.
const ITEM_PICKUP_RADIUS: float = 2.2
const LOCAL_PICKUP_RADIUS: float = 2.5
const LOCAL_PICKUP_THROW_STRENGTH: float = 4.0
const POS_SCALE: float = 100.0
const ROT_SCALE: float = 1000.0
const DEFAULT_MAX_JUMP_HEIGHT: float = (JUMP_VELOCITY * JUMP_VELOCITY) / (2.0 * GRAVITY)
const SLIDE_DURATION: float = 0.8
const FOOTSTEP_INTERVAL: float = 0.38
const SLIDE_SPEED_MULTIPLIER: float = 1.7
const JUMP_BUFFER_TIME: float = 0.12
const COYOTE_TIME: float = 0.10
const DOUBLE_JUMP_MIN_MULTIPLIER: float = 0.3

# --- POWER-UP EFFECTS ---
## SPEED_BURST (RUSH): multiply run speed for a few seconds when used.
const SPEED_BURST_MULT: float = 2.0
const SPEED_BURST_DURATION: float = 8.0
## PUMP: holding the Action button while its prompt is the idle PUMP (nothing to
## grab or use) pushes the pace - double speed, paid for with the same stamina
## drain as carrying an item. The range check is throttled because it queries
## physics.
const PUMP_SPEED_MULT: float = 2.0
const PUMP_PICKABLE_POLL: float = 0.1
## MEGA_LEAP (LEAP): super jumps at this multiple of the normal jump force for
## MEGA_LEAP_DURATION seconds.
const MEGA_LEAP_MULT: float = 4.0
const MEGA_LEAP_DURATION: float = 8.0
## TWIN: spawns a decoy clone that mirrors the player's movement for
## TWIN_DURATION seconds. Client-side and visual-only, like the other power-ups.
const TWIN_DURATION: float = 8.0
## The decoy stands beside the player at a random distance in this range
## (metres), so it reads as a separate body rather than a copy glued on.
const TWIN_DECOY_DISTANCE_MIN: float = 1.2
const TWIN_DECOY_DISTANCE_MAX: float = 1.8
## How far the decoy may drift forward/back from straight to the side (degrees).
const TWIN_BEARING_JITTER_DEG: float = 30.0
## Fallback scene for the decoy when the local player's own scene path is unknown.
const TWIN_SKIN_SCENE_PATH: String = "res://scenes/skin.tscn"
## Lightweight visual-only node the decoy's character parts are re-parented onto.
const REMOTE_PLAYER_SCRIPT := preload("res://scripts/player/RemotePlayer.gd")
## SMOKE_GRENADE (SMOG): for SMOKE_DURATION seconds, pressing Action drops a
## stationary smoke cloud at the player's feet. Each cloud then lives for its own
## SMOKE_CLOUD_LIFETIME. Purely visual and client-side for now, like the others.
const SMOKE_DURATION: float = 8.0
## Half-width of a dropped cloud in metres (~8x the player's size across).
const SMOKE_CLOUD_RADIUS: float = 7.0
## Minimum seconds between drops while the SMOG window is running.
const SMOKE_DROP_COOLDOWN: float = 0.6
## The standalone cloud prefab. Kept for the warm-up path only; real drops go
## through FX3D, which owns the per-world instance cap.
## Spawned under the scene root (not the player) so it stays put, and so
## multiplayer can replicate it by position + seed.
const SMOKE_CLOUD_SCENE := preload("res://scenes/smoke_cloud.tscn")
## Shared empty result from get_active_power_up(), so the idle case allocates nothing.
const NO_ACTIVE_POWER_UP := {}
## powerup.gdshader: an animated, additive glow drawn around the player for the
## whole power-up usage window. It is a billboarded quad that wraps the character
## (see _ensure_aura_node), so it reads as an aura surrounding the player instead
## of an outline hugging its silhouette.
const POWERUP_SHADER := preload("res://assets/shaders/powerup.gdshader")
## Tint and strength pushed into the aura material; both are also tunable in
## powerup.gdshader itself.
const POWERUP_TINT := Color(1.0, 1.0, 1.0, 1.0)
const POWERUP_AURA_PROGRESS: float = 1.0
## World-space size (metres) of the aura quad. The character is ~1m tall, so this
## leaves a visible band of glow all the way around it.
const POWERUP_AURA_SIZE := Vector2(2.0, 2.0)
## Local height the aura is centred on - the player's mid-body (the capsule sits
## at y 0.2, spanning roughly -0.3..0.7).
const POWERUP_AURA_HEIGHT: float = 0.25
## Hand slot in skin.tscn (bone: mixamorig_LeftHand). Holds a copy of every
## weapon mesh; it only shows while a swing/shot is being played.
const WEAPON_HAND_ATTACH_PATH: String = "Skeleton3D/BoneAttachment3D"
## Back slot in skin.tscn (bone: mixamorig_Spine1). Holds the same weapon meshes
## and is where a carried weapon rides the rest of the time.
const WEAPON_BACK_ATTACH_PATH: String = "Skeleton3D/BackBoneAttachment3D"
## Muzzle of the drawn weapon: where bullets, smoke and the flash leave from, and
## the only thing that decides where a shot goes. It hangs off the Skeleton3D root,
## not a bone, so the shoot animation cannot swing the aim. Falls back to the hand
## slot, then to the chest, when a rig has no marker.
const WEAPON_MUZZLE_PATH: String = "Skeleton3D/Marker3D"
## Projectile spawned on every "shoot" action (see _fire_bullet).
const BULLET_SCENE_PATH: String = "res://scenes/props/bullet.tscn"
## Pooled muzzle flash: built once on the first shot, then only restarted, so the
## fire path never allocates nodes and never touches a light.
const MUZZLE_FLASH_SCENE_PATH: String = "res://scenes/fx/muzzle_flash.tscn"

@export_group("Weapon Aim")
## Debug: draws the exact line the next bullet will take, from the muzzle. The
## muzzle marker decides the direction, so this is how it is checked by eye.
@export var show_shot_line: bool = false
## Length of that debug line, in metres.
@export var shot_line_length: float = 12.0
@export_group("")

# --- STORM DAMAGE ---
@export var storm_center: Vector2 = Vector2(0, 0)
@export var storm_radius: float = 10.0
@export var storm_damage_per_second: float = 10.0
var _storm_damage: StormDamageComponent = null
var _storm_eye: Node = null

# --- MOMENTUM CONSTANTS ---
const ACCELERATION: float = 25.0  # How fast you reach max speed (Ground)
const FRICTION: float = 22.0      # How fast you stop (Ground)
const AIR_RESISTANCE: float = 6.0 # (Now bypassed for instant air movement)

# --- SQUASH & STRETCH ---
const SQUASH_SCALE: float = 0.5
const STRETCH_SCALE: float = 1.5
const SQUASH_STRETCH_SPEED: float = 12.0

# --- RUN BOUNCE ---
const RUN_BOUNCE_HEIGHT: float = 0.12
const RUN_BOUNCE_SPEED: float = 18.0
const RUN_BOUNCE_SQUASH: float = 0.08
const RUN_BOUNCE_WOBBLE: float = 0.06

const AUTO_ORBIT_DEADZONE: float = 0.25
const AUTO_ORBIT_SHARPNESS_RAD: float = 1.57080  # deg_to_rad(90.0)
const RETREAT_ZOOM_SMOOTHNESS: float = 4.0

# --- STAMINA ---
# The pool, drain/regen rates and the empty throttle live in StaminaComponent
# (scripts/player/components/stamina_component.gd), attached in _ready.

# --- HEALTH ---
const MAX_HEALTH: float = HealthComponent.MAX
const HEALTH_REGEN_DELAY: float = HealthComponent.REGEN_DELAY
const HEALTH_REGEN_RATE: float = HealthComponent.REGEN_RATE
const RESPAWN_DELAY: float = 2.0

const LANDING_BOB_DURATION: float = 0.14
## How fast the landing FOV punch decays back to the base FOV (higher = shorter flash).
const LANDING_FOV_DECAY: float = 14.0

# --- CLIMBING (attachable surfaces: scripts/environment/ClimbableSurface.gd) ---
## Up/down and sideways speed while attached to a surface (m/s).
const CLIMB_SPEED: float = 2.6
## How hard the capsule hugs the face while climbing, so move_and_slide keeps it
## in contact with the surface instead of drifting off it (m/s toward the wall).
const CLIMB_STICK_SPEED: float = 1.2
## Horizontal push away from the face when jumping off a surface (m/s).
const CLIMB_JUMP_AWAY_SPEED: float = 4.5
## Horizontal push toward the face when a climb ends without a jump, so topping
## out on a ledge steps onto it instead of dropping straight back down the face.
const CLIMB_VAULT_SPEED: float = 3.0
## How long the launch vector (jump-off / vault) owns horizontal velocity before
## normal air control starts following input again.
const CLIMB_PUSH_TIME: float = 0.18
## Re-grab delay after letting go, so jumping off does not re-attach instantly
## while the player is still standing inside the trigger volume.
const CLIMB_REATTACH_COOLDOWN: float = 0.5
## Yaw offset (rad) added to the mesh while climbing. The climb clip swings the
## body the opposite way round from the run/idle clips, so the whole model needs
## half a turn to keep the chest and hands on the wall.
const CLIMB_MESH_YAW_OFFSET: float = PI

## Hips track of the weapon-action layer. Pulled out of the upper-body filter
## while climbing: see _set_action_hips_filter.
const ACTION_HIPS_FILTER_PATH := "Skeleton3D:mixamorig_Hips"

const ANIM_NAME_TO_ID: Dictionary = {
	"idle": 0,
	"running": 1,
	"runningjump": 2,
	"falling": 3,
	"runningslide": 4,
	"climb": 5
}

## Weapon action kinds sent in update_state (`act`). The server forwards them to
## every other client, which replays the clip + muzzle flash from the matching
## seq. 0 = no action.
const ACTION_KIND_SHOOT: int = 1
const ACTION_KIND_HOOK: int = 2

# --- CHOG ROOM / BUTTON ---
## Keep in sync with the backend CHOG room id. The CHOG gameplay feature was
## removed; the room and activation button remain, and the button is repurposed.
const CHOG_ROOM_ID: String = "match-chog-world-order"

# --- INPUT VARIABLES ---
var gamepad_index: int = 0

var _dev_cheat_unlocked: bool = false
var _dev_cheat_buffer: String = ""
var _dev_cheat_last_time: int = 0


## Health fraction (of MAX_HEALTH) at or below which the near-death fall animation
## plays once, right before the health bar empties.
const HEALTH_CRITICAL_FRACTION: float = HealthComponent.CRITICAL_FRACTION
## Fallback length of the near-death fall animation, if the clip cannot be read.
const CRITICAL_FALL_FALLBACK: float = 2.5

# --- PICKUP VARIABLES ---
var held_object: RigidBody3D = null
@export var hold_distance: float = 0.25
@export var hold_height: float = 1.5
var last_pickup_request_ms: int = 0
## Action button caption when a rideable vehicle is close by.
const RIDE_CAPTION := "RIDE"
## Action button caption while the player is on board.
const RIDE_EXIT_CAPTION := "EXIT"
## The vehicle the local player is riding (the van). Null while on foot.
var riding_vehicle: Node3D = null
## Collision layers/mask saved while riding, so they can be restored on exit.
var _ride_saved_layer: int = 0
var _ride_saved_mask: int = 0
## Cached rideable vehicles (group "rideable"), rebuilt when the tree changes.
var _rideables: Array[Node3D] = []
var _rideables_dirty: bool = true
var held_local_pickup: RigidBody3D = null ## hand/objective (chicken)
var held_powerup_pickup: RigidBody3D = null
## The power-up granted by the currently carried pickup (LocalPickup.PowerUpMode).
var held_power_up_mode: int = LocalPickup.PowerUpMode.NONE
## Timed power-up that is currently running (LocalPickup.PowerUpMode), or NONE.
## Only one runs at a time; using another replaces it.
var _active_power_up_mode: int = LocalPickup.PowerUpMode.NONE
## Seconds left on the running timed power-up.
var _active_power_up_remaining: float = 0.0
## Server-authoritative slow remaining (ms), set from network snapshot.
var _server_slow_remaining_ms: float = 0.0
## Total duration of the running timed power-up, for the HUD's progress ring.
var _active_power_up_duration: float = 0.0
## Inventory slots (2x2 HUD): 0=ranged, 1=melee, 2=chicken/hand, 3=powerup.
enum InventorySlot { RANGED = 0, MELEE = 1, HAND = 2, POWERUP = 3 }
var selected_inventory_slot: int = InventorySlot.HAND

## Ranged weapon slot (AK47/GLOCK/RPG).
var held_ranged_weapon_kind: int = LocalPickup2.WeaponKind.NONE
var held_ranged_weapon_uses: int = 0
var held_ranged_weapon_max_uses: int = 0
var _held_ranged_weapon_pickup: RigidBody3D = null

## Melee weapon slot (SWORD/KNIFE).
var held_melee_weapon_kind: int = LocalPickup2.WeaponKind.NONE
var held_melee_weapon_uses: int = 0
var held_melee_weapon_max_uses: int = 0
var _held_melee_weapon_pickup: RigidBody3D = null

## Backward-compatible aliases for code paths still using the old single-weapon model.
## These reflect the currently selected weapon slot (ranged or melee), or NONE.
var held_weapon_kind: int:
	get:
		return _get_active_weapon_kind()
	set(value):
		_set_active_weapon_kind(value)
var held_weapon_uses: int:
	get:
		return _get_active_weapon_uses()
	set(value):
		_set_active_weapon_uses(value)
var held_weapon_max_uses: int:
	get:
		return _get_active_weapon_max_uses()
	set(value):
		_set_active_weapon_max_uses(value)
var _held_weapon_pickup: RigidBody3D:
	get:
		return _get_active_weapon_pickup()
	set(value):
		_set_active_weapon_pickup(value)
## True while a hook/shoot clip owns the pose. `_handle_animations` stands down
## for its length, otherwise the next frame travels straight back to idle/running
## and the clip is never seen.
var _weapon_action_active: bool = false
## Bumped on every action start. The await in _play_weapon_action only puts the
## weapon away if it is still the newest action: a shot fired during the previous
## clip restarts it, and the older timer must not cancel the newer shot.
var _weapon_action_generation: int = 0
## Monotonic action counter + kind sent in update_state. A remote copy replays the
## clip once per new counter value; the value itself is meaningless otherwise.
var _weapon_action_seq: int = 0
var _weapon_action_kind: int = 0
## Swing queued by the input frame, resolved on the next physics tick because the
## physics space cannot be queried from _process.
var _pending_melee: Dictionary = {}
# --- GAMEPLAY CALLOUTS (HUD TextFX2) ---
var _kill_streak_count: int = 0
var _kill_streak_timer: float = 0.0
const KILL_STREAK_WINDOW: float = 4.0
## One-shot diagnostic: the first shot of a session prints its numbers, so a rig
## with a backwards gun can be told apart from a broken aim in the Output panel.
var _shot_reported: bool = false
## Debug shot line, built on demand and kept as one mesh.
var _aim_line: MeshInstance3D = null
var _aim_line_mesh: ImmediateMesh = null
## A shot clip is only 0.2 s, so the recoil snapped straight back to idle and read
## as a flicker. The final (aim) pose is held this much longer before the lock is
## released. The hook does not use it: its swing is already the whole point.
const SHOOT_END_HOLD: float = 0.16
## The hook clip is 2.4 s at 1x and its long wind-up reads as "the swing never
## starts". Godot 4's Animation resource has no speed property, so the hook state
## is retimed with AnimationNodeAnimation's custom timeline (see _setup_anim_tree)
## and the pose lock uses this same length.
const HOOK_PLAYBACK_SECONDS: float = 1.3
## Shared powerup.gdshader material, built once (in _ready, with a lazy fallback)
## and handed to the aura quad.
var _powerup_material: ShaderMaterial = null
## The billboarded quad the aura is drawn on. Built once, then shown/hidden and
## re-aimed at the camera while an effect runs, so a later power-up never
## reconstructs anything.
var _powerup_aura: MeshInstance3D = null
## True while the aura quad is showing.
var _powerup_visual_active: bool = false
## Camera the aura billboards towards, cached so the per-frame aim never has to
## ask the viewport for it again.
var _powerup_camera: Camera3D = null
## Last (quad position, camera position) the aura was aimed with. Standing still
## changes neither, so those frames skip the billboard write altogether.
var _powerup_aim_from := Vector3.ZERO
var _powerup_aim_at := Vector3.ZERO
var _powerup_aim_valid: bool = false
## One-shot per process: the aura shader has had a real drawn frame to compile.
static var _powerup_prewarmed: bool = false
## Set when MEGA_LEAP (LEAP) is used; consumed in the next physics step to launch.
var _mega_leap_pending: bool = false
## The TWIN decoy clone while the effect is running, or null.
var _twin_decoy: Node3D = null
## The decoy's Skeleton3D, mirrored directly (the root must not carry the
## skeleton's scale again, or the clone shrinks to a fraction of the size).
var _twin_decoy_mesh: Node3D = null
## The decoy's random per-spawn world-space offset, frozen at spawn so the clone
## keeps its distance and never swings around the player when they turn. Its
## rotation still tracks the player each step, spinning about its own axis.
var _twin_world_offset: Vector3 = Vector3.ZERO
## Seconds until the next SMOG cloud may be dropped.
var _smoke_drop_cooldown: float = 0.0
## Set once the SMOG effect's sprite + shader have been warmed up, so respawns and
## later matches in the same process don't pay to build them again.
static var _smoke_prewarmed: bool = false
## Cached once; avoids a tree search every pickup/drop.
var _cached_buttons_hud: Node = null
## HUD "bullets" label (hud.tscn Node3/CanvasLayer/bullets), cached on first use.
var _cached_bullets_label: Label = null
## Near-death fall: while true, the run/idle animation states stay suppressed and
## the "fall" animation plays once after health drops to the critical threshold.
var _is_dying_fall: bool = false
## Seconds left on the near-death fall; the run/idle states resume at zero.
var _critical_fall_timer: float = 0.0

# --- CAMERA & ZOOM SETTINGS ---
@export var camera_distance: float = 2.0
@export var camera_screen_offset: Vector2 = Vector2(0.0,0.25) # x: -1 (left) to 1 (right), y: -1 (bottom) to 1 (top)
@export var camera_smoothness: float = 18.0
@export var follow_sharpness: float = 24.0 # how hard the camera locks on (steady-state lag = speed / value)
@export var follow_sharpness_retreat: float = 34.0 # tighter lock while strafing/backpedaling
@export var auto_orbit_speed: float = 1.1
@export var auto_orbit_threshold_deg: float = 40.0 # deadzone before the camera chases the move direction
@export var min_pitch: float = deg_to_rad(0.0)
@export var max_pitch: float = deg_to_rad(60.0)
@export var min_zoom: float = 1.8
@export var max_zoom: float = 2.2
@export var move_zoom_out: float = 0.5 # subtle pull-back while running left/right/back (costly: shows more geometry)
@export var max_zoom_ceiling: float = 6.5 # absolute hard cap for the move_zoom_out boost
@export var altitude_zoom_factor: float = 0.0
@export var bus_zoom: float = 3.0
@export var bus_camera_look_target: Vector2 = Vector2(0.0, 0.0) # xz point the camera self-adjusts toward while riding the bus
@export var bus_camera_recenter_speed: float = 1.4 # higher = pulls back to the look target faster, 0 = disabled
@export var bus_camera_height_offset: float = 0.5 # lifts the camera while riding the bus
## Orbit pivot on the vehicle while riding it, in the vehicle's own local
## space. The van's origin sits on the ground, so this is the point the camera
## swings around.
@export var ride_camera_pivot: Vector3 = Vector3(0.0, 2.3, 0.0)
## Orbit distance while riding a vehicle. The van is 4.3 m long, so the camera
## sits further back than the on-foot distance.
@export var ride_camera_distance: float = 6.0
## Lowest pitch allowed while riding. The camera sits further from the pivot
## than on foot, so the normal floor would sink it into the ground.
@export_range(0.0, 40.0, 0.5) var dive_ramp_low: float = 15.0 # below this altitude (y) the dive camera blend is fully off
@export_range(0.0, 200.0, 0.5) var dive_ramp_high: float = 55.0 # at/above this altitude (y) the dive camera blend is full while falling
@export_range(0.5, 20.0, 0.5) var dive_ramp_speed: float = 5.0 # how quickly the dive blend eases to its target (higher = snappier)
@export_range(0.0, 20.0, 0.5) var dive_fov_boost_max: float = 8.0 # extra FOV while diving at full speed
@export_range(5.0, 100.0, 1.0) var dive_fov_ref_speed: float = 35.0 # fall speed (m/s) that reaches the full dive FOV boost
@export_range(0.0, 15.0, 0.5) var landing_fov_kick_max: float = 6.0 # FOV flash on a hard landing
## How hard weapons move the camera (0 disables every kick and shake). Keep the
## option exposed: repeated shake is the first thing that makes a shooter
## unplayable for some players.
@export_range(0.0, 1.0, 0.05) var weapon_fx_intensity: float = 0.85
## Time scale for fired bullets. 1.0 is real speed; 0.05 is the slow-motion test
## mode that makes a shot lob out of the gun, arc down and land where you can walk
## up to it. Everything debug-only (long lifetime, bullets that linger on the floor,
## the [bullet] prints) switches itself on below 1.0.
@export_range(0.02, 1.0, 0.01) var bullet_speed_scale: float = 1.0
## Projectile drop. 1.0 is real gravity, 0.0 makes shots run dead straight. Real
## speed makes the drop invisible over normal range; it is what puts a debug shot on
## the floor where you can see it.
@export_range(0.0, 4.0, 0.1) var bullet_gravity_scale: float = 1.0
## Draws the aim-assist LOS cylinder for each shot (radius/range) so you can tune it.
@export var debug_los_cylinder: bool = false
@export var fov: float = 70.0
@export var touch_orbit_sensitivity: float = 0.032
@export var joystick_orbit_sensitivity: float = 0.003
@export var joystick_orbit_clamp: float = 40.0
@export var joystick_orbit_invert_x: bool = false
@export var joystick_orbit_invert_y: bool = false
@export var touch_edge_ignore_margin: float = 32.0 # Ignore touches that START within this many px of a screen edge
@export var swipe_down_threshold: float = 20.0
@export var swipe_up_threshold: float = 70.0
@export var swipe_x_tolerance: float = 80.0
@export var swipe_max_duration_ms: int = 450

# --- DEMO AGENT SETTINGS ---
@export var demo_agent: bool = false
@export var demo_move_speed: float = 3.2
@export var demo_orbit_radius: float = 3.5
@export var demo_orbit_speed: float = 1.1
@export var demo_jump_min_interval: float = 1.5
@export var demo_jump_max_interval: float = 4.5
@export var demo_wobble_amount: float = 0.6

# --- NODE REFERENCES ---
@onready var camera: Camera3D = _resolve_camera_node()

# [CHANGED] Replaced RayCast3D with Area3D
@onready var pickup_area: Area3D = $Area3D

@onready var name_label: Label3D = $Label3D
@onready var anim_player: AnimationPlayer = $animator
@onready var anim_tree: AnimationTree = $AnimationTree
@onready var mesh: Skeleton3D = $Skeleton3D

# --- STATE VARIABLES ---
var root: Node = null
var is_local: bool = false
var velocity_y: float = 0.0
var cam_rot_x: float = deg_to_rad(30)
var cam_rot_y: float = 0.0
var current_animation: String = "idle"
var anim_state_machine: AnimationNodeStateMachinePlayback = null
var _action_playback: AnimationNodeStateMachinePlayback = null
## Weapon-action one-shot layer, kept so its Hips track can be taken out of the
## upper-body filter while climbing (see _set_action_hips_filter).
var _action_oneshot: AnimationNodeOneShot = null
## Full-body emote one-shot layer. The dashboard preview fires this on a timer
## so the passive nad feels alive; gameplay can reuse it for an emote wheel.
var _emote_anim: AnimationNodeAnimation = null
var _emote_oneshot: AnimationNodeOneShot = null
var camera_distance_current: float = 0.0
var camera_distance_bias: float = 0.0
var camera_is_airborne: bool = false
var camera_is_moving: bool = false
var camera_retreat_axis: float = 0.0 # 1.0 when running left/right/back, 0.0 when running forward
var _camera_retreat_smooth: float = 0.0
var _camera_retreat_velocity: float = 0.0
var _zoom_cap_override: float = -1.0 # < 0 means "use the authored max_zoom"
var _effective_camera_distance: float = 0.0
@export var max_jump_height: float = DEFAULT_MAX_JUMP_HEIGHT
var _last_world_y: float = 0.0
var _airborne_start_y: float = 0.0
var _was_on_floor: bool = true
var _slide_timer: float = 0.0
var _footstep_timer: float = 0.0
var _fall_sound_player: AudioStreamPlayer3D = null
var _is_sliding: bool = false
var _slide_direction: Vector3 = Vector3.ZERO
var _air_horizontal_velocity: Vector3 = Vector3.ZERO
var _jump_requested: bool = false
var _last_recovery_ms: int = 0
var _jump_buffer_timer: float = 0.0
var _coyote_timer: float = 0.0
var _double_jump_available: bool = false
var _double_jump_used: bool = false
var _double_jump_air_time: float = 0.0

# --- CLIMB STATE (set by ClimbableSurface.gd, see the climb API near the bottom) ---
var _is_climbing: bool = false
var _climb_surface: Node3D = null
## Outward normal of the face being climbed: horizontal, pointing back at the player.
var _climb_normal: Vector3 = Vector3.ZERO
## Counts down while a jump-off / vault vector is in charge of horizontal velocity.
var _climb_push_timer: float = 0.0
var _climb_reattach_cooldown: float = 0.0
## Intentional climb: nearby climbable offered by ClimbableSurface/Actor; action button grabs it.
var _climb_offer_surface: Node3D = null
var _climb_offer_normal: Vector3 = Vector3.ZERO

var _stamina: StaminaComponent = null
## PUMP sprint: holding Action while the prompt is idle (PUMP) gives a short
## speed burst, paid for with carry-style stamina drain, until released.
var _pumping: bool = false
var _pump_held_last: bool = false
var _pump_pickable_in_range: bool = false
var _pump_poll_timer: float = 0.0
## Compatibility proxy: the HUD reads `player.get("stamina")`, and older code
## assigns to it. The real pool lives in the component.
var stamina: float:
	get:
		return _stamina.stamina if _stamina != null else 0.0
	set(value):
		if _stamina != null:
			_stamina.stamina = value

# --- HEALTH STATE ---
var _health: HealthComponent = null
## Compatibility proxy: HUD/older code read `health`, `get_health()`,
## `get_max_health()`; the real pool lives in the component.
var health: float:
	get:
		return _health.health if _health != null else 0.0
	set(value):
		if _health != null:
			_health.health = value
var _health_regen_timer: float:
	get:
		return _health.regen_timer if _health != null else 0.0
	set(value):
		if _health != null:
			_health.regen_timer = value
var _is_dead: bool = false
var _respawn_timer: float = 0.0
var _cached_health_bar: Node = null  # Cached once; avoid per-hit tree scans

var _prev_joy_a_pressed: bool = false
var _ground_jump_count: int = 0

# Performance optimization variables
var _camera_update_skip_frames: int = 0
var _camera_ray_exclude: Array[RID] = []
var _sin_cam_y: float = 0.0
var _cos_cam_y: float = 0.0
var _sin_cam_x: float = 0.0
var _cos_cam_x: float = 0.0
var _cached_viewport_size: Vector2 = Vector2.ZERO
var _slow_update_timer: float = 0.0
const SLOW_UPDATE_INTERVAL: float = 0.1 # 10 FPS for non-critical updates
var _landing_bob_timer: float = 0.0
var _landing_bob_strength: float = 0.0
## 0 on the ground, ramps to 1 while airborne and falling from altitude. Drives
## the dive camera blend (zoom, stiffness, FOV) so jumping off the bus eases in
## and out instead of switching at a hard height.
var _dive_level: float = 0.0
## Temporary FOV punch after a hard landing; decays back to zero over ~0.4s.
var _landing_fov_kick: float = 0.0
var _spawn_flash_done: bool = false
var _squash_stretch_y: float = 1.0
var _squash_stretch_velocity: float = 0.0
var _squash_stretch_target: float = 1.0
var _run_bounce_time: float = 0.0
var _was_airborne: bool = false
var _jump_peak_reached: bool = false
var _base_scale: Vector3
var _camera_distance_velocity: float = 0.0
var _camera_position_velocity: Vector3 = Vector3.ZERO
var _camera_fov_velocity: float = 0.0
var _mesh_yaw_velocity: float = 0.0
var _camera_collision_distance: float = 0.0
var _camera_collision_hold_timer: float = 0.0
var _camera_base_target_prev: Vector3 = Vector3.ZERO
var _camera_base_target_curr: Vector3 = Vector3.ZERO
var _camera_follow_target: Vector3 = Vector3.ZERO
var _camera_follow_velocity: Vector3 = Vector3.ZERO
var _camera_look_target: Vector3 = Vector3.ZERO
var _camera_look_target_velocity: Vector3 = Vector3.ZERO
var _demo_home_center: Vector3 = Vector3.ZERO
var _demo_orbit_angle: float = 0.0
var _demo_orbit_direction: float = 1.0
var _demo_jump_timer: float = 0.0
var _demo_wobble_phase: float = 0.0
var _demo_rng: RandomNumberGenerator = RandomNumberGenerator.new()
var _demo_last_safe_position: Vector3 = Vector3.ZERO
var _demo_offground_timer: float = 0.0

const DEMO_RECOVERY_FALL_DISTANCE: float = 8.0
const DEMO_RECOVERY_OFFGROUND_TIME: float = 1.25
const DEMO_RECOVERY_RAISE_OFFSET: float = 1.0

const CAMERA_COLLISION_MARGIN: float = 0.18
const CAMERA_COLLISION_HOLD_TIME: float = 0.08
const CAMERA_COLLISION_RECOVERY_SPEED: float = 10.0
const CAMERA_COLLISION_RADIUS: float = 0.25
const CAMERA_GROUND_CLEARANCE: float = 0.35
const CAMERA_GROUND_RAY_UP: float = 4.0
const CAMERA_GROUND_RAY_DOWN: float = 8.0
const SPRING_SETTLE_EPSILON: float = 0.0005
const SPRING_SETTLE_VELOCITY_EPSILON: float = 0.0005

var touch_joystick: Node = null
var network_tick_timer: float = 0.0
var network_heartbeat_timer: float = 0.0
const NETWORK_TICK_ACTIVE: float = 0.05 # 20 Hz while moving (matches server BROADCAST_RATE)
const NETWORK_TICK_IDLE: float = 0.33
const NETWORK_HEARTBEAT: float = 1.0
var player_id: String = "" :
	set(new_id):
		player_id = new_id
		_refresh_name_label()

var display_name: String = "" :
	set(new_name):
		display_name = new_name.strip_edges()
		_refresh_name_label()

var active_touches: int = 0
var touch_orbit_pending: Vector2 = Vector2.ZERO
var joystick_orbit_pending: Vector2 = Vector2.ZERO
var _touch_slide_start_pos: Vector2 = Vector2.ZERO
var _touch_slide_start_time_ms: int = 0
var _touch_slide_start_cam_rot_x: float = 0.0
var _edge_ignored_touch_indices: Dictionary = {} # Finger indices whose press landed in the edge dead zone
var _touch_slide_start_cam_rot_y: float = 0.0
var _slide_requested: bool = false
var _slide_camera_restore_active: bool = false
var _camera_ray_query: PhysicsRayQueryParameters3D = PhysicsRayQueryParameters3D.new()
var _camera_ray_layer_set: bool = false
var _camera_shape_query: PhysicsShapeQueryParameters3D = PhysicsShapeQueryParameters3D.new()
var _camera_sphere_shape: SphereShape3D = SphereShape3D.new()
var _camera_ground_ray_query: PhysicsRayQueryParameters3D = PhysicsRayQueryParameters3D.new()
var _camera_shape_query_ready: bool = false
var _cached_shader_player_pos: Vector3 = Vector3.INF
var _cached_chicken_node: RigidBody3D = null
## Every pickup in LocalPickup.GROUP, cached. The HUD asks whether anything is in
## grab range ten times a second, and walking the group on every ask cost ~50 us;
## rebuilding the list only when a node enters or leaves the tree costs ~3 us.
var _local_pickup_nodes: Array[RigidBody3D] = []
var _local_pickup_nodes_dirty: bool = true
## Experimental: outline the pickup the Action button would GRAB, so the player
## can see what the prompt is about to take. Cleared the moment grab is pressed.
const GRAB_OUTLINE_SHADER: Shader = preload("res://assets/shaders/outline.gdshader")
const GRAB_OUTLINE_COLOR: Color = Color(1.0, 0.9, 0.2, 1.0)
const GRAB_OUTLINE_SIZE: float = 1.1
const GRAB_HIGHLIGHT_POLL: float = 0.1
## Pickup marker meshes that turn yellow while the grab outline is shown.
const GRAB_MARKER_NAMES: Array[StringName] = [&"line", &"box", &"MeshInstance3D"]
var _grab_highlight_target: Node = null
var _grab_highlight_nodes: Array[Node] = []
var _grab_highlight_tints: Array[Dictionary] = []
var _grab_highlight_timer: float = 0.0
## How long to wait before re-scanning the "bus" group after a miss (see
## _apply_bus_riding): one immediate lookup, then at most once a second.
const BUS_LOOKUP_RETRY_MSEC: int = 1000
## The bus deck is only a few metres across. The old 35 m radius counted any
## player inside the whole route as "on the bus", so riders were dragged along
## with it long after jumping off and looked locked in the air.
const BUS_RIDE_RADIUS: float = 5.0
const BUS_RIDE_HEIGHT: float = 6.0

var _bus_node: Node3D = null
var _bus_last_pos: Vector3 = Vector3.ZERO
var _bus_last_yaw: float = 0.0
var _bus_lookup_retry_at_msec: int = 0
var _is_riding_bus: bool = false

func _resolve_camera_node() -> Camera3D:
	var parent_node: Node = get_parent()
	while parent_node != null:
		var direct_camera := parent_node.get_node_or_null("PlayerManager/Camera3D")
		if direct_camera is Camera3D:
			return direct_camera
		direct_camera = parent_node.get_node_or_null("Camera3D")
		if direct_camera is Camera3D:
			return direct_camera
		parent_node = parent_node.get_parent()

	var scene_root := get_tree().root if get_tree() != null else null
	if scene_root != null:
		var cameras := scene_root.find_children("*", "Camera3D", true, false)
		for candidate in cameras:
			if candidate is Camera3D:
				return candidate
	return null

func _ready() -> void:
	# Hide hit-confetti until an actual bullet hit plays it.
	var _hfx = find_child("HitConfetti", true, false)
	if _hfx is GPUParticles3D:
		(_hfx as GPUParticles3D).emitting = false
		(_hfx as GPUParticles3D).one_shot = true
	camera_distance = clamp(camera_distance, min_zoom, _zoom_cap_base())
	camera_distance_current = camera_distance
	cam_rot_x = min_pitch
	cam_rot_y = deg_to_rad(90.0)
	_last_world_y = global_position.y
	_airborne_start_y = global_position.y
	_was_on_floor = is_on_floor()
	_slide_timer = 0.0
	_is_sliding = false
	# Pickups can only appear or disappear by entering or leaving the tree, so these
	# two signals are enough to keep the cached grab list honest.
	get_tree().node_added.connect(_on_tree_node_changed)
	get_tree().node_removed.connect(_on_tree_node_changed)
	
	# The stamina pool is a component (ECS-lite layer, see scripts/ecs). Attached
	# before the first physics frame, which is also when the HUD may read it.
	_stamina = StaminaComponent.new()
	Entity.attach(self, _stamina)
	_health = HealthComponent.new()
	Entity.attach(self, _health)
	_storm_damage = StormDamageComponent.new()
	Entity.attach(self, _storm_damage)

	# Initialize health
	health = MAX_HEALTH
	_health_regen_timer = 0.0
	_is_dead = false
	_respawn_timer = 0.0
	_cached_health_bar = _find_health_bar()  # One-time lookup, avoids per-hit tree scans
	
	# Auto-detect StormEye for damage zone
	_storm_eye = get_tree().get_first_node_in_group("storm_eye")
	if _storm_eye:
		if _storm_eye.has_method("get_storm_center"):
			storm_center = _storm_eye.get_storm_center()
		elif _storm_eye.has_property("global_position"):
			storm_center = Vector2(_storm_eye.global_position.x, _storm_eye.global_position.z)
		if _storm_eye.has_method("get_storm_radius"):
			storm_radius = _storm_eye.get_storm_radius()
		elif _storm_eye.has_property("cylinder_radius"):
			storm_radius = _storm_eye.cylinder_radius
		if _storm_eye.has_method("get_damage_per_second"):
			storm_damage_per_second = _storm_eye.get_damage_per_second()
		elif _storm_eye.has_property("damage_per_second"):
			storm_damage_per_second = _storm_eye.damage_per_second
	else:
		print("Player: No StormEye found in group 'storm_eye', using defaults")

	# SMOG warm-up: build the smoke cloud's sprite + shader now (off the first
	# drop). Only in matches (the lobby/preview has no storm), and only once per
	# process, so a respawn or a later match does not repeat it.
	if _storm_eye != null and not _smoke_prewarmed:
		_prewarm_smoke_cloud.call_deferred()

	_cached_viewport_size = get_viewport().get_visible_rect().size
	_setup_anim_tree()
	# The rig ships with every hand weapon; only a held weapon may be visible.
	_set_weapon_visual(LocalPickup2.WeaponKind.NONE)
	# Deferred: the HUD is a sibling scene, so it may not be in the tree yet. Hides
	# the authored placeholder until a weapon is carried.
	_update_hud_bullets.call_deferred()
	_play_anim("idle")
	_refresh_name_label()
	_refresh_touch_joystick()
	_connect_joystick_signals()
	_update_global_player_shader_pos(true)
	# Aura FX: skip dedicated prewarm on low-end mobile web (cheap shader; avoids startup cost).
	if _storm_eye != null and not _powerup_prewarmed and not (OS.has_feature("web") or OS.has_feature("mobile")):
		_prewarm_powerup_aura.call_deferred()
	# Death dissolve warm-up: same idea, so the first death does not stutter on a
	# shader compile. Death can happen in any scene, so this one is unconditional.
	_prewarm_death_dissolve.call_deferred()

	# CHOG gameplay feature removed; the button is repurposed by input handling.

func _setup_anim_tree() -> void:
	# --- BlendTree + OneShot architecture ---
	# Movement animations play on a state machine (lower body always updates).
	# Weapon actions (hook/shoot) play on a separate one-shot layer filtered to
	# the upper body, so legs keep running/sliding while the torso swings or fires.
	var blend_tree := AnimationNodeBlendTree.new()

	# -- movement state machine (idle, running, jump, slide, fall, climb) --
	var movement_machine := AnimationNodeStateMachine.new()
	var move_states := ["idle", "running", "runningjump", "falling", "runningslide", "fall", "climb"]
	for state_name in move_states:
		var node := AnimationNodeAnimation.new()
		node.animation = state_name
		movement_machine.add_node(state_name, node)
	for from_name in move_states:
		for to_name in move_states:
			if from_name != to_name:
				var trans := AnimationNodeStateMachineTransition.new()
				trans.switch_mode = AnimationNodeStateMachineTransition.SWITCH_MODE_SYNC
				trans.xfade_time = 0.06 if to_name == "idle" else 0.12
				movement_machine.add_transition(from_name, to_name, trans)

	# -- action state machine (hook, shoot) --
	var action_machine := AnimationNodeStateMachine.new()
	var action_names := ["hook", "shoot"]
	for action_name in action_names:
		var node := AnimationNodeAnimation.new()
		node.animation = action_name
		if action_name == "hook":
			# The clip is 2.4 s and its long wind-up reads as "the swing never
			# starts". Godot 4's Animation resource has no speed property, so the
			# clip is stretched onto a shorter timeline instead. Keep this length
			# in step with HOOK_PLAYBACK_SECONDS: the pose lock uses it too.
			node.use_custom_timeline = true
			node.timeline_length = HOOK_PLAYBACK_SECONDS
			node.stretch_time_scale = true
		action_machine.add_node(action_name, node)
	for from_name in action_names:
		for to_name in action_names:
			if from_name != to_name:
				var trans := AnimationNodeStateMachineTransition.new()
				trans.switch_mode = AnimationNodeStateMachineTransition.SWITCH_MODE_IMMEDIATE
				trans.xfade_time = 0.04
				action_machine.add_transition(from_name, to_name, trans)

	# -- OneShot: upper-body bone filter --
	var oneshot := AnimationNodeOneShot.new()
	oneshot.filter_enabled = true
	var upper_body_paths := [
		# Hips is included so the full rotation chain (Hips → Spine → Spine2 →
		# shoulders → arms) stays internally consistent with the weapon clip.
		# It is pulled back out while climbing (the climb clip's Hips are turned
		# half a turn from every other clip — see _set_action_hips_filter).
		# The leg bones (LeftUpLeg, RightUpLeg and descendants) are NOT filtered,
		# so they keep playing the movement animation.
		ACTION_HIPS_FILTER_PATH,
		"Skeleton3D:mixamorig_Spine", "Skeleton3D:mixamorig_Spine1", "Skeleton3D:mixamorig_Spine2",
		"Skeleton3D:mixamorig_Neck", "Skeleton3D:mixamorig_Head",
		"Skeleton3D:mixamorig_LeftShoulder", "Skeleton3D:mixamorig_LeftArm",
		"Skeleton3D:mixamorig_LeftForeArm", "Skeleton3D:mixamorig_LeftHand",
		"Skeleton3D:mixamorig_LeftHandIndex1", "Skeleton3D:mixamorig_LeftHandIndex2",
		"Skeleton3D:mixamorig_LeftHandIndex3",
		"Skeleton3D:mixamorig_RightShoulder", "Skeleton3D:mixamorig_RightArm",
		"Skeleton3D:mixamorig_RightForeArm", "Skeleton3D:mixamorig_RightHand",
		"Skeleton3D:mixamorig_RightHandIndex1", "Skeleton3D:mixamorig_RightHandIndex2",
		"Skeleton3D:mixamorig_RightHandIndex3",
	]
	for path in upper_body_paths:
		oneshot.set_filter_path(NodePath(path), true)
	oneshot.fadein_time = 0.05
	oneshot.fadeout_time = 0.1
	_action_oneshot = oneshot

	# -- emote one-shot: full-body flourish on top of everything. The dashboard
	#    preview fires it on a timer (see dshbord.gd); the node is full-body so
	#    it cleanly overrides idle and hands the pose back when the clip ends.
	var emote_anim := AnimationNodeAnimation.new()
	emote_anim.animation = "emote"
	var emote_shot := AnimationNodeOneShot.new()
	emote_shot.fadein_time = 0.12
	emote_shot.fadeout_time = 0.18
	_emote_anim = emote_anim
	_emote_oneshot = emote_shot

	# -- wire BlendTree: movement -> OneShot(in) -> actions -> emote -> output --
	blend_tree.add_node("movement", movement_machine)
	blend_tree.add_node("actions", action_machine)
	blend_tree.add_node("action_shot", oneshot)
	blend_tree.add_node("emote", emote_anim)
	blend_tree.add_node("emote_shot", emote_shot)
	blend_tree.connect_node("action_shot", 0, "movement")
	blend_tree.connect_node("action_shot", 1, "actions")
	blend_tree.connect_node("emote_shot", 0, "action_shot")
	blend_tree.connect_node("emote_shot", 1, "emote")
	blend_tree.connect_node("output", 0, "emote_shot")

	anim_tree.tree_root = blend_tree
	anim_tree.active = true
	anim_state_machine = anim_tree.get("parameters/movement/playback") as AnimationNodeStateMachinePlayback
	_action_playback = anim_tree.get("parameters/actions/playback") as AnimationNodeStateMachinePlayback
	_camera_collision_distance = camera_distance
	_camera_base_target_prev = global_transform.origin + Vector3(0, 1.5, 0)
	_camera_base_target_curr = _camera_base_target_prev
	_camera_follow_target = _camera_base_target_curr
	_camera_look_target = _camera_follow_target
	_demo_home_center = global_position
	_demo_last_safe_position = global_position
	_demo_wobble_phase = randf_range(0.0, TAU)
	_base_scale = mesh.scale

	if not pickup_area:
		print("ERROR: $Area3D node not found! Please add an Area3D with a CollisionShape to the player.")

func configure_demo_agent(
	home_center: Vector3,
	orbit_radius: float = 3.5,
	orbit_speed: float = 1.1,
	orbit_phase: float = 0.0,
	orbit_direction: float = 1.0,
	jump_min_interval: float = 1.5,
	jump_max_interval: float = 4.5,
	wobble_amount: float = 0.6
) -> void:
	demo_agent = true
	_demo_home_center = home_center
	demo_orbit_radius = maxf(0.25, orbit_radius)
	demo_orbit_speed = maxf(0.05, orbit_speed)
	_demo_orbit_angle = orbit_phase
	_demo_orbit_direction = -1.0 if orbit_direction < 0.0 else 1.0
	demo_jump_min_interval = maxf(0.2, jump_min_interval)
	demo_jump_max_interval = maxf(demo_jump_min_interval, jump_max_interval)
	demo_wobble_amount = maxf(0.0, wobble_amount)
	_demo_rng.randomize()
	_demo_jump_timer = _demo_rng.randf_range(demo_jump_min_interval, demo_jump_max_interval)
	_demo_wobble_phase = _demo_rng.randf_range(0.0, TAU)
	_demo_last_safe_position = home_center + Vector3(0, DEMO_RECOVERY_RAISE_OFFSET, 0)
	_demo_offground_timer = 0.0
	
	# Initialize health for demo agent
	health = MAX_HEALTH
	_health_regen_timer = 0.0
	_is_dead = false
	_respawn_timer = 0.0

func _register_local_kill(victim_name: String = "") -> void:
	if _kill_streak_timer <= 0.0:
		_kill_streak_count = 0
	_kill_streak_count += 1
	_kill_streak_timer = KILL_STREAK_WINDOW
	var text := "KILL!"
	var color := Color(1.0, 0.92, 0.25, 1.0)
	match _kill_streak_count:
		2:
			text = "DOUBLE KILL!"
			color = Color(1.0, 0.7, 0.15, 1.0)
		3:
			text = "TRIPLE KILL!"
			color = Color(1.0, 0.45, 0.15, 1.0)
		4:
			text = "MULTI KILL!"
			color = Color(1.0, 0.25, 0.25, 1.0)
		_:
			if _kill_streak_count >= 5:
				text = "RAMPAGE!"
				color = Color(0.85, 0.3, 1.0, 1.0)
	var events := get_tree().get_first_node_in_group("events_bridge") if get_tree() else null
	if events != null and events.has_method("show_kill_callout"):
		# Skull + x2/x3, no sentence. The big callout stays readable without
		# covering the fight.
		events.call("show_kill_callout", _kill_streak_count, color)
	elif events != null and events.has_method("show_game_callout"):
		events.call("show_game_callout", text, color)
	# Report the kill to the room feed: "tobi eliminated alice". The room stamps
	# the sender's playerId on the event and echoes it over the events stream, so
	# only draw it here when that stream is unavailable.
	var victim := victim_name.strip_edges()
	if victim != "":
		var killer := display_name.strip_edges()
		if killer == "":
			killer = player_id.substr(0, 8)
		var kill_line := "%s eliminated %s" % [killer, victim]
		var connected: bool = root != null and root.get("connected") == true
		if connected and root.has_method("send_client_event"):
			root.call("send_client_event", "kill", kill_line, {})
		var stream_live := events != null and events.has_method("is_stream_connected") and bool(events.call("is_stream_connected"))
		if events != null and events.has_method("show_local_event") and (not connected or not stream_live):
			events.call("show_local_event", kill_line)


func _process(delta: float) -> void:
	if not is_local:
		return
	# Polled so it works even if another node consumes the key event first.
	if Input.is_action_just_pressed("switchkey"):
		_cycle_inventory_slot(1)
	_update_camera_visual(delta)
	_update_grab_highlight(delta)
	if _kill_streak_timer > 0.0:
		_kill_streak_timer = maxf(0.0, _kill_streak_timer - delta)
		if _kill_streak_timer <= 0.0:
			_kill_streak_count = 0
	# CHOG gameplay gate removed.

func _refresh_name_label() -> void:
	if not name_label:
		return
	var resolved_name = display_name
	if resolved_name == "":
		resolved_name = player_id.substr(0, 8)
	name_label.text = resolved_name

func _play_jump_sound() -> void:
	var audio := get_node_or_null("/root/Audio")
	if audio != null and audio.has_method("play_sfx"):
		audio.call("play_sfx", "jump", {"volume_db": -2.0})

func request_jump() -> void:
	if not _is_movement_allowed():
		return
	_play_jump_sound()
	if _is_climbing:
		# Jumping while attached means "let go and push off the face". Flagged here
		# and consumed on the next physics tick, where the launch vector, the face
		# detach and the animation change all land together.
		_jump_requested = true
		return
	_jump_buffer_timer = JUMP_BUFFER_TIME
	if is_on_floor():
		velocity_y = _current_jump_velocity()
		_jump_requested = false
		if not _double_jump_available:
			_ground_jump_count += 1
			if _ground_jump_count >= 2:
				_double_jump_available = true
				_ground_jump_count = 0
	else:
		_jump_requested = true

func request_slide() -> void:
	_slide_requested = true

func request_pickup() -> void:
	if not _is_movement_allowed():
		return
	call_deferred("_perform_pickup_request")

func _perform_pickup_request() -> void:
	if not _is_movement_allowed():
		return
	# Normal rideables use Action; degen uses CHOG.
	if _try_ride_vehicle(false):
		return
	# While the LEAP power-up is running, the Action (GRAB) button is the mega
	# jump button — but only while grounded: mid-air presses are ignored so LEAP
	# can't be chained into an infinite double-jump. The normal jump is unaffected.
	if _is_mega_leap_active():
		_trigger_mega_leap()
		return
	# While the SMOG power-up is running, the Action button drops smoke clouds.
	if _is_smoke_active():
		_try_drop_smoke_cloud()
		return

	# Slot-aware action: use the selected inventory slot's item, otherwise pick up.
	match selected_inventory_slot:
		InventorySlot.RANGED, InventorySlot.MELEE:
			if held_weapon_kind != LocalPickup2.WeaponKind.NONE:
				_use_held_weapon()
				return
		InventorySlot.HAND:
			if _is_local_holding_pickup():
				_drop_local_pickup()
				return
		InventorySlot.POWERUP:
			if held_powerup_pickup != null and is_instance_valid(held_powerup_pickup):
				# Power-ups need the player body, so step off degen first.
				_dismount_before_power_up()
				_use_held_power_up()
				return

	# Selected slot was empty: let the grab prompt pick things up.
	_clear_grab_highlight()
	if _try_start_climb_offer():
		return
	if _try_pickup_local():
		return
	if _try_pickup_weapon():
		return
	_try_pickup()

func _input(event: InputEvent) -> void:
	if not is_local:
		return
	if get_viewport().is_input_handled():
		return
	if get_tree().get_first_node_in_group("minimap_expanded") != null:
		return

	if event is InputEventKey and event.pressed and not event.echo:
		var key := OS.get_keycode_string(event.keycode).to_upper()
		if key.length() == 1:
			var now := Time.get_ticks_msec()
			if _dev_cheat_last_time == 0 or now - _dev_cheat_last_time > 1500:
				_dev_cheat_buffer = ""
			_dev_cheat_buffer += key
			if _dev_cheat_buffer.length() > 7:
				_dev_cheat_buffer = _dev_cheat_buffer.substr(_dev_cheat_buffer.length() - 7)
			_dev_cheat_last_time = now
			if _dev_cheat_buffer == "CHOGDEV":
				_dev_cheat_buffer = ""
				_dev_cheat_unlocked = true

	# --- CHOG / RIDE ---
	# CHOG button is used to get on/off CHOG rideables (e.g. degen).
	if event.is_action_pressed("chog"):
		if _try_ride_vehicle(true):
			get_viewport().set_input_as_handled()
			return

	if event is InputEventScreenTouch:
		if event.pressed:
			# Dead zone along the screen edges so system gestures / accidental touches
			# near the frame never hijack the slide detection.
			if _is_touch_in_edge_margin(event.position):
				_edge_ignored_touch_indices[event.index] = true
				return
			active_touches += 1
			_touch_slide_start_pos = event.position
			_touch_slide_start_time_ms = Time.get_ticks_msec()
			_touch_slide_start_cam_rot_x = cam_rot_x
			_touch_slide_start_cam_rot_y = cam_rot_y
		else:
			if _edge_ignored_touch_indices.erase(event.index):
				return
			var swipe_vector: Vector2 = event.position - _touch_slide_start_pos
			var swipe_duration: int = Time.get_ticks_msec() - _touch_slide_start_time_ms
			if swipe_vector.y > swipe_down_threshold and absf(swipe_vector.x) < swipe_x_tolerance and swipe_duration <= swipe_max_duration_ms:
				_slide_requested = true
			active_touches = max(0, active_touches - 1)

	# --- 1. MOUSE CAMERA CONTROLS ---
	if event is InputEventMouseMotion and Input.is_mouse_button_pressed(MOUSE_BUTTON_LEFT):
		if active_touches > 0 or DisplayServer.is_touchscreen_available():
			return
		cam_rot_y -= event.relative.x * 0.005
		cam_rot_x = clamp(cam_rot_x + event.relative.y * 0.005, min_pitch, max_pitch)

	# Mouse Wheel Zoom
	if event is InputEventMouseButton:
		var zoom_range: float = _zoom_cap_base() - min_zoom
		if event.button_index == MOUSE_BUTTON_WHEEL_UP and event.pressed:
			camera_distance_bias = clamp(camera_distance_bias - 0.5, -zoom_range, zoom_range)
		elif event.button_index == MOUSE_BUTTON_WHEEL_DOWN and event.pressed:
			camera_distance_bias = clamp(camera_distance_bias + 0.5, -zoom_range, zoom_range)

	# --- 2. PICKUP CONTROLS ---
	if _is_movement_allowed() and event.is_action_pressed("pickup"):
		_perform_pickup_request()

# Shows or hides again the skin parts that sit outside the regular look (the
# shirt, the wig and the glove) and paints the character's skin in the reveal
# colour while the key is held. SkinApplier remembers the state each part had
# CHOG reveal gameplay removed; button is repurposed.

# Invisible dead zone along all four screen edges. Any touch that STARTS here is
# ignored entirely (no orbit, no slide, no joystick) because OS/browser gestures
# live at the frame - home indicator, notch, notification shade, swipe-backs.
func _is_touch_in_edge_margin(touch_pos: Vector2) -> bool:
	if touch_edge_ignore_margin <= 0.0:
		return false
	var vp := get_viewport().get_visible_rect().size
	return touch_pos.x < touch_edge_ignore_margin \
		or touch_pos.y < touch_edge_ignore_margin \
		or touch_pos.x > vp.x - touch_edge_ignore_margin \
		or touch_pos.y > vp.y - touch_edge_ignore_margin

func _physics_process(delta: float) -> void:
	if demo_agent and not is_local:
		_update_demo_agent(delta)
		return
	if not is_local:
		return
	_process_pending_los_shots()

	# Melee is queued from the input frame and resolved here: the physics space
	# cannot be queried from _process, so the swing lands on the next tick.
	if not _pending_melee.is_empty():
		var swing := _pending_melee
		_pending_melee = {}
		_melee_strike(swing)

	_check_map_recovery()
	_update_camera_zoom(delta)
	_update_camera_collision_logic(delta)
	_update_shot_line()
	_update_weapon_fire_cam(delta)
	_landing_bob_timer = maxf(0.0, _landing_bob_timer - delta)
	# Climb timers tick here, before the climb branch can take over the frame, so
	# the re-grab cooldown and the launch window always run down.
	_climb_reattach_cooldown = maxf(0.0, _climb_reattach_cooldown - delta)
	_climb_push_timer = maxf(0.0, _climb_push_timer - delta)
	if _active_power_up_remaining > 0.0:
		_active_power_up_remaining = maxf(0.0, _active_power_up_remaining - delta)
		if _active_power_up_remaining <= 0.0:
			# Timed effect ran out.
			if _active_power_up_mode == LocalPickup.PowerUpMode.TWIN:
				_despawn_twin_decoy()
			_active_power_up_mode = LocalPickup.PowerUpMode.NONE
			_active_power_up_duration = 0.0
			# Put the original materials back now that usage time is over.
			apply_powerup_visual(false)
			_broadcast_powerup(LocalPickup.PowerUpMode.NONE, false)
		else:
			# Keep aura aimed at camera (throttled internally for perf).
			_maintain_powerup_visual()

	if _server_slow_remaining_ms > 0.0:
		_server_slow_remaining_ms = maxf(0.0, _server_slow_remaining_ms - delta * 1000.0)
	if _smoke_drop_cooldown > 0.0:
		_smoke_drop_cooldown = maxf(0.0, _smoke_drop_cooldown - delta)

	if _is_dying_fall:
		_critical_fall_timer = maxf(0.0, _critical_fall_timer - delta)
		if _critical_fall_timer <= 0.0:
			_is_dying_fall = false

	var input_dir := Vector2.ZERO
	var movement_allowed := _is_movement_allowed()
	var is_falling_anim_playing := current_animation == "falling"
	var was_on_floor_before_move := is_on_floor()
	var vertical_speed_before_move := velocity_y

	# Riding a vehicle: the vehicle owns the movement and the player is parked
	# on its ride marker. The camera is driven from _process, so the view keeps
	# following the vehicle while this branch holds the body still.
	if riding_vehicle != null:
		velocity = Vector3.ZERO
		velocity_y = 0.0
		_follow_ride_marker()
		# The orbit pivot follows the vehicle, so it has to be refreshed here:
		# the normal path that updates it sits below this early return.
		_camera_base_target_prev = _camera_base_target_curr
		_camera_base_target_curr = _camera_base_target()
		# The touch drag and the joystick orbit are applied further down, after
		# this early return, so they have to be applied here as well or the
		# orbit control dies as soon as the player climbs in.
		_apply_touch_orbit()
		# The van moves, the player does not: the camera must not treat this as
		# walking, or the pitch floor would clamp the view.
		camera_is_moving = false
		# This early return skips Entity.tick and the dissolve sync below, which
		# used to make the storm harmless while mounted. Keep the health pool,
		# regen and the health-driven burn running while the vehicle owns movement.
		if _health != null:
			_health.dead = _is_dead
			_health.tick(delta)
		if _storm_damage != null:
			_storm_damage.tick(delta)
		DeathDissolve.sync_health(self, health, MAX_HEALTH)
		return

	if movement_allowed:
		input_dir.y += Input.get_action_strength("move_forward")
		input_dir.y -= Input.get_action_strength("move_back")
		input_dir.x -= Input.get_action_strength("move_left")
		input_dir.x += Input.get_action_strength("move_right")

	var lx := Input.get_joy_axis(gamepad_index, JOY_AXIS_LEFT_X)
	var ly := Input.get_joy_axis(gamepad_index, JOY_AXIS_LEFT_Y)

	if movement_allowed:
		if abs(lx) > DEADZONE: input_dir.x += lx
		if abs(ly) > DEADZONE: input_dir.y -= ly
	var input_strength := minf(input_dir.length(), 1.0)
	if input_strength > 0.0:
		input_dir = input_dir.normalized() * input_strength
	
	# Anything that has to end the climb (death, a blocked match, the punch /
	# near-death fall lock) is resolved before the climb branch claims the frame.
	if _is_climbing and (_is_dead or _is_action_locked() or _is_riding_bus or not _is_movement_allowed()):
		end_climb(_climb_surface, false)

	if _is_climbing:
		_physics_process_climb(delta, input_dir)
		return

	if movement_allowed and not _is_riding_bus and input_dir.length_squared() > 0.05 and touch_orbit_pending == Vector2.ZERO and joystick_orbit_pending == Vector2.ZERO:
		# The orbit demand is a *relative* turn away from the current camera heading, not an
		# absolute world yaw. Using an absolute target made the camera chase a heading that
		# ignored where it already was, so holding forward from any starting angle swung the
		# camera to a fixed world direction instead of leaving it alone.
		# Backward input is clamped away: it would flip the sign of the turn every frame and
		# vibrate the camera, so backpedaling deliberately leaves the view where it is.
		var orbit_turn := atan2(input_dir.x, maxf(input_dir.y, 0.0))
		if absf(orbit_turn) > deg_to_rad(auto_orbit_threshold_deg):
			var turn_sharpness := clampf(absf(orbit_turn) / AUTO_ORBIT_SHARPNESS_RAD, 0.0, 1.0)
			# Positive input_dir.x means "strafe right", which should rotate the view to the
			# right, so the turn is negated to match the other cam_rot_y writers above.
			cam_rot_y -= signf(orbit_turn) * turn_sharpness * auto_orbit_speed * delta

	_apply_touch_orbit()

	if not is_on_floor():
		_double_jump_air_time += delta

	var jump_requested_now := false
	if not is_on_floor():
		var gravity_scale: float = 0.5 if is_falling_anim_playing else 1.0
		velocity_y -= GRAVITY * gravity_scale * delta
	else:
		jump_requested_now = _jump_requested or Input.is_action_just_pressed("jump") or Input.is_joy_button_pressed(gamepad_index, JOY_BUTTON_A)
		_jump_requested = false
		if movement_allowed and jump_requested_now:
			if Input.is_action_just_pressed("jump") or (Input.is_joy_button_pressed(gamepad_index, JOY_BUTTON_A) and not _prev_joy_a_pressed):
				_play_jump_sound()
			velocity_y = _current_jump_velocity()
			if not _double_jump_available:
				_ground_jump_count += 1
				if _ground_jump_count >= 2:
					_double_jump_available = true
					_ground_jump_count = 0
		else:
			velocity_y = 0

	var move_basis := Basis(Vector3.UP, cam_rot_y)
	var forward = -move_basis.z
	var right = move_basis.x
	forward.y = 0
	right.y = 0
	forward = forward.normalized()
	right = right.normalized()

	var move_direction = forward * input_dir.y + right * input_dir.x
	if move_direction.length_squared() > 1.0:
		move_direction = move_direction.normalized()

	var slide_requested_now := Input.is_action_just_pressed("slide") or _slide_requested
	if slide_requested_now:
		var slide_from_touch: bool = _slide_requested
		if movement_allowed and is_on_floor() and move_direction.length_squared() > 0.01 and not _is_sliding and not _is_action_locked():
			_slide_requested = false
			_start_slide(move_direction, slide_from_touch)
		else:
			_slide_requested = false

	if is_on_floor():
		_coyote_timer = COYOTE_TIME
	else:
		_coyote_timer = maxf(0.0, _coyote_timer - delta)

	var jump_just_pressed := Input.is_action_just_pressed("jump")
	var jump_joy_held := Input.is_joy_button_pressed(gamepad_index, JOY_BUTTON_A)
	var jump_joy_just_pressed := jump_joy_held and not _prev_joy_a_pressed
	_prev_joy_a_pressed = jump_joy_held
	var jump_any_held_or_pressed := jump_just_pressed or jump_joy_held
	if jump_any_held_or_pressed:
		_jump_buffer_timer = JUMP_BUFFER_TIME
		if not is_on_floor() and _double_jump_available and not _double_jump_used and (jump_just_pressed or jump_joy_just_pressed):
			_play_jump_sound()
			var jump_velocity := _current_jump_velocity()
			# Apex time scales with the jump, otherwise the falloff curve runs off the
			# end of a shorter jump and the double jump never reaches full strength.
			var apex_time := jump_velocity / GRAVITY
			var progress := clampf(_double_jump_air_time / apex_time, 0.0, 1.0)
			var smooth := progress * progress * (3.0 - 2.0 * progress)
			velocity_y = jump_velocity * lerpf(DOUBLE_JUMP_MIN_MULTIPLIER, 1.0, smooth)
			_double_jump_used = true
			_double_jump_available = false
			_jump_buffer_timer = 0.0
	else:
		_jump_buffer_timer = maxf(0.0, _jump_buffer_timer - delta)

	if is_on_floor():
		var buffered_jump := movement_allowed and (_jump_buffer_timer > 0.0) and (jump_requested_now or _coyote_timer > 0.0)
		if buffered_jump:
			velocity_y = _current_jump_velocity()
			_jump_buffer_timer = 0.0
			if not _double_jump_available and not jump_requested_now:
				_ground_jump_count += 1
				if _ground_jump_count >= 2:
					_double_jump_available = true
					_ground_jump_count = 0

	# --- STAMINA ---
	# The component owns the pool; this frame only reports the player's intent.
	var is_moving_input := move_direction.length_squared() > 0.05
	var is_holding := _is_local_holding_chicken() or _is_local_holding_pickup()
	# PUMP sprint: hold the Action button while it shows the idle PUMP (nothing
	# to grab/use) to run at 2x speed and burn stamina as if carrying something.
	var pump_held := movement_allowed and Input.is_action_pressed("pickup")
	if pump_held and not _pump_held_last:
		_pump_poll_timer = 0.0
	_pump_held_last = pump_held
	_pumping = pump_held and _action_is_idle_for_pump(delta)
	_stamina.moving = is_moving_input
	_stamina.holding = is_holding or _pumping
	_stamina.effort = input_strength
	_health.dead = _is_dead
	Entity.tick(self, delta)
	var speed_to_use := SPEED * _stamina.speed_multiplier()
	# The pump burst only applies while stamina can still pay for it; once the
	# carry-style throttle latches, slow down like a tired carrier until recovery.
	if _pumping and not _stamina.is_throttled():
		speed_to_use *= PUMP_SPEED_MULT
	# RUSH: while the burst is active, run at a multiple of the normal speed.
	if _active_power_up_mode == LocalPickup.PowerUpMode.SPEED_BURST and _active_power_up_remaining > 0.0:
		speed_to_use *= SPEED_BURST_MULT
	if _server_slow_remaining_ms > 0.0:
		speed_to_use *= 0.45

	# --- HEALTH REGEN / RESPAWN ---
	# Regen is handled by HealthComponent.tick; respawn stays here.
	if _is_dead:
		_respawn_timer = maxf(0.0, _respawn_timer - delta)
		if _respawn_timer <= 0.0:
			respawn_at_spawn_point()

	# Storm damage is handled by StormDamageComponent.tick via Entity.tick.

	# --- DEATH DISSOLVE ---
	# The burn follows health, so damage is visible on the body as it lands
	# instead of only once the player is already dead. Placed after storm damage
	# so a hit taken this frame shows this frame.
	DeathDissolve.sync_health(self, health, MAX_HEALTH)

	# --- MOMENTUM CALCULATION ---
	if _climb_push_timer > 0.0:
		# Launching off a climb surface: the away/vault vector owns horizontal
		# velocity for its short window instead of being snapped to the input.
		pass
	elif movement_allowed and not _is_action_locked():
		var target_vel = move_direction * speed_to_use

		# [MOMENTUM UPDATE] If we are in the air, use max speed instantly (no acceleration)
		if is_on_floor():
			var accel_to_use = ACCELERATION
			var friction_to_use = FRICTION
			var weight = accel_to_use if move_direction.length_squared() > 0.0 else friction_to_use
			velocity.x = move_toward(velocity.x, target_vel.x, weight * delta)
			velocity.z = move_toward(velocity.z, target_vel.z, weight * delta)
		else:
			# Snap to max speed instantly in the air
			velocity.x = target_vel.x
			velocity.z = target_vel.z
	else:
		velocity.x = move_toward(velocity.x, 0, FRICTION * delta)
		velocity.z = move_toward(velocity.z, 0, FRICTION * delta)
		# The near-death fall locks the player in place, so no glide under the
		# animation — but unlike a blocked match they still fall while airborne.
		if not _is_action_locked():
			velocity_y = 0.0

	if _mega_leap_pending:
		# Applied here (not from input) so the grounded "velocity_y = 0" above
		# cannot wipe it before it reaches velocity.y.
		_mega_leap_pending = false
		velocity_y = _current_jump_velocity() * MEGA_LEAP_MULT

	velocity.y = velocity_y

	if _is_sliding:
		_slide_timer = maxf(0.0, _slide_timer - delta)
		if not _is_action_locked():
			var slide_speed := speed_to_use * SLIDE_SPEED_MULTIPLIER
			velocity.x = _slide_direction.x * slide_speed
			velocity.z = _slide_direction.z * slide_speed
		_apply_slide_camera_restore(delta)
		if _slide_timer <= 0.0 or not is_on_floor():
			_stop_slide()

	move_and_slide()

	if is_on_floor() and not was_on_floor_before_move:
		_start_landing_bob(vertical_speed_before_move)
		if is_local:
			var audio := get_node_or_null("/root/Audio")
			if audio != null and audio.has_method("play_sfx"):
				audio.call("play_sfx", "land")
		# Landing re-arms the double jump: the earned charge carries over until it is
		# actually used, so the HUD can show "double available" while grounded.
		_double_jump_used = false
		_double_jump_air_time = 0.0
		_zoom_cap_override = -1.0
	_apply_bus_riding()

	# Squash & stretch on jump/land
	var on_floor_now := is_on_floor()
	if on_floor_now:
		if _was_airborne:
			_squash_stretch_target = SQUASH_SCALE
		else:
			_squash_stretch_target = 1.0
		_was_airborne = false
	else:
		if not _was_airborne:
			_squash_stretch_target = SQUASH_SCALE
			_jump_peak_reached = false
		elif velocity_y > 0 and not _jump_peak_reached:
			_squash_stretch_target = STRETCH_SCALE
		elif velocity_y < 0:
			_jump_peak_reached = true
			_squash_stretch_target = 1.0
		_was_airborne = true

	var ss_result := _spring_float(_squash_stretch_y, _squash_stretch_velocity, _squash_stretch_target, SQUASH_STRETCH_SPEED, delta)
	_squash_stretch_y = ss_result[0]
	_squash_stretch_velocity = ss_result[1]

	# --- RUN BOUNCE ---
	var is_running := current_animation == "running" and is_on_floor() and not _is_sliding
	if is_running:
		_run_bounce_time += delta * RUN_BOUNCE_SPEED
		var bounce_sin := sin(_run_bounce_time)
		var bounce_y := absf(bounce_sin) * RUN_BOUNCE_HEIGHT
		var step_squash := 1.0 - RUN_BOUNCE_SQUASH * absf(bounce_sin)
		var step_wobble := RUN_BOUNCE_WOBBLE * sin(_run_bounce_time * 2.0)
		mesh.scale.y = _base_scale.y * _squash_stretch_y * step_squash
		mesh.scale.x = _base_scale.x * (1.0 + RUN_BOUNCE_SQUASH * 0.5 * absf(bounce_sin))
		mesh.scale.z = _base_scale.z * (1.0 + RUN_BOUNCE_SQUASH * 0.5 * absf(bounce_sin))
		mesh.position.y = bounce_y
		mesh.rotation.z = step_wobble
	else:
		_run_bounce_time = 0.0
		mesh.scale.y = _base_scale.y * _squash_stretch_y
		mesh.scale.x = _base_scale.x
		mesh.scale.z = _base_scale.z
		mesh.position.y = lerp(mesh.position.y, 0.0, delta * 15.0)
		mesh.rotation.z = lerp(mesh.rotation.z, 0.0, delta * 15.0)

	camera_is_airborne = not is_on_floor()
	camera_is_moving = velocity.x * velocity.x + velocity.z * velocity.z > 0.01
	camera_retreat_axis = maxf(-input_dir.y, absf(input_dir.x)) if movement_allowed else 0.0
	_camera_base_target_prev = _camera_base_target_curr
	_camera_base_target_curr = _camera_base_target()

	if move_direction.length_squared() > 0.0025:
		var target_yaw := atan2(move_direction.x, move_direction.z)
		var yaw_result := _spring_angle(mesh.rotation.y, _mesh_yaw_velocity, target_yaw, 20.0, delta)
		mesh.rotation.y = yaw_result[0]
		_mesh_yaw_velocity = yaw_result[1]

	_handle_animations(move_direction)
	_tick_footsteps(delta, move_direction)
	_handle_camera_gamepad(delta)
	_mirror_twin_decoy()

	var net_active: bool = (move_direction.length_squared() > 0.0025) or _is_local_holding_chicken() or _is_local_holding_pickup() or (current_animation == "running") or _is_riding_bus
	if current_animation == "runningjump" or current_animation == "falling" or current_animation == "runningslide":
		net_active = true

	# Only send network updates in gameplay (root is PlayerManager with WebSocket);
	# the root check itself lives inside _frame_ticks.
	_frame_ticks(net_active)

var _last_real_net_ms: float = 0.0
# Set by _set_anim when the pose actually changes, so the send block in
# _physics_process can emit it on that frame instead of waiting for the (much
# slower) idle tick window. The frame that flips to "idle" is also the frame that
# clears `net_active`, so without this the stop transition used to sit in the queue
# for up to NETWORK_TICK_IDLE (0.33 s) and remote clients kept showing the run loop.
var _anim_state_dirty: bool = false

# ---------------------------------------------------------------------------
# Frame ticks
# ---------------------------------------------------------------------------
## Network send window + slow periodic ticks, extracted from _physics_process so
## the climb branch (which bypasses the rest of the movement code) keeps the same
## send cadence and keeps the shared player-position shader fed.
func _frame_ticks(net_active: bool) -> void:
	# Only send network updates in gameplay (root is PlayerManager with WebSocket)
	if not (root and root.has_method("send_xp_update")):
		net_active = false

	var now_ms := float(Time.get_ticks_msec())
	if _last_real_net_ms == 0.0:
		_last_real_net_ms = now_ms
	var real_delta := (now_ms - _last_real_net_ms) / 1000.0
	_last_real_net_ms = now_ms

	network_tick_timer += real_delta
	network_heartbeat_timer += real_delta
	var tick_window := NETWORK_TICK_ACTIVE if net_active else NETWORK_TICK_IDLE
	var force_heartbeat := network_heartbeat_timer >= NETWORK_HEARTBEAT
	# An animation change is an event, not a periodic sample, so send it on this frame:
	# the frame that flips to "idle" also clears `net_active`, which used to leave the
	# stop transition sitting behind the 0.33 s idle window.
	var anim_changed := _anim_state_dirty
	if network_tick_timer >= tick_window or force_heartbeat or anim_changed:
		_send_state_to_server(force_heartbeat)
		_anim_state_dirty = false
		network_tick_timer = 0.0
		if force_heartbeat:
			network_heartbeat_timer = 0.0

	_slow_update_timer += real_delta
	if _slow_update_timer >= SLOW_UPDATE_INTERVAL:
		_slow_update_timer = 0.0
		_update_global_player_shader_pos()
		_refresh_name_label()

## Ring-of-death damage tick, shared by the normal path and the climb branch so
## hanging off a wall inside the storm does not make the player storm-proof.
## Skipped while dead: the dead body is about to respawn, and accumulating storm
## damage there would leave a leftover chunk that fires the instant they come back.

# ---------------------------------------------------------------------------
# Climb API (called by scripts/environment/ClimbableSurface.gd)
# ---------------------------------------------------------------------------
## Offer a climbable surface to the local player. The action button shows GRAB
## and climbing only starts when the player presses it intentionally.
func offer_climb(surface: Node3D, normal: Vector3 = Vector3.ZERO) -> void:
	if not is_local or surface == null or _is_climbing:
		return
	if _is_dead or _is_action_locked() or _is_sliding or _is_riding_bus or not _is_movement_allowed():
		clear_climb_offer(surface)
		return
	if _climb_reattach_cooldown > 0.0:
		return
	var resolved := _resolve_climb_normal(surface, normal)
	if resolved.length_squared() < 0.0001:
		clear_climb_offer(surface)
		return
	_climb_offer_surface = surface
	_climb_offer_normal = resolved


func clear_climb_offer(surface: Node3D = null) -> void:
	if surface != null and _climb_offer_surface != surface:
		return
	_climb_offer_surface = null
	_climb_offer_normal = Vector3.ZERO


func has_climb_offer() -> bool:
	return _climb_offer_surface != null and is_instance_valid(_climb_offer_surface) and not _is_climbing


func _try_start_climb_offer() -> bool:
	if not has_climb_offer():
		return false
	if has_pickable_in_range():
		return false
	var surface := _climb_offer_surface
	var normal := _climb_offer_normal
	clear_climb_offer()
	begin_climb(surface, normal)
	return _is_climbing


func _send_remote_grab_request(target: Node) -> void:
	if target == null or not is_instance_valid(target):
		return
	if root == null or not "ws" in root or root.ws == null:
		return
	if root.ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	var target_id := str(target.get("player_id"))
	if target_id == "" or target_id == player_id:
		return
	root.ws.send(MsgPack.pack({
		"type": "grab_request",
		"target_id": target_id
	}))


## Attach the local player to a climbable surface. `normal` is the surface's own
## outward face normal (pointing back at the player); pass Vector3.ZERO and it is
## worked out from where the player stands relative to the surface origin.
func begin_climb(surface: Node3D, normal: Vector3 = Vector3.ZERO) -> void:
	if not is_local or surface == null or _is_climbing:
		return
	# Refuse while dead, locked into a punch / near-death fall, sliding, riding the
	# bus, during a blocked match, or during the re-grab delay after letting go.
	if _is_dead or _is_action_locked() or _is_sliding or _is_riding_bus:
		return
	if not _is_movement_allowed() or _climb_reattach_cooldown > 0.0:
		return

	clear_climb_offer(surface)
	_is_climbing = true
	_climb_surface = surface
	_climb_normal = _resolve_climb_normal(surface, normal)
	if _climb_normal.length_squared() < 0.0001:
		# No climbable face here (nothing to stand against, or a floor-ish normal
		# the caller already rejected): back out instead of attaching to a wall.
		_is_climbing = false
		_climb_surface = null
		return

	# Grabbing a remote player is a networked action: ask the server to apply
	# a short slow debuff so it actually affects their movement.
	if surface.has_method("is_remote_player") and bool(surface.call("is_remote_player")):
		_send_remote_grab_request(surface)

	# Weapon actions must not take Hips back while attached: their Hips pose is
	# half a turn away from the climb clip's and would spin the model to the
	# camera on the first shot.
	_set_action_hips_filter(false)

	# Stop dead and square up to the face: climbing is a controlled attachment,
	# not a slide down it. Jump/run pose leftovers are cleared so the climb loop
	# starts from the model's rest pose.
	velocity = Vector3.ZERO
	velocity_y = 0.0
	_stop_slide()
	_slide_requested = false
	_jump_requested = false
	_jump_buffer_timer = 0.0
	_coyote_timer = 0.0
	_double_jump_available = false
	_double_jump_used = false
	_double_jump_air_time = 0.0
	_squash_stretch_y = 1.0
	_squash_stretch_velocity = 0.0
	_squash_stretch_target = 1.0
	_run_bounce_time = 0.0
	_mesh_yaw_velocity = 0.0
	mesh.position.y = 0.0
	mesh.rotation.z = 0.0
	mesh.scale = _base_scale
	# Face the wall straight away; the run/idle yaw spring is bypassed while attached.
	mesh.rotation.y = atan2(-_climb_normal.x, -_climb_normal.z) + CLIMB_MESH_YAW_OFFSET
	# Airborne bookkeeping restarts from here, so detaching mid-wall is classified
	# as a fall from the detach point instead of from the last time we touched floor.
	_was_on_floor = false
	_airborne_start_y = global_position.y
	_last_world_y = global_position.y
	_set_anim("climb")

## Let go of the surface. `jump_off` launches away from the face (jump pressed),
## `vault` nudges toward it so exiting over the top edge lands on the ledge.
## `surface` is a guard: a body_exited from some other volume is ignored.
func end_climb(surface: Node3D = null, jump_off: bool = false, vault: bool = false) -> void:
	if not _is_climbing:
		return
	if surface != null and surface != _climb_surface:
		return

	_is_climbing = false
	_climb_surface = null
	_climb_reattach_cooldown = CLIMB_REATTACH_COOLDOWN
	var normal := _climb_normal
	_climb_normal = Vector3.ZERO
	# Off the wall the movement clips and the weapon clips share the same Hips
	# orientation again, so the action layer may own Hips once more.
	_set_action_hips_filter(true)

	if jump_off:
		# Push away from the face and hop off. The push owns horizontal velocity
		# for CLIMB_PUSH_TIME so the first frames of air control cannot cancel it.
		velocity = normal * CLIMB_JUMP_AWAY_SPEED
		velocity_y = _current_jump_velocity()
		_double_jump_available = false
		_double_jump_used = false
		_double_jump_air_time = 0.0
		_climb_push_timer = CLIMB_PUSH_TIME
	elif vault:
		velocity.x = -normal.x * CLIMB_VAULT_SPEED
		velocity.z = -normal.z * CLIMB_VAULT_SPEED
		velocity.y = 0.0
		velocity_y = 0.0
		_climb_push_timer = CLIMB_PUSH_TIME
	else:
		# Simple let-go (out of the volume, or the climb was cancelled): gravity
		# takes over on the next frame's normal path.
		velocity.y = 0.0
		velocity_y = 0.0

## Outward normal of the face being climbed: horizontal, pointing back at the
## player. Vector3.ZERO means "no climbable face here".
func _resolve_climb_normal(surface: Node3D, normal: Vector3) -> Vector3:
	normal.y = 0.0
	if normal.length_squared() > 0.0001:
		return normal.normalized()
	# Straight line from the surface origin back out to the player.
	var fallback := global_position - surface.global_position
	fallback.y = 0.0
	if fallback.length_squared() > 0.0001:
		return fallback.normalized()
	return Vector3.ZERO

## One physics frame of climbing: look-around, jump-off, movement on the face and
## the network send. Returns to _physics_process, which skips its normal path.
func _physics_process_climb(delta: float, input_dir: Vector2) -> void:
	# Camera look-around and follow keep working while attached; gravity, stamina,
	# slide, momentum and _handle_animations are all bypassed on purpose.
	_apply_touch_orbit()
	_handle_camera_gamepad(delta)
	if _storm_damage != null:
		_storm_damage.tick(delta)
	_slide_requested = false
	_jump_buffer_timer = 0.0

	# Jump (keyboard / touch button / gamepad A) = let go and push off the face.
	var jump_joy_held := Input.is_joy_button_pressed(gamepad_index, JOY_BUTTON_A)
	var jump_joy_just := jump_joy_held and not _prev_joy_a_pressed
	_prev_joy_a_pressed = jump_joy_held
	if Input.is_action_just_pressed("jump") or _jump_requested or jump_joy_just:
		if Input.is_action_just_pressed("jump") or jump_joy_just:
			_play_jump_sound()
		_jump_requested = false
		end_climb(_climb_surface, true)
		return

	var normal := _climb_normal
	# Moving climbable actors (bots/other players): refresh normal so the hug/yaw
	# track the actor as it moves ("horde" stacking).
	if _climb_surface != null and is_instance_valid(_climb_surface) and _climb_surface.get_node_or_null("ClimbActor") != null:
		var live := global_position - _climb_surface.global_position
		live.y = 0.0
		if live.length_squared() > 0.0001:
			normal = live.normalized()
			_climb_normal = normal
	var right := Vector3.UP.cross(normal)
	if right.length_squared() < 0.0001:
		right = Vector3.RIGHT
	right = right.normalized()

	# Forward/back (input_dir.y) climbs up and down the face, strafe (input_dir.x)
	# shuffles sideways along it, and a constant hug toward the wall keeps the
	# capsule in contact with the surface.
	var horizontal := right * (input_dir.x * CLIMB_SPEED) - normal * CLIMB_STICK_SPEED
	velocity.x = horizontal.x
	velocity.z = horizontal.z
	velocity.y = input_dir.y * CLIMB_SPEED
	velocity_y = velocity.y

	move_and_slide()

	# Hold the face yaw while climbing; but when shooting, face where the camera
	# looks so the gun/marker points that way (marker-only shots still follow the
	# rig). Aim uses the same +Z-forward yaw as normal movement (atan2(x,z)).
	var climb_yaw := atan2(-normal.x, -normal.z) + CLIMB_MESH_YAW_OFFSET
	var aim_shooting := _weapon_action_active and _weapon_action_kind == ACTION_KIND_SHOOT
	if aim_shooting:
		var aim_dir := _camera_forward()
		aim_dir.y = 0.0
		if aim_dir.length_squared() > 0.0001:
			climb_yaw = atan2(aim_dir.x, aim_dir.z)
	mesh.rotation.y = climb_yaw
	# Climb anim's wall-facing pose fights camera aim; use a neutral base while
	# aim-shooting so the upper-body shot (and gun/marker) faces forward.
	_set_anim("idle" if aim_shooting else "climb")
	_mirror_twin_decoy()

	camera_is_airborne = not is_on_floor()
	camera_is_moving = input_dir.length_squared() > 0.05
	camera_retreat_axis = maxf(-input_dir.y, absf(input_dir.x))
	_camera_base_target_prev = _camera_base_target_curr
	_camera_base_target_curr = _camera_base_target()

	_frame_ticks(input_dir.length_squared() > 0.0025)

func _update_demo_agent(delta: float) -> void:
	if _demo_should_recover():
		_recover_demo_agent()
		return

	_demo_orbit_angle = wrapf(_demo_orbit_angle + (delta * demo_orbit_speed * _demo_orbit_direction), 0.0, TAU)

	var orbit_offset := Vector3(cos(_demo_orbit_angle), 0.0, sin(_demo_orbit_angle)) * demo_orbit_radius
	var wobble_offset := Vector3(
		sin((_demo_orbit_angle * 1.7) + _demo_wobble_phase),
		0.0,
		cos((_demo_orbit_angle * 1.3) + _demo_wobble_phase)
	) * demo_wobble_amount
	var target_pos := _demo_home_center + orbit_offset + wobble_offset
	var move_direction := target_pos - global_position
	move_direction.y = 0.0
	if move_direction.length_squared() > 0.001:
		move_direction = move_direction.normalized()
	else:
		move_direction = Vector3.ZERO

	if not is_on_floor():
		velocity_y -= GRAVITY * delta
	else:
		velocity_y = 0.0
		_demo_jump_timer -= delta
		if _demo_jump_timer <= 0.0:
			velocity_y = JUMP_VELOCITY * _demo_rng.randf_range(0.85, 1.15)
			_demo_jump_timer = _demo_rng.randf_range(demo_jump_min_interval, demo_jump_max_interval)

	# Apply momentum to demo agent
	var demo_target_vel = move_direction * demo_move_speed
	
	if is_on_floor():
		velocity.x = move_toward(velocity.x, demo_target_vel.x, ACCELERATION * delta)
		velocity.z = move_toward(velocity.z, demo_target_vel.z, ACCELERATION * delta)
	else:
		# Demo agent also snaps in air
		velocity.x = demo_target_vel.x
		velocity.z = demo_target_vel.z
		
	velocity.y = velocity_y
	move_and_slide()
	_apply_bus_riding()

	var on_floor_demo := is_on_floor()
	if on_floor_demo:
		if _was_airborne:
			_squash_stretch_target = SQUASH_SCALE
		else:
			_squash_stretch_target = 1.0
		_was_airborne = false
	else:
		if not _was_airborne:
			_squash_stretch_target = SQUASH_SCALE
			_jump_peak_reached = false
		elif velocity_y > 0 and not _jump_peak_reached:
			_squash_stretch_target = STRETCH_SCALE
		elif velocity_y < 0:
			_jump_peak_reached = true
			_squash_stretch_target = 1.0
		_was_airborne = true

	var ss_demo := _spring_float(_squash_stretch_y, _squash_stretch_velocity, _squash_stretch_target, SQUASH_STRETCH_SPEED, delta)
	_squash_stretch_y = ss_demo[0]
	_squash_stretch_velocity = ss_demo[1]

	# --- RUN BOUNCE (DEMO) ---
	var is_running_demo := current_animation == "running" and is_on_floor() and not _is_sliding
	if is_running_demo:
		_run_bounce_time += delta * RUN_BOUNCE_SPEED
		var bounce_sin_d := sin(_run_bounce_time)
		var bounce_y_d := absf(bounce_sin_d) * RUN_BOUNCE_HEIGHT
		var step_squash_d := 1.0 - RUN_BOUNCE_SQUASH * absf(bounce_sin_d)
		var step_wobble_d := RUN_BOUNCE_WOBBLE * sin(_run_bounce_time * 2.0)
		mesh.scale.y = _base_scale.y * _squash_stretch_y * step_squash_d
		mesh.scale.x = _base_scale.x * (1.0 + RUN_BOUNCE_SQUASH * 0.5 * absf(bounce_sin_d))
		mesh.scale.z = _base_scale.z * (1.0 + RUN_BOUNCE_SQUASH * 0.5 * absf(bounce_sin_d))
		mesh.position.y = bounce_y_d
		mesh.rotation.z = step_wobble_d
	else:
		_run_bounce_time = 0.0
		mesh.scale.y = _base_scale.y * _squash_stretch_y
		mesh.scale.x = _base_scale.x
		mesh.scale.z = _base_scale.z
		mesh.position.y = lerp(mesh.position.y, 0.0, delta * 15.0)
		mesh.rotation.z = lerp(mesh.rotation.z, 0.0, delta * 15.0)

	camera_is_airborne = not is_on_floor()
	camera_is_moving = velocity.x * velocity.x + velocity.z * velocity.z > 0.01
	_camera_base_target_prev = _camera_base_target_curr
	_camera_base_target_curr = _camera_base_target()

	if move_direction.length_squared() > 0.0025:
		var target_yaw := atan2(move_direction.x, move_direction.z)
		var yaw_result := _spring_angle(mesh.rotation.y, _mesh_yaw_velocity, target_yaw, 14.0, delta)
		mesh.rotation.y = yaw_result[0]
		_mesh_yaw_velocity = yaw_result[1]

	if camera_is_airborne:
		if velocity_y < 0.0:
			current_animation = "falling"
			_play_anim("falling")
		else:
			current_animation = "runningjump"
			_play_anim("runningjump")
	elif camera_is_moving:
		current_animation = "running"
		_play_anim("running")
	else:
		current_animation = "idle"
		_play_anim("idle")

	if is_on_floor():
		_demo_last_safe_position = global_position
		_demo_offground_timer = 0.0
	else:
		_demo_offground_timer += delta

func _demo_should_recover() -> bool:
	if global_position.y < _demo_home_center.y - DEMO_RECOVERY_FALL_DISTANCE:
		return true
	if _demo_offground_timer >= DEMO_RECOVERY_OFFGROUND_TIME and not is_on_floor():
		return true
	return false

func _recover_demo_agent() -> void:
	var recovery_pos := _demo_last_safe_position
	if recovery_pos == Vector3.ZERO:
		recovery_pos = _demo_home_center
	recovery_pos.y = maxf(recovery_pos.y, _demo_home_center.y) + DEMO_RECOVERY_RAISE_OFFSET

	global_position = recovery_pos
	velocity = Vector3.ZERO
	velocity_y = 0.0
	_demo_jump_timer = _demo_rng.randf_range(demo_jump_min_interval, demo_jump_max_interval)
	_demo_offground_timer = 0.0
	camera_is_airborne = false
	camera_is_moving = false
	current_animation = "idle"
	_play_anim("idle")
	
	# Reset health on recovery
	health = MAX_HEALTH
	_health_regen_timer = 0.0
	_is_dead = false
	_respawn_timer = 0.0
	# A recovery is a revive like any other: make sure a burn in progress cannot
	# leave the model invisible or invisible-but-solid.
	DeathDissolve.restore(self)

func _check_map_recovery() -> void:
	if global_position.y >= -5.0:
		return

	var now_ms := Time.get_ticks_msec()
	if now_ms - _last_recovery_ms < 750:
		return

	_last_recovery_ms = now_ms
	_is_dying_fall = false
	_critical_fall_timer = 0.0
	_is_sliding = false
	_slide_timer = 0.0
	_slide_direction = Vector3.ZERO
	_slide_camera_restore_active = false
	_jump_requested = false
	_air_horizontal_velocity = Vector3.ZERO
	velocity = Vector3.ZERO
	velocity_y = 0.0
	cam_rot_x = clamp(cam_rot_x, min_pitch, max_pitch)
	_dive_level = 0.0
	_landing_fov_kick = 0.0
	current_animation = "idle"
	_play_anim("idle")

	# Break the hold so a respawn does not drag the item across the map.
	if _is_local_holding_pickup():
		_drop_local_pickup()

	# Reset health on map recovery (fell off world)
	health = MAX_HEALTH
	_health_regen_timer = 0.0
	_is_dead = false
	_respawn_timer = 0.0
	DeathDissolve.restore(self)

	# Get spawn position - try root first, then search scene for spawn marker
	var spawn_pos: Vector3
	if root and root.has_method("get_local_spawn_position"):
		spawn_pos = root.get_local_spawn_position()
	else:
		# Search for myplayerswpanpoint marker in scene (PlayerManager export)
		var player_manager = get_tree().get_first_node_in_group("player_manager")
		if player_manager and player_manager.has_method("get_local_spawn_position"):
			spawn_pos = player_manager.get_local_spawn_position()
		else:
			spawn_pos = Vector3(0, 2, 0)
	
	global_position = spawn_pos

	_last_world_y = global_position.y
	_airborne_start_y = global_position.y
	_was_on_floor = true
	_update_global_player_shader_pos(true)
	_send_state_to_server(true)

func _start_landing_bob(fall_velocity: float) -> void:
	var impact_speed := absf(fall_velocity)
	if impact_speed < 4.5:
		return
	_landing_bob_strength = clamp((impact_speed - 4.5) / 12.0, 0.0, 1.0)
	_landing_bob_timer = LANDING_BOB_DURATION
	# Short FOV punch on hard landings: the harder the impact, the bigger the
	# flash, decaying back to normal over a fraction of a second in
	# _update_camera_visual.
	_landing_fov_kick = landing_fov_kick_max * (0.35 + 0.65 * _landing_bob_strength)

func _try_pickup():
	if not pickup_area:
		return
	var now = Time.get_ticks_msec()
	if now - last_pickup_request_ms < PICKUP_REQUEST_COOLDOWN_MS:
		return
	last_pickup_request_ms = now
	var bodies = pickup_area.get_overlapping_bodies()
	var best_target: RigidBody3D = null
	var shortest_dist: float = 999.0
	for body in bodies:
		if body is RigidBody3D and body != self and body.is_in_group("pickup_items"):
			var dist = global_position.distance_to(body.global_position)
			if dist < shortest_dist:
				shortest_dist = dist
				best_target = body
	if best_target == null:
		var entities: Array[RigidBody3D] = [
			_get_cached_chicken_node(),
		]
		var fallback_dist: float = ITEM_PICKUP_RADIUS
		for entity in entities:
			if entity != null and entity.is_in_group("pickup_items"):
				var dist = global_position.distance_to(entity.global_position)
				if dist < fallback_dist:
					fallback_dist = dist
					best_target = entity
	if best_target and root and root.ws and root.ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
		# Server-authoritative grab: the outline comes off with the press.
		_clear_grab_highlight()
		root.ws.send(MsgPack.pack({
			"type": "pickup_request",
			"item_id": best_target.name
		}))

func _drop_object():
	if not _is_local_holding_chicken():
		return
	if not root or not root.ws:
		return
	if root.ws.get_ready_state() != WebSocketPeer.STATE_OPEN:
		return
	var item_id = "Chicken"
	var throw_dir = -camera.global_transform.basis.z
	root.ws.send(MsgPack.pack({
		"type": "drop_request",
		"item_id": item_id,
		"throw_x": throw_dir.x * 5.0,
		"throw_y": max(1.0, throw_dir.y * 5.0),
		"throw_z": throw_dir.z * 5.0
	}))

func _is_local_holding_pickup() -> bool:
	return held_local_pickup != null and is_instance_valid(held_local_pickup) and held_local_pickup.has_method("is_being_held") and held_local_pickup.is_being_held()

# The objective chicken is carried and dropped like a plain pickup — it is never
# consumed as a power-up.
func _is_objective_item_mode(mode: int) -> bool:
	return mode == LocalPickup.PowerUpMode.CHICKEN

func _find_nearest_local_pickup() -> RigidBody3D:
	_refresh_local_pickup_nodes()
	var best: RigidBody3D = null
	var best_dist: float = LOCAL_PICKUP_RADIUS
	for node in _local_pickup_nodes:
		if not is_instance_valid(node):
			continue
		# Weapon pickups (LocalPickup2) share the minimap group but are grabbed by
		# their own finder below, never as a power-up.
		if node.has_method("is_weapon_pickup") and bool(node.call("is_weapon_pickup")):
			continue
		if not node.has_method("can_pick_up") or not node.can_pick_up():
			continue
		var dist: float = global_position.distance_to(node.global_position)
		if dist < best_dist:
			best_dist = dist
			best = node
	return best

# Rebuilds the cached pickup list after anything entered or left the tree. The
# group itself is only walked when that happened, not on every grab-range ask.
func _refresh_local_pickup_nodes() -> void:
	if not _local_pickup_nodes_dirty:
		return
	_local_pickup_nodes_dirty = false
	_local_pickup_nodes.clear()
	for node in get_tree().get_nodes_in_group(LocalPickup.GROUP):
		if node is RigidBody3D and is_instance_valid(node):
			_local_pickup_nodes.append(node)

func _on_tree_node_changed(_node: Node) -> void:
	_local_pickup_nodes_dirty = true
	_rideables_dirty = true

# LocalPickup items are never sent to the server, they are grabbed client side only.
func _try_pickup_local() -> bool:
	# 4-slot inventory: powerup and chicken/hand have dedicated slots.
	var now := Time.get_ticks_msec()
	if now - last_pickup_request_ms < PICKUP_REQUEST_COOLDOWN_MS:
		return false
	var target := _find_nearest_local_pickup()
	if target == null:
		return false
	var target_mode_value = target.get("power_up_mode")
	var target_mode := int(target_mode_value) if target_mode_value != null else LocalPickup.PowerUpMode.NONE
	var is_objective := _is_objective_item_mode(target_mode)
	if is_objective:
		if _is_local_holding_pickup():
			return false
	else:
		if held_powerup_pickup != null and is_instance_valid(held_powerup_pickup):
			return false
		if _active_power_up_remaining > 0.0:
			return false
	if not target.has_method("pick_up") or not target.pick_up(self):
		return false
	last_pickup_request_ms = now
	var mode_value = target.get("power_up_mode")
	var mode := int(mode_value) if mode_value != null else LocalPickup.PowerUpMode.NONE
	if is_objective:
		held_local_pickup = target
		selected_inventory_slot = InventorySlot.HAND
	else:
		held_powerup_pickup = target
		held_power_up_mode = mode
		selected_inventory_slot = InventorySlot.POWERUP
	_update_hud_power_up()
	_update_hud_inventory()
	return true

# --- WEAPONS (LocalPickup2) ---------------------------------------------
# Weapons use charges instead of timers: a pickup is grabbed, its hand mesh is
# revealed, and each Action press drains one charge from the HUD ring. At zero
# the mesh is hidden again and the pickup recycles to a far spot on the map.

func _is_ranged_weapon_kind(kind: int) -> bool:
	return kind in [LocalPickup2.WeaponKind.AK47, LocalPickup2.WeaponKind.GLOCK, LocalPickup2.WeaponKind.RPG]


func _is_melee_weapon_kind(kind: int) -> bool:
	return kind in [LocalPickup2.WeaponKind.SWORD, LocalPickup2.WeaponKind.KNIFE]


func _get_active_weapon_slot() -> int:
	if selected_inventory_slot == InventorySlot.RANGED:
		return InventorySlot.RANGED
	if selected_inventory_slot == InventorySlot.MELEE:
		return InventorySlot.MELEE
	# If a weapon slot has something and was last relevant, prefer it; but selection is explicit.
	return -1


func _get_active_weapon_kind() -> int:
	if selected_inventory_slot == InventorySlot.RANGED:
		return held_ranged_weapon_kind
	if selected_inventory_slot == InventorySlot.MELEE:
		return held_melee_weapon_kind
	return LocalPickup2.WeaponKind.NONE


func _set_active_weapon_kind(value: int) -> void:
	if selected_inventory_slot == InventorySlot.MELEE or _is_melee_weapon_kind(value):
		if selected_inventory_slot != InventorySlot.RANGED:
			held_melee_weapon_kind = value
			return
	held_ranged_weapon_kind = value


func _get_active_weapon_uses() -> int:
	if selected_inventory_slot == InventorySlot.RANGED:
		return held_ranged_weapon_uses
	if selected_inventory_slot == InventorySlot.MELEE:
		return held_melee_weapon_uses
	return 0


func _set_active_weapon_uses(value: int) -> void:
	if selected_inventory_slot == InventorySlot.MELEE:
		held_melee_weapon_uses = value
	else:
		held_ranged_weapon_uses = value


func _get_active_weapon_max_uses() -> int:
	if selected_inventory_slot == InventorySlot.RANGED:
		return held_ranged_weapon_max_uses
	if selected_inventory_slot == InventorySlot.MELEE:
		return held_melee_weapon_max_uses
	return 0


func _set_active_weapon_max_uses(value: int) -> void:
	if selected_inventory_slot == InventorySlot.MELEE:
		held_melee_weapon_max_uses = value
	else:
		held_ranged_weapon_max_uses = value


func _get_active_weapon_pickup() -> RigidBody3D:
	if selected_inventory_slot == InventorySlot.RANGED:
		return _held_ranged_weapon_pickup
	if selected_inventory_slot == InventorySlot.MELEE:
		return _held_melee_weapon_pickup
	return null


func _set_active_weapon_pickup(value: RigidBody3D) -> void:
	if selected_inventory_slot == InventorySlot.MELEE:
		_held_melee_weapon_pickup = value
	else:
		_held_ranged_weapon_pickup = value


func has_any_held_weapon() -> bool:
	return held_ranged_weapon_kind != LocalPickup2.WeaponKind.NONE \
		or held_melee_weapon_kind != LocalPickup2.WeaponKind.NONE


func _find_nearest_weapon_pickup() -> RigidBody3D:
	_refresh_local_pickup_nodes()
	var best: RigidBody3D = null
	var best_dist: float = LOCAL_PICKUP_RADIUS
	for node in _local_pickup_nodes:
		if not is_instance_valid(node):
			continue
		if not node.has_method("is_weapon_pickup") or not bool(node.call("is_weapon_pickup")):
			continue
		if not node.has_method("can_pick_up") or not node.can_pick_up():
			continue
		var dist: float = global_position.distance_to(node.global_position)
		if dist < best_dist:
			best_dist = dist
			best = node
	return best


func _try_pickup_weapon() -> bool:
	var now := Time.get_ticks_msec()
	if now - last_pickup_request_ms < PICKUP_REQUEST_COOLDOWN_MS:
		return false
	var target := _find_nearest_weapon_pickup()
	if target == null:
		return false
	var kind_value = target.get("weapon_kind")
	var kind := int(kind_value) if kind_value != null else LocalPickup2.WeaponKind.NONE
	var is_ranged := _is_ranged_weapon_kind(kind)
	var is_melee := _is_melee_weapon_kind(kind)
	if not is_ranged and not is_melee:
		return false
	# 4-slot inventory: ranged and melee can be held simultaneously.
	if is_ranged and held_ranged_weapon_kind != LocalPickup2.WeaponKind.NONE:
		return false
	if is_melee and held_melee_weapon_kind != LocalPickup2.WeaponKind.NONE:
		return false
	if not target.has_method("pick_up") or not target.pick_up(self):
		return false
	var total: int = 1
	if target.has_method("total_uses"):
		total = int(target.call("total_uses"))
	else:
		var uses_value = target.get("uses")
		total = int(uses_value) if uses_value != null else 1
	total = maxi(total, 1)
	if is_ranged:
		_held_ranged_weapon_pickup = target
		held_ranged_weapon_kind = kind
		held_ranged_weapon_max_uses = total
		held_ranged_weapon_uses = total
		selected_inventory_slot = InventorySlot.RANGED
	else:
		_held_melee_weapon_pickup = target
		held_melee_weapon_kind = kind
		held_melee_weapon_max_uses = total
		held_melee_weapon_uses = total
		selected_inventory_slot = InventorySlot.MELEE
	last_pickup_request_ms = now
	_set_weapon_visual(kind)
	_update_hud_power_up()
	_update_hud_inventory()
	return true


# Spends one charge. The last press hides the hand mesh and sends the pickup to
# a fresh spot so it is never re-grabbed where the player stood.
func _use_held_weapon() -> void:
	if held_weapon_kind == LocalPickup2.WeaponKind.NONE:
		return
	if held_weapon_uses <= 0:
		_clear_held_weapon(true)
		return
	# Melee stays one-swing-at-a-time: a hook cannot cancel itself. Guns do not
	# wait - see the `_weapon_action_active` branch below.
	if _weapon_action_active and held_weapon_kind in [
			LocalPickup2.WeaponKind.KNIFE, LocalPickup2.WeaponKind.SWORD]:
		return
	if is_local:
		var clip := ""
		match held_weapon_kind:
			LocalPickup2.WeaponKind.KNIFE, LocalPickup2.WeaponKind.SWORD:
				clip = "hook"
			LocalPickup2.WeaponKind.AK47, LocalPickup2.WeaponKind.GLOCK, LocalPickup2.WeaponKind.RPG:
				clip = "shoot"
		if clip != "":
			# Fire and forget: the clip's own timer puts the weapon away. A press
			# that lands during the previous clip starts a new one and the older
			# timer stands down by generation, so a burst never waits its turn.
			_play_weapon_action(clip)
		held_weapon_uses -= 1
		_update_hud_power_up()
		return
	held_weapon_uses -= 1
	_update_hud_power_up()
	if held_weapon_uses <= 0:
		_clear_held_weapon(true)


## Plays a one-shot weapon clip on the upper-body layer while the lower body
## keeps playing whatever movement animation is active (idle, running, sliding…).
##
## The BlendTree root wires movement → OneShot ← actions. Firing the OneShot
## overlays the action clip onto the upper-body bones only (filter_enabled),
## leaving legs untouched. `_handle_animations` keeps updating the movement
## machine throughout, so transitions like running→idle happen naturally.
func _play_weapon_action(clip: String) -> void:
	var length := _start_weapon_action(clip)
	if length < 0.0:
		return
	var generation := _weapon_action_generation
	await get_tree().create_timer(maxf(length, 0.05)).timeout
	# A shot fired during this clip already bumped the generation: that newer one
	# owns the hand and the lock now, so this timer must not put the gun away.
	if generation != _weapon_action_generation:
		return
	# Abort the OneShot so the movement machine reclaims the full body (upper +
	# lower). Without this the action clip loops and the torso stays frozen.
	anim_tree.set("parameters/action_shot/request", AnimationNodeOneShot.ONE_SHOT_REQUEST_ABORT)
	_weapon_action_active = false
	# Restore climb hip ownership when a climb-aim shot ends.
	if _is_climbing:
		_set_action_hips_filter(false)
	_set_weapon_drawn(false)
	# The last charge is spent on press, but the hand is only emptied here so the
	# final shot still gets its clip on screen.
	if is_local and held_weapon_kind != LocalPickup2.WeaponKind.NONE and held_weapon_uses <= 0:
		_clear_held_weapon(true)


## Everything a weapon action does on its first frame: pose lock, hand swap,
## effects (bullet, flash, kick) and the OneShot request. Returns the clip length
## in seconds, or -1 when the clip is missing.
##
## Split out of _play_weapon_action so a rapid second press can restart the shot
## without spawning a second coroutine that would later put the weapon away.
func _start_weapon_action(clip: String) -> float:
	if anim_player == null or not anim_player.has_animation(clip):
		return -1.0
	var anim := anim_player.get_animation(clip)
	# The hook state is retimed with a custom timeline (see _setup_anim_tree), so
	# its playback length is that timeline, not the clip's own length.
	var length := HOOK_PLAYBACK_SECONDS if clip == "hook" else anim.length
	# A shot is only 0.2 s: hold the final (aim) pose a beat longer so it reads.
	if clip == "shoot":
		length += SHOOT_END_HOLD
	# While climbing, aim-facing shots orient the whole mesh to camera (like
	# running), so the action can own hips normally; wall-facing climb keeps hips
	# with the climb clip to avoid the 180° spin.
	if _is_climbing:
		_set_action_hips_filter(not (clip == "shoot"))
	_weapon_action_generation += 1
	_weapon_action_active = true
	# Network sync: remotes replay the clip and the muzzle flash from this event.
	# It is sent on the same frame (see _frame_ticks/_send_state_to_server).
	_weapon_action_seq += 1
	_weapon_action_kind = ACTION_KIND_HOOK if clip == "hook" else ACTION_KIND_SHOOT
	# Snap climb aim immediately so the gun/marker don't flash the opposite/wall
	# facing for a frame before the climb loop applies camera-facing yaw.
	if _is_climbing and _weapon_action_kind == ACTION_KIND_SHOOT:
		var aim_dir := _camera_forward()
		aim_dir.y = 0.0
		if aim_dir.length_squared() > 0.0001:
			mesh.rotation.y = atan2(aim_dir.x, aim_dir.z)
	# The decoy is a RemotePlayer clone, so it replays the action locally instead
	# of waiting for a snapshot (there is none for a local swing).
	if _twin_decoy != null and is_instance_valid(_twin_decoy) and _twin_decoy.has_method("play_action"):
		_twin_decoy.call("play_action", _weapon_action_kind)
	# Drawn right before the first animated frame: the back copy disappears and
	# the hand copy appears for exactly as long as the clip runs.
	_set_weapon_drawn(true)
	# Fire the screen/world effects on the same frame the clip starts. Doing it
	# after the `await` would land the kick a third of a second late, which reads
	# as input lag rather than recoil.
	_trigger_weapon_fx(clip)
	# Quick mobile feedback test: a short haptic pulse on each local shot.
	if is_local and clip == "shoot" and (OS.has_feature("android") or OS.has_feature("ios")):
		Input.vibrate_handheld(40)
	# Travel the action state machine to the right clip, then fire the OneShot.
	# Re-firing while it is already running restarts the clip from the top.
	if _action_playback:
		_action_playback.travel(clip)
	anim_tree.set("parameters/action_shot/request", AnimationNodeOneShot.ONE_SHOT_REQUEST_FIRE)
	# For network sync: record which clip is playing so remotes can show it.
	current_animation = clip
	_anim_state_dirty = true
	return length


## The climb clip's Hips are swung half a turn round from every other clip,
## which is why the mesh gets CLIMB_MESH_YAW_OFFSET while attached to a wall.
## If the weapon layer kept overwriting Hips during a hook/shoot, that half turn
## would disappear and the model would snap around to face the camera. On a
## wall, Hips therefore stays owned by the climb loop and the action only
## overlays the spine/arms on top of it.
func _set_action_hips_filter(enabled: bool) -> void:
	if _action_oneshot == null:
		return
	_action_oneshot.set_filter_path(NodePath(ACTION_HIPS_FILTER_PATH), enabled)


# Drops the carried weapon state. When `recycle` is true the pickup is respawned
# somewhere far away; the hand mesh is always hidden.
func _clear_held_weapon(recycle: bool, slot: int = -1) -> void:
	var target_slot := slot
	if target_slot == -1:
		if selected_inventory_slot == InventorySlot.RANGED or selected_inventory_slot == InventorySlot.MELEE:
			target_slot = selected_inventory_slot
		elif held_ranged_weapon_kind != LocalPickup2.WeaponKind.NONE and held_melee_weapon_kind == LocalPickup2.WeaponKind.NONE:
			target_slot = InventorySlot.RANGED
		elif held_melee_weapon_kind != LocalPickup2.WeaponKind.NONE and held_ranged_weapon_kind == LocalPickup2.WeaponKind.NONE:
			target_slot = InventorySlot.MELEE
		else:
			target_slot = selected_inventory_slot

	var item: RigidBody3D = null
	if target_slot == InventorySlot.RANGED:
		item = _held_ranged_weapon_pickup
		held_ranged_weapon_kind = LocalPickup2.WeaponKind.NONE
		held_ranged_weapon_uses = 0
		held_ranged_weapon_max_uses = 0
		_held_ranged_weapon_pickup = null
	elif target_slot == InventorySlot.MELEE:
		item = _held_melee_weapon_pickup
		held_melee_weapon_kind = LocalPickup2.WeaponKind.NONE
		held_melee_weapon_uses = 0
		held_melee_weapon_max_uses = 0
		_held_melee_weapon_pickup = null
	else:
		return

	# Update visual based on currently selected weapon slot.
	var active_kind := _get_active_weapon_kind()
	_set_weapon_visual(active_kind)
	_update_hud_power_up()
	_update_hud_inventory()
	if not recycle or item == null or not is_instance_valid(item):
		return
	if item.has_method("deplete_and_respawn"):
		item.call("deplete_and_respawn", global_position)


# Shows exactly the weapon mesh of `kind`, carried on the back (NONE hides every
# weapon and both slots). The hand slot stays hidden until a swing or shot draws
# the weapon - see _set_weapon_drawn.
func _set_weapon_visual(kind: int) -> void:
	var carried_on_back := _has_weapon_back_slot()
	_show_weapon_on(WEAPON_BACK_ATTACH_PATH, kind)
	# A rig without a back slot (an older skin scene) keeps the weapon in the hand.
	_show_weapon_on(WEAPON_HAND_ATTACH_PATH, LocalPickup2.WeaponKind.NONE if carried_on_back else kind)
	# The twin decoy is a RemotePlayer clone of this rig: keep its copy in step so
	# the clone is armed the same way.
	if _twin_decoy != null and is_instance_valid(_twin_decoy) and _twin_decoy.has_method("show_remote_weapon"):
		_twin_decoy.call("show_remote_weapon", kind)


func _has_weapon_back_slot() -> bool:
	return get_node_or_null(WEAPON_BACK_ATTACH_PATH) != null


# Both attachment slots hold the same five models, so one table drives them.
# Hiding the slot itself is what keeps an empty rig cheap: the back slot also
# ships a knife and an RPG, which would otherwise ride every character's spine.
func _show_weapon_on(slot_path: String, kind: int) -> void:
	LocalPickup2.show_weapon_in_slot(self, slot_path, kind)


# A swing/shot needs the weapon in the hand: the back copy is hidden just before
# the clip starts and put back when it ends. Reads `held_weapon_kind` on the way
# out, so a weapon lost mid-swing (death, last charge) simply stays hidden.
func _set_weapon_drawn(drawn: bool) -> void:
	# Nothing to swap on a rig without a back slot: the hand already carries it.
	if not _has_weapon_back_slot():
		return
	_show_weapon_on(WEAPON_BACK_ATTACH_PATH, LocalPickup2.WeaponKind.NONE if drawn else held_weapon_kind)
	_show_weapon_on(WEAPON_HAND_ATTACH_PATH, held_weapon_kind if drawn else LocalPickup2.WeaponKind.NONE)


# Shows the weapon ANOTHER player is carrying, from the server's item state. It
# rides their back, the same way the local player's does between swings: a remote
# copy has no charges, HUD or input of its own.
func show_remote_weapon(kind: int) -> void:
	_set_weapon_visual(kind)


# On death the weapon is lost: mesh off, pickup recycled to a random spot.
func _drop_weapon_on_death() -> void:
	if held_weapon_kind == LocalPickup2.WeaponKind.NONE:
		return
	_clear_held_weapon(true)

func _drop_local_pickup() -> void:
	var drop_hand := selected_inventory_slot == InventorySlot.HAND and _is_local_holding_pickup()
	var drop_powerup := selected_inventory_slot == InventorySlot.POWERUP and held_powerup_pickup != null and is_instance_valid(held_powerup_pickup)
	var item: RigidBody3D = null
	if drop_hand:
		item = held_local_pickup
		held_local_pickup = null
		# only clear chicken mode if no powerup pickup remains; keep powerup mode for powerup slot
		if held_powerup_pickup == null or not is_instance_valid(held_powerup_pickup):
			if _is_objective_item_mode(held_power_up_mode):
				held_power_up_mode = LocalPickup.PowerUpMode.NONE
	elif drop_powerup:
		item = held_powerup_pickup
		held_powerup_pickup = null
		if not _is_local_holding_pickup():
			held_power_up_mode = LocalPickup.PowerUpMode.NONE
		else:
			# keep chicken mode if chicken still held
			var hm = held_local_pickup.get("power_up_mode") if held_local_pickup != null and is_instance_valid(held_local_pickup) else null
			held_power_up_mode = int(hm) if hm != null else LocalPickup.PowerUpMode.NONE
	else:
		# fallback: prefer hand objective, then powerup
		if _is_local_holding_pickup():
			item = held_local_pickup
			held_local_pickup = null
		elif held_powerup_pickup != null and is_instance_valid(held_powerup_pickup):
			item = held_powerup_pickup
			held_powerup_pickup = null
		held_power_up_mode = LocalPickup.PowerUpMode.NONE
	_update_hud_power_up()
	_update_hud_inventory()
	if item == null or not is_instance_valid(item):
		return
	if not item.has_method("drop"):
		return
	var throw_dir := Vector3.ZERO
	if camera != null:
		throw_dir = -camera.global_transform.basis.z
	if throw_dir.length_squared() < 0.0001:
		throw_dir = -global_transform.basis.z
	item.drop(throw_dir * LOCAL_PICKUP_THROW_STRENGTH)

# On death, an unused power-up is left exactly where the player fell, so it can
# be recovered on the spot. Unlike a manual drop it is not thrown along the
# camera direction, and unlike a used power-up it is never recycled to a random
# map spot. The holder is stripped of the pickup and its HUD slot.
func _drop_power_up_at_death() -> void:
	var items: Array[RigidBody3D] = []
	if held_local_pickup != null and is_instance_valid(held_local_pickup):
		items.append(held_local_pickup)
	if held_powerup_pickup != null and is_instance_valid(held_powerup_pickup):
		items.append(held_powerup_pickup)
	held_local_pickup = null
	held_powerup_pickup = null
	held_power_up_mode = LocalPickup.PowerUpMode.NONE
	_update_hud_power_up()
	_update_hud_inventory()
	for item in items:
		if item == null or not is_instance_valid(item):
			continue
		if not item.has_method("drop"):
			continue
		item.global_position = global_position
		item.drop(Vector3.ZERO)

# The server-tracked id of the pickup the local player is carrying, or "".
func _held_local_item_id() -> String:
	if held_local_pickup == null or not is_instance_valid(held_local_pickup):
		return ""
	if held_local_pickup.has_method("server_item_id"):
		return String(held_local_pickup.call("server_item_id"))
	return ""

# The server says another player now holds the item we were carrying (it was
# snatched). Drop the local claim silently — no drop_request, the server already
# decided who has it, and it will broadcast the item's new spot.
func release_item_if_holding(item_id: String) -> void:
	if held_local_pickup != null and is_instance_valid(held_local_pickup) and held_local_pickup.has_method("server_item_id"):
		if String(held_local_pickup.call("server_item_id")) == item_id:
			var item := held_local_pickup
			held_local_pickup = null
			if held_powerup_pickup == null or not is_instance_valid(held_powerup_pickup):
				held_power_up_mode = LocalPickup.PowerUpMode.NONE
			_update_hud_power_up()
			_update_hud_inventory()
			if item.has_method("release_silently"):
				item.call("release_silently")
			return
	if held_powerup_pickup != null and is_instance_valid(held_powerup_pickup) and held_powerup_pickup.has_method("server_item_id"):
		if String(held_powerup_pickup.call("server_item_id")) == item_id:
			var item := held_powerup_pickup
			held_powerup_pickup = null
			if held_local_pickup == null or not is_instance_valid(held_local_pickup):
				held_power_up_mode = LocalPickup.PowerUpMode.NONE
			_update_hud_power_up()
			_update_hud_inventory()
			if item.has_method("release_silently"):
				item.call("release_silently")
			return
	# A weapon shares the same single carried slot.
	if _held_weapon_pickup != null and is_instance_valid(_held_weapon_pickup):
		if not _held_weapon_pickup.has_method("server_item_id"):
			return
		if String(_held_weapon_pickup.call("server_item_id")) != item_id:
			return
		var weapon := _held_weapon_pickup
		held_weapon_kind = LocalPickup2.WeaponKind.NONE
		held_weapon_uses = 0
		held_weapon_max_uses = 0
		_held_weapon_pickup = null
		_set_weapon_visual(LocalPickup2.WeaponKind.NONE)
		_update_hud_power_up()
		if weapon.has_method("release_silently"):
			weapon.call("release_silently")

# Steps off any rideable before a power-up is consumed. The degen uses the CHOG
# button to dismount, so Action is free to start the power-up; without this the
# player would stay mounted and the power-up movement effects would be skipped.
func _dismount_before_power_up() -> void:
	if riding_vehicle == null or not is_instance_valid(riding_vehicle):
		return
	if riding_vehicle.has_method("exit_ride"):
		riding_vehicle.call("exit_ride")
	# The vehicle may have had a stale rider and skipped the callback; make sure
	# the player is detached either way.
	if riding_vehicle != null and is_instance_valid(riding_vehicle):
		exit_vehicle()

# Uses the held power-up pickup: it is consumed here and teleports to a random
# far-away spot on the map instead of being dropped at the player's feet, then
# its effect is applied.
func _use_held_power_up() -> void:
	var item := held_powerup_pickup
	var mode := held_power_up_mode
	if item != null and is_instance_valid(item):
		var pmv = item.get("power_up_mode")
		mode = int(pmv) if pmv != null else mode
	held_powerup_pickup = null
	# If chicken is still held, don't wipe its mode; otherwise clear.
	if held_local_pickup == null or not is_instance_valid(held_local_pickup):
		held_power_up_mode = LocalPickup.PowerUpMode.NONE
	else:
		var hm = held_local_pickup.get("power_up_mode")
		held_power_up_mode = int(hm) if hm != null else LocalPickup.PowerUpMode.NONE
	# Activate before refreshing the HUD so the caption can switch straight to the
	# running effect instead of flashing GRAB for a frame.
	_activate_power_up(mode)
	_update_hud_power_up()
	_update_hud_inventory()
	if item == null or not is_instance_valid(item):
		return
	# The SERVER owns where a used power-up reappears, so this only releases the
	# hold and tells the server to re-roll; the new spot arrives via the item
	# snapshot. Falls back to a local respawn for any unsynced pickup.
	if item.has_method("consume_for_server"):
		item.call("consume_for_server")
	elif item.has_method("consume_and_respawn"):
		item.call("consume_and_respawn", global_position)

# Applies the one-shot effect for a consumed power-up. Modes without an effect
# yet simply do nothing (the pickup is still consumed and recycled).
func _activate_power_up(mode: int) -> void:
	match mode:
		LocalPickup.PowerUpMode.SPEED_BURST:
			# RUSH: 2x run speed for 8 seconds.
			_start_timed_power_up(LocalPickup.PowerUpMode.SPEED_BURST, SPEED_BURST_DURATION)
		LocalPickup.PowerUpMode.TWIN:
			# TWIN: spawn a decoy clone that mirrors movement for 8 seconds.
			_start_timed_power_up(LocalPickup.PowerUpMode.TWIN, TWIN_DURATION)
			_spawn_twin_decoy()
		LocalPickup.PowerUpMode.SMOKE_GRENADE:
			# SMOG: 8 seconds during which the Action button drops smoke clouds.
			# Drop the first cloud immediately, right where the player used it.
			_start_timed_power_up(LocalPickup.PowerUpMode.SMOKE_GRENADE, SMOKE_DURATION)
			_smoke_drop_cooldown = 0.0
			_try_drop_smoke_cloud()
		LocalPickup.PowerUpMode.MEGA_LEAP:
			# LEAP: 8 seconds during which the Action button launches 4x jumps,
			# plus an immediate launch on use.
			_start_timed_power_up(LocalPickup.PowerUpMode.MEGA_LEAP, MEGA_LEAP_DURATION)
			_trigger_mega_leap()
		_:
			pass

# True while the timed MEGA_LEAP effect is still running.
func _is_mega_leap_active() -> bool:
	return _active_power_up_mode == LocalPickup.PowerUpMode.MEGA_LEAP and _active_power_up_remaining > 0.0

# Launches a 4x mega jump, one per time the player leaves the ground. The launch
# is deferred to the next physics step so the grounded "velocity_y = 0" reset
# can't cancel it. Mid-air presses during the LEAP window are ignored, so the
# player must land before the Action button launches another mega jump.
func _trigger_mega_leap() -> void:
	if not is_on_floor():
		return
	_mega_leap_pending = true

# Plays the near-death fall animation once when health drops to the critical
# threshold (5% of max), right before the health bar empties.
func _start_critical_fall() -> void:
	if _is_dying_fall or _is_action_locked():
		return
	_is_dying_fall = true
	var duration := CRITICAL_FALL_FALLBACK
	var fall_anim := anim_player.get_animation("fall") as Animation
	if fall_anim != null:
		duration = fall_anim.length
	_critical_fall_timer = duration
	_set_anim("fall")

# --- TWIN DECOY ---
# Spawns the TWIN decoy. It is a visual-only copy of the local player: the same
# skin scene is instanced, its physics nodes are stripped, and its visual children
# are re-parented onto a lightweight RemotePlayer node. That gives us an animated
# character we drive ourselves without it running player.gd's gameplay logic.
func _spawn_twin_decoy() -> void:
	_despawn_twin_decoy()
	if not is_inside_tree():
		return
	_roll_twin_randomness()
	var scene := _resolve_decoy_scene()
	if scene == null:
		return
	var source := scene.instantiate() as Node3D
	if source == null:
		return
	var applier := SkinApplier.new()
	applier.apply_skin(source, _resolve_decoy_skin_name())
	_strip_decoy_physics(source)
	var decoy: Node3D = REMOTE_PLAYER_SCRIPT.new()
	decoy.name = "TwinDecoy"
	for child in source.get_children():
		source.remove_child(child)
		child.owner = null
		decoy.add_child(child)
	source.queue_free()
	# Parent to the scene root so it lives and dies with the current scene and
	# never shows up where gameplay code expects an actual player node.
	var parent := get_tree().current_scene
	if parent == null:
		parent = get_parent()
	if parent == null:
		decoy.queue_free()
		return
	parent.add_child(decoy)
	decoy.set("display_name", "")  # no floating name over the decoy
	_twin_decoy = decoy
	_twin_decoy_mesh = decoy.get_node_or_null("Skeleton3D") as Node3D
	# A clone of this rig: carry whatever weapon the player currently holds.
	if decoy.has_method("show_remote_weapon"):
		decoy.call("show_remote_weapon", held_weapon_kind)
	_mirror_twin_decoy()


func _despawn_twin_decoy() -> void:
	if _twin_decoy != null and is_instance_valid(_twin_decoy):
		_twin_decoy.queue_free()
	_twin_decoy = null
	_twin_decoy_mesh = null


# Follows the player with a world-space offset frozen at spawn, and mirrors the
# player's rotation live so the clone faces the same way - spinning about its own
# axis rather than swinging around the player. Its animation state is kept in
# sync each step. Mirrors the decoy's own Skeleton3D (not the root) so the
# skeleton's authored scale is not applied a second time.
func _mirror_twin_decoy() -> void:
	if _twin_decoy == null or not is_instance_valid(_twin_decoy):
		_twin_decoy = null
		_twin_decoy_mesh = null
		return
	if _twin_decoy_mesh == null or not is_instance_valid(_twin_decoy_mesh):
		_twin_decoy_mesh = _twin_decoy.get_node_or_null("Skeleton3D") as Node3D
		if _twin_decoy_mesh == null:
			return
	var src := mesh.global_transform
	_twin_decoy_mesh.global_transform = Transform3D(src.basis, src.origin + _twin_world_offset)
	if _twin_decoy.has_method("set_animation_state"):
		_twin_decoy.call("set_animation_state", current_animation)


# Rolls the decoy's random side distance and bearing once per spawn and freezes
# the resulting world-space offset, so the clone keeps its distance and never
# swings around the player. Facing is mirrored live, not rolled.
func _roll_twin_randomness() -> void:
	var rng := RandomNumberGenerator.new()
	rng.randomize()
	var distance := rng.randf_range(TWIN_DECOY_DISTANCE_MIN, TWIN_DECOY_DISTANCE_MAX)
	var bearing := deg_to_rad(rng.randf_range(-TWIN_BEARING_JITTER_DEG, TWIN_BEARING_JITTER_DEG))
	var local_offset := Vector3(cos(bearing) * distance, 0.0, sin(bearing) * distance)
	_twin_world_offset = mesh.global_transform.basis.orthonormalized() * local_offset


func _resolve_decoy_scene() -> PackedScene:
	var path := scene_file_path
	if path.is_empty():
		path = TWIN_SKIN_SCENE_PATH
	return load(path) as PackedScene


# Uses the skin this player node actually wears, which apply_skin records on the
# node itself - so the duplicate matches in every flow (gameplay, lobby, skin
# cycled with T), not just where a root node exposes local_skin_name. Falls back
# to the gameplay root's skin name, then the default skin.
func _resolve_decoy_skin_name() -> String:
	var own := str(get_meta(SkinApplier.APPLIED_SKIN_META, ""))
	if own != "":
		return own
	if root != null:
		var skin_name = root.get("local_skin_name")
		if skin_name is String and not (skin_name as String).is_empty():
			return str(skin_name)
	return SkinApplier.DEFAULT_SKIN


# Removes every physics node so the decoy is purely visual and cannot collide,
# push the player, or trigger pickup areas.
func _strip_decoy_physics(node: Node) -> void:
	for child in node.get_children():
		if child is CollisionObject3D or child is CollisionShape3D or child is Area3D or child is RayCast3D:
			node.remove_child(child)
			child.queue_free()
			continue
		_strip_decoy_physics(child)


# --- SMOKE CLOUDS (SMOG) ---
# True while the SMOG effect's 8-second drop window is running.
func _is_smoke_active() -> bool:
	return _active_power_up_mode == LocalPickup.PowerUpMode.SMOKE_GRENADE and _active_power_up_remaining > 0.0


# Builds one throwaway smoke cloud so the first real drop doesn't hitch. The
# first cloud otherwise pays, on the frame Action is pressed, for generating its
# 64x64 noise sprite and for compiling its particle material's shader variant.
# Neither is huge alone, but together they read as a stutter right as the player
# uses the power-up. Off-screen geometry is culled before its material compiles,
# so the warm-up cloud is parked in front of the camera; it is kept fully
# transparent, so nothing shows. One-shot per process.
func _prewarm_smoke_cloud() -> void:
	if _smoke_prewarmed:
		return
	if DisplayServer.get_name() == "headless":
		return
	var camera := _resolve_camera_node()
	if camera == null:
		return
	var cloud := SMOKE_CLOUD_SCENE.instantiate() as Node3D
	if cloud == null:
		return
	_smoke_prewarmed = true
	cloud.call("setup", SMOKE_CLOUD_RADIUS, 1)
	cloud.call("set_warmup")
	var parent := get_tree().current_scene
	if parent == null:
		parent = get_parent()
	if parent == null:
		cloud.queue_free()
		return
	parent.add_child(cloud)
	# Two metres in front of the camera: inside the frustum, so it is drawn.
	cloud.global_position = camera.global_position - camera.global_transform.basis.z * 2.0
	# Give the renderer a couple of drawn frames to compile the material, then drop it.
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	if is_instance_valid(cloud):
		cloud.queue_free()


# Drops a smog cloud at the player's feet, if the drop cooldown has elapsed.
func _try_drop_smoke_cloud() -> void:
	if _smoke_drop_cooldown > 0.0:
		return
	_smoke_drop_cooldown = SMOKE_DROP_COOLDOWN
	var rng := RandomNumberGenerator.new()
	rng.randomize()
	var drop_position := global_position + Vector3(0.0, SMOKE_CLOUD_RADIUS * 0.3, 0.0)
	var spawn_seed := rng.randi()
	_spawn_smoke_cloud(drop_position, spawn_seed)
	_broadcast_fx("smoke", drop_position, spawn_seed, SMOKE_CLOUD_RADIUS)
	var audio := get_node_or_null("/root/Audio")
	if audio != null and audio.has_method("play_at"):
		audio.call("play_at", "smog_drop", drop_position)


# Tells the room about a world effect so every other client rebuilds it from the
# same position + seed. Uses the existing client_event -> /events feed (the room
# server republishes any client_event with a non-empty message), so no server
# change is needed. Events.gd routes `fx` to FX3D and drops the sender's echo,
# because the thrower already spawned the cloud locally.
func _broadcast_fx(id: String, world_position: Vector3, spawn_seed: int, radius: float) -> void:
	if root == null or not root.has_method("send_client_event"):
		return
	root.call("send_client_event", "fx", id, {
		"fx": id,
		# Godot's MsgPack.pack writes float64s little-endian, but the Rust room
		# server (rmp-serde) decodes MessagePack's big-endian floats. Raw x/y/z
		# therefore arrive byte-swapped and collapse to ~0, which put every
		# remote cloud at the world origin. Send centimetre ints like
		# update_state's qx/qy/qz so the values survive the wire unchanged.
		"qx": _quantize_pos(world_position.x),
		"qy": _quantize_pos(world_position.y),
		"qz": _quantize_pos(world_position.z),
		"seed": spawn_seed,
		"qradius": int(round(radius * POS_SCALE)),
	})


# Tells the room when a timed power-up starts or ends so other clients can draw
# the same aura and, for TWIN, a decoy. Ints only: Godot's MsgPack float64s are
# little-endian while the room server decodes big-endian (see _broadcast_fx).
func _broadcast_powerup(mode: int, active: bool, duration: float = 0.0) -> void:
	if root == null or not root.has_method("send_client_event"):
		return
	root.call("send_client_event", "powerup", "aura", {
		"mode": int(mode),
		"on": 1 if active else 0,
		"dur": int(round(duration * 1000.0)),
	})


# Network seam: the cloud is spawned through FX3D, the single world-effect host.
# The multiplayer version forwards the same position + seed as an `fx` event;
# every client calls FX3D.spawn_from_event() and rebuilds an identical cloud
# without touching the cloud itself.
func _spawn_smoke_cloud(world_position: Vector3, spawn_seed: int) -> void:
	var fx = FX3D_SCRIPT.ensure(null, FX3D_SCENE)
	if fx == null:
		return
	fx.spawn("smoke", world_position, {
		"seed": spawn_seed,
		"radius": SMOKE_CLOUD_RADIUS,
	})


# Starts (or replaces) the single timed power-up the HUD draws a ring for.
func _start_timed_power_up(mode: int, duration: float) -> void:
	# Leaving a TWIN effect for any other effect tears the decoy down.
	if mode != LocalPickup.PowerUpMode.TWIN:
		_despawn_twin_decoy()
	_active_power_up_mode = mode
	_active_power_up_duration = duration
	_active_power_up_remaining = duration
	# Wrap the player in the power-up aura for the whole usage window
	# (idempotent: a replacement effect just keeps the aura on).
	apply_powerup_visual(true)
	if _powerup_material != null:
		_powerup_material.set_shader_parameter(
			"tint", LocalPickup.POWER_UP_COLORS.get(mode, POWERUP_TINT))
	# Remote clients draw the same aura and, for TWIN, the decoy.
	_broadcast_powerup(mode, true, duration)
	if is_local:
		var audio := get_node_or_null("/root/Audio")
		if audio != null and audio.has_method("play_sfx"):
			audio.call("play_sfx", "powerup_activate")


# --- POWER-UP VISUAL (aura) ---
# Builds the shared powerup material once. Kept lazy-safe so it also works if
# _ready has not run yet or the shader failed to preload at parse time.
func _ensure_powerup_material() -> void:
	if _powerup_material != null:
		return
	var shader := POWERUP_SHADER as Shader
	if shader == null:
		return
	_powerup_material = ShaderMaterial.new()
	_powerup_material.shader = shader
	_powerup_material.set_shader_parameter("tint", POWERUP_TINT)
	_powerup_material.set_shader_parameter("AuraProgres", POWERUP_AURA_PROGRESS)


# Builds the aura quad once and parents it to the player. It is a separate,
# billboarded MeshInstance3D rather than a pass on the body meshes: a glow that
# wraps *around* the character cannot be produced by the character's own
# geometry (that only ever gives an outline). It is named so SkinApplier's
# MeshInstance3D sweep ignores it - that only matches body/cheek/crown/
# attachment/eye names - and is shadow-less, so it never costs an extra pass.
func _ensure_aura_node() -> MeshInstance3D:
	if _powerup_aura != null and is_instance_valid(_powerup_aura):
		return _powerup_aura
	_ensure_powerup_material()
	if _powerup_material == null:
		return null
	var quad := QuadMesh.new()
	quad.size = POWERUP_AURA_SIZE
	var aura := MeshInstance3D.new()
	aura.name = "powerup_aura"
	aura.mesh = quad
	aura.material_override = _powerup_material
	aura.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	aura.position = Vector3(0.0, POWERUP_AURA_HEIGHT, 0.0)
	aura.visible = false
	add_child(aura)
	_powerup_aura = aura
	return aura


# Compiles the death burn's shader on a throwaway frame, so the first death does
# not eat the stall. Measured on this machine: the first death frame goes from
# ~44-62 ms cold to ~14-24 ms warm, against a ~7-11 ms idle baseline, which keeps
# the stutter inside the 30fps frame budget instead of dropping one.
func _prewarm_death_dissolve() -> void:
	DeathDissolve.prewarm(self)


# Compiles the aura's shader on a throwaway frame, so the first real power-up
# never eats the stall. Same trick as _prewarm_smoke_cloud: culled geometry never
# compiles its material, so the quad is parked in front of the camera at zero
# strength - drawn, but fully transparent, so nothing shows - given two drawn
# frames, then put back on the player. One-shot per process.
func _prewarm_powerup_aura() -> void:
	if _powerup_prewarmed:
		return
	if DisplayServer.get_name() == "headless":
		return
	var aura := _ensure_aura_node()
	if aura == null:
		return
	if not is_inside_tree():
		return
	var camera := get_viewport().get_camera_3d()
	if camera == null:
		return
	_powerup_prewarmed = true
	_powerup_camera = camera
	_powerup_material.set_shader_parameter("AuraProgres", 0.0)
	aura.visible = true
	# Two metres in front of the camera: inside the frustum, so it is drawn.
	aura.global_position = camera.global_position - camera.global_transform.basis.z * 2.0
	aura.look_at(camera.global_position)
	await RenderingServer.frame_post_draw
	await RenderingServer.frame_post_draw
	if not is_instance_valid(aura):
		return
	_powerup_material.set_shader_parameter("AuraProgres", POWERUP_AURA_PROGRESS)
	# Put the quad back on the player; the next aim re-orients it.
	aura.position = Vector3(0.0, POWERUP_AURA_HEIGHT, 0.0)
	_powerup_aim_valid = false
	if _powerup_visual_active:
		_aim_aura_at_camera(true)
	else:
		aura.visible = false


# Turns the aura on for the whole usage window and hides it again when the
# effect ends. Entering/leaving only toggles `visible` - the quad and material
# are built once, so a later power-up allocates nothing.
func apply_powerup_visual(active: bool) -> void:
	if active:
		var aura := _ensure_aura_node()
		if aura == null:
			return
		# A prewarm may still be holding the aura at zero strength.
		_powerup_material.set_shader_parameter("AuraProgres", POWERUP_AURA_PROGRESS)
		_powerup_visual_active = true
		# Covers the (rare) case of a use landing mid-prewarm, while the quad is
		# still parked in front of the camera.
		aura.position = Vector3(0.0, POWERUP_AURA_HEIGHT, 0.0)
		aura.visible = true
		_aim_aura_at_camera(true)
	else:
		if not _powerup_visual_active:
			return
		_powerup_visual_active = false
		if _powerup_aura != null and is_instance_valid(_powerup_aura):
			_powerup_aura.visible = false


# Re-aims the aura while the effect runs. Throttled for low-end/mobile perf.
var _powerup_aim_tick: int = 0
func _maintain_powerup_visual() -> void:
	if not _powerup_visual_active:
		return
	_powerup_aim_tick = (_powerup_aim_tick + 1) % 3
	if _powerup_aim_tick != 0:
		return
	_aim_aura_at_camera()


# Faces the aura at the camera. look_at() points -Z at its target and the
# QuadMesh normal is +Z, so the node's -Z is aimed away from the camera.
func _aim_aura_at_camera(force: bool = false) -> void:
	if _powerup_aura == null or not is_instance_valid(_powerup_aura):
		return
	if not is_inside_tree():
		return
	if _powerup_camera == null or not is_instance_valid(_powerup_camera):
		_powerup_camera = get_viewport().get_camera_3d()
	if _powerup_camera == null:
		return
	var aura_pos := _powerup_aura.global_position
	var camera_pos := _powerup_camera.global_position
	if not force and _powerup_aim_valid \
			and aura_pos.is_equal_approx(_powerup_aim_from) \
			and camera_pos.is_equal_approx(_powerup_aim_at):
		return
	var to_camera := camera_pos - aura_pos
	if to_camera.length_squared() < 0.000001:
		return
	_powerup_aim_from = aura_pos
	_powerup_aim_at = camera_pos
	_powerup_aim_valid = true
	_powerup_aura.look_at(aura_pos - to_camera, Vector3.UP)

# HUD API: describes the running timed power-up, or an empty dictionary when none.
func get_active_power_up() -> Dictionary:
	if _active_power_up_mode == LocalPickup.PowerUpMode.NONE or _active_power_up_remaining <= 0.0:
		return NO_ACTIVE_POWER_UP
	return {
		"label": LocalPickup.POWER_UP_LABELS.get(_active_power_up_mode, ""),
		"color": LocalPickup.POWER_UP_COLORS.get(_active_power_up_mode, Color.WHITE),
		"remaining": _active_power_up_remaining,
		"duration": _active_power_up_duration,
	}


## True while the Action button is held with nothing else to do (the HUD shows
## PUMP): the player is sprint-pumping for 2x speed, draining stamina like carry.
func is_pump_sprinting() -> bool:
	return _pumping


## The Action button has nothing else to do this frame, so holding it can pump.
## Mirrors the PUMP caption gate; the pickable check is throttled because it
## queries physics.
func _action_is_idle_for_pump(delta: float) -> bool:
	if get_action_context_caption() != "":
		return false
	if _is_mega_leap_active() or _is_smoke_active():
		return false
	if held_weapon_kind != LocalPickup2.WeaponKind.NONE:
		return false
	if _is_local_holding_pickup() or held_power_up_mode != LocalPickup.PowerUpMode.NONE:
		return false
	if _is_local_holding_chicken():
		return false
	if _active_power_up_remaining > 0.0 and _active_power_up_mode != LocalPickup.PowerUpMode.NONE:
		return false
	_pump_poll_timer -= delta
	if _pump_poll_timer <= 0.0:
		_pump_poll_timer = PUMP_PICKABLE_POLL
		_pump_pickable_in_range = has_pickable_in_range()
	return not _pump_pickable_in_range

# HUD API: whether anything is close enough to grab right now -- power-ups and
# weapons alike. Runs off the cached pickup list, so the HUD can ask ten times a
# second without walking the scene tree.
func has_pickable_in_range() -> bool:
	_refresh_local_pickup_nodes()
	for node in _local_pickup_nodes:
		if not is_instance_valid(node):
			continue
		if global_position.distance_to(node.global_position) >= LOCAL_PICKUP_RADIUS:
			continue
		if node.has_method("can_pick_up") and node.can_pick_up():
			return true
	if pickup_area != null:
		for body in pickup_area.get_overlapping_bodies():
			if body is RigidBody3D and body != self and body.is_in_group("pickup_items"):
				return true
	var entities: Array[RigidBody3D] = [
		_get_cached_chicken_node(),
	]
	for entity in entities:
		if entity != null and entity.is_in_group("pickup_items") \
				and global_position.distance_to(entity.global_position) < ITEM_PICKUP_RADIUS:
			return true
	return false


func _update_grab_highlight(delta: float) -> void:
	if not is_local:
		return
	_grab_highlight_timer -= delta
	if _grab_highlight_timer > 0.0:
		return
	_grab_highlight_timer = GRAB_HIGHLIGHT_POLL
	_set_grab_highlight(_get_grab_highlight_target())


func _get_grab_highlight_target() -> Node3D:
	# Highlight only what the Action button would actually GRAB on press. Anything
	# that makes the press do something else (ride/exit, use a running or held
	# power, spend a weapon, drop what you carry) means the prompt is not GRAB.
	if not _is_movement_allowed():
		return null
	if get_action_context_caption() != "":
		return null
	if _is_mega_leap_active() or _is_smoke_active():
		return null
	if held_weapon_kind != LocalPickup2.WeaponKind.NONE:
		return null
	if _is_local_holding_pickup():
		return null
	if _is_local_holding_chicken():
		return null
	# A running timed effect owns the Action button caption, so it is not a GRAB.
	if _active_power_up_remaining > 0.0 and _active_power_up_mode != LocalPickup.PowerUpMode.NONE:
		return null

	var local_target := _find_nearest_local_pickup()
	if local_target != null:
		return local_target
	var weapon_target := _find_nearest_weapon_pickup()
	if weapon_target != null:
		return weapon_target
	return _find_nearest_objective_pickup()


func _find_nearest_objective_pickup() -> RigidBody3D:
	# Mirrors _try_pickup(): bodies inside the grab area first, then a direct
	# distance fallback for the chicken (server-authoritative).
	var best_target: RigidBody3D = null
	var shortest_dist: float = INF
	if pickup_area != null:
		for body in pickup_area.get_overlapping_bodies():
			if body is RigidBody3D and body != self and body.is_in_group("pickup_items"):
				var dist: float = global_position.distance_to(body.global_position)
				if dist < shortest_dist:
					shortest_dist = dist
					best_target = body
	if best_target == null:
		var fallback_dist: float = ITEM_PICKUP_RADIUS
		for entity in [_get_cached_chicken_node()]:
			if entity != null and is_instance_valid(entity) and entity.is_in_group("pickup_items"):
				var dist: float = global_position.distance_to(entity.global_position)
				if dist < fallback_dist:
					fallback_dist = dist
					best_target = entity
	return best_target


func _set_grab_highlight(target: Node) -> void:
	if target == _grab_highlight_target:
		# Same item: keep the outline in place. If it vanished, drop it.
		if target != null and not is_instance_valid(target):
			_clear_grab_highlight()
		return
	_clear_grab_highlight()
	if target == null or not is_instance_valid(target) or not is_instance_valid(self):
		return
	_grab_highlight_target = target
	_apply_grab_outline(target)


func _clear_grab_highlight() -> void:
	for node in _grab_highlight_nodes:
		if is_instance_valid(node):
			node.queue_free()
	_grab_highlight_nodes.clear()
	for tint in _grab_highlight_tints:
		var mesh_node: Variant = tint.get("node", null)
		if mesh_node is MeshInstance3D and is_instance_valid(mesh_node):
			(mesh_node as MeshInstance3D).material_override = tint.get("material_override", null)
	_grab_highlight_tints.clear()
	_grab_highlight_target = null


func _apply_grab_outline(target: Node) -> void:
	if GRAB_OUTLINE_SHADER == null:
		return
	var mat := ShaderMaterial.new()
	mat.shader = GRAB_OUTLINE_SHADER
	mat.set_shader_parameter("color", GRAB_OUTLINE_COLOR)
	mat.set_shader_parameter("size", GRAB_OUTLINE_SIZE)
	var yellow_mat := StandardMaterial3D.new()
	yellow_mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	yellow_mat.albedo_color = GRAB_OUTLINE_COLOR
	for mesh_instance in _collect_visible_meshes(target):
		if not is_instance_valid(mesh_instance) or mesh_instance.mesh == null:
			continue
		var outline := MeshInstance3D.new()
		outline.name = "GrabOutline"
		outline.mesh = mesh_instance.mesh
		outline.material_override = mat
		outline.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		mesh_instance.add_child(outline)
		_grab_highlight_nodes.append(outline)
	_tint_grab_markers(target, yellow_mat)


func _tint_grab_markers(node: Node, yellow_mat: Material) -> void:
	if node == null or not is_instance_valid(node):
		return
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		if mi.name in GRAB_MARKER_NAMES and mi.name != &"GrabOutline":
			_grab_highlight_tints.append({
				"node": mi,
				"material_override": mi.material_override,
			})
			mi.material_override = yellow_mat
	for child in node.get_children():
		_tint_grab_markers(child, yellow_mat)


func _collect_visible_meshes(node: Node) -> Array[MeshInstance3D]:
	var result: Array[MeshInstance3D] = []
	if node == null or not is_instance_valid(node):
		return result
	if node is MeshInstance3D:
		var mi := node as MeshInstance3D
		if mi.visible and mi.is_visible_in_tree() and mi.mesh != null and mi.name != "GrabOutline":
			result.append(mi)
	for child in node.get_children():
		result.append_array(_collect_visible_meshes(child))
	return result

# --- RIDING (local play only) ------------------------------------------------
## HUD API: the caption the Action button shows for a vehicle. "RIDE" when a
## rideable is close by, "EXIT" while the player is on board, empty otherwise.
func set_server_slow_remaining_ms(ms: float) -> void:
	_server_slow_remaining_ms = maxf(0.0, ms)

func get_action_context_caption() -> String:
	if riding_vehicle != null and is_instance_valid(riding_vehicle):
		if not _is_chog_rideable(riding_vehicle):
			return RIDE_EXIT_CAPTION
	if _nearest_rideable(false) != null:
		return RIDE_CAPTION
	if has_climb_offer() and not has_pickable_in_range():
		return "GRAB"
	return ""

## Called by the vehicle when the local player climbs in. The vehicle owns the
## movement from here on: the player is parked on its ride marker and stops
## colliding with the world so the chassis does not shove them around.
func enter_vehicle(vehicle: Node3D) -> void:
	if not is_local or vehicle == null:
		return
	if riding_vehicle == vehicle:
		return
	riding_vehicle = vehicle
	_ride_saved_layer = collision_layer
	_ride_saved_mask = collision_mask
	collision_layer = 0
	collision_mask = 0
	velocity = Vector3.ZERO
	velocity_y = 0.0
	# The camera pivots on the vehicle now, so the solved collision distance
	# (measured against the old pivot) has to be re-solved.
	_camera_collision_distance = 0.0
	if _is_climbing:
		end_climb(_climb_surface, false)
	if _is_sliding:
		_stop_slide()
	# Parked riders should sit still instead of freezing in whatever run/slide
	# pose they had when they pressed RIDE.
	_play_anim("idle")
	current_animation = "idle"
	# Degen parks the rider by setting the body yaw. The mesh keeps the player's
	# last facing as a local rotation, so zero it to face degen's +Z.
	if vehicle.has_method("get_ride_position"):
		mesh.rotation.y = 0.0
		_mesh_yaw_velocity = 0.0

## Called by the vehicle when the player gets out again.
func exit_vehicle() -> void:
	if riding_vehicle == null:
		return
	riding_vehicle = null
	collision_layer = _ride_saved_layer
	collision_mask = _ride_saved_mask
	velocity = Vector3.ZERO
	velocity_y = 0.0
	# Degen rotates the rider body to follow the mount. player.gd assumes the
	# body stays at yaw 0 and drives mesh.rotation.y as world yaw, so move any
	# accumulated body yaw into the mesh to keep facing correct after dismount.
	var body_yaw := global_rotation.y
	if absf(body_yaw) > 0.0001:
		var b := global_transform.basis.rotated(Vector3.UP, -body_yaw)
		global_transform = Transform3D(b, global_position)
		mesh.rotation.y += body_yaw
		_mesh_yaw_velocity = 0.0

## Handles ride on/off. chog_only=true means only CHOG rideables (e.g. degen).
func _try_ride_vehicle(chog_only: bool = false) -> bool:
	if riding_vehicle != null and is_instance_valid(riding_vehicle):
		if _is_chog_rideable(riding_vehicle) != chog_only:
			return false
		if riding_vehicle.has_method("exit_ride"):
			riding_vehicle.call("exit_ride")
		else:
			exit_vehicle()
		return true
	var vehicle := _nearest_rideable(chog_only)
	if vehicle == null:
		return false
	if vehicle.has_method("ride") and bool(vehicle.call("ride", self)):
		return true
	return false


func _is_chog_rideable(node: Node) -> bool:
	return node != null and is_instance_valid(node) and node.has_method("is_chog_ride") and bool(node.call("is_chog_ride"))

## The closest rideable vehicle this player may climb into.
func _nearest_rideable(chog_only: bool = false) -> Node3D:
	_refresh_rideables()
	var best: Node3D = null
	var best_dist: float = INF
	for node in _rideables:
		if not is_instance_valid(node) or node == self:
			continue
		if _is_chog_rideable(node) != chog_only:
			continue
		if not node.has_method("can_ride") or not bool(node.call("can_ride", self)):
			continue
		var dist: float = global_position.distance_to(node.global_position)
		if dist < best_dist:
			best_dist = dist
			best = node
	return best

## Rebuilds the cached rideable list after anything entered or left the tree.
func _refresh_rideables() -> void:
	if not _rideables_dirty:
		return
	_rideables_dirty = false
	_rideables.clear()
	for node in get_tree().get_nodes_in_group(&"rideable"):
		if node is Node3D and is_instance_valid(node):
			_rideables.append(node as Node3D)

## Keeps the rider glued to the vehicle's ride marker while on board.
func _follow_ride_marker() -> void:
	var vehicle := riding_vehicle
	if vehicle == null or not is_instance_valid(vehicle):
		exit_vehicle()
		return
	if vehicle.has_method("get_ride_position"):
		var ride_position: Vector3 = vehicle.call("get_ride_position")
		global_position = ride_position
		return
	if not vehicle.has_method("get_ride_marker"):
		return
	var marker: Marker3D = vehicle.call("get_ride_marker")
	if marker != null and is_instance_valid(marker):
		global_position = marker.global_position

# Shows the carried power-up or weapon (if any) on the HUD Action button.
# `duration` tells the HUD how long the held pickup's effect would run, so it can
# draw the countdown ring as a full "ready" ring while the pickup is carried.
# Weapons pass `uses_left`/`uses_total` instead: their ring drains by charges.
var _hud_inventory_connected := false

func _on_hud_inventory_slot_selected(slot_index: int) -> void:
	if not is_local:
		return
	selected_inventory_slot = clampi(slot_index, 0, 3)
	var active_kind := _get_active_weapon_kind()
	_set_weapon_visual(active_kind)
	_update_hud_power_up()
	_update_hud_inventory()


func _cycle_inventory_slot(direction: int) -> void:
	if not is_local:
		return
	var next := wrapi(selected_inventory_slot + direction, 0, 4)
	_on_hud_inventory_slot_selected(next)


func _update_hud_inventory() -> void:
	var hud := get_tree().get_first_node_in_group("hud_inventory")
	if hud == null or not is_instance_valid(hud):
		return
	if not hud.has_method("set_slot") or not hud.has_method("set_selected"):
		return
	if not _hud_inventory_connected and hud.has_signal("slot_selected"):
		var cb := Callable(self, "_on_hud_inventory_slot_selected")
		if not hud.is_connected("slot_selected", cb):
			hud.connect("slot_selected", cb)
		_hud_inventory_connected = true

	# 0 ranged, 1 melee, 2 hand/chicken, 3 powerup
	var ranged_title := "RNG"
	var ranged_icon: Texture2D = null
	var ranged_count := ""
	var ranged_empty := held_ranged_weapon_kind == LocalPickup2.WeaponKind.NONE
	if not ranged_empty:
		ranged_title = LocalPickup2.WEAPON_NODE_NAMES.get(held_ranged_weapon_kind, "RNG").to_upper()
		ranged_count = str(held_ranged_weapon_uses)

	var melee_title := "MLE"
	var melee_icon: Texture2D = null
	var melee_count := ""
	var melee_empty := held_melee_weapon_kind == LocalPickup2.WeaponKind.NONE
	if not melee_empty:
		melee_title = LocalPickup2.WEAPON_NODE_NAMES.get(held_melee_weapon_kind, "MLE").to_upper()
		melee_count = str(held_melee_weapon_uses)

	var hand_title := "HAND"
	var hand_icon: Texture2D = null
	var hand_count := ""
	var hand_empty := true
	if _is_local_holding_pickup():
		if held_local_pickup != null and is_instance_valid(held_local_pickup):
			var hm = held_local_pickup.get("power_up_mode")
			var hmi := int(hm) if hm != null else LocalPickup.PowerUpMode.NONE
			if _is_objective_item_mode(hmi):
				hand_title = "CHKN"
				if ResourceLoader.exists("res://assets/img/chick.png"):
					hand_icon = load("res://assets/img/chick.png")
			else:
				hand_title = "ITEM"
		else:
			hand_title = "ITEM"
		hand_empty = false

	var power_title := "PWR"
	var power_icon: Texture2D = null
	var power_count := ""
	var powerup_mode := held_power_up_mode
	if held_powerup_pickup != null and is_instance_valid(held_powerup_pickup):
		var pm = held_powerup_pickup.get("power_up_mode")
		powerup_mode = int(pm) if pm != null else powerup_mode
	var power_empty := powerup_mode == LocalPickup.PowerUpMode.NONE or _is_objective_item_mode(powerup_mode) or held_powerup_pickup == null or not is_instance_valid(held_powerup_pickup)
	if not power_empty:
		power_title = LocalPickup.POWER_UP_LABELS.get(powerup_mode, "PWR")
		if power_title.length() > 4:
			power_title = power_title.substr(0, 4)

	hud.call("set_slot", 0, ranged_icon, ranged_count, ranged_empty, ranged_title)
	hud.call("set_slot", 1, melee_icon, melee_count, melee_empty, melee_title)
	hud.call("set_slot", 2, hand_icon, hand_count, hand_empty, hand_title)
	hud.call("set_slot", 3, power_icon, power_count, power_empty, power_title)
	hud.call("set_selected", selected_inventory_slot)


func _update_hud_power_up() -> void:
	_update_hud_bullets()
	var buttons := _find_buttons_hud()
	if buttons == null or not buttons.has_method("show_power_up"):
		return
	var label := ""
	var color: Color = Color.WHITE
	var duration := 0.0
	var uses_left := -1
	var uses_total := 0
	var selected := selected_inventory_slot
	if selected == InventorySlot.RANGED or selected == InventorySlot.MELEE:
		if held_weapon_kind != LocalPickup2.WeaponKind.NONE:
			label = LocalPickup2.ACTION_CAPTION
			color = LocalPickup2.ACTION_COLOR
			duration = 0.0
			uses_left = held_weapon_uses
			uses_total = held_weapon_max_uses
	elif selected == InventorySlot.HAND:
		if _is_local_holding_pickup():
			label = "DROP"
			color = Color.WHITE
			duration = 0.0
	elif selected == InventorySlot.POWERUP:
		var pmode := held_power_up_mode
		if held_powerup_pickup != null and is_instance_valid(held_powerup_pickup):
			var pmv = held_powerup_pickup.get("power_up_mode")
			pmode = int(pmv) if pmv != null else pmode
		if held_powerup_pickup != null and is_instance_valid(held_powerup_pickup) and pmode != LocalPickup.PowerUpMode.NONE and not _is_objective_item_mode(pmode):
			if held_powerup_pickup.has_method("power_up_label"):
				label = str(held_powerup_pickup.call("power_up_label"))
				color = held_powerup_pickup.call("power_up_color")
			else:
				label = LocalPickup.POWER_UP_LABELS.get(pmode, "")
				color = LocalPickup.POWER_UP_COLORS.get(pmode, Color.WHITE)
			duration = _timed_duration_for(pmode)
	buttons.call("show_power_up", label, color, duration, uses_left, uses_total)
	_update_hud_inventory()

# How long the given power-up's effect runs once used, or 0 for pickups with no
# timed effect (they are consumed without a countdown).
func _timed_duration_for(mode: int) -> float:
	match mode:
		LocalPickup.PowerUpMode.SPEED_BURST:
			return SPEED_BURST_DURATION
		LocalPickup.PowerUpMode.TWIN:
			return TWIN_DURATION
		LocalPickup.PowerUpMode.SMOKE_GRENADE:
			return SMOKE_DURATION
		LocalPickup.PowerUpMode.MEGA_LEAP:
			return MEGA_LEAP_DURATION
	return 0.0


# ---------------------------------------------------------------------------
# CHOG room / button (gameplay feature removed, button repurposed)
# ---------------------------------------------------------------------------

func _is_chog_room() -> bool:
	if root == null:
		return false
	var match_id := str(root.get("local_match_id")).strip_edges()
	return match_id == CHOG_ROOM_ID

func _chog_can_activate() -> bool:
	return _is_chog_room() or _dev_cheat_unlocked


# Finds the HUD node that owns the Action button (buttons.gd). Only scanned once.
func _find_buttons_hud() -> Node:
	if _cached_buttons_hud != null and is_instance_valid(_cached_buttons_hud):
		return _cached_buttons_hud
	_cached_buttons_hud = null
	var hud := get_tree().root.find_child("Hud", true, false)
	if hud == null:
		return null
	var holder := hud.find_child("buttons_holder", true, false)
	if holder == null:
		return null
	for child in holder.get_children():
		if child.has_method("show_power_up"):
			_cached_buttons_hud = child
			break
	return _cached_buttons_hud


# Finds the HUD bullet counter (hud.tscn: Node3/CanvasLayer/bullets). Only scanned
# once; a HUD that is swapped or freed is found again on the next call.
func _find_bullets_label() -> Label:
	if _cached_bullets_label != null and is_instance_valid(_cached_bullets_label):
		return _cached_bullets_label
	_cached_bullets_label = null
	var hud := get_tree().root.find_child("Hud", true, false)
	if hud == null:
		return null
	_cached_bullets_label = hud.find_child("bullets", true, false) as Label
	return _cached_bullets_label


## Keeps the HUD bullet counter on the carried weapon: charges left / the magazine.
## Hidden when nothing is held, so the authored placeholder never sits on screen.
## Called wherever the held weapon changes (grab, every spent charge, drop).
func _update_hud_bullets() -> void:
	if not is_local:
		return
	var label := _find_bullets_label()
	if label == null:
		return
	if held_weapon_kind == LocalPickup2.WeaponKind.NONE:
		label.visible = false
		return
	label.visible = true
	label.text = "%d / %d" % [held_weapon_uses, held_weapon_max_uses]

# --- STORM ZONE ---
## The server shrinks the storm over the match. The damage zone is simulated
## here, so re-read the live centre/radius from the StormEye instead of trusting
## the values captured at spawn, or the damage boundary would stay at its
## starting size while the visible wall moved.
func _refresh_storm_zone() -> void:
	if _storm_eye == null or not is_instance_valid(_storm_eye):
		_storm_eye = get_tree().get_first_node_in_group("storm_eye")
	if _storm_eye == null:
		return
	if _storm_eye.has_method("get_storm_radius"):
		storm_radius = _storm_eye.get_storm_radius()
	if _storm_eye.has_method("get_storm_center"):
		storm_center = _storm_eye.get_storm_center()

# --- HEALTH SYSTEM ---
func take_damage(amount: float, source: Node = null, is_bullet: bool = false) -> void:
	if _is_dead:
		return
	# While riding degen, incoming damage hits the mount first. If the mount is
	# already dead, fall through so the rider can still be hurt. Storm damage is
	# sourced from the player itself: it chews through both the mount and the
	# rider, because a vehicle does not make the storm harmless. Bullets and
	# melee are still absorbed by the mount so the rider stays protected.
	if riding_vehicle != null and is_instance_valid(riding_vehicle) and riding_vehicle.has_method("take_damage"):
		var mount_dead := false
		if riding_vehicle.has_method("is_dead"):
			mount_dead = bool(riding_vehicle.call("is_dead"))
		if not mount_dead:
			riding_vehicle.call("take_damage", amount, source, is_bullet)
			if source != self:
				return
	if _health != null:
		_health.apply_damage(amount)
	else:
		health = maxf(0.0, health - amount)
		_health_regen_timer = HEALTH_REGEN_DELAY

	# Bullet hits pop a white confetti burst ("I got hit" / target-hit feedback).
	if is_bullet:
		_play_hit_confetti()

	# Flash the health bar on damage (cached reference from _ready; no per-hit tree search)
	if _cached_health_bar != null and not is_instance_valid(_cached_health_bar):
		_cached_health_bar = null
	if _cached_health_bar and _cached_health_bar.has_method("_on_damage_taken"):
		_cached_health_bar._on_damage_taken()
	
	var depleted := _health.is_depleted() if _health != null else health <= 0.0
	var critical := _health.is_critical() if _health != null else (health > 0.0 and health <= MAX_HEALTH * HEALTH_CRITICAL_FRACTION)
	if depleted:
		die()
	elif critical:
		_start_critical_fall()

func _find_health_bar() -> Node:
	var hud := get_tree().root.find_child("Hud", true, false)
	if hud == null:
		return null
	return hud.find_child("HealthBar", true, false)

func die() -> void:
	if _is_dead:
		return
	_is_dead = true
	_respawn_timer = RESPAWN_DELAY
	# Step off any rideable before the death burn. Otherwise the corpse keeps
	# riding degen/van through the respawn timer.
	if riding_vehicle != null and is_instance_valid(riding_vehicle):
		if riding_vehicle.has_method("exit_ride"):
			riding_vehicle.call("exit_ride")
		if riding_vehicle != null and is_instance_valid(riding_vehicle):
			exit_vehicle()
	if _fall_sound_player != null and is_instance_valid(_fall_sound_player):
		_fall_sound_player.stop()
		_fall_sound_player.queue_free()
		_fall_sound_player = null
	if is_local:
		var audio := get_node_or_null("/root/Audio")
		if audio != null and audio.has_method("play_sfx"):
			audio.call("play_sfx", "death")
	
	# Disable movement and input
	velocity = Vector3.ZERO
	velocity_y = 0.0
	
	# Drop held items
	if _is_local_holding_chicken():
		_drop_object()
	if _is_local_holding_pickup():
		# An unused power-up stays where the player died (never recycled to a
		# random spot) and the player is stripped of it.
		_drop_power_up_at_death()
	# A weapon is lost on death: the hand mesh goes away and its pickup is
	# recycled to a random spot on the map.
	_drop_weapon_on_death()
	
	# Burn the body away. The burn takes most of the respawn delay so the model
	# is gone before the player reappears at the spawn point.
	DeathDissolve.begin(self, RESPAWN_DELAY * 0.7)

	# Visual feedback - could add death animation here
	print("Player died! Respawning in ", RESPAWN_DELAY, "s...")

func respawn_at_spawn_point() -> void:
	if not _is_dead:
		return
	
	# Notify server of elimination (death) so it resets possession time.
	if root and root.has_method("send_client_event"):
		var fallen := display_name.strip_edges()
		if fallen == "":
			fallen = player_id.substr(0, 8)
		var death_line := "%s was eliminated" % fallen
		var connected: bool = root.get("connected") == true
		if connected:
			root.call("send_client_event", "eliminated", death_line, {})
		var bridge := get_tree().get_first_node_in_group("events_bridge") if get_tree() else null
		if bridge != null and bridge.has_method("show_local_event"):
			var stream_live := bridge.has_method("is_stream_connected") and bool(bridge.call("is_stream_connected"))
			if not connected or not stream_live:
				bridge.call("show_local_event", death_line)
	
	# Reset health
	health = MAX_HEALTH
	_health_regen_timer = 0.0
	_is_dead = false
	# Put the skin back before the player is visible again; the dissolve left the
	# model fully discarded.
	DeathDissolve.restore(self)
	
	# Reset stamina
	_stamina.reset()
	
	# Reset movement state
	velocity = Vector3.ZERO
	velocity_y = 0.0
	_is_sliding = false
	_slide_timer = 0.0
	_jump_requested = false
	_double_jump_available = false
	_double_jump_used = false
	_coyote_timer = 0.0
	_jump_buffer_timer = 0.0
	
	# Respawn at spawn point
	var spawn_pos: Vector3
	if root and root.has_method("get_local_spawn_position"):
		spawn_pos = root.get_local_spawn_position()
	else:
		# Search for myplayerswpanpoint marker in scene (PlayerManager export)
		var player_manager = get_tree().get_first_node_in_group("player_manager")
		if player_manager and player_manager.has_method("get_local_spawn_position"):
			spawn_pos = player_manager.get_local_spawn_position()
		else:
			spawn_pos = Vector3(0, 2, 0)
	
	global_position = spawn_pos
	_last_world_y = spawn_pos.y
	_airborne_start_y = spawn_pos.y
	_was_on_floor = true
	
	# Reset camera
	cam_rot_x = min_pitch
	cam_rot_y = deg_to_rad(90.0)
	camera_distance_current = camera_distance
	_camera_base_target_prev = global_transform.origin + Vector3(0, 1.5, 0)
	_camera_base_target_curr = _camera_base_target_prev
	_camera_follow_target = _camera_base_target_curr
	_camera_look_target = _camera_follow_target
	
	# Reset animation
	_is_dying_fall = false
	_critical_fall_timer = 0.0
	current_animation = "idle"
	_play_anim("idle")
	
	# Notify server of new position (only if in gameplay with WebSocket)
	if root and root.has_method("send_xp_update"):  # PlayerManager has this method
		_send_state_to_server(true)
	_update_global_player_shader_pos(true)
	
	print("Player respawned at ", spawn_pos)

func _on_damage_taken() -> void:
	# Called by health bar for visual feedback
	pass

func is_dead() -> bool:
	return _is_dead

func get_health() -> float:
	return health

func get_max_health() -> float:
	return MAX_HEALTH

func _is_local_holding_chicken() -> bool:
	if not root or not root.has_method("is_local_player_holding_chicken"):
		return false
	return root.is_local_player_holding_chicken()

var _spring_rv: Array = [0.0, 0.0]
var _spring_rv3: Array = [Vector3.ZERO, Vector3.ZERO]

func _spring_float(current: float, vel: float, target: float, sharpness: float, delta: float) -> Array:
	if absf(current - target) <= SPRING_SETTLE_EPSILON and absf(vel) <= SPRING_SETTLE_VELOCITY_EPSILON:
		_spring_rv[0] = target; _spring_rv[1] = 0.0
		return _spring_rv
	var omega := maxf(sharpness, 0.001)
	var x := current - target
	var exp_factor := exp(-omega * delta)
	var temp := (vel + omega * x) * delta
	var next_value := target + (x + temp) * exp_factor
	var next_velocity := (vel - omega * temp) * exp_factor
	if absf(next_value - target) <= SPRING_SETTLE_EPSILON and absf(next_velocity) <= SPRING_SETTLE_VELOCITY_EPSILON:
		_spring_rv[0] = target; _spring_rv[1] = 0.0
		return _spring_rv
	_spring_rv[0] = next_value; _spring_rv[1] = next_velocity
	return _spring_rv

func _spring_vec3(current: Vector3, vel: Vector3, target: Vector3, sharpness: float, delta: float) -> Array:
	var eps2 := SPRING_SETTLE_EPSILON * SPRING_SETTLE_EPSILON
	if current.distance_squared_to(target) <= eps2 and vel.length_squared() <= SPRING_SETTLE_VELOCITY_EPSILON * SPRING_SETTLE_VELOCITY_EPSILON:
		_spring_rv3[0] = target; _spring_rv3[1] = Vector3.ZERO
		return _spring_rv3
	var omega := maxf(sharpness, 0.001)
	var x := current - target
	var exp_factor := exp(-omega * delta)
	var temp := (vel + omega * x) * delta
	var next_value := target + (x + temp) * exp_factor
	var next_velocity := (vel - omega * temp) * exp_factor
	if next_value.distance_squared_to(target) <= eps2 and next_velocity.length_squared() <= SPRING_SETTLE_VELOCITY_EPSILON * SPRING_SETTLE_VELOCITY_EPSILON:
		_spring_rv3[0] = target; _spring_rv3[1] = Vector3.ZERO
		return _spring_rv3
	_spring_rv3[0] = next_value; _spring_rv3[1] = next_velocity
	return _spring_rv3

func _apply_bus_riding() -> void:
	if _bus_node != null and not is_instance_valid(_bus_node):
		_bus_node = null
	if _bus_node == null:
		# A failed "does this map have a bus?" lookup only needs retrying
		# occasionally; scanning the group every physics tick was pure waste on
		# maps that never spawn one.
		var now := Time.get_ticks_msec()
		if now < _bus_lookup_retry_at_msec:
			return
		_bus_lookup_retry_at_msec = now + BUS_LOOKUP_RETRY_MSEC
		_bus_node = get_tree().get_first_node_in_group("bus")
		if _bus_node:
			_bus_last_pos = _bus_node.global_position
			_bus_last_yaw = _bus_node.global_rotation.y
	if _bus_node == null:
		return
	var bus_pos := _bus_node.global_position
	var bus_yaw := _bus_node.global_rotation.y
	var to_bus := global_position - bus_pos
	var on_bus: bool = (
		absf(to_bus.y) < BUS_RIDE_HEIGHT
		and Vector2(to_bus.x, to_bus.z).length_squared() < BUS_RIDE_RADIUS * BUS_RIDE_RADIUS
	)
	if _is_riding_bus or on_bus:
		# Follow the bus's full transform delta, not just its translation: the
		# deck yaws as the bus circles, so a rider that only copied the position
		# would slowly rotate off the deck and end up hanging in the air.
		var offset := global_position - _bus_last_pos
		offset = offset.rotated(Vector3.UP, wrapf(bus_yaw - _bus_last_yaw, -PI, PI))
		global_position = bus_pos + offset
		_is_riding_bus = on_bus
		if on_bus:
			_zoom_cap_override = bus_zoom
		else:
			_zoom_cap_override = -1.0
	_bus_last_pos = bus_pos
	_bus_last_yaw = bus_yaw

func _zoom_cap_base() -> float:
	return bus_zoom if _zoom_cap_override >= 0.0 else max_zoom

func _camera_base_target() -> Vector3:
	# Riding a vehicle: orbit the vehicle, not the seat inside it. The pivot
	# follows the van as it drives, so the camera keeps working normally.
	if riding_vehicle != null and is_instance_valid(riding_vehicle):
		if riding_vehicle.has_method("get_ride_camera_target"):
			var ride_target: Vector3 = riding_vehicle.call("get_ride_camera_target")
			return ride_target
		return riding_vehicle.global_transform * ride_camera_pivot
	var height: float = 1.5 + (bus_camera_height_offset if _is_riding_bus else 0.0)
	return global_transform.origin + Vector3(0, height, 0)

func _apply_bus_camera_recenter(delta: float) -> void:
	if not _is_riding_bus or bus_camera_recenter_speed <= 0.0:
		return
	var to_target: Vector2 = bus_camera_look_target - Vector2(global_position.x, global_position.z)
	if to_target.length_squared() < 0.0001:
		return
	var target_yaw: float = atan2(-to_target.x, -to_target.y)
	cam_rot_y = lerp_angle(cam_rot_y, target_yaw, clampf(delta * bus_camera_recenter_speed, 0.0, 1.0))

func _spring_angle(current: float, vel: float, target: float, sharpness: float, delta: float) -> Array:
	var wrapped_target := current + angle_difference(current, target)
	return _spring_float(current, vel, wrapped_target, sharpness, delta)

func _handle_camera_gamepad(delta: float) -> void:
	var rx := Input.get_joy_axis(gamepad_index, JOY_AXIS_RIGHT_X)
	var ry := Input.get_joy_axis(gamepad_index, JOY_AXIS_RIGHT_Y)
	if abs(rx) > DEADZONE:
		cam_rot_y -= rx * 0.05 * delta * 60
	if abs(ry) > DEADZONE:
		cam_rot_x = clamp(cam_rot_x + ry * 0.05 * delta * 60, min_pitch, max_pitch)

func _update_dive_level(delta: float) -> void:
	# Continuous "skydive" camera blend: 0 on the ground, ramping toward 1 while
	# the player is actually airborne and falling from altitude. Every downstream
	# value (zoom, follow stiffness, FOV) is lerped through this, so leaving the
	# bus and hitting the ground eases instead of snapping at a hard height.
	var dive_target: float = 0.0
	if not is_on_floor() and velocity_y < 0.0:
		var band := maxf(dive_ramp_high - dive_ramp_low, 0.001)
		dive_target = clampf((global_position.y - dive_ramp_low) / band, 0.0, 1.0)
	_dive_level = move_toward(_dive_level, dive_target, delta * dive_ramp_speed)

func _update_camera_zoom(delta: float) -> void:
	_apply_bus_camera_recenter(delta)
	_update_dive_level(delta)
	var movement_allowed := _is_movement_allowed()
	var base_zoom_cap: float = _zoom_cap_base()
	var dive_zoom_cap: float = base_zoom_cap * 2.0
	# Running left/right/back drifts the player toward the near edge of the frame. A short spring
	# on the axis keeps the pull-back from stepping, which is what read as screen shake.
	var raw_retreat: float = 0.0
	if _dive_level <= 0.01 and not _is_riding_bus and current_animation != "falling":
		raw_retreat = camera_retreat_axis
	var retreat_result := _spring_float(_camera_retreat_smooth, _camera_retreat_velocity, raw_retreat, RETREAT_ZOOM_SMOOTHNESS, delta)
	_camera_retreat_smooth = retreat_result[0]
	_camera_retreat_velocity = retreat_result[1]
	var retreat_boost: float = _camera_retreat_smooth * move_zoom_out
	var zoom_ceiling: float = maxf(max_zoom_ceiling, dive_zoom_cap + retreat_boost)
	var ground_zoom: float = lerp(min_zoom, base_zoom_cap, 0.5)
	var state_zoom: float = min_zoom
	if current_animation == "falling":
		# The dive camera: high above the ground the view pulls back to frame the
		# fall (dive_zoom_cap), blending into the tight min_zoom tuck as the
		# player approaches the ground instead of switching at a hard height.
		state_zoom = lerp(min_zoom, dive_zoom_cap, _dive_level)
	elif camera_is_airborne:
		state_zoom = base_zoom_cap
	elif camera_is_moving:
		state_zoom = ground_zoom + retreat_boost
	elif not movement_allowed and root and root.has_method("is_waiting_for_players") and root.is_waiting_for_players():
		state_zoom = base_zoom_cap
	var target_distance: float = clamp(state_zoom + camera_distance_bias, min_zoom, zoom_ceiling)
	if _is_riding_bus:
		target_distance = bus_zoom
	if riding_vehicle != null and is_instance_valid(riding_vehicle):
		# Pull the camera back so the whole vehicle is in frame instead of the
		# inside of its body. Vehicles may override the distance (degen wants a
		# tighter shot than the van).
		if riding_vehicle.has_method("get_ride_camera_distance"):
			target_distance = float(riding_vehicle.call("get_ride_camera_distance"))
		else:
			target_distance = ride_camera_distance
	var distance_result := _spring_float(camera_distance_current, _camera_distance_velocity, target_distance, camera_smoothness, delta)
	camera_distance_current = distance_result[0]
	_camera_distance_velocity = distance_result[1]
	var altitude_zoom: float = clamp(global_transform.origin.y * altitude_zoom_factor, 0.0, zoom_ceiling - min_zoom)
	_effective_camera_distance = clamp(camera_distance_current + altitude_zoom, min_zoom, zoom_ceiling)
	_sin_cam_y = sin(cam_rot_y)
	_cos_cam_y = cos(cam_rot_y)
	_sin_cam_x = sin(cam_rot_x)
	_cos_cam_x = cos(cam_rot_x)

func _update_camera_collision_logic(delta: float) -> void:
	_camera_update_skip_frames += 1
	if _camera_update_skip_frames < 3:
		return
	_camera_update_skip_frames = 0
	var target_pos: Vector3 = _camera_follow_target
	var cam_dir := Vector3(_sin_cam_y * _cos_cam_x, _sin_cam_x, _cos_cam_y * _cos_cam_x)
	if cam_dir.length_squared() < 0.0001:
		cam_dir = Vector3.BACK
	var desired_pos: Vector3 = target_pos + cam_dir * _effective_camera_distance

	var space_state: PhysicsDirectSpaceState3D = get_world_3d().direct_space_state
	if not _camera_shape_query_ready:
		_camera_sphere_shape.radius = CAMERA_COLLISION_RADIUS
		_camera_shape_query.shape = _camera_sphere_shape
		_camera_shape_query.collision_mask = 1
		_camera_ground_ray_query.collision_mask = 1
		_camera_shape_query_ready = true

	# Exclude this player, carried chicken, and ridden vehicle.
	_camera_ray_exclude.clear()
	_camera_ray_exclude.append(get_rid())
	if _is_local_holding_chicken():
		var chicken_node: RigidBody3D = _get_cached_chicken_node()
		if chicken_node != null:
			_camera_ray_exclude.append(chicken_node.get_rid())
	if riding_vehicle != null and is_instance_valid(riding_vehicle) \
	and riding_vehicle is CollisionObject3D:
		_camera_ray_exclude.append((riding_vehicle as CollisionObject3D).get_rid())
	_camera_shape_query.exclude = _camera_ray_exclude
	_camera_ground_ray_query.exclude = _camera_ray_exclude

	# Sphere sweep from target to desired camera position. This is more robust
	# than a thin ray against terrain seams/edges.
	var target_collision_distance := _effective_camera_distance
	var motion := desired_pos - target_pos
	if motion.length_squared() > 0.000001:
		_camera_shape_query.transform = Transform3D(Basis.IDENTITY, target_pos)
		_camera_shape_query.motion = motion
		_camera_shape_query.margin = 0.0
		var cast := space_state.cast_motion(_camera_shape_query)
		if cast.size() >= 1:
			var safe_fraction := clampf(float(cast[0]), 0.0, 1.0)
			var hit_distance := _effective_camera_distance * safe_fraction
			if safe_fraction < 0.9999:
				target_collision_distance = maxf(0.05, hit_distance - CAMERA_COLLISION_MARGIN)
				_camera_collision_hold_timer = CAMERA_COLLISION_HOLD_TIME
				if _camera_collision_distance <= 0.0:
					_camera_collision_distance = target_collision_distance
				else:
					_camera_collision_distance = minf(_camera_collision_distance, target_collision_distance)
			else:
				_camera_collision_hold_timer = maxf(0.0, _camera_collision_hold_timer - delta * 2.0)
				if _camera_collision_hold_timer <= 0.0:
					_camera_collision_distance = move_toward(_camera_collision_distance, target_collision_distance, delta * 2.0 * CAMERA_COLLISION_RECOVERY_SPEED)

	# Ground-height clamp: prevent camera from going below terrain/world.
	var resolved_pos := target_pos + cam_dir * target_collision_distance
	_camera_ground_ray_query.from = resolved_pos + Vector3.UP * CAMERA_GROUND_RAY_UP
	_camera_ground_ray_query.to = resolved_pos + Vector3.DOWN * CAMERA_GROUND_RAY_DOWN
	var ground_hit: Dictionary = space_state.intersect_ray(_camera_ground_ray_query)
	if ground_hit.has("position"):
		var min_y := float((ground_hit.position as Vector3).y) + CAMERA_GROUND_CLEARANCE
		if resolved_pos.y < min_y:
			var clamped_distance := target_collision_distance
			if absf(cam_dir.y) > 0.0001:
				var solved_d := (min_y - target_pos.y) / cam_dir.y
				# Keep the camera on its orbit ray when possible; only accept a
				# solution that stays between target and current collision distance.
				if solved_d >= 0.05 and solved_d <= target_collision_distance:
					clamped_distance = solved_d
				else:
					# Can't solve along the ray without clipping; pull close as a safe fallback.
					clamped_distance = 0.05
			else:
				clamped_distance = 0.05
			target_collision_distance = maxf(0.05, clamped_distance)
			_camera_collision_distance = minf(_camera_collision_distance, target_collision_distance) if _camera_collision_distance > 0.0 else target_collision_distance
			_camera_collision_hold_timer = CAMERA_COLLISION_HOLD_TIME

	# Ensure we never exceed desired distance.
	_camera_collision_distance = clampf(_camera_collision_distance, 0.05, _effective_camera_distance)


func _update_camera_visual(delta: float) -> void:
	var interp := Engine.get_physics_interpolation_fraction()
	var raw_target_pos: Vector3 = _camera_base_target_prev.lerp(_camera_base_target_curr, interp)
	# While skydiving the camera has to track a fast-falling player, so it runs
	# several times stiffer than on the ground. Blended through _dive_level
	# instead of a hard height switch, so the approach to the ground eases off.
	var follow_omega := lerpf(lerpf(follow_sharpness, follow_sharpness_retreat, _camera_retreat_smooth), 80.0, _dive_level)
	var pos_smoothness := lerpf(camera_smoothness, camera_smoothness * 5.0, _dive_level)
	var look_smoothness := lerpf(camera_smoothness * 0.85, camera_smoothness * 0.85 * 5.0, _dive_level)
	var follow_result := _spring_vec3(_camera_follow_target, _camera_follow_velocity, raw_target_pos, follow_omega, delta)
	_camera_follow_target = follow_result[0]
	_camera_follow_velocity = follow_result[1]
	var target_pos: Vector3 = _camera_follow_target
	cam_rot_x = clamp(cam_rot_x, min_pitch, max_pitch)
	_sin_cam_x = sin(cam_rot_x)
	_cos_cam_x = cos(cam_rot_x)
	var cam_offset: Vector3 = Vector3(_sin_cam_y * _cos_cam_x, _sin_cam_x, _cos_cam_y * _cos_cam_x) 
	var camera_direction := cam_offset 
	if camera_direction.length_squared() < 0.0001:
		camera_direction = Vector3.FORWARD
	var desired_pos := target_pos + camera_direction * _camera_collision_distance
	if _landing_bob_timer > 0.0:
		var landing_progress: float = 1.0 - (_landing_bob_timer / LANDING_BOB_DURATION)
		var landing_t := 1.0 - landing_progress
		var landing_offset: float = _landing_bob_strength * 0.18 * landing_t * landing_t
		desired_pos.y -= landing_offset
	var position_result := _spring_vec3(camera.global_position, _camera_position_velocity, desired_pos, pos_smoothness, delta)
	camera.global_position = position_result[0]
	_camera_position_velocity = position_result[1]
	var look_result := _spring_vec3(_camera_look_target, _camera_look_target_velocity, target_pos, look_smoothness, delta)
	_camera_look_target = look_result[0]
	_camera_look_target_velocity = look_result[1]
	camera.look_at(_camera_look_target, Vector3.UP)
	# Dive FOV: falling fast from altitude widens the view (speed-scaled); a hard
	# landing adds a short FOV punch that decays back to the base FOV.
	_landing_fov_kick = maxf(0.0, _landing_fov_kick - delta * LANDING_FOV_DECAY)
	var fall_speed := -minf(velocity_y, 0.0)
	var speed_fraction := clampf(fall_speed / maxf(dive_fov_ref_speed, 0.001), 0.0, 1.0)
	var dive_fov := dive_fov_boost_max * _dive_level * speed_fraction
	var target_fov: float = fov + dive_fov + _landing_fov_kick
	var fov_result := _spring_float(camera.fov, _camera_fov_velocity, target_fov, camera_smoothness * 1.1, delta)
	camera.fov = fov_result[0]
	_camera_fov_velocity = fov_result[1]
	var dist_to_target: float = maxf(camera_distance_current, 0.001)
	var v_fov_rad: float = deg_to_rad(camera.fov)
	if _cached_viewport_size == Vector2.ZERO:
		_cached_viewport_size = get_viewport().get_visible_rect().size
	var aspect: float = _cached_viewport_size.x / max(1.0, _cached_viewport_size.y)
	var half_height: float = dist_to_target * tan(v_fov_rad / 2.0)
	var half_width: float = half_height * aspect
	camera.h_offset = -camera_screen_offset.x * half_width
	camera.v_offset = -camera_screen_offset.y * half_height
	# Last, so it sits on top of the solved follow pose and is fully rebuilt next
	# frame: the shake can never accumulate into the aim.
	_apply_camera_shake(delta)

func _quantize_pos(value: float) -> int:
	return int(round(value * POS_SCALE))

func _quantize_rot(value: float) -> int:
	return int(round(value * ROT_SCALE))

var _payload: Dictionary = {}
# (unused payload placeholders removed)

func _send_state_to_server(_force_send := false) -> void:
	# Only send if root is PlayerManager with active WebSocket
	if not root or not root.has_method("send_xp_update"):
		return
	if root.ws.get_ready_state() == WebSocketPeer.STATE_OPEN:
		root._last_server_position = global_transform.origin
		root._has_last_server_position = true
		var qx := _quantize_pos(global_transform.origin.x)
		var qy := _quantize_pos(global_transform.origin.y)
		var qz := _quantize_pos(global_transform.origin.z)
		var qrot := _quantize_rot(mesh.rotation.y)
		var anim_id := int(ANIM_NAME_TO_ID.get(current_animation, 0))
		_payload["type"] = "update_state"
		_payload["qx"] = qx
		_payload["qy"] = qy
		_payload["qz"] = qz
		_payload["qrot"] = qrot
		_payload["anim_id"] = anim_id
		_payload["slide"] = 1 if _is_sliding else 0
		_payload["skin"] = str(root.local_skin_name) if root != null else ""
		# Cosmetic weapon action: the other clients replay it when the counter moves.
		_payload["act"] = _weapon_action_kind
		_payload["act_seq"] = _weapon_action_seq
		_payload.erase("chicken")
		root.ws.send(MsgPack.pack(_payload))

func _update_global_player_shader_pos(force: bool = false) -> void:
	if not is_local:
		return
	if not force and global_position.distance_squared_to(_cached_shader_player_pos) < 0.0001:
		return
	_cached_shader_player_pos = global_position
	RenderingServer.global_shader_parameter_set("player_pos", global_position)

func set_animation_state(new_state: String):
	if is_local: return
	if new_state == current_animation: return
	current_animation = new_state
	_play_anim(new_state)

# True while the near-death fall animation is playing and must not be interrupted:
# the player stops and the run/idle states stay suppressed until it completes.
func _is_action_locked() -> bool:
	return _is_dying_fall

func _tick_footsteps(delta: float, move_dir: Vector3) -> void:
	if not is_local or _is_dead or _is_sliding or _is_climbing or _is_riding_bus:
		_footstep_timer = 0.0
		return
	if not is_on_floor():
		_footstep_timer = 0.0
		return
	if not _is_movement_allowed() or move_dir.length_squared() < 0.05:
		_footstep_timer = 0.0
		return
	_footstep_timer -= delta
	if _footstep_timer > 0.0:
		return
	_footstep_timer = FOOTSTEP_INTERVAL
	var audio := get_node_or_null("/root/Audio")
	if audio != null and audio.has_method("play_sfx"):
		var variant := (randi() % 4) + 1
		audio.call("play_sfx", "footstep_%02d" % variant, {"volume_db": -8.0})

func _handle_animations(move_dir: Vector3) -> void:
	if not is_local: return
	if _is_climbing:
		# Attached to a surface: the climb loop owns the pose. The climb branch in
		# _physics_process normally sets this; the guard covers any other caller.
		_set_anim("climb")
		return
	if _is_dying_fall:
		# Nearly dead: hold the fall animation for its full length.
		_set_anim("fall")
		return
	# During a weapon action (hook/shoot), the upper-body OneShot layer owns the
	# torso+arms. Movement animations must keep updating so the legs stay in sync
	# with actual movement (running, sliding, idle). No early return here.
	if _weapon_action_active:
		_last_world_y = global_position.y
	if not _is_movement_allowed():
		_set_anim("idle")
		_was_on_floor = is_on_floor()
		_last_world_y = global_position.y
		return
	if _is_sliding:
		_set_anim("runningslide")
		_last_world_y = global_position.y
		return
	var on_floor_now := is_on_floor()
	var current_y := global_position.y
	if on_floor_now:
		_was_on_floor = true
		_airborne_start_y = current_y
		_last_world_y = current_y
		var horizontal_speed_sq = velocity.x * velocity.x + velocity.z * velocity.z
		# Test movement intent, not just raw speed. A throttled player moves at a fraction
		# of SPEED and can fall under the 0.5 m/s this speed test requires, which would drop
		# them to idle mid-stride while they are clearly driving the character. Input keeps
		# the run loop alive at any throttle strength; the speed test is kept so residual
		# momentum still animates after input is released.
		if move_dir.length_squared() > 0.05 or horizontal_speed_sq > 0.25:
			_set_anim("running")
		else:
			_set_anim("idle")
		return
	if _was_on_floor:
		_airborne_start_y = current_y
	_was_on_floor = false
	var y_delta := current_y - _last_world_y
	var height_from_takeoff := current_y - _airborne_start_y
	var vertical_distance_from_takeoff: float = absf(height_from_takeoff)
	var is_falling: bool = ((velocity_y <= 0.0 and height_from_takeoff < 0.0 and vertical_distance_from_takeoff >= max_jump_height) or (y_delta < -0.01 and height_from_takeoff < 0.0 and vertical_distance_from_takeoff >= max_jump_height))
	if is_falling:
		_set_anim("falling")
	else:
		_set_anim("runningjump")
	_last_world_y = current_y

func _is_movement_allowed() -> bool:
	if root and root.has_method("is_match_running"):
		return root.is_match_running()
	return true

## Jump velocity for the local player, weakened while the stamina throttle is on so a
## tired player also jumps shorter. Read before the stamina block runs, so this uses
## last frame's throttle state, which is a one-frame lag and not worth reordering for.
func _current_jump_velocity() -> float:
	return JUMP_VELOCITY * _stamina.jump_multiplier()

func _get_cached_chicken_node() -> RigidBody3D:
	if _cached_chicken_node != null and is_instance_valid(_cached_chicken_node):
		return _cached_chicken_node
	if root and root.has_method("get_chicken_node"):
		var chicken = root.get_chicken_node()
		if chicken is RigidBody3D:
			_cached_chicken_node = chicken
			return _cached_chicken_node
	return null

func _update_fall_sound(prev_anim: String, next_anim: String) -> void:
	if not is_local:
		return
	var should_play := next_anim == "falling"
	var is_playing := _fall_sound_player != null and is_instance_valid(_fall_sound_player) and _fall_sound_player.playing
	if should_play and not is_playing:
		var audio := get_node_or_null("/root/Audio")
		if audio != null and audio.has_method("play_on"):
			_fall_sound_player = audio.call("play_on", "fall_loop", self, {"volume_db": -10.0, "max_distance": 30.0})
			if _fall_sound_player != null and is_instance_valid(_fall_sound_player):
				var stream = _fall_sound_player.stream
				if stream is AudioStreamWAV:
					stream.loop_mode = AudioStreamWAV.LOOP_FORWARD
					stream.loop_end = int(stream.get_length() * stream.mix_rate)
				_fall_sound_player.play()
	elif (not should_play) and is_playing:
		_fall_sound_player.stop()
		_fall_sound_player.queue_free()
		_fall_sound_player = null

func _set_anim(anim_name: String) -> void:
	if current_animation == anim_name:
		return
	var prev_anim := current_animation
	current_animation = anim_name
	_update_fall_sound(prev_anim, current_animation)
	# Mark it so the next _physics_process sends it right away (see the send block).
	_anim_state_dirty = true
	# "hook" and "shoot" live in the action state machine, not the movement one.
	# They are fired via the OneShot in _play_weapon_action; skip the movement travel.
	if anim_name == "hook" or anim_name == "shoot":
		return
	_play_anim(anim_name)

func _play_anim(anim_name: String) -> void:
	if anim_state_machine:
		anim_state_machine.travel(anim_name)

## Plays a full-body emote/flourish on top of the movement and weapon layers.
## The dashboard preview fires this on a randomized timer so the passive nad
## feels alive; gameplay can reuse it for an emote wheel later. Returns the clip
## length in seconds, or 0 when the clip is missing.
func play_emote(emote_name: String) -> float:
	if _emote_anim == null or _emote_oneshot == null or anim_tree == null:
		return 0.0
	var anim := anim_player.get_animation(emote_name)
	if anim == null:
		return 0.0
	_emote_anim.animation = emote_name
	anim_tree.set("parameters/emote_shot/request", AnimationNodeOneShot.ONE_SHOT_REQUEST_FIRE)
	return anim.length

func _start_slide(move_direction: Vector3, slide_from_touch: bool = false) -> void:
	_is_sliding = true
	_slide_timer = SLIDE_DURATION
	_slide_direction = move_direction.normalized()
	_slide_camera_restore_active = slide_from_touch
	current_animation = "runningslide"
	_anim_state_dirty = true
	_play_anim("runningslide")
	if is_local:
		var audio := get_node_or_null("/root/Audio")
		if audio != null and audio.has_method("play_sfx"):
			audio.call("play_sfx", "slide")

func _stop_slide() -> void:
	_is_sliding = false
	_slide_timer = 0.0
	_slide_direction = Vector3.ZERO
	_slide_camera_restore_active = false

func _refresh_touch_joystick() -> void:
	touch_joystick = get_tree().get_first_node_in_group("touch_joystick")

func _connect_joystick_signals() -> void:
	if touch_joystick == null:
		_refresh_touch_joystick()
	if touch_joystick and not touch_joystick.is_connected("camera_dragged", _on_joystick_camera_drag):
		touch_joystick.connect("camera_dragged", _on_joystick_camera_drag)

func _on_joystick_camera_drag(relative: Vector2) -> void:
	if not is_local:
		return
	joystick_orbit_pending += relative

func _apply_touch_orbit() -> void:
	var has_touch_orbit := touch_orbit_pending != Vector2.ZERO
	var has_joystick_orbit := joystick_orbit_pending != Vector2.ZERO
	if not has_touch_orbit and not has_joystick_orbit:
		return
	var touch_delta: Vector2 = touch_orbit_pending
	var joystick_delta: Vector2 = joystick_orbit_pending
	touch_orbit_pending = Vector2.ZERO
	joystick_orbit_pending = Vector2.ZERO
	if has_touch_orbit:
		touch_delta.x = clamp(touch_delta.x, -64.0, 64.0)
		touch_delta.y = clamp(touch_delta.y, -64.0, 64.0)
		cam_rot_y -= touch_delta.x * touch_orbit_sensitivity
		cam_rot_x = clamp(cam_rot_x + touch_delta.y * touch_orbit_sensitivity, min_pitch, max_pitch)
	if has_joystick_orbit:
		joystick_delta.x = clamp(joystick_delta.x, -joystick_orbit_clamp, joystick_orbit_clamp)
		joystick_delta.y = clamp(joystick_delta.y, -joystick_orbit_clamp, joystick_orbit_clamp)
		if joystick_orbit_invert_x: joystick_delta.x = -joystick_delta.x
		if joystick_orbit_invert_y: joystick_delta.y = -joystick_delta.y
		cam_rot_y -= joystick_delta.x * joystick_orbit_sensitivity
		cam_rot_x = clamp(cam_rot_x + joystick_delta.y * joystick_orbit_sensitivity, min_pitch, max_pitch)

func _apply_slide_camera_restore(delta: float) -> void:
	if not _slide_camera_restore_active:
		return
	var restore_weight: float = clampf(delta * 6.0, 0.0, 1.0)
	cam_rot_y = lerp_angle(cam_rot_y, _touch_slide_start_cam_rot_y, restore_weight)
	cam_rot_x = clampf(lerpf(cam_rot_x, _touch_slide_start_cam_rot_x, restore_weight), min_pitch, max_pitch)
	if absf(angle_difference(cam_rot_y, _touch_slide_start_cam_rot_y)) < 0.001 and absf(cam_rot_x - _touch_slide_start_cam_rot_x) < 0.001:
		_slide_camera_restore_active = false

func disable_character_shadows() -> void:
	for child in find_children("*", "MeshInstance3D", true):
		child.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF

func _spawn_flash() -> void:
	var viewport := get_viewport()
	if viewport == null:
		return
	var cam = viewport.get_camera_3d()
	if cam == null:
		return
	var old_canvas = cam.get_node_or_null("_spawn_flash_canvas")
	if old_canvas:
		old_canvas.queue_free()
	var overlay := ColorRect.new()
	overlay.color = Color(1, 1, 1, 1)
	overlay.mouse_filter = Control.MOUSE_FILTER_IGNORE
	overlay.size = viewport.get_visible_rect().size
	var canvas := CanvasLayer.new()
	canvas.name = "_spawn_flash_canvas"
	canvas.layer = 100
	canvas.add_child(overlay)
	cam.add_child(canvas)
	var tween := create_tween()
	tween.tween_property(overlay, "color:a", 0.0, 0.35)
	tween.tween_callback(canvas.queue_free)

# --- WEAPON SCREEN FX -----------------------------------------------------
# One table drives what a shot does to the camera, per weapon: the shoulder
# kick, the shake trauma and the full-screen tint.
#
# Nothing 3D is spawned per shot. The muzzle flash used to add an OmniLight3D
# and a billboard every trigger pull, and creating/destroying a light stalls the
# GL Compatibility renderer badly — that was the fire-rate bottleneck. Everything
# below is a few floats plus one tween on the two weapons that tint the screen.
#
#   cam_time     seconds the shoulder kick lasts
#   cam_zoom     camera distance multiplier at the peak (1 = none, <1 pushes in)
#   cam_fov      FOV delta at the peak (negative widens the view)
#   cam_behind   how far the aim is pulled toward the pre-shot yaw/pitch
#   shake        camera trauma added on fire/swing (0..1)
#   screen       alpha of the full-screen tint, 0 = none
#   damage       health removed by the bullet this shot spawns, 0 = no projectile
#   bullet_speed metres per second for that bullet
#   melee_reach  swing distance in metres for a weapon with no `bullet_speed`
#   flash_scale  size of the muzzle flash (1 = the scene's authored 0.4 m quad)
#
# Every gun uses the same recoil trauma, so the whole firearms feel is one number
# to tune. Melee swings are separate (lighter, they have no muzzle event).
const GUN_SHAKE_TRAUMA := 0.85
## Melee swing shape: a sphere `MELEE_HIT_RADIUS` wide, centred `MELEE_REACH` in
## front of the player at chest height. 1.6 m + 0.7 m radius is about arm's length
## past the body, so a swing hits what looks like it should hit.
const MELEE_REACH: float = 1.6
const MELEE_HIT_RADIUS: float = 0.7
const MELEE_HEIGHT: float = 1.0
const WEAPON_FIRE_FX := {
	LocalPickup2.WeaponKind.GLOCK: {
		"cam_time": 0.20, "cam_zoom": 0.87, "cam_fov": 1.2, "cam_behind": 0.08,
		"shake": GUN_SHAKE_TRAUMA,
		"screen": 0.0,
		"damage": 20.0, "bullet_speed": 130.0, "flash_scale": 0.7,
		# Aim assist: a forgiving cylinder around the shot line, with damage that
		# falls off with distance. Tuned per weapon so each gun has its own feel.
		"aim_radius": 1.1, "los_range": 70.0,
		"falloff_start": 12.0, "falloff_end": 55.0, "falloff_min": 0.35,
		# Pistol tracer: short, pale and a touch wider than the default, so it
		# reads at 130 m/s instead of vanishing between frames.
		"trail_width": 0.08, "trail_tip_width": 0.006, "trail_length": 12.0,
		"trail_time": 0.16, "trail_color": Color(1.0, 0.86, 0.5, 0.95),
	},
	LocalPickup2.WeaponKind.AK47: {
		"cam_time": 0.24, "cam_zoom": 0.83, "cam_fov": 1.6, "cam_behind": 0.11,
		"shake": GUN_SHAKE_TRAUMA,
		"screen": 0.03, "screen_color": Color(1.0, 0.76, 0.42, 0.03), "screen_time": 0.12,
		"damage": 34.0, "bullet_speed": 170.0, "flash_scale": 1.3,
		# Aim assist: tighter than the pistol, but reaches further before falling off.
		"aim_radius": 1.0, "los_range": 90.0,
		"falloff_start": 18.0, "falloff_end": 75.0, "falloff_min": 0.3,
		# Rifle tracer: the longest and fattest of the guns, orange like the flash.
		"trail_width": 0.1, "trail_tip_width": 0.007, "trail_length": 14.0,
		"trail_time": 0.18, "trail_color": Color(1.0, 0.68, 0.3, 0.95),
	},
	LocalPickup2.WeaponKind.RPG: {
		# A rocket pulls the camera BACK and widens the view: a blast, not recoil.
		"cam_time": 0.45, "cam_zoom": 1.14, "cam_fov": -2.6, "cam_behind": 0.16,
		"shake": GUN_SHAKE_TRAUMA,
		"screen": 0.14, "screen_color": Color(1.0, 0.60, 0.28, 0.14), "screen_time": 0.24,
		"damage": 110.0, "flash_scale": 2.0,
		# Aim assist: a wide cylinder, so a direct hit is forgiving. (The visual
		# rocket still flies; the LOS resolves player damage at fire time.)
		"aim_radius": 2.2, "los_range": 80.0,
		"falloff_start": 6.0, "falloff_end": 50.0, "falloff_min": 0.5,
		# Slow enough to read, and barely dropped: a heavy rocket, not a rifle round.
		"bullet_speed": 32.0, "gravity": 0.2,
		# Fat orange exhaust instead of a rifle tracer, plus a slow smoke plume that
		# keeps drifting after impact. The rocket itself is a bigger, greener shell.
		"trail_width": 0.16, "trail_tip_width": 0.02, "trail_length": 7.0,
		"trail_time": 0.22, "trail_color": Color(1.0, 0.55, 0.2, 0.8),
		"smoke": true, "smoke_amount": 90, "smoke_lifetime": 2.4, "smoke_size": 0.9,
		"smoke_color": Color(0.82, 0.80, 0.76, 0.55),
		"mesh_scale": 2.6, "mesh_tint": Color(0.9, 0.95, 0.85),
	},
	LocalPickup2.WeaponKind.KNIFE: {
		"cam_time": 0.18, "cam_zoom": 0.92, "cam_fov": 0.6, "cam_behind": 0.06,
		"shake": 0.24,
		"screen": 0.0,
		"damage": 55.0, "melee_reach": 1.6,
	},
	LocalPickup2.WeaponKind.SWORD: {
		"cam_time": 0.26, "cam_zoom": 0.88, "cam_fov": 1.0, "cam_behind": 0.08,
		"shake": 0.32,
		"screen": 0.0,
		"damage": 120.0, "melee_reach": 1.9,
	},
}

## Camera shake, applied as a non-destructive offset after the follow camera has
## been placed. Trauma decays linearly and drives the amplitude directly, so the
## shake starts at full punch on the fire frame and eases out. All numbers are
## per-weapon in WEAPON_FIRE_FX (`shake`) — this block is the global shape.
const CAM_SHAKE_DECAY: float = 2.4
const CAM_SHAKE_MAX_YAW_DEG: float = 2.0
const CAM_SHAKE_MAX_PITCH_DEG: float = 1.4
const CAM_SHAKE_MAX_ROLL_DEG: float = 2.4
const CAM_SHAKE_MAX_OFFSET: float = 0.07

## Brief over-the-shoulder zoom behind the player on weapon fire.
var _weapon_fire_cam_active: bool = false
var _weapon_fire_cam_t: float = 0.0
const WEAPON_FIRE_CAM_DUR: float = 0.32
const WEAPON_FIRE_CAM_ZOOM_MULT: float = 0.85
const WEAPON_FIRE_CAM_FOV_DROP: float = 1.5
const WEAPON_FIRE_CAM_BEHIND_BLEND: float = 0.12
var _weapon_fire_cam_saved_dist: float = 0.0
var _weapon_fire_cam_saved_fov: float = 0.0
var _weapon_fire_cam_saved_yaw: float = 0.0
var _weapon_fire_cam_saved_pitch: float = 0.0
# Per-shot overrides of the kick, taken from WEAPON_FIRE_FX.
var _weapon_fire_cam_dur: float = WEAPON_FIRE_CAM_DUR
var _weapon_fire_cam_zoom: float = WEAPON_FIRE_CAM_ZOOM_MULT
var _weapon_fire_cam_fov_drop: float = WEAPON_FIRE_CAM_FOV_DROP
var _weapon_fire_cam_behind: float = WEAPON_FIRE_CAM_BEHIND_BLEND

var _cam_shake_trauma: float = 0.0
var _cam_shake_time: float = 0.0
## Bullet scene, loaded on the first shot instead of at spawn.
var _bullet_scene_cache: PackedScene = null
var _bullet_scene_checked: bool = false
## The player's single muzzle flash, parented to the muzzle marker. Reused for
## every shot (see _play_muzzle_flash).
var _muzzle_flash: Node = null
var _muzzle_flash_checked: bool = false
var _muzzle_flash_scene_cache: PackedScene = null
# LOS hitscans deferred to physics frame (direct_space_state unavailable from _input).
var _pending_los_shots: Array[Dictionary] = []


func _weapon_fx_config(kind: int) -> Dictionary:
	var cfg: Variant = WEAPON_FIRE_FX.get(kind)
	if cfg is Dictionary:
		return cfg
	return WEAPON_FIRE_FX[LocalPickup2.WeaponKind.GLOCK]


## Called from `_play_weapon_action` the moment the weapon is drawn, so the kick,
## the bullet and the shake land with the first frame of the clip. Nothing is
## allocated here beyond the bullet itself and one CanvasLayer on tinted weapons.
func _trigger_weapon_fx(clip: String) -> void:
	if not is_local or held_weapon_kind == LocalPickup2.WeaponKind.NONE:
		return
	var cfg := _weapon_fx_config(held_weapon_kind)
	_trigger_weapon_fire_cam(held_weapon_kind)
	_add_camera_shake(cfg.get("shake", 0.1))
	if clip == "hook":
		# Knife/sword: the swing is the hit, no projectile. Auto-slide for momentum/feel.
		if held_weapon_kind == LocalPickup2.WeaponKind.KNIFE or held_weapon_kind == LocalPickup2.WeaponKind.SWORD:
			_pending_melee = cfg
			if is_on_floor() and not _is_sliding and _is_movement_allowed():
				var slide_dir := Vector3(velocity.x, 0.0, velocity.z)
				if slide_dir.length_squared() < 0.01:
					slide_dir = _aim_direction()
					slide_dir.y = 0.0
				if slide_dir.length_squared() > 0.01:
					_start_slide(slide_dir, false)
		return
	if clip != "shoot":
		return
	_fire_bullet(cfg)
	_play_muzzle_flash(float(cfg.get("flash_scale", 1.0)))
	var screen_alpha: float = cfg.get("screen", 0.0)
	if screen_alpha > 0.0 and camera != null:
		WeaponFX.spawn_screen_flash(camera, cfg.get("screen_color", Color(1, 1, 1, screen_alpha)), cfg.get("screen_time", 0.2))


## Projectile look keys copied from WEAPON_FIRE_FX onto the bullet before it enters
## the tree. Bullet._ready() builds the trail and the smoke from whatever is set,
## so the RPG can look and fly differently without a second bullet scene.
const BULLET_LOOK_KEYS: Array[String] = [
	"trail", "trail_width", "trail_tip_width", "trail_color", "trail_time", "trail_length",
	"smoke", "smoke_amount", "smoke_lifetime", "smoke_size", "smoke_color",
	"mesh_scale", "mesh_tint",
]


## Spawns one projectile at the muzzle Marker3D and sends it along the marker's
## -Z, i.e. wherever the gun is facing. Weapons with no `damage` in their row
## (knife, sword) spawn nothing.
##
## The camera plays no part: rotate the marker in the rig to aim, and the bullet
## follows the gun even when the camera looks somewhere else.
func _fire_bullet(cfg: Dictionary) -> void:
	var damage: float = cfg.get("damage", 0.0)
	if damage <= 0.0:
		return
	var packed := _bullet_scene()
	if packed == null:
		return
	var origin := _muzzle_position()
	var aim := _shot_direction()
	if is_local:
		var audio := get_node_or_null("/root/Audio")
		if audio != null and audio.has_method("play_sfx"):
			var sfx_id := "pistol_fire"
			match held_weapon_kind:
				LocalPickup2.WeaponKind.AK47:
					sfx_id = "ak_fire"
				LocalPickup2.WeaponKind.RPG:
					sfx_id = "rpg_fire"
				_:
					sfx_id = "pistol_fire"
			audio.call("play_sfx", sfx_id)
	if OS.is_debug_build() and not _shot_reported:
		_shot_reported = true
		print("[shot] origin=%s dir=%s marker=%s" % [
			origin, aim, WEAPON_MUZZLE_PATH if get_node_or_null(WEAPON_MUZZLE_PATH) != null else "<missing>"])
	# Aim assist (cylinder LOS): resolve in physics (space state unavailable from input).
	# Visual projectile still flies but must not double-hit a player.
	var aim_radius := float(cfg.get("aim_radius", 0.0))
	if aim_radius > 0.0:
		var los_range := float(cfg.get("los_range", 60.0))
		_pending_los_shots.append({
			"origin": origin,
			"aim": aim,
			"damage": damage,
			"los_range": los_range,
			"aim_radius": aim_radius,
			"falloff_start": float(cfg.get("falloff_start", 10.0)),
			"falloff_end": float(cfg.get("falloff_end", 50.0)),
			"falloff_min": float(cfg.get("falloff_min", 0.35)),
			"debug": debug_los_cylinder,
		})
		if debug_los_cylinder:
			_draw_los_debug(origin, aim, los_range, aim_radius)
	# One global time scale: the per-weapon speeds stay real, so turning the debug
	# knob back to 1.0 is all it takes to ship.
	var speed := float(cfg.get("bullet_speed", 120.0)) * maxf(bullet_speed_scale, 0.02)
	var debug_bullets := bullet_speed_scale < 1.0
	var bullet: Node = packed.instantiate()
	if bullet is RigidBody3D:
		# Per-weapon gravity: the rocket barely drops, rifle rounds keep the arc.
		(bullet as RigidBody3D).gravity_scale = float(cfg.get("gravity", bullet_gravity_scale))
	# Slow motion is a debug mode: the shot arcs to the floor and rests there long
	# enough to be seen, which is the only cheap proof a projectile really exists.
	# Bullet._ready() starts the timers, so every value must be set before add_child().
	if "lifetime" in bullet:
		bullet.set("lifetime", 12.0 if debug_bullets else float(bullet.get("lifetime")))
	if "linger_after_hit" in bullet:
		bullet.set("linger_after_hit", 4.0 if debug_bullets else 0.0)
	if "debug" in bullet:
		bullet.set("debug", debug_bullets)
	if "los_player_damage" in bullet:
		bullet.set("los_player_damage", aim_radius > 0.0)
	# Per-weapon look (fat slow rocket with a plume, thin tracer for the guns).
	# Set before add_child(): Bullet._ready() builds the trail and smoke from it.
	for key in BULLET_LOOK_KEYS:
		if cfg.has(key) and key in bullet:
			bullet.set(key, cfg[key])
	var host := get_tree().current_scene
	if host == null:
		host = get_tree().root
	host.add_child(bullet)
	if bullet.has_method("launch"):
		bullet.call("launch", origin, aim, speed, damage, self)
	elif bullet is RigidBody3D:
		# A bullet.tscn without the Bullet script: still fire it, just without
		# damage, instead of dropping the shot on the floor.
		var body := bullet as RigidBody3D
		body.global_position = origin
		body.linear_velocity = aim * speed
		body.add_collision_exception_with(self)


## Where a shot leaves the gun: the muzzle Marker3D, else the hand slot, else the
## chest. Resolved per shot because the hand slot is rebuilt on every skin swap.
func _muzzle_position() -> Vector3:
	var marker := get_node_or_null(WEAPON_MUZZLE_PATH) as Node3D
	if marker != null:
		return marker.global_position
	var hand := get_node_or_null(WEAPON_HAND_ATTACH_PATH) as Node3D
	if hand != null:
		return hand.global_position
	return global_position + Vector3.UP * 1.35


## Loaded once, on the first shot. A missing scene warns once and disables bullets
## rather than erroring on every trigger pull.
func _bullet_scene() -> PackedScene:
	if _bullet_scene_cache != null:
		return _bullet_scene_cache
	if _bullet_scene_checked:
		return null
	_bullet_scene_checked = true
	if not ResourceLoader.exists(BULLET_SCENE_PATH):
		push_warning("Bullet scene missing: %s (shots will deal no damage)" % BULLET_SCENE_PATH)
		return null
	_bullet_scene_cache = load(BULLET_SCENE_PATH) as PackedScene
	return _bullet_scene_cache


## The muzzle flash scene, loaded on the first shot and cached like the bullet.
func _muzzle_flash_scene() -> PackedScene:
	if _muzzle_flash_scene_cache != null:
		return _muzzle_flash_scene_cache
	if _muzzle_flash_checked:
		return null
	_muzzle_flash_checked = true
	if not ResourceLoader.exists(MUZZLE_FLASH_SCENE_PATH):
		push_warning("Muzzle flash scene missing: %s (shots fire without a flash)" % MUZZLE_FLASH_SCENE_PATH)
		return null
	_muzzle_flash_scene_cache = load(MUZZLE_FLASH_SCENE_PATH) as PackedScene
	return _muzzle_flash_scene_cache


## Restarts the player's single muzzle flash. Built on the first shot and only
## re-triggered after that: the old flash created a billboard and an OmniLight3D
## per shot, and that light churn is what stalled the Compatibility renderer.
## Rebuilt only if the rig (and the marker it hangs off) was swapped out.
##
## `size` scales the whole emitter, so a rocket flashes far wider than a pistol
## without a second scene: it is a node scale, not a rebuild.
func _play_muzzle_flash(size: float = 1.0) -> void:
	if _muzzle_flash != null and not is_instance_valid(_muzzle_flash):
		_muzzle_flash = null
	if _muzzle_flash == null:
		var marker := get_node_or_null(WEAPON_MUZZLE_PATH) as Node3D
		if marker == null:
			return
		var packed := _muzzle_flash_scene()
		if packed == null:
			return
		_muzzle_flash = packed.instantiate()
		marker.add_child(_muzzle_flash)
	(_muzzle_flash as Node3D).scale = Vector3.ONE * maxf(size, 0.05)
	if _muzzle_flash.has_method("flash"):
		_muzzle_flash.call("flash")


## One swing: the closest damageable body inside a short sphere in front of the
## player takes the hit. Offline, exactly like Bullet: when the server owns
## damage, swap the take_damage() call for a request.
##
## Must run inside a physics frame (it queries the physics space); the input path
## queues it through `_pending_melee` for that reason.
func _melee_strike(cfg: Dictionary) -> void:
	var damage: float = cfg.get("damage", 0.0)
	if damage <= 0.0:
		return
	if is_local:
		var audio := get_node_or_null("/root/Audio")
		if audio != null and audio.has_method("play_sfx"):
			audio.call("play_sfx", "knife_swing")
	var world := get_world_3d()
	if world == null:
		return
	var state := world.direct_space_state
	if state == null:
		return
	# Aim flat: a swing at waist height should not go into the floor because the
	# camera happened to be looking down.
	var forward := _aim_direction()
	forward.y = 0.0
	if forward.length_squared() < 0.0001:
		forward = -global_transform.basis.z
	forward = forward.normalized()
	var reach := float(cfg.get("melee_reach", MELEE_REACH))

	var sphere := SphereShape3D.new()
	sphere.radius = MELEE_HIT_RADIUS
	var query := PhysicsShapeQueryParameters3D.new()
	query.shape = sphere
	query.transform = Transform3D(Basis.IDENTITY,
			global_position + Vector3.UP * MELEE_HEIGHT + forward * reach)
	query.exclude = [get_rid()]
	query.collide_with_bodies = true
	query.collide_with_areas = false

	var best: Node = null
	var best_distance := INF
	for hit in state.intersect_shape(query, 16):
		var collider := hit.get("collider") as Node
		if collider == null:
			continue
		var target := _damage_owner(collider)
		if target == null or target == self or target == riding_vehicle:
			continue
		var point: Vector3 = hit.get("point", global_position)
		var distance := global_position.distance_squared_to(point)
		if distance < best_distance:
			best_distance = distance
			best = target
	# Fallback for non-physics targets (e.g. match remotes are Node3D): a short
	# range/arc check against LOS candidates so melee still connects.
	if best == null:
		var swing_center := global_position + Vector3.UP * MELEE_HEIGHT + forward * reach
		for t in Bullet._los_candidates(self, get_tree()):
			if t == null or t == self or t == riding_vehicle or not is_instance_valid(t):
				continue
			if t.has_method("is_remote_player") and t.get("_is_dead") == true:
				continue
			if not (t is Node3D):
				continue
			var tc: Vector3 = Bullet._los_center(t)
			var flat := (tc - global_position)
			flat.y = 0.0
			if flat.length() > reach + MELEE_HIT_RADIUS + 0.6:
				continue
			if flat.length_squared() > 0.001 and forward.dot(flat.normalized()) < 0.15:
				continue
			var d := swing_center.distance_to(tc)
			if d < best_distance:
				best_distance = d
				best = t
	if best != null:
		best.call("take_damage", damage, self)


## Nearest node at or above `node` that owns a take_damage() method, or null. The
## collider is usually a hitbox, not the actor itself.
func _damage_owner(node: Node) -> Node:
	var current := node
	while current != null:
		if current.has_method("take_damage"):
			return current
		current = current.get_parent()
	return null


## Where the camera is looking, flattened to a unit vector. MELEE ONLY: bullets
## follow the muzzle marker, never the camera.
func _aim_direction() -> Vector3:
	var forward := _camera_forward()
	if forward != Vector3.ZERO:
		return forward
	return _body_forward()


## Where a shot goes: straight out of the muzzle marker's -Z. The direction comes
## from the rig alone, so the bullet goes where the gun is facing and the camera
## has no say at all. Rotate the marker in the editor to aim the gun.
##
## A rig with no marker falls back to the character's facing; a shot is never
## dropped on the floor and never follows the camera.
func _shot_direction() -> Vector3:
	var marker := get_node_or_null(WEAPON_MUZZLE_PATH) as Node3D
	if marker != null:
		var direction := -marker.global_transform.basis.z
		if direction.length_squared() > 0.0001:
			return direction.normalized()
	return _body_forward()


## The camera's look direction, or zero when there is no usable camera. Cameras
## mounted on the player itself (the lobby's character preview) are ignored: they
## look AT the character, so aiming along them would fire at the player's face.
func _camera_forward() -> Vector3:
	if camera == null or not is_instance_valid(camera) or _is_preview_camera(camera):
		return Vector3.ZERO
	var forward := -camera.global_transform.basis.z
	if forward.length_squared() <= 0.0001:
		return Vector3.ZERO
	return forward.normalized()


## The character's facing. The body node itself never rotates: the Skeleton3D turns
## instead (mesh.rotation.y = atan2(move.x, move.z)), which puts the rig's +Z on the
## movement direction. This model is authored facing +Z - its left foot sits on +X,
## which only holds for +Z forward - so +Z is forward here, not Godot's usual -Z.
## Used only when there is no camera and no marker.
func _body_forward() -> Vector3:
	if mesh != null and is_instance_valid(mesh):
		var dir := mesh.global_transform.basis.z
		if dir.length_squared() > 0.0001:
			return dir.normalized()
	return global_transform.basis.z.normalized()


## A preview rig is a camera parented under the player (lobby.tscn/Player/Camera3D)
## or one tagged with the "aim_preview" group. Gameplay cameras are always outside
## the player, e.g. PlayerManager/Camera3D.
func _is_preview_camera(which: Camera3D) -> bool:
	if which == null or not is_instance_valid(which):
		return true
	if which == self or is_ancestor_of(which):
		return true
	return which.is_in_group(&"aim_preview")


## Debug tool: draws the exact line the next bullet will take. Off cost is a single
## branch per tick.
func _update_shot_line() -> void:
	if not show_shot_line or not is_local:
		if _aim_line != null:
			_aim_line.visible = false
		return
	if _aim_line == null:
		_build_shot_line()
	var from := _muzzle_position()
	var direction := _shot_direction()
	var end := from + direction * maxf(shot_line_length, 0.1)
	_aim_line.visible = true
	_aim_line_mesh.clear_surfaces()
	_aim_line_mesh.surface_begin(Mesh.PRIMITIVE_LINES)
	_aim_line_mesh.surface_add_vertex(from)
	_aim_line_mesh.surface_add_vertex(end)
	# Short cross at the far end so the direction reads at a glance.
	var side := direction.cross(Vector3.UP)
	if side.length_squared() < 0.0001:
		side = Vector3.RIGHT
	side = side.normalized() * 0.35
	_aim_line_mesh.surface_add_vertex(end - side)
	_aim_line_mesh.surface_add_vertex(end + side)
	_aim_line_mesh.surface_end()


func _build_shot_line() -> void:
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_color = Color(1.0, 0.95, 0.25)
	material.no_depth_test = true
	material.disable_receive_shadows = true

	_aim_line_mesh = ImmediateMesh.new()
	_aim_line = MeshInstance3D.new()
	_aim_line.name = "ShotLine"
	_aim_line.mesh = _aim_line_mesh
	_aim_line.material_override = material
	_aim_line.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	# World-space vertices: the line must not swim with the animation.
	_aim_line.top_level = true
	add_child(_aim_line)


# Starts a brief over-the-shoulder zoom behind the player on weapon fire, using
# the held weapon's row from WEAPON_FIRE_FX.
func _trigger_weapon_fire_cam(kind: int = -1) -> void:
	if not is_local or camera == null or not is_instance_valid(camera):
		return
	var cfg := _weapon_fx_config(kind)
	if not _weapon_fire_cam_active:
		_weapon_fire_cam_saved_dist = camera_distance_current
		_weapon_fire_cam_saved_fov = camera.fov
		_weapon_fire_cam_saved_yaw = cam_rot_y
		_weapon_fire_cam_saved_pitch = cam_rot_x
	_weapon_fire_cam_active = true
	_weapon_fire_cam_t = 0.0
	_weapon_fire_cam_dur = maxf(0.05, float(cfg.get("cam_time", WEAPON_FIRE_CAM_DUR)))
	_weapon_fire_cam_zoom = float(cfg.get("cam_zoom", WEAPON_FIRE_CAM_ZOOM_MULT))
	_weapon_fire_cam_fov_drop = float(cfg.get("cam_fov", WEAPON_FIRE_CAM_FOV_DROP))
	_weapon_fire_cam_behind = float(cfg.get("cam_behind", WEAPON_FIRE_CAM_BEHIND_BLEND))


# Updates the weapon fire camera kick each physics frame.
func _update_weapon_fire_cam(delta: float) -> void:
	if not _weapon_fire_cam_active or camera == null or not is_instance_valid(camera):
		return
	_weapon_fire_cam_t += delta
	if _weapon_fire_cam_t >= _weapon_fire_cam_dur:
		_weapon_fire_cam_active = false
		return
	var t: float = _weapon_fire_cam_t / _weapon_fire_cam_dur
	var kick: float = sin(t * PI) * weapon_fx_intensity
	var target_dist: float = _weapon_fire_cam_saved_dist * lerp(1.0, _weapon_fire_cam_zoom, kick)
	# Don't let normal camera zoom override during the kick
	camera_distance_current = lerp(_weapon_fire_cam_saved_dist, target_dist, kick)
	camera.fov = lerp(_weapon_fire_cam_saved_fov, _weapon_fire_cam_saved_fov - _weapon_fire_cam_fov_drop, kick * 0.4)
	# Stay very close to current aim, just tighten slightly
	cam_rot_y = lerp_angle(cam_rot_y, _weapon_fire_cam_saved_yaw, kick * _weapon_fire_cam_behind)
	cam_rot_x = lerp(cam_rot_x, _weapon_fire_cam_saved_pitch, kick * _weapon_fire_cam_behind)


## Adds camera trauma (0..1). Stacking is clamped so a burst cannot go nuclear.
func _add_camera_shake(amount: float) -> void:
	if amount <= 0.0 or weapon_fx_intensity <= 0.0:
		return
	_cam_shake_trauma = clampf(_cam_shake_trauma + amount * weapon_fx_intensity, 0.0, 1.0)


## Applies the shake as an offset on top of the follow camera. Runs after
## `look_at`, so it never fights the aim: next frame rebuilds the transform from
## scratch and only the trauma value persists.
func _apply_camera_shake(delta: float) -> void:
	if _cam_shake_trauma <= 0.0 or camera == null or not is_instance_valid(camera):
		return
	_cam_shake_time += delta
	_cam_shake_trauma = maxf(0.0, _cam_shake_trauma - CAM_SHAKE_DECAY * delta)
	# Linear, not squared: per-weapon trauma is small (0.2–0.9), and squaring it
	# flattened everything under ~0.4 into an invisible twitch.
	var strength: float = _cam_shake_trauma
	if strength <= 0.0:
		return
	# Deterministic layered sines: cheap, continuous, and no RNG state to store.
	var t := _cam_shake_time
	var nx: float = sin(t * 47.0) * 0.6 + sin(t * 89.0) * 0.4
	var ny: float = sin(t * 53.0 + 1.7) * 0.6 + sin(t * 97.0 + 0.3) * 0.4
	var nr: float = sin(t * 41.0 + 2.4)
	var cam_basis := camera.global_transform.basis
	camera.global_position += cam_basis * Vector3(
		nx * CAM_SHAKE_MAX_OFFSET * strength,
		ny * CAM_SHAKE_MAX_OFFSET * strength,
		0.0
	)
	camera.rotate_object_local(Vector3.RIGHT, deg_to_rad(ny * CAM_SHAKE_MAX_PITCH_DEG * strength))
	camera.rotate_object_local(Vector3.UP, deg_to_rad(nx * CAM_SHAKE_MAX_YAW_DEG * strength))
	camera.rotate_object_local(Vector3.FORWARD, deg_to_rad(nr * CAM_SHAKE_MAX_ROLL_DEG * strength))


func _process_pending_los_shots() -> void:
	if _pending_los_shots.is_empty():
		return
	var shots := _pending_los_shots
	_pending_los_shots = []
	for shot in shots:
		if not is_instance_valid(self):
			return
		var los_hit: Node = Bullet.resolve_los_damage(self, shot["origin"], shot["aim"], shot["damage"],
				shot["los_range"], shot["aim_radius"],
				shot["falloff_start"], shot["falloff_end"], shot["falloff_min"])
		if los_hit != null and is_instance_valid(los_hit):
			var dead := bool(los_hit.get("_is_dead")) if los_hit.get("_is_dead") != null else false
			if not dead and los_hit.has_method("is_remote_player") == false \
			and not los_hit.has_method("is_degen") and "health" in los_hit:
				dead = float(los_hit.get("health")) <= 0.0
			if dead and not los_hit.has_method("is_degen"):
				var victim := ""
				if los_hit.get("display_name") != null:
					victim = str(los_hit.get("display_name"))
				_register_local_kill(victim)
		if bool(shot.get("debug", false)):
			print("[LOS-DBG] r=%.2f range=%.0f dmg=%.0f -> %s" % [
				float(shot["aim_radius"]), float(shot["los_range"]), float(shot["damage"]),
				str(los_hit.name) + ((" (%s)" % los_hit.get("display_name")) if los_hit != null and los_hit.get("display_name") != null else "") if los_hit != null else "none"
			])


# --- LOS cylinder (aim assist) target helpers ---

func is_remote_player() -> bool:
	return false


func get_los_center() -> Vector3:
	return global_position + Vector3.UP * 1.0


## Debug: draws the aim-assist cylinder for one shot (toggled by debug_los_cylinder).
func _draw_los_debug(origin: Vector3, dir: Vector3, length: float, radius: float) -> void:
	var host := get_tree().current_scene
	if host == null:
		return
	var mi := MeshInstance3D.new()
	mi.name = "LOSDebug"
	var cyl := CylinderMesh.new()
	cyl.top_radius = radius
	cyl.bottom_radius = radius
	cyl.height = maxf(length, 0.1)
	mi.mesh = cyl
	var mat := StandardMaterial3D.new()
	mat.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	mat.albedo_color = Color(1.0, 0.35, 0.1, 0.18)
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	mat.cull_mode = BaseMaterial3D.CULL_DISABLED
	mat.no_depth_test = true
	mi.material_override = mat
	host.add_child(mi)
	# CylinderMesh stands along +Y; rotate so +Y aligns with the shot direction.
	var up := dir.normalized()
	var ref := Vector3.UP if absf(up.dot(Vector3.UP)) < 0.98 else Vector3.RIGHT
	var right := ref.cross(up).normalized()
	var back := up.cross(right).normalized()
	mi.global_transform = Transform3D(right, up, back, origin + up * length * 0.5)
	get_tree().create_timer(0.22).timeout.connect(mi.queue_free)


# --- Bullet hit confetti (white, GPUParticles3D) ---
var _hit_confetti = null

func _play_hit_confetti() -> void:
	var fx = _get_hit_confetti()
	if fx == null or not is_instance_valid(fx):
		return
	if fx is GPUParticles3D:
		var p := fx as GPUParticles3D
		_apply_blood_hit_look(p)
		# Detach so a lethal hit can't hide the burst.
		var scene := get_tree().current_scene if get_tree() else null
		if scene != null and p.get_parent() != scene:
			if p.get_parent() == self:
				p.position = Vector3(0, 1.0, 0)
			p.reparent(scene)
			p.global_position = global_position + Vector3(0, 1.0, 0)
		elif p.get_parent() == self:
			p.position = Vector3(0, 1.0, 0)
		p.emitting = false
		p.restart()
		p.emitting = true
		if not p.finished.is_connected(_reclaim_hit_confetti):
			p.finished.connect(_reclaim_hit_confetti)


func _reclaim_hit_confetti() -> void:
	if _hit_confetti != null and is_instance_valid(_hit_confetti) and is_instance_valid(self):
		var p := _hit_confetti as GPUParticles3D
		if p.get_parent() != self:
			p.reparent(self)
		p.position = Vector3(0, 1.0, 0)


func _get_hit_confetti():
	if _hit_confetti != null and is_instance_valid(_hit_confetti):
		return _hit_confetti
	_hit_confetti = get_node_or_null("HitConfetti")
	if _hit_confetti == null:
		_hit_confetti = find_child("HitConfetti", true, false)
	if _hit_confetti == null:
		var created := GPUParticles3D.new()
		created.name = "HitConfetti"
		add_child(created)
		_hit_confetti = created
	_setup_hit_confetti(_hit_confetti)
	if _hit_confetti is GPUParticles3D:
		(_hit_confetti as GPUParticles3D).emitting = false
	return _hit_confetti


func _setup_hit_confetti(fx) -> void:
	if fx == null or not (fx is GPUParticles3D):
		return
	var p := fx as GPUParticles3D
	if p.has_meta("hit_fx_ready"):
		return
	p.one_shot = true
	p.explosiveness = 0.98
	p.amount = mini(maxi(p.amount, 36), 48)
	p.lifetime = 0.42
	p.local_coords = true
	p.visibility_aabb = AABB(Vector3(-3, -3, -3), Vector3(6, 6, 6))
	var mat := ParticleProcessMaterial.new()
	mat.direction = Vector3(1, 0, 0)
	mat.spread = 180.0
	mat.initial_velocity_min = 4.5
	mat.initial_velocity_max = 9.0
	mat.gravity = Vector3(0, -5.0, 0)
	mat.damping_min = 1.0
	mat.damping_max = 3.0
	mat.scale_min = 0.85
	mat.scale_max = 1.6
	p.process_material = mat
	var quad := QuadMesh.new()
	quad.size = Vector2(0.12, 0.12)
	var draw := StandardMaterial3D.new()
	draw.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	draw.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
	draw.vertex_color_use_as_albedo = true
	draw.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	quad.material = draw
	p.draw_pass_1 = quad
	p.set_meta("hit_fx_ready", true)
	p.set_meta("hit_mat", mat)
	p.set_meta("hit_draw", draw)
## Picks a representative color from this character's skin/meshes (cached).
func get_hit_fx_color() -> Color:
	if has_meta("hit_fx_color"):
		return get_meta("hit_fx_color")
	var c := Color(0.9, 0.85, 0.8, 1.0)
	for m in find_children("*", "MeshInstance3D", true, false):
		var mi := m as MeshInstance3D
		if mi == null or not mi.visible:
			continue
		var smat: Material = mi.material_override
		if smat == null:
			for s in range(mi.get_surface_override_material_count()):
				smat = mi.get_surface_override_material(s)
				if smat != null:
					break
		if smat == null and mi.mesh != null and mi.mesh.get_surface_count() > 0:
			smat = mi.mesh.surface_get_material(0)
		if smat is BaseMaterial3D:
			var ac: Color = (smat as BaseMaterial3D).albedo_color
			if ac.a > 0.05 and ac.get_luminance() > 0.02:
				c = ac
				break
		elif smat is ShaderMaterial:
			var found := false
			for k in ["albedo_color", "albedo", "base_color", "color", "tint", "skin_color"]:
				var v = (smat as ShaderMaterial).get_shader_parameter(k)
				if v is Color and (v as Color).a > 0.05:
					c = v; found = true; break
			if found: break
	set_meta("hit_fx_color", c)
	return c
func _apply_blood_hit_look(p: GPUParticles3D) -> void:
	# Recolor only (no allocations): victim's skin + a bit of random variation.
	_setup_hit_confetti(p)
	var base := get_hit_fx_color()
	var fx_color := base.lerp(base.lightened(randf_range(0.05, 0.45)), randf_range(0.25, 0.7))
	fx_color = (fx_color * Color(1.0, randf_range(0.92, 1.08), randf_range(0.85, 1.1))).clamp()
	fx_color.a = 1.0
	var mat = p.get_meta("hit_mat") if p.has_meta("hit_mat") else p.process_material
	if mat is ParticleProcessMaterial:
		(mat as ParticleProcessMaterial).color = fx_color
	var draw = p.get_meta("hit_draw") if p.has_meta("hit_draw") else (p.draw_pass_1.material if p.draw_pass_1 is QuadMesh else null)
	if draw is StandardMaterial3D:
		(draw as StandardMaterial3D).albedo_color = fx_color
func _build_hit_confetti() -> GPUParticles3D:
	var p := GPUParticles3D.new()
	p.name = "HitConfetti"
	p.emitting = false
	p.one_shot = true
	p.explosiveness = 0.98
	p.amount = 56
	p.lifetime = 0.45
	p.local_coords = true
	p.visibility_aabb = AABB(Vector3(-3, -3, -3), Vector3(6, 6, 6))
	var mat := ParticleProcessMaterial.new()
	# Explosive burst in all directions (blood splat).
	mat.direction = Vector3(0, 0, 0)
	mat.spread = 180.0
	mat.initial_velocity_min = 4.0
	mat.initial_velocity_max = 9.5
	mat.gravity = Vector3(0, -5.5, 0)
	mat.damping_min = 1.5
	mat.damping_max = 4.0
	mat.scale_min = 0.8
	mat.scale_max = 1.8
	mat.color = Color(0.9, 0.06, 0.06, 1.0)
	p.process_material = mat
	var quad := QuadMesh.new()
	quad.size = Vector2(0.11, 0.11)
	var draw := StandardMaterial3D.new()
	draw.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	draw.billboard_mode = BaseMaterial3D.BILLBOARD_PARTICLES
	draw.albedo_color = Color(0.95, 0.08, 0.08, 1.0)
	draw.vertex_color_use_as_albedo = true
	draw.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	quad.material = draw
	p.draw_pass_1 = quad
	p.position = Vector3(0, 1.0, 0)
	return p
