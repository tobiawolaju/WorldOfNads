//! The single-room arena simulation. Mirrors `backend/index.js` behaviour
//! (AOI replication, movement validation, storm, rewards, item holds, match
//! lifecycle) so the produced frames match the Node server.

use std::collections::{HashMap, HashSet};

use chrono;
use rand::Rng;
use serde_json::{json, Value};

use crate::config::*;
use crate::protocol::*;
use crate::settlement::{
    MonDropRef, MonEconomyReport, MonLedgerEvent, MonPlayerBalance, PlayerResult, RoundResult,
    Share, Split, Winner,
};

#[derive(Clone)]
pub struct Reward {
    pub accumulated_xp: f64,
    pub accumulated_mon: f64,
    pub chicken_hold_time: i64,
}

#[derive(Clone)]
pub struct Player {
    pub id: String,
    pub username: String,
    pub skin: String,
    pub x: f64,
    pub y: f64,
    pub z: f64,
    pub rotation_y: f64,
    pub animation: String,
    /// Last weapon action (0 = none, 1 = shoot, 2 = hook) and the client's
    /// monotonic counter. Forwarded to every other client so they can replay the
    /// clip and the muzzle flash; purely cosmetic, no damage is implied.
    pub action: i64,
    pub action_seq: i64,
    pub xp: i64,
    pub last_update_ms: i64,
    pub cell_key: String,
    pub conn_id: u64,
    pub orphaned_at: Option<i64>,
    pub reward: Reward,
    // New possession-time tracking (authoritative on server).
    pub accumulated_possession: f64,     // Total seconds this player has held the chicken.
    pub is_current_holder: bool,         // Whether this player currently holds the chicken.
    // Wall-clock (ms) of the last possession accounting point while holding the
    // chicken. Possession follows REAL time, not the 20 Hz simulation step: the
    // reward tick only fires once per second, so crediting `FIXED_DT` per tick
    // would make a "60 second" hold take 20 real minutes.
    pub possession_since_ms: Option<i64>,
    /// Server-authoritative grab/slow effect applied by another player.
    pub slowed_until_ms: i64,
    pub last_grab_at_ms: i64,
    /// MON carried this round, in micro-MON. This is match money, not a
    /// withdrawable balance: it becomes a settlement payout only through the
    /// round report. Every change goes through the MON ledger.
    pub carried_mon: i64,
}

/// A physical MON coin left in the arena by an eliminated/leaving carrier.
#[derive(Clone)]
pub struct MonDrop {
    pub id: String,
    /// Who dropped it. Kept for the ledger/feed, never used for ownership:
    /// anyone can collect an uncollected drop.
    pub owner_id: String,
    pub x: f64,
    pub y: f64,
    pub z: f64,
    pub amount_micro: i64,
    pub created_at_ms: i64,
}

/// One immutable MON balance-change record. `id` is the unique transaction id
/// the settlement report carries, so the control plane can de-duplicate.
#[derive(Clone)]
pub struct MonLedgerEntry {
    pub id: String,
    pub event: String,
    pub player_id: String,
    pub drop_id: String,
    pub amount_micro: i64,
    pub at_ms: i64,
}

#[derive(Clone)]
pub struct Item {
    pub id: String,
    pub x: f64,
    pub y: f64,
    pub z: f64,
    pub rotation_y: f64,
    pub is_held: bool,
    pub holder_id: Option<String>,
    pub vx: f64,
    pub vy: f64,
    pub vz: f64,
}

impl Item {
    fn new(id: &str) -> Self {
        Item {
            id: id.to_string(),
            x: 0.0,
            y: FLOOR_Y,
            z: 0.0,
            rotation_y: 0.0,
            is_held: false,
            holder_id: None,
            vx: 0.0,
            vy: 0.0,
            vz: 0.0,
        }
    }
}

pub struct RecipientState {
    pub last_sent_players: HashMap<String, PlayerNet>,
    pub last_sent_player_at: HashMap<String, i64>,
    pub last_sent_chicken: Option<ItemNet>,
    pub last_sent_items: Option<Vec<ItemNet>>,
    pub last_sent_mon_drops: Option<Vec<MonDropNet>>,
    pub last_sent_match: Option<MatchNet>,
    pub last_full_snapshot_at: i64,
    pub last_match_heartbeat_at: i64,
}

impl RecipientState {
    fn new() -> Self {
        RecipientState {
            last_sent_players: HashMap::new(),
            last_sent_player_at: HashMap::new(),
            last_sent_chicken: None,
            last_sent_items: None,
            last_sent_mon_drops: None,
            last_sent_match: None,
            last_full_snapshot_at: 0,
            last_match_heartbeat_at: 0,
        }
    }
}

#[derive(Default)]
pub struct TickOutput {
    /// (recipient player id, msgpack bytes)
    pub messages: Vec<(String, Vec<u8>)>,
    /// Ready-to-send JSON strings for the `/events` feed.
    pub events: Vec<String>,
    /// Msgpack event frames broadcast to every game socket. Used for live visual
    /// replication (fx/powerup) so clients do not depend on the separate /events
    /// WebSocket being connected to the same room.
    pub game_events: Vec<Vec<u8>>,
    pub close_all: bool,
    /// The result of a round that ended during this tick, ready to be reported to
    /// the control plane. `None` on every other tick.
    pub settlement: Option<RoundResult>,
}

pub struct Room {
    pub players: HashMap<String, Player>,
    pub chicken: Item,
    pub power_ups: HashMap<String, Item>,
    /// Wire ids of the spawned power-ups, in stable order. A config count above 1
    /// adds ids like `p1#2`, `p1#3`; the base id (`p1`) still names the first copy.
    pub power_up_ids: Vec<String>,
    /// Server-spawned weapon pickups, keyed by their wire id. Same contract as the
    /// power-ups: the server owns the spot and the holder, the client only shows
    /// the weapon the id stands for.
    pub weapons: HashMap<String, Item>,
    /// Wire ids of the spawned weapons, in stable order (`w1`, `w1#2`, ...).
    pub weapon_ids: Vec<String>,
    pub player_cell_index: HashMap<String, String>,
    pub cell_occupants: HashMap<String, HashSet<String>>,
    pub recipient_state: HashMap<String, RecipientState>,
    pub event_history: Vec<Value>,
    pub event_sequence: i64,
    pub pending_events: Vec<String>,
    /// Msgpack event frames for the game socket (fx/powerup replication).
    pub pending_game_events: Vec<Vec<u8>>,
    pub pending_reward_msgs: Vec<(String, Vec<u8>)>,
    pub match_time_left: f64,
    pub match_running: bool,
    pub match_started_this_round: bool,
    pub min_players_to_start: usize,
    pub max_players: Option<usize>,
    /// The MON pool this room's match actually funds, in MON.
    ///
    /// Comes from the match record (0.18 x the gross prize, the same split the
    /// escrow applies). A room with no match — the shared training lobby, or the
    /// `default` room a client falls back to — has no escrow and therefore no
    /// pool: it allocates nothing instead of inventing money.
    pub loot_box_pool_mon: f64,
    /// The funded pool converted to micro-MON for exact integer accounting.
    pub mon_pool_micro: i64,
    /// The part of the pool that could not be split equally across the roster
    /// (integer remainder) and is therefore not carried by anyone.
    pub mon_unallocated_micro: i64,
    /// How much was handed out at match start.
    pub mon_allocated_micro: i64,
    /// Total collected from drops this round (informational; already included
    /// in the carriers' balances).
    pub mon_collected_micro: i64,
    /// True once the pool was allocated for this round. Late joiners get 0.
    pub mon_allocated: bool,
    /// Uncollected physical drops, keyed by drop id.
    pub mon_drops: HashMap<String, MonDrop>,
    pub mon_drop_seq: i64,
    pub mon_event_seq: i64,
    /// Bounded, append-only balance-change ledger for the round.
    pub mon_ledger: Vec<MonLedgerEntry>,
    pub match_start_countdown: f64,
    pub storm_radius: f64,
    pub storm_shrink_timer: f64,
    pub storm_is_shrinking: bool,
    pub storm_shrink_progress: f64,
    pub storm_start_radius: f64,
    pub storm_target_radius: f64,
    pub reward_accumulator: f64,
    pub batch_reset_until_ms: i64,
    pub pending_close_all: bool,
    /// The round result captured at the moment the round ended.
    ///
    /// It has to be captured *before* `reset_round_for_next_batch` clears the
    /// players: possession totals, XP and carried MON all live on the
    /// players. The tick hands it to the caller once, then it is `None` again.
    pub pending_settlement: Option<RoundResult>,
}

impl Room {
    pub fn new() -> Self {
        // Unit tests stay deterministic even when a developer edits the JSON.
        let spawns = if cfg!(test) {
            SpawnConfig::default()
        } else {
            spawn_config()
        };
        Self::new_with_spawns(spawns)
    }

    /// Build a room from an explicit spawn config. Production uses `new()`, which
    /// loads `config/spawns.json`; tests can pass `SpawnConfig::default()` or a
    /// custom count map.
    pub fn new_with_spawns(spawns: SpawnConfig) -> Self {
        let (power_ups, power_up_ids) = build_items(&spawns, &POWER_UP_IDS);
        let (weapons, weapon_ids) = build_items(&spawns, &WEAPON_IDS);
        let mut room = Room {
            players: HashMap::new(),
            chicken: Item::new("Chicken"),
            power_ups,
            power_up_ids,
            weapons,
            weapon_ids,
            player_cell_index: HashMap::new(),
            cell_occupants: HashMap::new(),
            recipient_state: HashMap::new(),
            event_history: Vec::new(),
            event_sequence: 0,
            pending_events: Vec::new(),
            pending_game_events: Vec::new(),
            pending_reward_msgs: Vec::new(),
            match_time_left: MATCH_DURATION_SECONDS,
            match_running: false,
            match_started_this_round: false,
            min_players_to_start: DEFAULT_MIN_PLAYERS_TO_START,
            // Node keeps one `currentMaxPlayers` for both the connect-time guard and
            // `buildMatchState().maxPlayers`; read it once so the two stay in step.
            // Unset or `unlimited` means no cap, which is Node's default.
            max_players: max_players(),
            loot_box_pool_mon: 0.0,
            mon_pool_micro: 0,
            mon_unallocated_micro: 0,
            mon_allocated_micro: 0,
            mon_collected_micro: 0,
            mon_allocated: false,
            mon_drops: HashMap::new(),
            mon_drop_seq: 0,
            mon_event_seq: 0,
            mon_ledger: Vec::new(),
            match_start_countdown: -1.0,
            storm_radius: STORM_START_RADIUS,
            storm_shrink_timer: 0.0,
            storm_is_shrinking: false,
            storm_shrink_progress: 0.0,
            storm_start_radius: STORM_START_RADIUS,
            storm_target_radius: STORM_START_RADIUS,
            reward_accumulator: 0.0,
            batch_reset_until_ms: 0,
            pending_close_all: false,
            pending_settlement: None,
        };
        room.randomize_all_item_spawns();
        room
    }

    pub fn player_count(&self) -> usize {
        self.players.values().filter(|p| p.orphaned_at.is_none()).count()
    }

    pub fn event_history_snapshot(&self) -> Value {
        json!({ "type": "events_snapshot", "events": self.event_history })
    }

    // -- players -----------------------------------------------------------

    pub fn add_player(&mut self, id: &str, username: &str, skin: &str, xp: i64, conn_id: u64) {
        let player = Player {
            id: id.to_string(),
            username: username.to_string(),
            skin: skin.to_string(),
            x: 0.0,
            y: 0.0,
            z: 0.0,
            rotation_y: 0.0,
            animation: "idle".to_string(),
            action: 0,
            action_seq: 0,
            xp,
            last_update_ms: now_ms(),
            cell_key: String::new(),
            conn_id,
            orphaned_at: None,
            reward: Reward {
                accumulated_xp: 0.0,
                accumulated_mon: 0.0,
                chicken_hold_time: 0,
            },
            accumulated_possession: 0.0,
            is_current_holder: false,
            possession_since_ms: None,
            slowed_until_ms: 0,
            last_grab_at_ms: 0,
            carried_mon: 0,
        };
        self.players.insert(id.to_string(), player);
        self.update_player_cell_index(id);
        self.recipient_state
            .insert(id.to_string(), RecipientState::new());
    }

    pub fn maybe_start_countdown(&mut self) {
        if !self.match_running
            && self.match_start_countdown < 0.0
            && self.player_count() >= self.min_players_to_start
        {
            self.match_start_countdown = MATCH_START_COUNTDOWN_SECONDS;
        }
    }

    /// Returns a `state_delta { removed: [...] }` frame to broadcast, or `None`
    /// during a batch reset (everyone is being closed anyway).
    pub fn remove_player(&mut self, id: &str, now: i64) -> Option<Vec<u8>> {
        if !self.players.contains_key(id) {
            return None;
        }
        // A voluntary leave (or an expired reconnect) drops the carrier's MON at
        // their last position. A temporary disconnect only orphans the player, so
        // a reconnect cannot duplicate the balance or create a second drop.
        if self.match_running && now >= self.batch_reset_until_ms {
            self.drop_carried_mon(id, "left", now);
        }
        self.drop_held_items_at_player(id);
        let player = self.players.remove(id).unwrap();
        self.remove_from_cell_index(id);
        self.recipient_state.remove(id);

        if now < self.batch_reset_until_ms {
            return None;
        }

        self.publish_event(
            "player_left",
            &format!("{} left the game", player.username),
            id,
            &json!({}),
        );

        for state in self.recipient_state.values_mut() {
            state.last_sent_players.remove(id);
            state.last_sent_player_at.remove(id);
        }

        if !self.match_started_this_round && self.player_count() < self.min_players_to_start {
            self.match_running = false;
            self.match_time_left = MATCH_DURATION_SECONDS;
            self.match_start_countdown = -1.0;
        }

        let delta = StateDelta {
            msg_type: "state_delta",
            q: 1,
            removed: Some(vec![id.to_string()]),
            ..Default::default()
        };
        Some(encode(&delta))
    }

    // -- cell index --------------------------------------------------------

    fn update_player_cell_index(&mut self, id: &str) {
        let player = match self.players.get(id) {
            Some(p) => p,
            None => return,
        };
        let (cx, cz) = get_cell_coords(player.x, player.z);
        let next_key = get_cell_key(cx, cz);
        let previous = self.player_cell_index.get(id).cloned();

        if previous.as_deref() == Some(next_key.as_str()) {
            return;
        }
        if let Some(prev) = previous {
            if let Some(occupants) = self.cell_occupants.get_mut(&prev) {
                occupants.remove(id);
                if occupants.is_empty() {
                    self.cell_occupants.remove(&prev);
                }
            }
        }
        self.cell_occupants
            .entry(next_key.clone())
            .or_default()
            .insert(id.to_string());
        self.player_cell_index
            .insert(id.to_string(), next_key.clone());
        if let Some(p) = self.players.get_mut(id) {
            p.cell_key = next_key;
        }
    }

    fn remove_from_cell_index(&mut self, id: &str) {
        if let Some(previous) = self.player_cell_index.remove(id) {
            if let Some(occupants) = self.cell_occupants.get_mut(&previous) {
                occupants.remove(id);
                if occupants.is_empty() {
                    self.cell_occupants.remove(&previous);
                }
            }
        }
    }

    // -- items -------------------------------------------------------------

    fn item_mut(&mut self, item_id: &str) -> Option<&mut Item> {
        if item_id == "Chicken" {
            return Some(&mut self.chicken);
        }
        let base = base_item_id(item_id);
        if is_power_up_id(base) {
            return self.power_ups.get_mut(item_id);
        }
        if is_weapon_id(base) {
            return self.weapons.get_mut(item_id);
        }
        None
    }

    fn place_item_at_random_spawn(item: &mut Item, storm_radius: f64) {
        let (x, y, z, rot) = random_item_spawn_point(storm_radius);
        item.x = x;
        item.y = y;
        item.z = z;
        item.rotation_y = rot;
        item.vx = 0.0;
        item.vy = 0.0;
        item.vz = 0.0;
    }

    fn randomize_all_item_spawns(&mut self) {
        let storm_radius = self.storm_radius;
        for id in self.power_up_ids.clone() {
            if let Some(item) = self.power_ups.get_mut(&id) {
                item.is_held = false;
                item.holder_id = None;
                Self::place_item_at_random_spawn(item, storm_radius);
            }
        }
        for id in self.weapon_ids.clone() {
            if let Some(item) = self.weapons.get_mut(&id) {
                item.is_held = false;
                item.holder_id = None;
                Self::place_item_at_random_spawn(item, storm_radius);
            }
        }
        self.chicken.is_held = false;
        self.chicken.holder_id = None;
        Self::place_item_at_random_spawn(&mut self.chicken, storm_radius);
    }

    fn reset_chicken_state(&mut self) {
        self.chicken.is_held = false;
        self.chicken.holder_id = None;
        self.chicken.vx = 0.0;
        self.chicken.vy = 0.0;
        self.chicken.vz = 0.0;
    }

    fn drop_held_items_at_player(&mut self, holder_id: &str) {
        let (px, py, pz) = match self.players.get(holder_id) {
            Some(p) => (p.x, p.y, p.z),
            None => (0.0, 0.0, 0.0),
        };
        let holder_exists = self.players.contains_key(holder_id);
        let mut ids: Vec<String> = vec!["Chicken".to_string()];
        ids.extend(self.power_up_ids.iter().cloned());
        ids.extend(self.weapon_ids.iter().cloned());
        for id in ids {
            let matches_holder = self
                .item_mut(&id)
                .map(|item| item.holder_id.as_deref() == Some(holder_id))
                .unwrap_or(false);
            if !matches_holder {
                continue;
            }
            // Chicken holder dies/disconnects -> reset their accumulated possession.
            // (Players and items are separate fields, but the item borrow must end
            // before touching players, so do the player reset first.)
            if id == "Chicken" {
                if let Some(holder) = self.players.get_mut(holder_id) {
                    holder.accumulated_possession = 0.0;
                    holder.is_current_holder = false;
                    holder.possession_since_ms = None;
                }
            }
            if let Some(item) = self.item_mut(&id) {
                item.is_held = false;
                item.holder_id = None;
                if holder_exists {
                    item.x = px;
                    item.y = py;
                    item.z = pz;
                }
                item.vx = 0.0;
                item.vy = 0.0;
                item.vz = 0.0;
            }
        }
    }

    // -- client messages ---------------------------------------------------

    /// Credits the chicken holder with the REAL time that passed since the last
    /// accounting point (the reward tick runs once per second, but the wall clock
    /// is what the "60 seconds of possession" victory rule has to follow).
    ///
    /// The credit is applied on every reward tick and whenever the chicken
    /// changes hands, so the accumulated total is never off by more than a tick.
    fn credit_possession(&mut self, player_id: &str, now: i64) {
        if let Some(player) = self.players.get_mut(player_id) {
            if let Some(since) = player.possession_since_ms.take() {
                if now > since {
                    player.accumulated_possession += (now - since) as f64 / 1000.0;
                }
            }
        }
    }

    pub fn owns_player(&self, id: &str, conn_id: u64) -> bool {
        self.players.get(id).map(|p| p.orphaned_at.is_none() && p.conn_id == conn_id).unwrap_or(false)
    }

    pub fn orphan_player(&mut self, id: &str, conn_id: u64, now: i64) -> bool {
        let owns = match self.players.get(id) {
            Some(p) => p.orphaned_at.is_none() && p.conn_id == conn_id,
            None => return false,
        };
        if !owns {
            return false;
        }
        self.drop_held_items_at_player(id);
        self.remove_from_cell_index(id);
        if let Some(p) = self.players.get_mut(id) {
            p.orphaned_at = Some(now + RECONNECT_GRACE_MS);
            p.animation = "idle".to_string();
        }
        true
    }

    pub fn resume_player(&mut self, id: &str, username: &str, skin: &str, conn_id: u64, now: i64) -> bool {
        match self.players.get_mut(id) {
            Some(p) => {
                if !username.is_empty() {
                    p.username = username.to_string();
                }
                if !skin.is_empty() {
                    p.skin = skin.to_string();
                }
                p.conn_id = conn_id;
                p.orphaned_at = None;
                p.last_update_ms = now;
            }
            None => return false,
        }
        self.update_player_cell_index(id);
        true
    }

    pub fn player_identity(&self, id: &str) -> Option<(String, String, i64)> {
        self.players.get(id).map(|p| (p.username.clone(), p.skin.clone(), p.xp))
    }

    pub fn apply_update_state(&mut self, id: &str, data: &Value) {
        if !self.players.contains_key(id) {
            return;
        }
        let has_q = data.get("qx").and_then(|v| v.as_f64()).is_some()
            && data.get("qy").and_then(|v| v.as_f64()).is_some()
            && data.get("qz").and_then(|v| v.as_f64()).is_some();

        let nx = if has_q {
            dequantize_position(data.get("qx").and_then(|v| v.as_f64()).unwrap_or(f64::NAN))
        } else {
            data.get("x").and_then(|v| v.as_f64()).unwrap_or(f64::NAN)
        };
        let ny = if has_q {
            dequantize_position(data.get("qy").and_then(|v| v.as_f64()).unwrap_or(f64::NAN))
        } else {
            data.get("y").and_then(|v| v.as_f64()).unwrap_or(f64::NAN)
        };
        let nz = if has_q {
            dequantize_position(data.get("qz").and_then(|v| v.as_f64()).unwrap_or(f64::NAN))
        } else {
            data.get("z").and_then(|v| v.as_f64()).unwrap_or(f64::NAN)
        };

        let nrot = if let Some(qrot) = data.get("qrot").and_then(|v| v.as_f64()) {
            dequantize_rotation(qrot)
        } else {
            data.get("rotation_y")
                .and_then(|v| v.as_f64())
                .unwrap_or(f64::NAN)
        };

        if !nx.is_finite() || !ny.is_finite() || !nz.is_finite() || !nrot.is_finite() {
            return;
        }

        let anim_id = normalize_anim_id(data);
        let is_sliding = data.get("slide").and_then(|v| v.as_bool()).unwrap_or(false)
            || anim_id == 4
            || data
                .get("animation")
                .and_then(|v| v.as_str())
                .map(|a| a.trim().to_lowercase() == "runningslide")
                .unwrap_or(false);

        let now = now_ms();
        let player = self.players.get_mut(id).unwrap();
        let elapsed = ((now - player.last_update_ms) as f64 / 1000.0).min(0.5);
        player.last_update_ms = now;

        let dx = nx - player.x;
        let dy = ny - player.y;
        let dz = nz - player.z;
        let step_scale = elapsed.max(FIXED_DT);
        let slow_factor = if player.slowed_until_ms > now { GRAB_SLOW_FACTOR } else { 1.0 };
        let max_horizontal = MAX_PLAYER_SPEED * slow_factor * step_scale * if is_sliding { 1.75 } else { 1.0 };
        let max_vertical = MAX_PLAYER_VERTICAL_SPEED * step_scale;

        let horizontal_dist = (dx * dx + dz * dz).sqrt();
        if horizontal_dist <= max_horizontal || horizontal_dist == 0.0 {
            player.x = nx;
            player.z = nz;
        } else {
            let scale = max_horizontal / horizontal_dist;
            player.x += dx * scale;
            player.z += dz * scale;
        }

        if dy.abs() <= max_vertical || dy == 0.0 {
            player.y = ny;
        } else {
            player.y += dy.signum() * max_vertical;
        }

        player.rotation_y = nrot;
        player.animation = anim_id_to_name(anim_id).to_string();
        if let Some(skin) = data.get("skin").and_then(|v| v.as_str()) {
            player.skin = resolve_skin_name(skin);
        }

        // Weapon actions are events, not states. The shooter bumps a monotonic
        // counter when a clip starts; viewers replay a given value exactly once.
        // Assigning unconditionally keeps a re-sent update idempotent, and a lower
        // value (client restarted / reconnected) becomes the new baseline instead
        // of freezing the counter forever.
        if let Some(seq_raw) = data.get("act_seq").and_then(|v| v.as_f64()) {
            let seq = seq_raw.floor();
            if seq.is_finite() && seq >= 0.0 {
                player.action_seq = seq as i64;
                let kind = data
                    .get("act")
                    .and_then(|v| v.as_f64())
                    .unwrap_or(0.0)
                    .floor();
                // Only the three known kinds are accepted; an unknown value (a
                // newer client, a corrupted frame) reads as "no action" instead of
                // silently playing the wrong clip.
                player.action = if (0.0..=2.0).contains(&kind) {
                    kind as i64
                } else {
                    0
                };
            }
        }

        self.update_player_cell_index(id);
    }

    pub fn pickup_request(&mut self, id: &str, item_id: &str, now: i64) {
        let id = id.to_string();
        // First, get the item and check if it's already held by this player.
        let prev_holder_id = {
            let item = match self.item_mut(item_id) {
                Some(item) => item,
                None => return,
            };
            if item.is_held && item.holder_id.as_deref() == Some(id.as_str()) {
                return;
            }
            item.holder_id.clone()
        };

        // Handle chicken holder transfer - update previous holder.
        if item_id == "Chicken" {
            if let Some(prev_holder) = prev_holder_id.as_deref() {
                // Credit the previous holder for the time they actually held it.
                self.credit_possession(prev_holder, now);
                if let Some(prev) = self.players.get_mut(prev_holder) {
                    prev.is_current_holder = false;
                }
            }
            // Start accumulation for new holder.
            if let Some(new_holder) = self.players.get_mut(&id) {
                new_holder.is_current_holder = true;
                new_holder.possession_since_ms = Some(now);
            }
        }

        // Now update the item state.
        if let Some(item) = self.item_mut(item_id) {
            item.is_held = true;
            item.holder_id = Some(id);
        }
    }

    /// A carried item was USED. Power-ups and weapons are both re-rolled to a new
    /// spot so the item stays findable; a weapon is spent when its last charge
    /// goes, a power-up when it is activated.
    /// Server-authoritative grab: slows the target player's movement for a short time.
    pub fn grab_request(&mut self, attacker_id: &str, target_id: &str, now: i64) {
        if !self.match_running || attacker_id == target_id {
            return;
        }
        let (ax, ay, az, attacker_ok) = match self.players.get(attacker_id) {
            Some(p) if p.orphaned_at.is_none() && now - p.last_grab_at_ms >= GRAB_COOLDOWN_MS => (p.x, p.y, p.z, true),
            _ => return,
        };
        if !attacker_ok {
            return;
        }
        let (tx, ty, tz, target_ok) = match self.players.get(target_id) {
            Some(p) if p.orphaned_at.is_none() => (p.x, p.y, p.z, true),
            _ => return,
        };
        if !target_ok {
            return;
        }
        let dx = ax - tx;
        let dy = ay - ty;
        let dz = az - tz;
        if dx * dx + dy * dy + dz * dz > GRAB_RANGE * GRAB_RANGE {
            return;
        }
        if let Some(attacker) = self.players.get_mut(attacker_id) {
            attacker.last_grab_at_ms = now;
        }
        if let Some(target) = self.players.get_mut(target_id) {
            target.slowed_until_ms = target.slowed_until_ms.max(now + GRAB_SLOW_MS);
        }
    }

    pub fn use_request(&mut self, id: &str, item_id: &str) {
        let base = base_item_id(item_id);
        if !is_power_up_id(base) && !is_weapon_id(base) {
            return;
        }
        let allowed = self
            .item_mut(item_id)
            .map(|item| item.is_held && item.holder_id.as_deref() == Some(id))
            .unwrap_or(false);
        if !allowed {
            return;
        }
        let storm_radius = self.storm_radius;
        if let Some(item) = self.item_mut(item_id) {
            item.is_held = false;
            item.holder_id = None;
            Self::place_item_at_random_spawn(item, storm_radius);
        }
    }

    pub fn drop_request(&mut self, id: &str, item_id: &str, now: i64) {
        let (px, py, pz) = match self.players.get(id) {
            Some(p) => (p.x, p.y, p.z),
            None => return,
        };
        
        // Check if allowed first (without holding the item mutably).
        let allowed = {
            let item = match self.item_mut(item_id) {
                Some(item) => item,
                None => return,
            };
            item.is_held && item.holder_id.as_deref() == Some(id)
        };
        if !allowed {
            return;
        }

        // Handle chicken holder drop - update player state.
        if item_id == "Chicken" {
            // The holder keeps the time they already earned; only the running
            // part is settled here.
            self.credit_possession(id, now);
            if let Some(holder) = self.players.get_mut(id) {
                holder.is_current_holder = false;
                holder.possession_since_ms = None;
            }
        }

        // Now update the item state.
        if let Some(item) = self.item_mut(item_id) {
            item.is_held = false;
            item.holder_id = None;
            item.x = px;
            item.y = py;
            item.z = pz;
            item.vx = 0.0;
            item.vy = 0.0;
            item.vz = 0.0;
        }
    }

    /// Called when a player is eliminated (dies and respawns).
    /// Resets their accumulated possession time to zero per the new rules, and
    /// turns whatever MON they were carrying into a collectible drop.
    pub fn handle_player_eliminated(&mut self, player_id: &str) {
        let now = now_ms();
        if let Some(player) = self.players.get_mut(player_id) {
            player.accumulated_possession = 0.0;
            player.possession_since_ms = None;
            // If they were holding the chicken, drop it.
            if player.is_current_holder {
                player.is_current_holder = false;
                if self.chicken.is_held && self.chicken.holder_id.as_deref() == Some(player_id) {
                    self.reset_chicken_state();
                }
            }
        }
        self.drop_carried_mon(player_id, "eliminated", now);
    }

    // -- MON economy -------------------------------------------------------

    /// Split the match's funded MON pool equally across the eligible roster.
    ///
    /// Called exactly once when the match starts. A room with no funded pool
    /// allocates nothing (all balances stay 0), and a player who joins after the
    /// split gets 0: the pool is never re-minted for late arrivals.
    pub fn allocate_mon_pool(&mut self, now: i64) {
        if self.mon_allocated {
            return;
        }
        self.mon_allocated = true;
        let pool = (self.loot_box_pool_mon * MON_MICRO_PER_MON as f64)
            .round()
            .max(0.0) as i64;
        self.mon_pool_micro = pool;

        let eligible: Vec<String> = self
            .players
            .values()
            .filter(|p| p.orphaned_at.is_none())
            .map(|p| p.id.clone())
            .collect();

        if eligible.is_empty() || pool <= 0 {
            self.mon_unallocated_micro = pool;
            if pool > 0 {
                self.record_mon_event("unallocated", "", "", pool, now);
            }
            return;
        }

        let per = pool / eligible.len() as i64;
        self.mon_allocated_micro = per * eligible.len() as i64;
        self.mon_unallocated_micro = pool - self.mon_allocated_micro;

        for pid in &eligible {
            if let Some(player) = self.players.get_mut(pid) {
                player.carried_mon = per;
            }
            if per > 0 {
                self.record_mon_event("allocate", pid, "", per, now);
            }
        }
        if self.mon_unallocated_micro > 0 {
            self.record_mon_event("unallocated", "", "", self.mon_unallocated_micro, now);
        }

        let pool_mon = pool as f64 / MON_MICRO_PER_MON as f64;
        let per_mon = per as f64 / MON_MICRO_PER_MON as f64;
        let count = eligible.len();
        self.publish_event(
            "mon_allocated",
            &format!(
                "{:.4} MON split across {} players ({:.4} each)",
                pool_mon, count, per_mon
            ),
            "",
            &json!({
                "poolMicro": pool,
                "perPlayerMicro": per,
                "players": count,
                "unallocatedMicro": self.mon_unallocated_micro,
            }),
        );
    }

    fn record_mon_event(
        &mut self,
        event: &str,
        player_id: &str,
        drop_id: &str,
        amount_micro: i64,
        now: i64,
    ) {
        self.mon_event_seq += 1;
        self.mon_ledger.push(MonLedgerEntry {
            id: format!("mon-evt-{}", self.mon_event_seq),
            event: event.to_string(),
            player_id: player_id.to_string(),
            drop_id: drop_id.to_string(),
            amount_micro,
            at_ms: now,
        });
        if self.mon_ledger.len() > MON_MAX_LEDGER {
            self.mon_ledger.remove(0);
        }
    }

    /// Move a player's carried MON into a physical drop at their current spot.
    ///
    /// The carried balance is zeroed before the drop is inserted, so a repeated
    /// elimination/leave event cannot duplicate the same MON. Returns the drop id.
    fn drop_carried_mon(&mut self, player_id: &str, reason: &str, now: i64) -> Option<String> {
        let (x, y, z, amount) = match self.players.get(player_id) {
            Some(p) if p.carried_mon > 0 => (p.x, p.y, p.z, p.carried_mon),
            _ => return None,
        };
        if self.mon_drops.len() >= MON_MAX_DROPS {
            return None;
        }
        if let Some(player) = self.players.get_mut(player_id) {
            player.carried_mon = 0;
        }

        self.mon_drop_seq += 1;
        let drop_id = format!("mon-{}", self.mon_drop_seq);
        self.mon_drops.insert(
            drop_id.clone(),
            MonDrop {
                id: drop_id.clone(),
                owner_id: player_id.to_string(),
                x,
                y,
                z,
                amount_micro: amount,
                created_at_ms: now,
            },
        );
        self.record_mon_event("drop", player_id, &drop_id, amount, now);

        let name = self
            .players
            .get(player_id)
            .map(|p| p.username.clone())
            .unwrap_or_default();
        let mon = amount as f64 / MON_MICRO_PER_MON as f64;
        self.publish_event(
            "mon_dropped",
            &format!("{} dropped {:.4} MON ({})", name, mon, reason),
            player_id,
            &json!({
                "dropId": drop_id,
                "amountMicro": amount,
                "reason": reason,
            }),
        );
        Some(drop_id)
    }

    /// Validate and atomically claim a MON drop for a player.
    ///
    /// The room lock makes the existence check and the removal a single critical
    /// section, so two clients racing for the same coin can never both succeed:
    /// the second `remove` sees `None`.
    pub fn mon_pickup_request(&mut self, player_id: &str, drop_id: &str, now: i64) {
        if !self.match_running {
            return;
        }
        let (px, py, pz) = match self.players.get(player_id) {
            Some(p) if p.orphaned_at.is_none() => (p.x, p.y, p.z),
            _ => return,
        };
        let (dx, dy, dz) = match self.mon_drops.get(drop_id) {
            Some(drop) => (drop.x - px, drop.y - py, drop.z - pz),
            None => return,
        };
        if dx * dx + dy * dy + dz * dz > MON_PICKUP_RANGE * MON_PICKUP_RANGE {
            return;
        }

        // Claim: remove first, then credit. A concurrent request cannot find it.
        let loot = match self.mon_drops.remove(drop_id) {
            Some(loot) => loot,
            None => return,
        };
        if let Some(player) = self.players.get_mut(player_id) {
            player.carried_mon = player.carried_mon.saturating_add(loot.amount_micro);
        }
        self.mon_collected_micro = self.mon_collected_micro.saturating_add(loot.amount_micro);
        self.record_mon_event("collect", player_id, drop_id, loot.amount_micro, now);

        let name = self
            .players
            .get(player_id)
            .map(|p| p.username.clone())
            .unwrap_or_default();
        let mon = loot.amount_micro as f64 / MON_MICRO_PER_MON as f64;
        self.publish_event(
            "mon_collected",
            &format!("{} collected {:.4} MON", name, mon),
            player_id,
            &json!({
                "dropId": drop_id,
                "amountMicro": loot.amount_micro,
            }),
        );
    }

    /// MON not currently carried by anyone: uncollected drops plus the integer
    /// remainder that could not be split. Used by the HUD's live pool readout.
    pub fn mon_remaining_micro(&self) -> i64 {
        let dropped: i64 = self.mon_drops.values().map(|d| d.amount_micro).sum();
        dropped + self.mon_unallocated_micro
    }

    /// Clear the round's MON accounting. Called after the round result has been
    /// captured, so the report keeps the balances and ledger of the round that
    /// just ended while the next batch starts from a clean slate.
    fn reset_mon_economy(&mut self) {
        self.mon_pool_micro = 0;
        self.mon_unallocated_micro = 0;
        self.mon_allocated_micro = 0;
        self.mon_collected_micro = 0;
        self.mon_allocated = false;
        self.mon_drops.clear();
        self.mon_drop_seq = 0;
        self.mon_event_seq = 0;
        self.mon_ledger.clear();
    }

    fn mon_economy_report(&self) -> MonEconomyReport {
        let mut players: Vec<MonPlayerBalance> = self
            .players
            .values()
            .map(|player| MonPlayerBalance {
                player_id: player.id.clone(),
                player_name: player.username.clone(),
                carried_micro: player.carried_mon,
            })
            .collect();
        players.sort_by(|a, b| a.player_id.cmp(&b.player_id));

        let mut uncollected: Vec<MonDropRef> = self
            .mon_drops
            .values()
            .map(|drop| MonDropRef {
                drop_id: drop.id.clone(),
                owner_id: drop.owner_id.clone(),
                amount_micro: drop.amount_micro,
                x: drop.x,
                y: drop.y,
                z: drop.z,
            })
            .collect();
        uncollected.sort_by(|a, b| a.drop_id.cmp(&b.drop_id));

        let carried_micro: i64 = self.players.values().map(|p| p.carried_mon).sum();
        let dropped_micro: i64 = self.mon_drops.values().map(|d| d.amount_micro).sum();
        let events: Vec<MonLedgerEvent> = self
            .mon_ledger
            .iter()
            .map(|entry| MonLedgerEvent {
                id: entry.id.clone(),
                event: entry.event.clone(),
                player_id: entry.player_id.clone(),
                drop_id: entry.drop_id.clone(),
                amount_micro: entry.amount_micro,
                at_ms: entry.at_ms,
            })
            .collect();

        MonEconomyReport {
            pool_micro: self.mon_pool_micro,
            allocated_micro: self.mon_allocated_micro,
            carried_micro,
            dropped_micro,
            collected_micro: self.mon_collected_micro,
            unallocated_micro: self.mon_unallocated_micro,
            players,
            uncollected_drops: uncollected,
            events,
        }
    }

    pub fn request_full_state(&mut self, id: &str) {
        if let Some(state) = self.recipient_state.get_mut(id) {
            state.last_full_snapshot_at = 0;
        }
    }

    // -- events ------------------------------------------------------------

    pub fn publish_event(
        &mut self,
        event_type: &str,
        message: &str,
        player_id: &str,
        meta: &Value,
    ) {
        self.event_sequence += 1;
        let event = json!({
            "id": self.event_sequence,
            "eventType": event_type,
            "message": message,
            "playerId": player_id,
            "timestamp": chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true),
            "meta": meta,
        });
        self.event_history.push(event.clone());
        if self.event_history.len() > MAX_EVENT_HISTORY {
            self.event_history.remove(0);
        }
        let wrapped = json!({ "type": "event", "event": event });
        // Visual replication events also travel on the game socket so clients do
        // not miss them when the /events WebSocket is disconnected or on a
        // different room. The client dedupes by event id.
        if matches!(event_type, "fx" | "powerup") {
            self.pending_game_events.push(encode(&wrapped));
        }
        self.pending_events.push(wrapped.to_string());
    }

    // -- simulation --------------------------------------------------------

    fn simulate(&mut self, now: i64) {
        if self.match_running {
            self.match_time_left -= FIXED_DT;

            if self.storm_is_shrinking {
                self.storm_shrink_progress += FIXED_DT;
                let t = (self.storm_shrink_progress / STORM_SHRINK_DURATION).min(1.0);
                let smooth = t * t * (3.0 - 2.0 * t);
                self.storm_radius = self.storm_start_radius
                    + (self.storm_target_radius - self.storm_start_radius) * smooth;
                if self.storm_shrink_progress >= STORM_SHRINK_DURATION {
                    self.storm_is_shrinking = false;
                    self.storm_shrink_timer = 0.0;
                    self.storm_radius = self.storm_target_radius;
                }
            } else {
                self.storm_shrink_timer += FIXED_DT;
                if self.storm_shrink_timer >= STORM_SHRINK_INTERVAL {
                    self.storm_start_radius = self.storm_radius;
                    self.storm_target_radius =
                        (self.storm_start_radius - STORM_SHRINK_STEP).max(STORM_MIN_RADIUS);
                    if self.storm_target_radius < self.storm_start_radius {
                        self.storm_is_shrinking = true;
                        self.storm_shrink_progress = 0.0;
                    }
                }
            }

            self.reward_accumulator += FIXED_DT;
            if self.reward_accumulator >= REWARD_TICK_INTERVAL_SEC {
                self.reward_accumulator = 0.0;
                self.run_reward_tick(now);
            }

            // Only check global timeout if the match hasn't already ended via instant victory.
            // The instant victory path calls finish_round_with_instant_victory which sets
            // pending_close_all = true, so we can check that flag.
            if self.match_time_left <= 0.0 && !self.pending_close_all {
                self.finish_round(now);
            }
        } else if !self.match_started_this_round {
            self.match_time_left = MATCH_DURATION_SECONDS;
            if self.match_start_countdown >= 0.0 {
                self.match_start_countdown -= FIXED_DT;
                if self.match_start_countdown <= 0.0 {
                    self.match_start_countdown = -1.0;
                    // Someone left while the countdown ran: go back to waiting rather
                    // than starting a match with fewer players than the room needs. A
                    // leaver stays in `players` as an orphan for the reconnect grace
                    // window, so this is the check that notices them.
                    if self.player_count() >= self.min_players_to_start {
                        self.match_running = true;
                        self.match_started_this_round = true;
                        self.randomize_all_item_spawns();
                        // Split the funded MON pool across the players who are
                        // actually in the room at the bell. Late joiners get 0.
                        self.allocate_mon_pool(now);
                        // The chicken is re-spawned at match start, so nobody holds it.
                        // Clear the holder flags: a player who grabbed the chicken
                        // during the countdown would otherwise keep accruing
                        // possession without actually holding it.
                        let ids: Vec<String> = self.players.keys().cloned().collect();
                        for pid in ids {
                            if let Some(player) = self.players.get_mut(&pid) {
                                player.is_current_holder = false;
                                player.possession_since_ms = None;
                            }
                        }
                    }
                }
            } else if self.player_count() >= self.min_players_to_start {
                self.match_start_countdown = MATCH_START_COUNTDOWN_SECONDS;
            }
        }
    }

    fn run_reward_tick(&mut self, now: i64) {
        // Credit the chicken holder with the REAL time that passed since the
        // last accounting point. The reward tick only fires once per second, so
        // crediting `FIXED_DT` (the 20 Hz simulation step) here would run the
        // possession clock 20x too slow.
        {
            let ids: Vec<String> = self.players.keys().cloned().collect();
            for pid in ids {
                if let Some(player) = self.players.get_mut(&pid) {
                    if player.is_current_holder {
                        if let Some(since) = player.possession_since_ms.take() {
                            if now > since {
                                player.accumulated_possession += (now - since) as f64 / 1000.0;
                            }
                        }
                        player.possession_since_ms = Some(now);
                    }
                }
            }
        }

        let (chicken_x, chicken_z) = if self.chicken.is_held {
            match self
                .chicken
                .holder_id
                .as_ref()
                .and_then(|hid| self.players.get(hid))
            {
                Some(holder) => (holder.x, holder.z),
                None => (self.chicken.x, self.chicken.z),
            }
        } else {
            (self.chicken.x, self.chicken.z)
        };
        let ids: Vec<String> = self.players.keys().cloned().collect();
        for pid in ids {
            if let Some(player) = self.players.get_mut(&pid) {
                if player.orphaned_at.is_some() {
                    continue;
                }
                let dx = chicken_x - player.x;
                let dz = chicken_z - player.z;
                let dist = (dx * dx + dz * dz).sqrt();
                if dist <= XP_CHICKEN_RADIUS {
                    let proximity = 1.0 - (dist / XP_CHICKEN_RADIUS);
                    player.reward.accumulated_xp += XP_PER_SEC * proximity;
                    if proximity >= 0.999 {
                        player.reward.chicken_hold_time += 1;
                    }
                }
                // Only the current chicken holder accumulates possession time.
                // The time itself was credited above, in real seconds.
                if player.is_current_holder {
                    // Instant victory check: first to 60 seconds wins.
                    if player.accumulated_possession >= VICTORY_POSSESSION_SECONDS {
                        self.finish_round_with_instant_victory(now, &pid);
                        return;
                    }
                }
                // The HUD's MON readout is the carried match balance, not a
                // stream. Keep the legacy reward field in step so the existing
                // settlement report settles exactly what the player carried.
                player.reward.accumulated_mon =
                    player.carried_mon as f64 / MON_MICRO_PER_MON as f64;
            }
        }

        // MON still in the arena: uncollected drops plus the integer remainder
        // that was never allocated. This is what the HUD labels as the pool.
        let pool = self.mon_remaining_micro() as f64 / MON_MICRO_PER_MON as f64;
        let ids: Vec<String> = self.players.keys().cloned().collect();
        for pid in ids {
            let reward = &self.players[&pid].reward;
            let msg = RewardUpdate {
                msg_type: "reward_update",
                xp: reward.accumulated_xp.floor() as i64,
                mon: round6(reward.accumulated_mon),
                pool: round6(pool),
                hold_time: reward.chicken_hold_time,
                // New fields for possession progress HUD.
                possession_time: self.players[&pid].accumulated_possession.floor() as i64,
                victory_target: VICTORY_POSSESSION_SECONDS as i64,
            };
            self.pending_reward_msgs.push((pid, encode(&msg)));
        }
    }

    /// Every live player's totals for the round, ordered possession-first with a
    /// stable id tie-break so the same round always produces the same report.
    fn settlement_players(&self) -> Vec<PlayerResult> {
        let mut players: Vec<PlayerResult> = self
            .players
            .values()
            .filter(|player| player.orphaned_at.is_none())
            .map(|player| PlayerResult {
                player_id: player.id.clone(),
                player_name: player.username.clone(),
                possession_seconds: player.accumulated_possession.floor(),
                xp: player.reward.accumulated_xp.floor(),
                mon: round6(player.carried_mon as f64 / MON_MICRO_PER_MON as f64),
            })
            .collect();
        players.sort_by(|left, right| {
            right
                .possession_seconds
                .partial_cmp(&left.possession_seconds)
                .unwrap_or(std::cmp::Ordering::Equal)
                .then_with(|| left.player_id.cmp(&right.player_id))
        });
        players
    }

    /// Build the result the control plane settles from.
    ///
    /// Shares are derived from the *same* `meta` that was published to the
    /// clients, so the ledger and the result screen can never disagree. A round
    /// without a holder/progress pair (instant victory, deterministic fallback)
    /// collapses to a single 100% share for the winner.
    fn build_round_result(
        &self,
        now: i64,
        reason: &str,
        winner_id: Option<&str>,
        winner_name: &str,
        meta: &Value,
    ) -> RoundResult {
        let possession_of = |id: &str| -> f64 {
            self.players
                .get(id)
                .map(|player| player.accumulated_possession.floor())
                .unwrap_or(0.0)
        };

        let mut shares = Vec::new();
        for (id_key, name_key, time_key, share_key) in [
            ("holderId", "holderName", "holderTime", "holderShare"),
            ("progressId", "progressName", "progressTime", "progressShare"),
        ] {
            let id = meta.get(id_key).and_then(Value::as_str).unwrap_or("");
            if id.is_empty() {
                continue;
            }
            let share = meta.get(share_key).and_then(Value::as_f64).unwrap_or(0.0);
            if share <= 0.0 {
                continue;
            }
            shares.push(Share {
                player_id: id.to_string(),
                player_name: meta
                    .get(name_key)
                    .and_then(Value::as_str)
                    .unwrap_or("")
                    .to_string(),
                seconds: meta
                    .get(time_key)
                    .and_then(Value::as_f64)
                    .unwrap_or_else(|| possession_of(id)),
                share,
            });
        }

        if shares.is_empty() {
            if let Some(id) = winner_id {
                shares.push(Share {
                    player_id: id.to_string(),
                    player_name: winner_name.to_string(),
                    seconds: possession_of(id),
                    share: 1.0,
                });
            }
        }

        RoundResult {
            reason: reason.to_string(),
            ended_at: now,
            winner: winner_id.map(|id| Winner {
                player_id: id.to_string(),
                player_name: winner_name.to_string(),
                possession_seconds: possession_of(id),
            }),
            split: Split {
                is_split: shares.len() > 1,
                shares,
            },
            players: self.settlement_players(),
            mon_economy: self.mon_economy_report(),
        }
    }

    /// Called when a player reaches 60s possession time — instant victory.
    fn finish_round_with_instant_victory(&mut self, now: i64, victor_id: &str) {
        let victor_name = self
            .players
            .get(victor_id)
            .map(|p| p.username.clone())
            .unwrap_or_else(|| "Unknown".to_string());

        let meta = json!({
            "winnerId": victor_id,
            "winnerName": victor_name,
            "secondId": Value::Null,
            "secondName": "",
            "victoryType": "instant", // 60s possession reached
        });
        self.publish_event(
            "match_winner",
            &format!("{} reached 60s possession and wins!", victor_name),
            victor_id,
            &meta,
        );

        // Capture the result before the batch reset clears the players.
        self.pending_settlement =
            Some(self.build_round_result(now, "instant", Some(victor_id), &victor_name, &meta));

        self.reset_round_for_next_batch(now);
    }

    fn finish_round(&mut self, now: i64) {
        // Buzzer resolution: global timer expired.
        // Settle the running part of the current holder's possession first so the
        // split is based on the most accurate totals.
        if let Some(holder_id) = self.chicken.holder_id.clone() {
            self.credit_possession(&holder_id, now);
        }
        let (holder_id, holder_name, holder_possession) = if self.chicken.is_held {
            if let Some(holder) = self
                .chicken
                .holder_id
                .as_ref()
                .and_then(|h| self.players.get(h))
            {
                (Some(holder.id.clone()), holder.username.clone(), holder.accumulated_possession.floor())
            } else {
                (None, "No one".to_string(), 0.0)
            }
        } else {
            (None, "No one".to_string(), 0.0)
        };

        // Find eligible player with highest accumulated possession.
        let mut best_id = None;
        let mut best_name = "No one".to_string();
        let mut best_possession = 0.0;

        for player in self.players.values() {
            if player.orphaned_at.is_some() {
                continue; // Eliminated players are not eligible.
            }
            // Whole seconds only, so the Rust and Node servers compute the exact
            // same split shares for the same match.
            let possession = player.accumulated_possession.floor();
            if possession > best_possession {
                best_possession = possession;
                best_id = Some(player.id.clone());
                best_name = player.username.clone();
            } else if possession == best_possession && best_possession > 0.0 {
                // Deterministic tie-break: lower player id wins (stable ordering).
                if let Some(ref current_best) = best_id {
                    if player.id < *current_best {
                        best_id = Some(player.id.clone());
                        best_name = player.username.clone();
                    }
                }
            }
        }

        let (winner_id, winner_name, split_meta) = match (holder_id.clone(), best_id.clone()) {
            (Some(h_id), Some(b_id)) if h_id == b_id => {
                // Current holder is also the highest-progress player.
                // `json!` only borrows its operands, so the meta is built before
                // the ids/names are moved into the tuple.
                let meta = json!({
                    "split": false,
                    "holderShare": 1.0,
                    "progressShare": 0.0,
                    "holderId": h_id,
                    "holderName": holder_name,
                    "holderTime": holder_possession,
                    "progressId": b_id,
                    "progressName": best_name,
                    "progressTime": best_possession,
                });
                (Some(h_id), holder_name, meta)
            }
            (Some(h_id), Some(b_id)) => {
                // Different players: split reward proportionally to accumulated possession.
                let holder_time = holder_possession;
                let progress_time = best_possession;
                let total = holder_time + progress_time;
                let (holder_share, progress_share) = if total > 0.0 {
                    (holder_time / total, progress_time / total)
                } else {
                    (0.5, 0.5) // Safe fallback if both zero.
                };
                // Winner for event purposes is the holder (they have the chicken).
                // But we record the split in meta for the client.
                // Build meta first: json! only borrows its operands, so the moves
                // below are safe.
                let split_meta = json!({
                    "split": true,
                    "holderId": h_id,
                    "holderName": holder_name,
                    "holderTime": holder_time,
                    "holderShare": holder_share,
                    "progressId": b_id,
                    "progressName": best_name,
                    "progressTime": progress_time,
                    "progressShare": progress_share,
                });
                (Some(h_id), holder_name, split_meta)
            }
            (Some(h_id), None) => {
                // Holder exists but no other eligible player with possession.
                // Holder wins 100%.
                let meta = json!({
                    "split": false,
                    "holderShare": 1.0,
                    "progressShare": 0.0,
                    "holderId": h_id,
                    "holderName": holder_name,
                    "holderTime": holder_possession,
                    "progressId": "",
                    "progressName": "",
                    "progressTime": 0,
                });
                (Some(h_id), holder_name, meta)
            }
            (None, Some(b_id)) => {
                // No current holder; best possession player wins.
                let meta = json!({
                    "split": false,
                    "holderShare": 0.0,
                    "progressShare": 1.0,
                    "holderId": "",
                    "holderName": "",
                    "holderTime": 0,
                    "progressId": b_id,
                    "progressName": best_name,
                    "progressTime": best_possession,
                });
                (Some(b_id), best_name, meta)
            }
            (None, None) => {
                // No holder, no eligible player with possession.
                // Deterministic fallback: first player by id (stable ordering).
                let mut fallback_id = None;
                let mut fallback_name = "No one".to_string();
                let mut player_ids: Vec<String> = self.players.keys().cloned().collect();
                player_ids.sort();
                if let Some(id) = player_ids.first() {
                    if let Some(p) = self.players.get(id) {
                        if p.orphaned_at.is_none() {
                            fallback_id = Some(p.id.clone());
                            fallback_name = p.username.clone();
                        }
                    }
                }
                (fallback_id, fallback_name, json!({
                    "split": false,
                    "holderShare": 0.0,
                    "progressShare": 0.0,
                    "fallback": true,
                    "holderId": "",
                    "holderName": "",
                    "holderTime": 0,
                    "progressId": "",
                    "progressName": "",
                    "progressTime": 0,
                }))
            }
        };

        // Capture the reportable result before the players are cleared. The split
        // is read back from the same `meta` the clients received, so the ledger
        // and the result screen cannot disagree.
        self.pending_settlement = Some(self.build_round_result(
            now,
            "buzzer",
            winner_id.as_deref(),
            &winner_name,
            &split_meta,
        ));

        if let Some(ref wid) = winner_id {
            let message = format!("{} won the match", winner_name);
            let mut meta = split_meta;
            meta["winnerId"] = json!(wid);
            meta["winnerName"] = json!(winner_name);
            meta["victoryType"] = json!("buzzer");
            self.publish_event("match_winner", &message, wid, &meta);
        } else {
            let message = "No winner this match".to_string();
            let meta = json!({
                "winnerId": Value::Null,
                "winnerName": "No one",
                "victoryType": "buzzer",
                "split": false,
            });
            self.publish_event("match_winner", &message, "", &meta);
        }

        self.reset_round_for_next_batch(now);
    }

    fn reset_round_for_next_batch(&mut self, now: i64) {
        self.pending_close_all = true;

        self.players.clear();
        self.player_cell_index.clear();
        self.cell_occupants.clear();
        self.recipient_state.clear();
        self.pending_reward_msgs.clear();
        self.reward_accumulator = 0.0;

        self.reset_chicken_state();
        self.randomize_all_item_spawns();
        self.reset_mon_economy();

        self.match_running = false;
        self.match_time_left = MATCH_DURATION_SECONDS;
        self.match_started_this_round = false;
        self.match_start_countdown = -1.0;

        self.storm_radius = STORM_START_RADIUS;
        self.storm_shrink_timer = 0.0;
        self.storm_is_shrinking = false;
        self.storm_shrink_progress = 0.0;
        self.storm_start_radius = STORM_START_RADIUS;
        self.storm_target_radius = STORM_START_RADIUS;

        self.batch_reset_until_ms = now + 500;
    }

    fn build_encoded_match(&self) -> MatchNet {
        let countdown = if self.match_start_countdown >= 0.0 {
            self.match_start_countdown.ceil().max(0.0) as i64
        } else {
            0
        };
        MatchNet {
            t: (self.match_time_left * 100.0).round() as i64,
            r: if self.match_running { 1 } else { 0 },
            d: (MATCH_DURATION_SECONDS * 100.0).round() as i64,
            min: self.min_players_to_start as i64,
            max: self.max_players.map(|m| m as i64),
            sr: (self.storm_radius * 100.0).round() as i64,
            pl: self.player_count() as i64,
            c: countdown,
        }
    }

    pub fn tick(&mut self, now: i64) -> TickOutput {
        self.simulate(now);

        let mut out = TickOutput::default();
        out.events = std::mem::take(&mut self.pending_events);
        out.game_events = std::mem::take(&mut self.pending_game_events);
        // Taken before the `pending_close_all` early return: a finished round sets
        // both flags on the same tick, and the result must still reach the caller.
        out.settlement = self.pending_settlement.take();

        if self.pending_close_all {
            self.pending_close_all = false;
            out.close_all = true;
            return out;
        }

        // Expire orphaned players whose reconnect grace window has passed.
        let expired: Vec<String> = self
            .players
            .values()
            .filter(|p| p.orphaned_at.map(|t| t <= now).unwrap_or(false))
            .map(|p| p.id.clone())
            .collect();
        for id in expired {
            let _ = self.remove_player(&id, now);
        }

        // Only LIVE players are broadcast. An orphaned player is held for the
        // reconnect grace window so a client that comes back can resume it, but it
        // has no connection: sending it makes every other client render a frozen
        // avatar at its last position, and the player who just rejoined sees their
        // own ghost standing next to them. Dropping it here also makes the next
        // delta carry a `removed` entry, so clients drop it the moment the socket
        // goes away instead of waiting for the grace window to expire.
        let current_players: HashMap<String, PlayerNet> = self
            .players
            .values()
            .filter(|p| p.orphaned_at.is_none())
            .map(|p| (p.id.clone(), encode_player(p)))
            .collect();
        let current_chicken = encode_item(&self.chicken);
        let mut current_mon_drops: Vec<MonDropNet> =
            self.mon_drops.values().map(encode_mon_drop).collect();
        current_mon_drops.sort_by(|a, b| a.i.cmp(&b.i));
        let current_items: Vec<ItemNet> = self
            .power_up_ids
            .iter()
            .filter_map(|id| self.power_ups.get(id))
            .map(encode_item)
            .chain(
                self.weapon_ids
                    .iter()
                    .filter_map(|id| self.weapons.get(id))
                    .map(encode_item),
            )
            .collect();
        let current_match = self.build_encoded_match();

        let recipient_ids: Vec<String> = self
            .players
            .values()
            .filter(|p| p.orphaned_at.is_none())
            .map(|p| p.id.clone())
            .collect();
        let mut messages = std::mem::take(&mut self.pending_reward_msgs);

        for recipient_id in recipient_ids {
            if let Some(bytes) = build_recipient_payload(
                &self.players,
                &self.cell_occupants,
                &mut self.recipient_state,
                &recipient_id,
                &current_players,
                &current_chicken,
                &current_mon_drops,
                &current_match,
                &current_items,
                now,
            ) {
                messages.push((recipient_id, bytes));
            }
        }

        out.messages = messages;
        out
    }
}

// ---------------------------------------------------------------------------
// Free helpers (kept separate to keep field borrows disjoint)
// ---------------------------------------------------------------------------

fn get_cell_coords(x: f64, z: f64) -> (i32, i32) {
    (
        (x / CELL_SIZE).floor() as i32,
        (z / CELL_SIZE).floor() as i32,
    )
}

fn get_cell_key(cx: i32, cz: i32) -> String {
    format!("{}:{}", cx, cz)
}

fn encode_player(player: &Player) -> PlayerNet {
    PlayerNet {
        id: player.id.clone(),
        x: quantize_position(player.x),
        y: quantize_position(player.y),
        z: quantize_position(player.z),
        r: quantize_rotation(player.rotation_y),
        a: anim_name_to_id(&player.animation).unwrap_or(0),
        skin: if player.skin.is_empty() {
            "defaultnad".to_string()
        } else {
            player.skin.clone()
        },
        // Whole seconds only: the holder's possession is credited once a second, so
        // this changes at most once per tick and costs one delta per second.
        ps: player.accumulated_possession.floor() as i64,
        act: player.action,
        aseq: player.action_seq,
        sl: (player.slowed_until_ms - now_ms()).max(0),
        cm: player.carried_mon,
        u: None,
    }
}

fn encode_item(item: &Item) -> ItemNet {
    ItemNet {
        i: item.id.clone(),
        x: quantize_position(item.x),
        y: quantize_position(item.y),
        z: quantize_position(item.z),
        r: quantize_rotation(item.rotation_y),
        h: if item.is_held { 1 } else { 0 },
        o: item.holder_id.clone().unwrap_or_default(),
    }
}

fn encode_mon_drop(drop: &MonDrop) -> MonDropNet {
    MonDropNet {
        i: drop.id.clone(),
        x: quantize_position(drop.x),
        y: quantize_position(drop.y),
        z: quantize_position(drop.z),
        m: drop.amount_micro,
    }
}

/// Build the map + stable wire-id order for one item family. The first copy keeps
/// the base id (`w1`), later copies get `w1#2`, `w1#3`, ... so existing clients and
/// the first copy stay wire-compatible.
fn build_items(spawns: &SpawnConfig, bases: &[&str]) -> (HashMap<String, Item>, Vec<String>) {
    let mut items = HashMap::new();
    let mut ids = Vec::new();
    for base in bases {
        let count = spawns.pickups.get(*base).copied().unwrap_or(0);
        for copy in 0..count {
            let id = item_instance_id(base, copy);
            ids.push(id.clone());
            items.insert(id.clone(), Item::new(&id));
        }
    }
    (items, ids)
}

/// Radius that item spawns are drawn from for the storm's current size.
///
/// The storm is a circle centred on the origin that starts at STORM_START_RADIUS
/// and only shrinks, so every spawn has to stay inside the *current* circle or it
/// lands where players take storm damage (that is how the chicken ended up at the
/// far edge of the map). `ITEM_SPAWN_MARGIN` of clearance keeps it off the wall,
/// and the floor stops a closed-in storm from stacking every item on one point.
fn item_spawn_radius(storm_radius: f64) -> f64 {
    let safe = storm_radius.min(STORM_START_RADIUS) - ITEM_SPAWN_MARGIN;
    safe.clamp(ITEM_SPAWN_MIN_RADIUS, ITEM_SPAWN_RADIUS)
}

fn random_item_spawn_point(storm_radius: f64) -> (f64, f64, f64, f64) {
    let mut rng = rand::thread_rng();
    let radius = item_spawn_radius(storm_radius);
    // sqrt(u) instead of u keeps the disc uniform; without it everything would
    // bunch up around the centre.
    let distance = radius * rng.gen::<f64>().sqrt();
    let angle = rng.gen_range(0.0..(std::f64::consts::PI * 2.0));
    (
        distance * angle.cos(),
        FLOOR_Y,
        distance * angle.sin(),
        rng.gen_range(0.0..(std::f64::consts::PI * 2.0)),
    )
}

fn update_rate_for_distance(distance: f64) -> f64 {
    if distance <= NEAR_UPDATE_DISTANCE {
        NEAR_UPDATE_RATE
    } else if distance <= MEDIUM_UPDATE_DISTANCE {
        MEDIUM_UPDATE_RATE
    } else {
        FAR_UPDATE_RATE
    }
}

fn collect_visible_player_ids(
    players: &HashMap<String, Player>,
    cell_occupants: &HashMap<String, HashSet<String>>,
    recipient_id: &str,
) -> Vec<String> {
    let recipient = match players.get(recipient_id) {
        Some(p) => p,
        None => return vec![],
    };
    let (cx, cz) = get_cell_coords(recipient.x, recipient.z);
    let mut ids: HashSet<String> = HashSet::new();
    for dx in -CELL_REPLICATION_RADIUS..=CELL_REPLICATION_RADIUS {
        for dz in -CELL_REPLICATION_RADIUS..=CELL_REPLICATION_RADIUS {
            let key = get_cell_key(cx + dx, cz + dz);
            if let Some(occupants) = cell_occupants.get(&key) {
                for id in occupants {
                    ids.insert(id.clone());
                }
            }
        }
    }
    ids.insert(recipient_id.to_string());
    ids.into_iter().collect()
}

#[allow(clippy::too_many_arguments)]
fn build_recipient_payload(
    players: &HashMap<String, Player>,
    cell_occupants: &HashMap<String, HashSet<String>>,
    recipient_state: &mut HashMap<String, RecipientState>,
    recipient_id: &str,
    current_players: &HashMap<String, PlayerNet>,
    current_chicken: &ItemNet,
    current_mon_drops: &[MonDropNet],
    current_match: &MatchNet,
    current_items: &[ItemNet],
    now: i64,
) -> Option<Vec<u8>> {
    let recipient = players.get(recipient_id)?;
    let state = recipient_state
        .entry(recipient_id.to_string())
        .or_insert_with(RecipientState::new);

    let should_full = (now - state.last_full_snapshot_at) >= FULL_SNAPSHOT_INTERVAL_MS;
    let should_heartbeat = (now - state.last_match_heartbeat_at) >= MATCH_HEARTBEAT_INTERVAL_MS;

    let visible_ids = collect_visible_player_ids(players, cell_occupants, recipient_id);
    let mut visible: HashMap<String, PlayerNet> = HashMap::new();
    for id in &visible_ids {
        if let Some(encoded) = current_players.get(id) {
            visible.insert(id.clone(), encoded.clone());
        }
    }

    if should_full {
        let mut full: Vec<PlayerNet> = Vec::with_capacity(visible.len());
        for encoded in visible.values() {
            let mut entry = encoded.clone();
            entry.u = players.get(&encoded.id).map(|src| src.username.clone());
            full.push(entry);
        }

        state.last_sent_players = visible.clone();
        state.last_sent_player_at = visible.keys().map(|id| (id.clone(), now)).collect();
        state.last_sent_chicken = Some(current_chicken.clone());
        state.last_sent_mon_drops = Some(current_mon_drops.to_vec());
        state.last_sent_items = Some(current_items.to_vec());
        state.last_sent_match = Some(current_match.clone());
        state.last_full_snapshot_at = now;
        state.last_match_heartbeat_at = now;

        let msg = StateFull {
            msg_type: "state_full",
            q: 1,
            players: full,
            chicken: current_chicken.clone(),
            items: current_items.to_vec(),
            mon_drops: current_mon_drops.to_vec(),
            match_state: current_match.clone(),
        };
        return Some(encode(&msg));
    }

    let mut delta = StateDelta {
        msg_type: "state_delta",
        q: 1,
        ..Default::default()
    };

    let mut changed_players: Vec<PlayerNet> = Vec::new();
    for (id, encoded) in visible.iter() {
        let current = match players.get(id) {
            Some(p) => p,
            None => continue,
        };
        let distance = length3(
            current.x - recipient.x,
            current.y - recipient.y,
            current.z - recipient.z,
        );
        let last_sent_at = *state.last_sent_player_at.get(id).unwrap_or(&0);
        let interval_ms = 1000.0 / update_rate_for_distance(distance);
        // An action is an event: skip the distance rate limit so a shot reaches
        // every viewer on the next tick instead of waiting up to 200 ms.
        let action_changed = state
            .last_sent_players
            .get(id)
            .map(|p| p.aseq != encoded.aseq)
            .unwrap_or(true);
        if action_changed || (now - last_sent_at) as f64 >= interval_ms {
            changed_players.push(encoded.clone());
            state.last_sent_players.insert(id.clone(), encoded.clone());
            state.last_sent_player_at.insert(id.clone(), now);
        }
    }

    let mut removed: Vec<String> = Vec::new();
    let tracked: Vec<String> = state.last_sent_players.keys().cloned().collect();
    for id in tracked {
        if !visible.contains_key(&id) {
            removed.push(id.clone());
            state.last_sent_players.remove(&id);
            state.last_sent_player_at.remove(&id);
        }
    }

    let chicken_changed = state.last_sent_chicken.as_ref() != Some(current_chicken);
    let mon_drops_changed = state.last_sent_mon_drops.as_deref() != Some(current_mon_drops);
    let items_changed = state.last_sent_items.as_deref() != Some(current_items);
    let match_changed = state.last_sent_match.as_ref() != Some(current_match);

    if !changed_players.is_empty() {
        delta.players = Some(changed_players);
    }
    if !removed.is_empty() {
        delta.removed = Some(removed);
    }
    if chicken_changed || should_heartbeat {
        delta.chicken = Some(current_chicken.clone());
        state.last_sent_chicken = Some(current_chicken.clone());
    }
    if mon_drops_changed || should_heartbeat {
        delta.mon_drops = Some(current_mon_drops.to_vec());
        state.last_sent_mon_drops = Some(current_mon_drops.to_vec());
    }
    if items_changed || should_heartbeat {
        delta.items = Some(current_items.to_vec());
        state.last_sent_items = Some(current_items.to_vec());
    }
    if match_changed || should_heartbeat {
        delta.match_state = Some(current_match.clone());
        state.last_sent_match = Some(current_match.clone());
        state.last_match_heartbeat_at = now;
    }

    if delta.players.is_none()
        && delta.removed.is_none()
        && delta.chicken.is_none()
        && delta.mon_drops.is_none()
        && delta.items.is_none()
        && delta.match_state.is_none()
    {
        return None;
    }

    Some(encode(&delta))
}

/// Node `sanitizeMeta`: keep string/number/bool/null values with short keys.
pub fn sanitize_meta(value: Option<&Value>) -> Value {
    let mut out = serde_json::Map::new();
    if let Some(Value::Object(map)) = value {
        for (key, val) in map {
            if key.chars().count() > 40 {
                continue;
            }
            match val {
                Value::String(_) | Value::Number(_) | Value::Bool(_) | Value::Null => {
                    out.insert(key.clone(), val.clone());
                }
                _ => {}
            }
        }
    }
    Value::Object(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn connect_message_encodes_as_map() {
        let bytes = encode(&ConnectMsg {
            msg_type: "connect",
            id: "abc".into(),
            username: "bob".into(),
            skin: "s-default".into(),
            xp: 0,
        });
        let v: Value = rmp_serde::from_slice(&bytes).unwrap();
        assert_eq!(v["type"], "connect");
        assert_eq!(v["username"], "bob");
        assert_eq!(v["xp"], 0);
    }

    #[test]
    fn full_snapshot_has_expected_shape() {
        let mut room = Room::new();
        room.add_player("p1", "alice", "s-default", 0, 1);
        room.add_player("p2", "bob", "s-default", 0, 2);

        let out = room.tick(1_000_000_000_000);
        let (_, bytes) = out.messages.iter().find(|(id, _)| id == "p1").unwrap();
        let v: Value = rmp_serde::from_slice(bytes).unwrap();

        assert_eq!(v["type"], "state_full");
        assert_eq!(v["q"], 1);
        assert_eq!(v["players"].as_array().unwrap().len(), 2);
        assert_eq!(v["match"]["pl"], 2);
        assert_eq!(v["chicken"]["i"], "Chicken");
        assert_eq!(v["mon_drops"].as_array().unwrap().len(), 0);
        assert_eq!(v["players"].as_array().unwrap()[0]["cm"], 0);
        // One entry per server-tracked power-up and weapon, so retiring an id does
        // not leave this assertion behind (the HOOK removal did exactly that).
        assert_eq!(
            v["items"].as_array().unwrap().len(),
            POWER_UP_IDS.len() + WEAPON_IDS.len()
        );
        assert!(v["players"].as_array().unwrap()[0]["u"].is_string());
    }

    #[test]
    fn update_state_carries_weapon_actions() {
        let mut room = Room::new();
        room.add_player("p1", "alice", "s-default", 0, 1);

        let shot = serde_json::json!({
            "type": "update_state",
            "qx": 0, "qy": 0, "qz": 0, "qrot": 0, "anim_id": 0,
            "act": 1, "act_seq": 3
        });
        room.apply_update_state("p1", &shot);
        let player = room.players.get("p1").unwrap();
        assert_eq!(player.action, 1);
        assert_eq!(player.action_seq, 3);
        // The snapshot carries the pair unchanged, so a remote can replay it once.
        let encoded = encode_player(player);
        assert_eq!(encoded.act, 1);
        assert_eq!(encoded.aseq, 3);

        // An unknown kind (newer client / corrupted frame) reads as "no action".
        let unknown = serde_json::json!({
            "type": "update_state",
            "qx": 0, "qy": 0, "qz": 0, "qrot": 0, "anim_id": 0,
            "act": 9, "act_seq": 4
        });
        room.apply_update_state("p1", &unknown);
        let player = room.players.get("p1").unwrap();
        assert_eq!(player.action, 0);
        assert_eq!(player.action_seq, 4);
    }

    #[test]
    fn movement_is_clamped() {
        let mut room = Room::new();
        room.add_player("p1", "alice", "s-default", 0, 1);
        let data = serde_json::json!({
            "type": "update_state",
            "qx": 100000, "qy": 0, "qz": 0, "qrot": 0, "anim_id": 1
        });
        room.apply_update_state("p1", &data);
        let player = room.players.get("p1").unwrap();
        assert!(player.x <= MAX_PLAYER_SPEED * 0.5 + 0.001, "x={}", player.x);
        assert_eq!(player.animation, "running");
    }

    #[test]
    fn pickup_sets_authoritative_holder() {
        let mut room = Room::new();
        room.add_player("p1", "alice", "s-default", 0, 1);
        room.pickup_request("p1", "Chicken", 1_000_000_000_000);
        assert!(room.chicken.is_held);
        assert_eq!(room.chicken.holder_id.as_deref(), Some("p1"));

        // A second player can steal it (last claim wins).
        room.add_player("p2", "bob", "s-default", 0, 2);
        room.pickup_request("p2", "Chicken", 1_000_000_000_000);
        assert_eq!(room.chicken.holder_id.as_deref(), Some("p2"));
    }

    #[test]
    fn weapons_spawn_and_recycle_like_power_ups() {
        let mut room = live_room();
        // Every weapon starts free and placed by the round-start roll.
        for id in WEAPON_IDS {
            let item = &room.weapons[id];
            assert!(!item.is_held, "{id} must start unheld");
            assert!(item.holder_id.is_none(), "{id} must start unowned");
        }

        room.pickup_request("p1", "w1", 1_000_000_000_000);
        assert!(room.weapons["w1"].is_held);
        assert_eq!(room.weapons["w1"].holder_id.as_deref(), Some("p1"));

        // A spent weapon is released and re-rolled, exactly like a used power-up.
        room.use_request("p1", "w1");
        let item = &room.weapons["w1"];
        assert!(!item.is_held, "a used weapon must be free again");
        assert!(item.holder_id.is_none(), "a used weapon must be unowned");
    }

    #[test]
    fn spawn_config_creates_extra_item_copies() {
        let mut spawns = SpawnConfig::default();
        spawns.pickups.insert("w1".to_string(), 3);
        spawns.pickups.insert("p2".to_string(), 0);
        let mut room = Room::new_with_spawns(spawns);
        room.add_player("p1", "alice", "s-default", 0, 1);

        assert!(room.weapons.contains_key("w1"));
        assert!(room.weapons.contains_key("w1#2"));
        assert!(room.weapons.contains_key("w1#3"));
        assert!(!room.weapons.contains_key("w1#4"));
        assert!(!room.power_ups.contains_key("p2"));
        assert_eq!(
            room.weapon_ids
                .iter()
                .filter(|id| base_item_id(id) == "w1")
                .count(),
            3
        );

        // A suffixed copy is a normal server item: grab, spend, and re-roll it.
        room.pickup_request("p1", "w1#2", 1_000_000_000_000);
        assert!(room.weapons["w1#2"].is_held);
        assert_eq!(room.weapons["w1#2"].holder_id.as_deref(), Some("p1"));
        room.use_request("p1", "w1#2");
        assert!(!room.weapons["w1#2"].is_held);
        assert!(room.weapons["w1#2"].holder_id.is_none());
    }

    #[test]
    fn a_weapon_drops_where_its_holder_died() {
        let mut room = live_room();
        {
            let player = room.players.get_mut("p1").unwrap();
            player.x = 5.0;
            player.z = -3.0;
        }
        room.pickup_request("p1", "w3", 1_000_000_000_000);
        room.remove_player("p1", 1_000_000_000_000);

        let item = &room.weapons["w3"];
        assert!(!item.is_held);
        assert!(item.holder_id.is_none());
        assert!((item.x - 5.0).abs() < 1e-9, "x={}", item.x);
        assert!((item.z + 3.0).abs() < 1e-9, "z={}", item.z);
    }

    // -- win condition ----------------------------------------------------

    /// A room with two players and a live match.
    fn live_room() -> Room {
        let mut room = Room::new();
        room.add_player("p1", "alice", "s-default", 0, 1);
        room.add_player("p2", "bob", "s-default", 0, 2);
        room.match_running = true;
        room.match_started_this_round = true;
        room.match_start_countdown = -1.0;
        room.match_time_left = MATCH_DURATION_SECONDS;
        room
    }

    /// Advance the room by `seconds` of simulated time at the 20 Hz simulation
    /// rate, with the wall clock advancing in lockstep. The possession clock
    /// follows the wall clock, not the simulation step, so the two must be
    /// driven together here.
    fn advance(room: &mut Room, seconds: f64, now: &mut i64) -> TickOutput {
        let steps = (seconds * BROADCAST_RATE as f64).round() as i64;
        let mut out = TickOutput::default();
        for _ in 0..steps {
            *now += 1000 / BROADCAST_RATE as i64;
            out = room.tick(*now);
            if out.close_all {
                break;
            }
        }
        out
    }

    fn winner_meta(room: &Room) -> Value {
        let winner = room
            .event_history
            .iter()
            .rev()
            .find(|e| e["eventType"] == "match_winner")
            .expect("a match_winner event must be published");
        // `Value::clone` explicitly: `winner["meta"].clone()` would clone the
        // reference, not the value.
        Value::clone(&winner["meta"])
    }

    // -- item spawns ------------------------------------------------------

    /// Every item the round starts with: the chicken, the power-ups and the
    /// weapons, as (id, x, z).
    fn item_spots(room: &Room) -> Vec<(String, f64, f64)> {
        let mut spots = vec![("Chicken".to_string(), room.chicken.x, room.chicken.z)];
        for (id, item) in room.power_ups.iter() {
            spots.push((id.clone(), item.x, item.z));
        }
        for (id, item) in room.weapons.iter() {
            spots.push((id.clone(), item.x, item.z));
        }
        spots
    }

    #[test]
    fn items_spawn_inside_the_storm_circle_not_at_the_map_corners() {
        // The map is a 70x70 square but the storm is a 20 m circle around the
        // origin, so sampling the square could drop the chicken at a corner ~49 m
        // out - far outside the safe zone, where it is unreachable without taking
        // storm damage. Spawns must stay in the circle with a margin to spare.
        assert!(
            (item_spawn_radius(STORM_START_RADIUS) - ITEM_SPAWN_RADIUS).abs() < 1e-9,
            "an unshrunk storm must leave ITEM_SPAWN_RADIUS of room"
        );

        let mut room = live_room();
        for round in 0..200 {
            room.randomize_all_item_spawns();
            for (id, x, z) in item_spots(&room) {
                let distance = (x * x + z * z).sqrt();
                assert!(
                    distance <= ITEM_SPAWN_RADIUS + 1e-9,
                    "round {round}: {id} spawned {distance:.2} m from the centre, \
                     outside the {ITEM_SPAWN_RADIUS} m safe circle"
                );
            }
        }
    }

    #[test]
    fn item_respawns_follow_the_storm_as_it_shrinks() {
        // An item used mid-round respawns inside the *current* storm, so it is
        // still reachable after the circle has closed in.
        assert!((item_spawn_radius(8.0) - 4.0).abs() < 1e-9);
        assert!((item_spawn_radius(STORM_MIN_RADIUS) - ITEM_SPAWN_MIN_RADIUS).abs() < 1e-9);
        assert!((item_spawn_radius(1_000.0) - ITEM_SPAWN_RADIUS).abs() < 1e-9);

        let mut room = live_room();
        room.storm_radius = 8.0;
        room.randomize_all_item_spawns();
        for (id, x, z) in item_spots(&room) {
            let distance = (x * x + z * z).sqrt();
            assert!(
                distance <= 4.0 + 1e-9,
                "{id} spawned {distance:.2} m out with an 8 m storm"
            );
        }
    }

    #[test]
    fn possession_accrues_in_wall_clock_seconds() {
        let mut room = live_room();
        let mut now = 1_000_000_000_000i64;
        room.pickup_request("p1", "Chicken", now);
        advance(&mut room, 5.0, &mut now);

        let held = room.players.get("p1").unwrap().accumulated_possession;
        // 5 seconds of holding must buy ~5 seconds of possession: the reward
        // tick fires once per second, so crediting the 20 Hz simulation step
        // here would run the clock 20x too slow.
        assert!(
            (held - 5.0).abs() < 1.0,
            "5s of holding accrued {}s of possession",
            held
        );
    }

    // -- MON economy ------------------------------------------------------

    /// Give `room` a funded pool and split it across the current roster.
    fn allocate(room: &mut Room, pool_mon: f64, now: i64) {
        room.loot_box_pool_mon = pool_mon;
        room.allocate_mon_pool(now);
    }

    #[test]
    fn the_match_pool_is_split_equally_and_conserved() {
        let mut room = live_room();
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 1.8, now);

        // 1.8 MON across two players is 0.9 MON each, exact in micro-MON.
        assert_eq!(room.players["p1"].carried_mon, 900_000);
        assert_eq!(room.players["p2"].carried_mon, 900_000);
        assert_eq!(room.mon_allocated_micro, 1_800_000);
        assert_eq!(room.mon_unallocated_micro, 0);

        let report = room.mon_economy_report();
        assert_eq!(report.pool_micro, 1_800_000);
        assert_eq!(
            report.carried_micro + report.dropped_micro + report.unallocated_micro,
            report.pool_micro,
            "the pool must be fully accounted for"
        );

        // Allocating twice must not mint a second pool.
        room.allocate_mon_pool(now);
        assert_eq!(room.mon_allocated_micro, 1_800_000);
        assert_eq!(room.players["p1"].carried_mon, 900_000);
    }

    #[test]
    fn allocation_keeps_the_integer_remainder_unallocated() {
        let mut room = live_room();
        room.add_player("p3", "carol", "s-default", 0, 3);
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 1.0, now);

        // 1 MON / 3 = 0.333333 MON each, with 1 micro-MON left over.
        assert_eq!(room.players["p1"].carried_mon, 333_333);
        assert_eq!(room.players["p2"].carried_mon, 333_333);
        assert_eq!(room.players["p3"].carried_mon, 333_333);
        assert_eq!(room.mon_unallocated_micro, 1);
        assert_eq!(room.mon_pool_micro, 1_000_000);
    }

    #[test]
    fn a_late_joiner_gets_no_mon_from_the_already_split_pool() {
        let mut room = live_room();
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 1.8, now);
        room.add_player("p3", "carol", "s-default", 0, 3);

        assert_eq!(room.players["p3"].carried_mon, 0);
        assert_eq!(room.mon_allocated_micro, 1_800_000);
        assert_eq!(room.mon_unallocated_micro, 0);
    }

    #[test]
    fn a_room_without_a_funded_pool_allocates_nothing() {
        // The shared practice lobby has no match record and no escrow, so it has
        // no pool to allocate. It must not invent one.
        let mut room = live_room();
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 0.0, now);

        assert_eq!(room.mon_pool_micro, 0);
        assert_eq!(room.mon_allocated_micro, 0);
        assert_eq!(room.mon_unallocated_micro, 0);
        assert_eq!(room.players["p1"].carried_mon, 0);
        assert_eq!(room.players["p2"].carried_mon, 0);
    }

    #[test]
    fn elimination_drops_the_carried_mon_at_the_death_spot_and_zeroes_it() {
        let mut room = live_room();
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 1.8, now);
        {
            let player = room.players.get_mut("p1").unwrap();
            player.x = 4.0;
            player.y = 1.0;
            player.z = -2.0;
        }

        room.handle_player_eliminated("p1");

        assert_eq!(room.players["p1"].carried_mon, 0, "death must empty the wallet");
        let drop = room
            .mon_drops
            .values()
            .next()
            .expect("the carried MON must become a drop");
        assert_eq!(drop.owner_id, "p1");
        assert_eq!(drop.amount_micro, 900_000);
        assert_eq!(drop.x, 4.0);
        assert_eq!(drop.y, 1.0);
        assert_eq!(drop.z, -2.0);

        // The dropped amount is no longer carried, so it is reported as remaining.
        assert_eq!(room.mon_remaining_micro(), 900_000);
    }

    #[test]
    fn a_zero_balance_death_creates_no_valuable_drop() {
        let mut room = live_room();
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 0.0, now);

        room.handle_player_eliminated("p1");

        assert!(
            room.mon_drops.is_empty(),
            "a player with no MON must not create a coin"
        );
    }

    #[test]
    fn a_drop_can_only_be_collected_once_and_only_in_range() {
        let mut room = live_room();
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 1.8, now);
        room.handle_player_eliminated("p1");
        let drop_id = room.mon_drops.keys().next().unwrap().clone();

        // Out of range: nothing happens.
        room.players.get_mut("p2").unwrap().x = MON_PICKUP_RANGE * 10.0;
        room.mon_pickup_request("p2", &drop_id, now);
        assert_eq!(room.players["p2"].carried_mon, 900_000);
        assert!(room.mon_drops.contains_key(&drop_id));

        // In range: the drop is claimed atomically and credited once.
        room.players.get_mut("p2").unwrap().x = 0.0;
        room.mon_pickup_request("p2", &drop_id, now);
        assert_eq!(room.players["p2"].carried_mon, 1_800_000);
        assert!(!room.mon_drops.contains_key(&drop_id));
        assert_eq!(room.mon_collected_micro, 900_000);

        // A repeated request cannot pay the same drop twice.
        room.mon_pickup_request("p2", &drop_id, now);
        assert_eq!(room.players["p2"].carried_mon, 1_800_000);
        assert_eq!(room.mon_collected_micro, 900_000);
    }

    #[test]
    fn multiple_drops_are_collected_independently() {
        let mut room = live_room();
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 1.8, now);
        room.players.get_mut("p1").unwrap().x = 3.0;
        room.players.get_mut("p2").unwrap().x = -3.0;
        room.handle_player_eliminated("p1");
        room.handle_player_eliminated("p2");
        assert_eq!(room.mon_drops.len(), 2);

        let ids: Vec<String> = room.mon_drops.keys().cloned().collect();
        for drop_id in &ids {
            let x = room.mon_drops[drop_id].x;
            room.players.get_mut("p1").unwrap().x = x;
            room.mon_pickup_request("p1", drop_id, now);
        }

        assert_eq!(room.players["p1"].carried_mon, 1_800_000);
        assert!(room.mon_drops.is_empty());
        assert_eq!(room.mon_collected_micro, 1_800_000);
    }

    #[test]
    fn a_voluntary_leave_drops_the_remaining_mon() {
        let mut room = live_room();
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 1.8, now);
        room.players.get_mut("p1").unwrap().x = 5.0;

        room.remove_player("p1", now);

        assert!(!room.players.contains_key("p1"));
        let drop = room
            .mon_drops
            .values()
            .next()
            .expect("leaving must drop the carried MON");
        assert_eq!(drop.owner_id, "p1");
        assert_eq!(drop.amount_micro, 900_000);
        assert_eq!(drop.x, 5.0);
    }

    #[test]
    fn a_temporary_disconnect_keeps_the_balance_for_reconnect() {
        let mut room = live_room();
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 1.8, now);

        assert!(room.orphan_player("p1", 1, now));
        assert!(room.mon_drops.is_empty(), "a disconnect is not a leave");
        assert_eq!(room.players["p1"].carried_mon, 900_000);

        // Reconnecting resumes the same wallet; it never pays out twice.
        assert!(room.resume_player("p1", "alice", "s-default", 9, now));
        assert_eq!(room.players["p1"].carried_mon, 900_000);
        assert!(room.mon_drops.is_empty());
    }

    #[test]
    fn an_expired_reconnect_grace_drops_the_balance_exactly_once() {
        let mut room = live_room();
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 1.8, now);
        assert!(room.orphan_player("p1", 1, now));

        // The tick after the grace window removes the orphan and drops its MON.
        let after = now + RECONNECT_GRACE_MS + 1;
        room.tick(after);
        assert!(!room.players.contains_key("p1"));
        assert_eq!(room.mon_drops.len(), 1);
        assert_eq!(room.mon_drops.values().next().unwrap().amount_micro, 900_000);
    }

    #[test]
    fn the_settlement_report_conserves_the_mon_pool() {
        let mut room = live_room();
        let now = 1_000_000_000_000i64;
        allocate(&mut room, 1.8, now);
        // Alice dies, Bob collects her coin, then the buzzer ends the round.
        room.handle_player_eliminated("p1");
        let drop_id = room.mon_drops.keys().next().unwrap().clone();
        room.mon_pickup_request("p2", &drop_id, now);

        room.match_time_left = 0.0;
        let out = room.tick(now);
        let result = out.settlement.expect("the buzzer must produce a settlement");

        let economy = result.mon_economy;
        assert_eq!(economy.pool_micro, 1_800_000);
        assert_eq!(economy.carried_micro, 1_800_000);
        assert_eq!(economy.dropped_micro, 0);
        assert_eq!(economy.unallocated_micro, 0);
        assert_eq!(economy.collected_micro, 900_000);
        assert_eq!(
            economy.carried_micro + economy.dropped_micro + economy.unallocated_micro,
            economy.pool_micro
        );

        let bob = economy
            .players
            .iter()
            .find(|p| p.player_id == "p2")
            .expect("Bob must appear in the report");
        assert_eq!(bob.carried_micro, 1_800_000);
        let alice = economy
            .players
            .iter()
            .find(|p| p.player_id == "p1")
            .expect("Alice must appear in the report");
        assert_eq!(alice.carried_micro, 0);

        // Every balance change has a unique event id.
        let mut ids: Vec<&str> = economy.events.iter().map(|e| e.id.as_str()).collect();
        let total = ids.len();
        ids.sort_unstable();
        ids.dedup();
        assert_eq!(ids.len(), total, "MON ledger event ids must be unique");
        assert!(economy.events.iter().any(|e| e.event == "allocate"));
        assert!(economy.events.iter().any(|e| e.event == "drop"));
        assert!(economy.events.iter().any(|e| e.event == "collect"));
    }

    #[test]
    fn instant_victory_fires_at_sixty_seconds_and_closes_the_round() {
        let mut room = live_room();
        let mut now = 1_000_000_000_000i64;
        room.pickup_request("p1", "Chicken", now);
        let out = advance(&mut room, 65.0, &mut now);

        assert!(out.close_all, "the round must be closed after the victory");
        let meta = winner_meta(&room);
        assert_eq!(meta["victoryType"], "instant");
        assert_eq!(meta["winnerName"], "alice");
        assert_eq!(meta["winnerId"], "p1");
    }

    #[test]
    fn dropping_the_chicken_freezes_possession_and_re_pickup_resumes_it() {
        let mut room = live_room();
        let mut now = 1_000_000_000_000i64;
        room.pickup_request("p1", "Chicken", now);
        advance(&mut room, 3.0, &mut now);
        let held = room.players.get("p1").unwrap().accumulated_possession;
        assert!((held - 3.0).abs() < 1.0, "held={}", held);

        // Dropping keeps the time already earned but stops the clock.
        room.drop_request("p1", "Chicken", now);
        advance(&mut room, 5.0, &mut now);
        let frozen = room.players.get("p1").unwrap().accumulated_possession;
        assert!(
            (frozen - held).abs() < 0.5,
            "possession must not grow while the chicken is dropped: {} vs {}",
            frozen,
            held
        );

        // Picking it up again continues from the same total.
        room.pickup_request("p1", "Chicken", now);
        advance(&mut room, 2.0, &mut now);
        let resumed = room.players.get("p1").unwrap().accumulated_possession;
        assert!(
            resumed > frozen + 1.0 && resumed < frozen + 3.0,
            "re-pickup must resume the same clock: {} (frozen {})",
            resumed,
            frozen
        );
    }

    #[test]
    fn death_resets_accumulated_possession() {
        let mut room = live_room();
        let mut now = 1_000_000_000_000i64;
        room.pickup_request("p1", "Chicken", now);
        advance(&mut room, 5.0, &mut now);
        assert!(room.players.get("p1").unwrap().accumulated_possession > 4.0);

        room.handle_player_eliminated("p1");
        let player = room.players.get("p1").unwrap();
        assert_eq!(player.accumulated_possession, 0.0);
        assert!(!player.is_current_holder);
        assert!(
            !room.chicken.is_held,
            "the chicken must be released when its holder dies"
        );
    }

    #[test]
    fn buzzer_splits_the_reward_between_the_holder_and_the_progress_leader() {
        let mut room = live_room();
        let mut now = 1_000_000_000_000i64;
        // Alice holds the chicken for 40s, then Bob takes over.
        room.pickup_request("p1", "Chicken", now);
        advance(&mut room, 40.0, &mut now);
        room.drop_request("p1", "Chicken", now);
        room.pickup_request("p2", "Chicken", now);
        advance(&mut room, 10.0, &mut now);

        // Expire the global match timer.
        room.match_time_left = 0.0;
        let out = room.tick(now);
        assert!(out.close_all, "the buzzer must close the round");

        let meta = winner_meta(&room);
        assert_eq!(meta["victoryType"], "buzzer");
        assert_eq!(meta["split"], true);
        assert_eq!(meta["holderName"], "bob");
        assert_eq!(meta["progressName"], "alice");
        let holder_share = meta["holderShare"].as_f64().unwrap();
        let progress_share = meta["progressShare"].as_f64().unwrap();
        assert!(
            (holder_share + progress_share - 1.0).abs() < 1e-9,
            "the shares must sum to 1: {} + {}",
            holder_share,
            progress_share
        );
        assert!(
            holder_share < progress_share,
            "alice accumulated more possession time: {} vs {}",
            holder_share,
            progress_share
        );
    }

    /// The buzzer meta always names the holder and the progress leader.
    ///
    /// The client renders the buzzer screen from these fields, and the on-chain
    /// settlement needs the times, so every outcome has to carry them - not
    /// only the split one.
    #[test]
    fn the_buzzer_meta_always_names_the_holder_and_the_progress_leader() {
        // Alice holds the chicken the whole time: she is both the holder and
        // the progress leader, so the reward is not split.
        let mut room = live_room();
        let mut now = 1_000_000_000_000i64;
        room.pickup_request("p1", "Chicken", now);
        advance(&mut room, 20.0, &mut now);

        room.match_time_left = 0.0;
        let out = room.tick(now);
        assert!(out.close_all, "the buzzer must close the round");

        let meta = winner_meta(&room);
        assert_eq!(meta["victoryType"], "buzzer");
        assert_eq!(meta["split"], false);
        assert_eq!(meta["holderShare"], 1.0);
        assert_eq!(meta["progressShare"], 0.0);
        assert_eq!(meta["holderName"], "alice");
        assert_eq!(meta["progressName"], "alice");
        let holder_time = meta["holderTime"].as_f64().unwrap();
        let progress_time = meta["progressTime"].as_f64().unwrap();
        assert!(
            (holder_time - 20.0).abs() < 1.5,
            "the holder time should be about 20s, got {}",
            holder_time
        );
        assert!(
            (progress_time - 20.0).abs() < 1.5,
            "the progress time should be about 20s, got {}",
            progress_time
        );
    }

    /// Without a holder, the progress leader wins and is still named.
    #[test]
    fn the_buzzer_meta_names_the_progress_leader_without_a_holder() {
        let mut room = live_room();
        let mut now = 1_000_000_000_000i64;
        // Alice accumulates possession and then drops the chicken, so nobody
        // holds it when the timer expires.
        room.pickup_request("p1", "Chicken", now);
        advance(&mut room, 15.0, &mut now);
        room.drop_request("p1", "Chicken", now);

        room.match_time_left = 0.0;
        let out = room.tick(now);
        assert!(out.close_all, "the buzzer must close the round");

        let meta = winner_meta(&room);
        assert_eq!(meta["victoryType"], "buzzer");
        assert_eq!(meta["split"], false);
        assert_eq!(meta["holderShare"], 0.0);
        assert_eq!(meta["progressShare"], 1.0);
        assert_eq!(meta["winnerName"], "alice");
        assert_eq!(meta["progressName"], "alice");
        let progress_time = meta["progressTime"].as_f64().unwrap();
        assert!(
            (progress_time - 15.0).abs() < 1.5,
            "the progress time should be about 15s, got {}",
            progress_time
        );
        assert_eq!(meta["holderName"], "");
        assert_eq!(meta["holderTime"], 0);
    }

    // -- settlement -------------------------------------------------------

    /// The buzzer result carries the same split the clients were shown, so the
    /// ledger and the result screen cannot disagree.
    #[test]
    fn the_buzzer_result_is_captured_for_the_control_plane() {
        let mut room = live_room();
        let mut now = 1_000_000_000_000i64;
        room.pickup_request("p1", "Chicken", now);
        advance(&mut room, 40.0, &mut now);
        room.drop_request("p1", "Chicken", now);
        room.pickup_request("p2", "Chicken", now);
        advance(&mut room, 10.0, &mut now);

        room.match_time_left = 0.0;
        let out = room.tick(now);

        let meta = winner_meta(&room);
        let result = out.settlement.expect("the buzzer must produce a settlement");
        assert_eq!(result.reason, "buzzer");
        assert_eq!(result.ended_at, now);
        assert!(result.split.is_split);
        assert_eq!(result.split.shares.len(), 2);

        let holder = &result.split.shares[0];
        let progress = &result.split.shares[1];
        assert_eq!(holder.player_id, "p2");
        assert_eq!(progress.player_id, "p1");
        assert_eq!(
            holder.share,
            meta["holderShare"].as_f64().unwrap(),
            "the report must reuse the published holder share"
        );
        assert_eq!(
            progress.share,
            meta["progressShare"].as_f64().unwrap(),
            "the report must reuse the published progress share"
        );
        assert!(
            (holder.share + progress.share - 1.0).abs() < 1e-9,
            "the shares must sum to 1"
        );

        let winner = result.winner.expect("the holder must be the winner");
        assert_eq!(winner.player_id, "p2");
        assert!(winner.possession_seconds >= 9.0, "got {}", winner.possession_seconds);

        // Every player's round totals travel with the result, most possession first.
        assert_eq!(result.players.len(), 2);
        assert_eq!(result.players[0].player_id, "p1");
        assert!(result.players[0].possession_seconds >= 39.0);
        assert!(result.players[0].xp > 0.0, "proximity XP must be reported");

        // The result is handed out exactly once.
        assert!(room.tick(now).settlement.is_none());
    }

    /// An instant victory is a single-winner round: one 100% share.
    #[test]
    fn the_instant_victory_result_is_captured_for_the_control_plane() {
        let mut room = live_room();
        let mut now = 1_000_000_000_000i64;
        room.pickup_request("p1", "Chicken", now);
        let out = advance(&mut room, 65.0, &mut now);

        let result = out
            .settlement
            .expect("the instant victory must produce a settlement");
        assert_eq!(result.reason, "instant");
        assert!(!result.split.is_split);
        assert_eq!(result.split.shares.len(), 1);
        assert_eq!(result.split.shares[0].player_id, "p1");
        assert_eq!(result.split.shares[0].share, 1.0);

        let winner = result.winner.expect("there must be a winner");
        assert_eq!(winner.player_name, "alice");
        assert!(
            winner.possession_seconds >= 60.0,
            "the victor must have at least 60s, got {}",
            winner.possession_seconds
        );
    }

}
