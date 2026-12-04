//! Simulation/network constants. These mirror `backend/index.js` exactly so the
//! Rust room server produces byte-compatible frames.

use std::collections::BTreeMap;
use std::sync::OnceLock;

use serde::Deserialize;

pub const PORT: u16 = 8080;

pub const BROADCAST_RATE: u64 = 20;
pub const FIXED_DT: f64 = 1.0 / 20.0;

// Distance-banded replication rates (players).
pub const NEAR_UPDATE_RATE: f64 = 20.0;
pub const MEDIUM_UPDATE_RATE: f64 = 15.0;
pub const FAR_UPDATE_RATE: f64 = 6.0;
pub const NEAR_UPDATE_DISTANCE: f64 = 12.0;
pub const MEDIUM_UPDATE_DISTANCE: f64 = 28.0;

// Area-of-interest grid.
pub const CELL_SIZE: f64 = 18.0;
pub const CELL_REPLICATION_RADIUS: i32 = 3;

pub const FULL_SNAPSHOT_INTERVAL_MS: i64 = 2000;
pub const MATCH_HEARTBEAT_INTERVAL_MS: i64 = 1000;

// Quantization.
pub const POS_SCALE: f64 = 100.0; // centimeters
pub const ROT_SCALE: f64 = 1000.0; // milliradians

pub const MAX_CLIENT_BUFFERED_BYTES: usize = 512 * 1024;

// Websocket limits.
pub const WS_RATE_LIMIT_WINDOW_MS: i64 = 1000;
pub const WS_RATE_LIMIT_MAX_MESSAGES: u32 = 60;
pub const WS_MAX_MESSAGE_SIZE: usize = 4096;
pub const RATE_LIMIT_BAN_DURATION_MS: i64 = 60000;

// Heartbeat sweep. Node pings each game socket every `GAME_HEARTBEAT_INTERVAL_MS` and
// terminates any socket that missed the previous pong, so a client that disappears
// without a clean close does not linger as a frozen player.
pub const GAME_HEARTBEAT_INTERVAL_MS: u64 = 30_000;

// Reconnect grace. A dropped socket keeps its player for this long, so a client that
// reconnects (Godot reconnects in ~4–9 s) can resume the same entity (same position,
// same held items, same id) instead of arriving as a second player. While the player
// is orphaned, their avatar is hidden from everyone and they are not counted in
// `match.pl`. Node has no equivalent; this is a UX improvement for bad networks.
pub const RECONNECT_GRACE_MS: i64 = 20_000;

// How long the server waits for a client to close its own socket after the round
// ended before the socket is dropped anyway.
//
// The round-end notice travels as an ordinary data frame, because an HTTP edge
// proxy (Render's) terminates the WebSocket session itself: a server-sent close
// frame never reaches the client, so the client would sit in a finished round
// until the proxy timed the connection out. The notice tells the client to close
// its side (a client-sent close frame does get through), and this grace period is
// the fallback for a client that ignores the notice.
pub const ROUND_END_GRACE_MS: u64 = 2_000;

// Movement validation.
pub const MAX_PLAYER_SPEED: f64 = 12.0;
pub const GRAB_RANGE: f64 = 3.0;
pub const GRAB_COOLDOWN_MS: i64 = 1500;
pub const GRAB_SLOW_MS: i64 = 2000;
pub const GRAB_SLOW_FACTOR: f64 = 0.45;
pub const MAX_PLAYER_VERTICAL_SPEED: f64 = 36.0;
pub const MAX_THROW_IMPULSE: f64 = 8.0;
pub const CHICKEN_GRAVITY: f64 = 14.0;
pub const FLOOR_Y: f64 = 1.195;

// Match.
pub const MATCH_DURATION_SECONDS: f64 = 480.0;
pub const DEFAULT_MIN_PLAYERS_TO_START: usize = 2;
pub const MATCH_START_COUNTDOWN_SECONDS: f64 = 5.0;

// Victory condition.
pub const VICTORY_POSSESSION_SECONDS: f64 = 60.0;

// Storm.
pub const STORM_START_RADIUS: f64 = 95.0;
pub const STORM_SHRINK_INTERVAL: f64 = 20.0;
pub const STORM_SHRINK_DURATION: f64 = 5.0;
pub const STORM_SHRINK_STEP: f64 = 6.0;
pub const STORM_MIN_RADIUS: f64 = 8.0;

// Rewards.
pub const XP_PER_SEC: f64 = 10.0;
pub const XP_CHICKEN_RADIUS: f64 = 8.0;
pub const REWARD_TICK_INTERVAL_SEC: f64 = 1.0;

// MON loot economy.
//
// The match's funded MON pool (the same pool the old lootbox used, 0.18 x the
// gross prize) is split equally across the eligible roster when the match
// starts. Players carry their share; an elimination or a leave drops the
// carrier's remaining balance as a physical coin, and anyone can collect it.
// The pool is never minted in-game: the server only redistributes what the
// match record funded, and the settlement report accounts for every unit.
pub const MON_MICRO_PER_MON: i64 = 1_000_000;
/// How close a player must be to a MON drop to collect it (3D metres).
pub const MON_PICKUP_RANGE: f64 = 2.5;
/// A hard cap so a pathological round cannot allocate unbounded drop state.
pub const MON_MAX_DROPS: usize = 256;
/// Keep the in-memory economic ledger bounded; the settlement report carries
/// the full accounting summary and the most recent events.
pub const MON_MAX_LEDGER: usize = 512;

// Item spawns.
//
// Items are scattered inside the storm, not across the whole square map. The
// storm is a circle around the origin that starts at STORM_START_RADIUS and only
// ever shrinks, while ARENA_HALF_SIZE describes the square the client minimap
// covers (+/-105). Sampling the square put a corner spawn (up to ~148 from the
// centre) far outside the 95 m safe zone, so the chicken could land somewhere
// nobody could stand without taking storm damage. Spawns are drawn from
// ITEM_SPAWN_RADIUS (the starting circle less a margin of clearance) instead, and
// further clamped to the storm's current radius as it shrinks.
pub const ARENA_HALF_SIZE: f64 = 105.0;
pub const ITEM_SPAWN_MARGIN: f64 = 4.0;
pub const ITEM_SPAWN_RADIUS: f64 = STORM_START_RADIUS - ITEM_SPAWN_MARGIN;
// Floor for the shrink clamp, so a storm that has closed to STORM_MIN_RADIUS
// still spreads respawns over a couple of metres instead of stacking them.
pub const ITEM_SPAWN_MIN_RADIUS: f64 = 1.0;

// Events feed.
pub const MAX_EVENT_HISTORY: usize = 100;

// The server-tracked power-up item ids. p4 is retired: it belonged to the HOOK
// power-up, which the client no longer has.
pub const POWER_UP_IDS: [&str; 4] = ["p1", "p2", "p3", "p5"];

/// The server-tracked weapon pickup ids. Like the power-ups, every client has one
/// copy of each and the server owns the spot and the holder; the id fixes which
/// weapon it spawns as (see LocalPickup2.SERVER_WEAPON_KINDS on the client).
pub const WEAPON_IDS: [&str; 5] = ["w1", "w2", "w3", "w4", "w5"];

/// Maximum copies of one pickup id the spawn config may request. Keeps a typo in
/// `spawns.json` from flooding the arena (and the replication payload).
pub const MAX_ITEM_COPIES: usize = 32;

/// The editable pickup-spawn config. `pickups` maps a base server id (p1..p5,
/// w1..w5) to the number of copies to spawn. The chicken is intentionally not
/// represented: it is the objective item and always spawns exactly once.
#[derive(Debug, Clone, Deserialize)]
pub struct SpawnConfig {
    #[serde(default)]
    pub pickups: BTreeMap<String, usize>,
}

impl Default for SpawnConfig {
    fn default() -> Self {
        let mut pickups = BTreeMap::new();
        for id in POWER_UP_IDS {
            pickups.insert(id.to_string(), 1);
        }
        for id in WEAPON_IDS {
            pickups.insert(id.to_string(), 1);
        }
        Self { pickups }
    }
}

/// Loaded once per process. Edit `config/spawns.json` (or point
/// `SPAWN_CONFIG_PATH` at another file) and restart the server to apply changes.
pub fn spawn_config() -> SpawnConfig {
    static CONFIG: OnceLock<SpawnConfig> = OnceLock::new();
    CONFIG.get_or_init(load_spawn_config).clone()
}

fn load_spawn_config() -> SpawnConfig {
    let explicit = std::env::var("SPAWN_CONFIG_PATH").ok().filter(|v| !v.trim().is_empty());
    let mut candidates: Vec<String> = Vec::new();
    if let Some(path) = explicit {
        candidates.push(path);
    }
    candidates.push("config/spawns.json".to_string());
    candidates.push("backend-rust/config/spawns.json".to_string());

    for path in candidates {
        match std::fs::read_to_string(&path) {
            Ok(raw) => match serde_json::from_str::<SpawnConfig>(&raw) {
                Ok(config) => {
                    let config = sanitize_spawn_config(config);
                    tracing::info!(
                        "spawns: loaded {} pickup entries from {}",
                        config.pickups.len(),
                        path
                    );
                    return config;
                }
                Err(err) => {
                    tracing::warn!("spawns: could not parse {}: {}", path, err);
                }
            },
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
            Err(err) => tracing::warn!("spawns: could not read {}: {}", path, err),
        }
    }

    tracing::warn!(
        "spawns: config file not found; using one copy of every power-up and weapon"
    );
    SpawnConfig::default()
}

fn sanitize_spawn_config(config: SpawnConfig) -> SpawnConfig {
    let mut clean = BTreeMap::new();
    for (raw_id, count) in config.pickups {
        let base = base_item_id(raw_id.trim()).to_string();
        if base == "Chicken" {
            tracing::warn!("spawns: ignoring Chicken; it always spawns once");
            continue;
        }
        if !is_power_up_id(&base) && !is_weapon_id(&base) {
            tracing::warn!("spawns: ignoring unknown pickup id {:?}", raw_id);
            continue;
        }
        let count = count.min(MAX_ITEM_COPIES);
        if count == 0 {
            clean.remove(&base);
        } else {
            clean.insert(base, count);
        }
    }
    SpawnConfig { pickups: clean }
}

/// Strip the instance suffix from a spawn id (`w1#2` -> `w1`). The first copy of
/// an id has no suffix, so existing clients and save data keep the same names.
pub fn base_item_id(item_id: &str) -> &str {
    item_id.split_once('#').map(|(base, _)| base).unwrap_or(item_id)
}

/// The wire id for the `copy`-th instance of a base pickup (`copy` is 0-based).
pub fn item_instance_id(base: &str, copy: usize) -> String {
    if copy == 0 {
        base.to_string()
    } else {
        format!("{}#{}", base, copy + 1)
    }
}

pub fn is_power_up_id(item_id: &str) -> bool {
    POWER_UP_IDS.iter().any(|id| *id == item_id)
}

pub fn is_weapon_id(item_id: &str) -> bool {
    WEAPON_IDS.iter().any(|id| *id == item_id)
}

/// Capacity of the room, mirroring Node's `currentMaxPlayers`.
///
/// `None` means unlimited, which is Node's default (`let currentMaxPlayers = null`).
/// Set `MAX_PLAYERS=N` to reject further connections with a `1008 match_full` close
/// (Node takes this value from its matchmaker/DB instead of the environment);
/// `MAX_PLAYERS=unlimited`, or leaving it unset, keeps the room open.
pub fn max_players() -> Option<usize> {
    let raw = std::env::var("MAX_PLAYERS").ok()?;
    let value = raw.trim();
    if value.is_empty() || value.eq_ignore_ascii_case("unlimited") {
        return None;
    }
    match value.parse::<usize>() {
        Ok(parsed) if parsed > 0 => Some(parsed),
        _ => {
            tracing::warn!(
                "ignoring invalid MAX_PLAYERS={:?} (expected a positive integer or \"unlimited\")",
                raw
            );
            None
        }
    }
}

// ─── Allocated-match registry ───
//
// A room may only exist for a match a host actually created. Hosts create matches
// in the control plane (sponsor dashboard -> Firebase); the Node backend mirrors
// that list at `GET /internal/matches`, and this room server pulls it so that an
// arbitrary `?room=<anything>` cannot spawn an arena. See `registry.rs`.

/// Control-plane (Node) base URL the registry is mirrored from.
pub fn control_plane_url() -> String {
    std::env::var("CONTROL_PLANE_URL")
        .ok()
        .map(|v| v.trim().trim_end_matches('/').to_string())
        .filter(|v| !v.is_empty())
        .unwrap_or_else(|| "https://worldofnads.onrender.com".to_string())
}

/// Shared secret for the control plane's `/internal/*` endpoints. When the control
/// plane leaves its own `INTERNAL_SECRET` unset it accepts any value, so an empty
/// secret still works in development; set the same value on both services to lock
/// the endpoint down.
pub fn internal_secret() -> String {
    std::env::var("INTERNAL_SECRET").unwrap_or_default()
}

/// Shared secret the control plane signs session tokens with. `None` means this side
/// accepts any well-formed token (see `auth.rs`), matching how the control plane treats
/// an unset `INTERNAL_SECRET`: play keeps working while the two services are not yet
/// configured together. Set the same value on both services to actually enforce it.
pub fn session_token_secret() -> Option<String> {
    std::env::var("SESSION_TOKEN_SECRET")
        .ok()
        .map(|v| v.trim().to_string())
        .filter(|v| !v.is_empty())
}

/// How long a mirrored match-list snapshot is trusted before it is re-fetched.
///
/// A short TTL means the control plane is polled constantly (15 s worked out at ~5.8k
/// requests a day, which drew a 429 from the free instance). A join for an id the mirror
/// does not know forces a refresh immediately regardless, so a freshly created match is
/// still joinable within seconds; this only bounds how long a *limit change* takes to
/// land.
pub const MATCH_REGISTRY_TTL_MS: i64 = 60_000;

/// When the registry cannot judge a `room` id at all (it holds no data yet — e.g. right
/// after a cold start, or during a control-plane outage), `false` routes the client to
/// the shared `default` room and `true` refuses the connection. An id the registry *can*
/// judge and finds unallocated is always refused. Either way a non-existent match id can
/// never spawn its own room.
pub fn strict_rooms() -> bool {
    std::env::var("STRICT_ROOMS")
        .map(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "true" | "yes"))
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn default_spawn_config_has_one_of_each_pickup() {
        let config = SpawnConfig::default();
        for id in POWER_UP_IDS.iter().chain(WEAPON_IDS.iter()) {
            assert_eq!(config.pickups.get(*id).copied(), Some(1), "{id}");
        }
        assert!(!config.pickups.contains_key("Chicken"));
    }

    #[test]
    fn instance_ids_keep_the_first_copy_compatible() {
        assert_eq!(item_instance_id("w1", 0), "w1");
        assert_eq!(item_instance_id("w1", 1), "w1#2");
        assert_eq!(base_item_id("w1"), "w1");
        assert_eq!(base_item_id("w1#2"), "w1");
        assert_eq!(base_item_id("p5#12"), "p5");
    }

    #[test]
    fn spawn_config_ignores_chicken_and_unknown_ids() {
        let mut pickups = BTreeMap::new();
        pickups.insert("w1".to_string(), 3);
        pickups.insert("p2".to_string(), 0);
        pickups.insert("Chicken".to_string(), 5);
        pickups.insert("nope".to_string(), 2);
        let config = sanitize_spawn_config(SpawnConfig { pickups });
        assert_eq!(config.pickups.get("w1").copied(), Some(3));
        assert!(!config.pickups.contains_key("p2"));
        assert!(!config.pickups.contains_key("Chicken"));
        assert!(!config.pickups.contains_key("nope"));
    }

    #[test]
    fn spawn_config_clamps_runaway_counts() {
        let mut pickups = BTreeMap::new();
        pickups.insert("w2".to_string(), MAX_ITEM_COPIES + 100);
        let config = sanitize_spawn_config(SpawnConfig { pickups });
        assert_eq!(config.pickups.get("w2").copied(), Some(MAX_ITEM_COPIES));
    }
}
