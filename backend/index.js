import { createServer } from 'http';
import { WebSocketServer } from 'ws';
import { randomUUID, createHmac, timingSafeEqual } from 'crypto';
import { encode as mpEncode, decode as mpDecode } from '@msgpack/msgpack';
import { getPlayerWallet, findActiveMatch, markMatchSettled, getAllMatches, updateMatchStatus, saveReward, updateUserRoles, getPlayerProfile, searchUsers, saveSkin, getSkin, getAllSkins, getPlayerSkin, setPlayerSkin, getMatchRecord, updateMatchRecord, creditPlayerResult, patchReward, getRewardsForUser } from './firebaseClient.js';
import { settleMatchOnchain, settleMatchSplitOnchain, batchStreamMON, lootBoxSteal, getLootBoxPoolOnchain, mintXP, contractWithdraw, createSkinOnchain, getNextSkinId, calcMonPerSec, getMatchOnchain, getContractStatus, getSkinBalance } from './contractClient.js';
import { settleRound, parsePrizeMon, round6, LOOTBOX_POOL_SHARE } from './settlement.js';
import { initAnalyticsDb, logAnalyticsEvent, getAnalyticsSummary, getAnalyticsTimeseries, exportAnalyticsEvents, getMatchPlayerCounts } from './analyticsService.js';
import { refreshAllUserPfps } from './refreshUserPfps.js';
import { attachmentsForId, loadCombos, loadDefaults } from './skinIndex.js';
import {
  approveDeviceLogin,
  cancelDeviceLogin,
  exchangeDeviceLogin,
  fetchPrivyUser,
  getAuthenticatedSession,
  getDeviceLoginStatus,
  lookupDeviceLogin,
  logoutSession,
  refreshSession,
  startDeviceLogin,
  verifyPrivyAccessToken
} from './authService.js';
import {
  createChogOwnershipHandler,
  createChogOwnershipService,
  createRateLimiter
} from './chogNft.js';
import { createAvatarDirectoryHandler } from './avatarDirectory.js';
import { linkWalletKey, mintSkinForAccount } from './walletService.js';

const PORT = process.env.PORT || 8080;
const BROADCAST_RATE = 20;
const FIXED_DT = 1 / BROADCAST_RATE;
const NEAR_UPDATE_RATE = 20;
const MEDIUM_UPDATE_RATE = 15;
const FAR_UPDATE_RATE = 6;
const NEAR_UPDATE_DISTANCE = 12.0;
const MEDIUM_UPDATE_DISTANCE = 28.0;
const CELL_SIZE = 18.0;
const CELL_REPLICATION_RADIUS = 3;
const FULL_SNAPSHOT_INTERVAL_MS = 2000;
const MATCH_HEARTBEAT_INTERVAL_MS = 1000;
const POS_SCALE = 100; // centimeters
const ROT_SCALE = 1000; // milliradians
const MAX_CLIENT_BUFFERED_BYTES = 512 * 1024;

// Shared with the Rust room server so both services accept the same token: this
// service signs session tokens with it (see `createSessionToken`) and the room server
// verifies the signature. Left empty, the room server accepts tokens unverified — play
// keeps working, but the handshake no longer proves the token came from here. Set the
// same value on both services to enforce it.
const SESSION_TOKEN_SECRET = process.env.SESSION_TOKEN_SECRET || '';
const WS_RATE_LIMIT_WINDOW_MS = 1000;
const WS_RATE_LIMIT_MAX_MESSAGES = 60;
const WS_MAX_MESSAGE_SIZE = 4096;
const RATE_LIMIT_BAN_DURATION_MS = 60000;
const SESSION_TOKEN_EXPIRY_MS = 1800000; // 30 minutes — long enough for match + reconnection
const sessionTokens = new Map();
const rateLimitTracker = new Map();
const ipBanTracker = new Map();

const MAX_PLAYER_SPEED = 12.0; // units/sec horizontal clamp against teleport cheating
// Vertical is clamped separately: jumps/falls move far faster vertically than a
// player can run. The LEAP mega-leap launches at ~24 u/s up and falls back at the
// same speed, so a single 3D cap (MAX_PLAYER_SPEED) used to halve it for everyone
// else. Bounded, but with room for that leap (and network jitter).
const MAX_PLAYER_VERTICAL_SPEED = 36.0; // units/sec vertical allowance (mega-leap/falls)
const PICKUP_RADIUS = 2.2;
// Stealing works off the distance to the HOLDER (not the item), since the item
// rides ~1 off their body.
const STEAL_RADIUS = 2.0;
const MAX_THROW_IMPULSE = 8.0;
const CHICKEN_GRAVITY = 14.0;
const FLOOR_Y = 1.195;
const MATCH_DURATION_SECONDS = 480.0;
// A match card is shown for the round plus this much slack after it ends; the
// status worker uses the same window when it flips live -> completed.
const MATCH_END_BUFFER_SECONDS = 60;
// How early a match starts reading as live: the status worker's lead.
const MATCH_LIVE_LEAD_SECONDS = 300;

/**
 * Status to *display* for a match record, reconciled with the clock.
 *
 * The worker at the bottom of this file owns the stored `status`, but it can
 * only run while the service is awake. Cards kept advertising "upcoming"/"live"
 * for days after the round when that flip never landed, so readers derive the
 * state the same way the worker would have. Terminal statuses win over the
 * clock; `cancelled` is returned as-is (callers that do not expect it already
 * filter those records out).
 */
function deriveMatchStatus(match, nowSeconds = Math.floor(Date.now() / 1000)) {
  const status = String(match?.status || '').trim().toLowerCase();
  if (status === 'cancelled' || status === 'canceled' || status === 'refunded') {
    return 'cancelled';
  }
  if (status === 'settled' || status === 'completed' || status === 'finished') {
    return 'completed';
  }
  // The shared training lobby is not a round: it never starts and never ends.
  if (match?.ctaMode === 'play') return 'live';

  const startTime = Number(match?.startTime);
  if (!Number.isFinite(startTime) || startTime <= 0) {
    return status === 'live' || status === 'upcoming' ? status : 'upcoming';
  }
  if (nowSeconds >= startTime + MATCH_DURATION_SECONDS + MATCH_END_BUFFER_SECONDS) {
    return 'completed';
  }
  if (nowSeconds >= startTime - MATCH_LIVE_LEAD_SECONDS) {
    return 'live';
  }
  return 'upcoming';
}
const DEFAULT_MIN_PLAYERS_TO_START = 2;
const VICTORY_POSSESSION_SECONDS = 60.0;
const ANIM_NAME_TO_ID = Object.freeze({
  idle: 0,
  running: 1,
  runningjump: 2,
  falling: 3,
  runningslide: 4,
  climb: 5
});
const ANIM_ID_TO_NAME = Object.freeze({
  0: 'idle',
  1: 'running',
  2: 'runningjump',
  3: 'falling',
  4: 'runningslide',
  5: 'climb'
});


const MAX_EVENT_HISTORY = 100;
let eventSequence = 0;
const eventHistory = [];

const players = {};
let matchTimeLeft = MATCH_DURATION_SECONDS;
let matchRunning = false;
let matchStartedThisRound = false;
let isBatchResetting = false;
let currentMinPlayersToStart = 2; // Force minimum of 2 for now
let currentMaxPlayers = null;

// Pre-start lobby countdown: once enough players are connected, wait this long
// so everyone gets a clear "Match starts in N…" before movement unlocks.
const MATCH_START_COUNTDOWN_SECONDS = 5;
let matchStartCountdown = -1; // -1 = not counting down; >0 = counting to start

// Storm radius (server-authoritative)
const STORM_START_RADIUS = 95.0;
let stormRadius = STORM_START_RADIUS;
const STORM_SHRINK_INTERVAL = 20.0;
const STORM_SHRINK_DURATION = 5.0;
const STORM_SHRINK_STEP = 6.0;
const STORM_MIN_RADIUS = 8.0;
let stormShrinkTimer = 0.0;
let stormIsShrinking = false;
let stormShrinkProgress = 0.0;
let stormStartRadius = STORM_START_RADIUS;
let stormTargetRadius = STORM_START_RADIUS;
const recipientNetworkState = new Map();
const playerCellIndex = new Map();
const cellOccupants = new Map();
const backgroundJobs = [];
let backgroundJobActive = false;

// --- MATCH REWARDS (server-authoritative, off-chain for now) ---
// The server owns reward accrual and pushes it to clients via reward_update.
// XP is earned by PROXIMITY to the chicken (linear falloff out to
// XP_CHICKEN_RADIUS, so hugging it pays the most). MON is earned only while
// HOLDING the lootbox, streamed out of that match's lootbox pool.
// The on-chain mint/payout step is NOT wired yet — this is the "fully on the
// server first" stage; clients only display what the server computes.
const XP_PER_SEC = 10;                 // XP/sec earned at point-blank chicken range
const XP_CHICKEN_RADIUS = 8.0;         // how far "near the chicken" reaches (world units)
const REWARD_TICK_INTERVAL_SEC = 1.0;  // accumulate once per second
// The MON stream is real money out of the match's lootbox: holders earn it while
// they carry the box, and the control plane commits it on-chain at settlement.
// `MON_STREAM_POOL_SHARE` of the pool streams out over a full round; the rest
// stays in the box for whoever holds it at the bell, minus a gas burn per steal.
// Both values mirror backend-rust/src/config.rs and WONsLootBox.
let activeLootBoxPoolMon = 0.0;
let activeLootBoxSteals = 0;
const MON_STREAM_POOL_SHARE = 0.6;
const LOOTBOX_STEAL_COST_MON = 0.001;
const playerRewards = {};              // playerId -> { accumulatedXP, accumulatedMON, chickenHoldTime }
let rewardAccumulator = 0.0;           // seconds since the last reward tick


const chicken = {
  id: 'Chicken',
  x: 1.9764378,
  y: 1.195,
  z: -1.5649502,
  rotationY: 0,
  isHeld: false,
  holderId: null,
  vx: 0,
  vy: 0,
  vz: 0
};

const DEFAULT_CHICKEN_STATE = {
  x: 1.9764378,
  y: 1.195,
  z: -1.5649502,
  rotationY: 0
};

const lootbox = {
  id: 'LootBox',
  x: 5,
  y: 1.195,
  z: 0,
  rotationY: 0,
  isHeld: false,
  holderId: null,
  vx: 0,
  vy: 0,
  vz: 0
};

const DEFAULT_LOOTBOX_STATE = {
  x: 5,
  y: 1.195,
  z: 0,
  rotationY: 0
};

// --- POWER-UPS (server-authoritative) ---
// The five map power-ups. Like the chicken and lootbox they are owned by the
// server: it picks a random spot for each at match start, tracks who is holding
// them, re-rolls the spot when they are used, and drops them where the holder
// died or disconnected. Clients mirror the server position and hide a power-up
// while it is being carried.
const POWER_UP_IDS = ['p1', 'p2', 'p3', 'p4', 'p5'];

// Whole-map random spawn bounds. The client minimap is 210x210 centred on the
// origin; ARENA_HALF_SIZE is that square's half width and stays the hard outer
// bound. Spawns are drawn from inside the starting storm circle (see
// itemSpawnRadius), which is slightly smaller than the square.
const ARENA_HALF_SIZE = 105.0;
const ITEM_SPAWN_MARGIN = 4.0;
const ITEM_SPAWN_RADIUS = Math.min(STORM_START_RADIUS, ARENA_HALF_SIZE) - ITEM_SPAWN_MARGIN;
const ITEM_SPAWN_MIN_RADIUS = 1.0;

const powerUps = {};
for (const id of POWER_UP_IDS) {
  powerUps[id] = {
    id,
    x: 0,
    y: FLOOR_Y,
    z: 0,
    rotationY: 0,
    isHeld: false,
    holderId: null,
    vx: 0,
    vy: 0,
    vz: 0
  };
}

// --- MATCH-START ITEM SPAWNS ---
// The server picks where every item starts each match (whole map, see above)
// and re-rolls the spot whenever an item is used. y is FLOOR_Y so items rest on
// the floor instead of the editor scene positions (the chicken node in
// gameplay.tscn floats high above the terrain).

function length3(x, y, z) {
  return Math.sqrt(x * x + y * y + z * z);
}

function quantizePosition(value) {
  return Math.round(value * POS_SCALE);
}

function dequantizePosition(value) {
  return value / POS_SCALE;
}

function quantizeRotation(value) {
  return Math.round(value * ROT_SCALE);
}

function dequantizeRotation(value) {
  return value / ROT_SCALE;
}

function getCellCoords(x, z) {
  return {
    cx: Math.floor(x / CELL_SIZE),
    cz: Math.floor(z / CELL_SIZE)
  };
}

function getCellKey(cx, cz) {
  return `${cx}:${cz}`;
}

function getPlayerCellKey(player) {
  if (!player) return '';
  const { cx, cz } = getCellCoords(player.x, player.z);
  return getCellKey(cx, cz);
}

function removePlayerFromCellIndex(playerId) {
  const previousCellKey = playerCellIndex.get(playerId);
  if (!previousCellKey) return;
  const occupants = cellOccupants.get(previousCellKey);
  if (occupants) {
    occupants.delete(playerId);
    if (occupants.size === 0) {
      cellOccupants.delete(previousCellKey);
    }
  }
  playerCellIndex.delete(playerId);
}

function updatePlayerCellIndex(playerId, player) {
  const nextCellKey = getPlayerCellKey(player);
  const previousCellKey = playerCellIndex.get(playerId);
  if (previousCellKey === nextCellKey) {
    return nextCellKey;
  }

  if (previousCellKey) {
    const previousOccupants = cellOccupants.get(previousCellKey);
    if (previousOccupants) {
      previousOccupants.delete(playerId);
      if (previousOccupants.size === 0) {
        cellOccupants.delete(previousCellKey);
      }
    }
  }

  let occupants = cellOccupants.get(nextCellKey);
  if (!occupants) {
    occupants = new Set();
    cellOccupants.set(nextCellKey, occupants);
  }
  occupants.add(playerId);
  playerCellIndex.set(playerId, nextCellKey);
  player.cellKey = nextCellKey;
  return nextCellKey;
}

function collectVisiblePlayerIds(recipientId) {
  const recipient = players[recipientId];
  if (!recipient) return [];

  const { cx, cz } = getCellCoords(recipient.x, recipient.z);
  const ids = new Set();

  for (let dx = -CELL_REPLICATION_RADIUS; dx <= CELL_REPLICATION_RADIUS; dx += 1) {
    for (let dz = -CELL_REPLICATION_RADIUS; dz <= CELL_REPLICATION_RADIUS; dz += 1) {
      const cellKey = getCellKey(cx + dx, cz + dz);
      const occupants = cellOccupants.get(cellKey);
      if (!occupants) continue;
      for (const id of occupants) {
        ids.add(id);
      }
    }
  }

  ids.add(recipientId);
  return Array.from(ids);
}

function enqueueBackgroundJob(label, task) {
  backgroundJobs.push({ label, task });
  if (backgroundJobActive) {
    return;
  }

  backgroundJobActive = true;
  setImmediate(async () => {
    while (backgroundJobs.length > 0) {
      const job = backgroundJobs.shift();
      if (!job) {
        continue;
      }
      try {
        await job.task();
      } catch (error) {
        console.error(`[BackgroundJob] ${job.label} failed:`, error);
      }
    }
    backgroundJobActive = false;
  });
}

function isRateLimited(ws) {
  const ip = ws._socket?.remoteAddress || 'unknown';
  const banExpiry = ipBanTracker.get(ip);
  if (banExpiry && Date.now() < banExpiry) return true;
  if (banExpiry) ipBanTracker.delete(ip);

  const now = Date.now();
  let entry = rateLimitTracker.get(ws);
  if (!entry || now - entry.windowStart > WS_RATE_LIMIT_WINDOW_MS) {
    entry = { windowStart: now, count: 0 };
    rateLimitTracker.set(ws, entry);
  }
  entry.count++;
  if (entry.count > WS_RATE_LIMIT_MAX_MESSAGES) {
    ipBanTracker.set(ip, now + RATE_LIMIT_BAN_DURATION_MS);
    console.warn(`[RateLimit] Banned ${ip} for ${RATE_LIMIT_BAN_DURATION_MS}ms`);
    ws.close(1008, 'rate_limited');
    return true;
  }
  return false;
}

function signSessionExpiry(expiresAt) {
  return createHmac('sha256', SESSION_TOKEN_SECRET).update(String(expiresAt)).digest('hex');
}

function createSessionToken(username) {
  // `<expiresAt>.<hmac(expiresAt)>`. The token is deliberately free of `:` — the client
  // sends it as `?username=<token>:<name>` and both servers split that on the first
  // colon, so a colon inside the token would cut the handshake in the wrong place.
  const expiresAt = Date.now() + SESSION_TOKEN_EXPIRY_MS;
  const token = SESSION_TOKEN_SECRET
    ? `${expiresAt}.${signSessionExpiry(expiresAt)}`
    : randomUUID().replace(/-/g, '');
  sessionTokens.set(token, {
    username,
    createdAt: Date.now()
  });
  return token;
}

function verifySessionToken(token) {
  const session = sessionTokens.get(token);
  const now = Date.now();
  if (SESSION_TOKEN_SECRET) {
    // Signed token: check it the way the Rust room server does, so a client can carry
    // one token across both services and through a restart of either.
    const dot = token.indexOf('.');
    const expiresAt = dot > 0 ? Number(token.slice(0, dot)) : NaN;
    const signature = dot > 0 ? token.slice(dot + 1) : '';
    const expected = Number.isFinite(expiresAt) ? signSessionExpiry(expiresAt) : '';
    if (
      expected === '' ||
      signature.length !== expected.length ||
      !timingSafeEqual(Buffer.from(signature, 'utf8'), Buffer.from(expected, 'utf8'))
    ) {
      return null;
    }
    if (now > expiresAt) return null;
    // The signature is good; the in-memory map still supplies the username exactly as
    // before, so a restart of this service still invalidates the session.
    return session ? session.username : null;
  }
  if (!session) return null;
  if (now - session.createdAt > SESSION_TOKEN_EXPIRY_MS) {
    sessionTokens.delete(token);
    return null;
  }
  return session.username;
}

function sanitizeMessage(value) {
  if (typeof value !== 'string') {
    return '';
  }
  return value.trim().slice(0, 220);
}

function sanitizeUsername(value) {
  if (typeof value !== 'string') {
    return '';
  }
  return value.trim().replace(/\s+/g, ' ').slice(0, 24);
}

function resolveSkinName(value) {
  const key = String(value || '').trim().toLowerCase().replace(/\s+/g, ' ');
  return key || 's-default';
}

function sanitizeMeta(value) {
  if (!value || typeof value !== 'object' || Array.isArray(value)) {
    return {};
  }
  const safe = {};
  for (const [key, item] of Object.entries(value)) {
    if (typeof key !== 'string' || key.length > 40) {
      continue;
    }
    if (typeof item === 'string' || typeof item === 'number' || typeof item === 'boolean' || item === null) {
      safe[key] = item;
    }
  }
  return safe;
}

function setCors(res) {
  res.setHeader('Access-Control-Allow-Origin', '*');
  res.setHeader('Access-Control-Allow-Methods', 'GET,POST,OPTIONS');
  // `Authorization` is required by /auth/device/approve and /auth/me, which the
  // web approval page calls with a Privy access token.
  res.setHeader('Access-Control-Allow-Headers', 'Content-Type, Authorization');
}

function sendJson(res, status, payload) {
  setCors(res);
  res.writeHead(status, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify(payload));
}

/**
 * Device-auth endpoints tolerate an empty body (the native client may POST with
 * no payload at all), so a parse failure is not treated as a hard error.
 */
async function readOptionalJsonBody(req) {
  try {
    return await readJsonBody(req);
  } catch (error) {
    return {};
  }
}

function getClientIp(req) {
  const forwarded = String(req.headers['x-forwarded-for'] || '');
  if (forwarded) return forwarded.split(',')[0].trim();
  return String(req.socket?.remoteAddress || '');
}

/** Maps an authService result onto an HTTP response, including Retry-After. */
function sendAuthResult(res, result) {
  if (result?.ok) {
    sendJson(res, result.status || 200, { ok: true, ...result.payload });
    return;
  }
  if (result?.retry_after) {
    setCors(res);
    res.setHeader('Retry-After', String(result.retry_after));
  }
  sendJson(res, result?.status || 500, { ok: false, error: result?.error || 'internal_error' });
}

function extractBearerToken(authorizationHeader) {
  const value = String(authorizationHeader || '').trim();
  const match = /^Bearer\s+(.+)$/i.exec(value);
  return match ? match[1].trim() : '';
}

/**
 * Identity for the Chog Genesis ownership check.
 *
 * Two existing credential types are accepted:
 *   - a WON session token (native/desktop device login), whose stored user
 *     record carries the address of the Privy Ethereum wallet;
 *   - a Privy access token (web build), verified by the Privy SDK and resolved
 *     to the same linked wallet server-side.
 *
 * The wallet address never comes from the request; only from one of those
 * verified identities. Anything else is a 401.
 */
async function authenticateChogOwnership(authorizationHeader) {
  const token = extractBearerToken(authorizationHeader);
  if (!token) {
    return { ok: false, status: 401, error: 'missing_access_token' };
  }

  let session = { ok: false };
  try {
    session = await getAuthenticatedSession({ authorizationHeader });
  } catch (error) {
    // A native-session lookup failure must not block the web (Privy) path.
    console.warn('[ChogNFT] native session lookup failed');
  }
  if (session.ok) {
    const user = session.payload?.user || {};
    return {
      ok: true,
      userId: user.user_id || user.username || '',
      walletAddress: user.wallet_address || ''
    };
  }

  const verified = await verifyPrivyAccessToken(token);
  if (!verified.ok) {
    return { ok: false, status: 401, error: 'invalid_access_token' };
  }
  const privyUser = await fetchPrivyUser(verified.claims.userId);
  if (!privyUser) {
    return { ok: false, status: 503, error: 'identity_unavailable' };
  }
  return {
    ok: true,
    userId: privyUser.id,
    walletAddress: privyUser.walletAddress || ''
  };
}

// Mainnet-only reader for the Chog Genesis gate. Constructed lazily in the
// sense that it performs no RPC until the first request. A bad address/RPC
// configuration must not take the whole game backend down: the endpoint fails
// closed with 503 and the rest of the service keeps running.
let chogOwnershipService;
try {
  chogOwnershipService = createChogOwnershipService();
} catch (error) {
  const code = typeof error?.message === 'string' && /^[a-z0-9_]{1,64}$/.test(error.message)
    ? error.message
    : 'invalid_configuration';
  console.error(`[ChogNFT] ownership reader disabled: ${code}`);
  chogOwnershipService = {
    async isHolder() {
      throw new Error('service_unavailable');
    }
  };
}
const handleChogOwnership = createChogOwnershipHandler({
  authenticate: authenticateChogOwnership,
  service: chogOwnershipService,
  rateLimiter: createRateLimiter(),
  sendJson
});

// Public avatar lookup for the in-game event feed. Usernames are already
// broadcast to the room in the events payload, so this only pairs that name
// with its public picture — see `avatarDirectory.js` for the full contract.
const handleProfilePicture = createAvatarDirectoryHandler({
  lookupProfile: getPlayerProfile,
  getClientIp,
  sendJson
});

async function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    let body = '';
    req.on('data', (chunk) => {
      body += chunk;
      if (body.length > 1_000_000) {
        reject(new Error('Payload too large'));
      }
    });
    req.on('end', () => {
      if (!body) return resolve({});
      try {
        resolve(JSON.parse(body));
      } catch (error) {
        reject(error);
      }
    });
  });
}

// ---------------------------------------------------------------------------
// Party / friend invites
// ---------------------------------------------------------------------------
// A party is the "squad" behind the plus slots on the dashboards: up to four
// players who launch the same match together. The match itself is unchanged -
// it is still a free-for-all, one winner - so this only synchronises presence,
// invites, ready state and the launch countdown.
//
// State is deliberately in-process: a party lives for minutes, both clients
// poll it, and a Render restart simply drops stale squads. Nothing here touches
// the game simulation or the settlement flow.

const PARTY_MAX_MEMBERS = 4;
const PARTY_COUNTDOWN_MS = 5000;
const PARTY_INVITE_TTL_MS = 3 * 60 * 1000;
const PARTY_IDLE_TTL_MS = 45 * 60 * 1000;

const partyStore = new Map();
const partyMembership = new Map();
const partyInvites = new Map();

/** Display names are database keys, so strip controls and cap the length. */
function cleanPartyName(value) {
  return String(value || '')
    .replace(/[\u0000-\u001f\u007f]/g, '')
    .trim()
    .slice(0, 40);
}

/** Match ids are Firebase keys and URL path segments. */
function cleanMatchId(value) {
  return String(value || '')
    .replace(/[^A-Za-z0-9_-]/g, '')
    .slice(0, 64);
}

function partyPendingFor(partyId, nowMs) {
  const rows = [];
  for (const invite of partyInvites.values()) {
    if (invite.partyId === partyId && invite.expiresAt > nowMs) {
      rows.push({ to: invite.to, pfp: invite.pfp || '', expiresAt: invite.expiresAt });
    }
  }
  return rows;
}

function partyView(party, nowMs) {
  if (!party) return null;
  return {
    id: party.id,
    host: party.host,
    matchId: party.matchId,
    status: party.status,
    countdownMs: PARTY_COUNTDOWN_MS,
    countdownEnd: party.countdownEnd,
    maxMembers: PARTY_MAX_MEMBERS,
    members: party.members.map((member) => ({
      username: member.username,
      ready: !!member.ready,
      skin: member.skin || 's-default',
      pfp: member.pfp || '',
      joinedAt: member.joinedAt
    })),
    pending: partyPendingFor(party.id, nowMs),
    serverNow: nowMs
  };
}

function partyForUser(username) {
  const partyId = partyMembership.get(username);
  if (!partyId) return null;
  const party = partyStore.get(partyId);
  if (!party) {
    partyMembership.delete(username);
    return null;
  }
  return party;
}

function invitesForUser(username, nowMs) {
  const rows = [];
  for (const [inviteId, invite] of partyInvites.entries()) {
    if (invite.to !== username) continue;
    if (invite.expiresAt <= nowMs || !partyStore.has(invite.partyId)) {
      partyInvites.delete(inviteId);
      continue;
    }
    rows.push({ ...invite });
  }
  rows.sort((a, b) => b.createdAt - a.createdAt);
  return rows;
}

function deleteParty(partyId) {
  partyStore.delete(partyId);
  for (const [username, id] of partyMembership.entries()) {
    if (id === partyId) partyMembership.delete(username);
  }
  for (const [inviteId, invite] of partyInvites.entries()) {
    if (invite.partyId === partyId) partyInvites.delete(inviteId);
  }
}

function partyCleanup(nowMs) {
  for (const [inviteId, invite] of partyInvites.entries()) {
    if (invite.expiresAt <= nowMs) partyInvites.delete(inviteId);
  }
  for (const [partyId, party] of partyStore.entries()) {
    if (nowMs - party.updatedAt > PARTY_IDLE_TTL_MS) {
      deleteParty(partyId);
      continue;
    }
    // A squad that finished its launch countdown is done. Clients launch within
    // a few seconds; after a minute the party is stale and must not keep an old
    // countdown on a dashboard that is opened later.
    if (
      party.status === 'countdown' &&
      party.countdownEnd &&
      nowMs > party.countdownEnd + 60_000
    ) {
      deleteParty(partyId);
    }
  }
}

function resetPartyReady(party) {
  for (const member of party.members) member.ready = false;
  party.status = 'open';
  party.countdownEnd = null;
}

/** Recomputes the all-ready countdown after any membership/ready change. */
function touchParty(party, nowMs) {
  party.updatedAt = nowMs;
  const allReady =
    party.members.length > 0 &&
    party.members.every((member) => member.ready);
  if (allReady) {
    if (party.status !== 'countdown' || party.countdownEnd === null) {
      party.status = 'countdown';
      party.countdownEnd = nowMs + PARTY_COUNTDOWN_MS;
    }
    return;
  }
  if (party.status === 'countdown') {
    party.status = 'open';
    party.countdownEnd = null;
  }
}

/** Opens the host's party, or returns the one they already own. */
function openPartyFor(host, matchId, skin, nowMs, hostPfp = '') {
  const existing = partyForUser(host);
  if (existing) {
    if (existing.host !== host) return { error: 'already_in_party' };
    if (matchId && matchId !== existing.matchId) {
      existing.matchId = matchId;
      resetPartyReady(existing);
    }
    return { party: existing };
  }
  const party = {
    id: randomUUID(),
    host,
    matchId,
    status: 'open',
    countdownEnd: null,
    members: [{ username: host, ready: false, skin: skin || 's-default', pfp: hostPfp || '', joinedAt: nowMs }],
    createdAt: nowMs,
    updatedAt: nowMs
  };
  partyStore.set(party.id, party);
  partyMembership.set(host, party.id);
  return { party };
}

/** Shared response for every action that leaves the caller in a party. */
function sendPartyState(res, username, nowMs) {
  const party = partyForUser(username);
  sendJson(res, 200, {
    ok: true,
    party: partyView(party, nowMs),
    invites: invitesForUser(username, nowMs),
    serverNow: nowMs
  });
}

function partyError(res, status, error, nowMs, username) {
  sendJson(res, status, {
    ok: false,
    error,
    party: username ? partyView(partyForUser(username), nowMs) : null,
    invites: username ? invitesForUser(username, nowMs) : []
  });
}


/**
 * Side effects the settlement flow needs. Kept in one object so the settlement
 * logic itself stays free of Firebase/ethers imports and is unit-testable.
 */
const settlementDeps = {
  getMatch: getMatchRecord,
  // `getMatchOnchain` is the ethers reader; the settlement layer names it after
  // what it returns. It throws when the escrow cannot be read (see settlement.js).
  getOnchainMatch: getMatchOnchain,
  getPlayerWallet,
  saveReward,
  patchReward,
  creditPlayerResult,
  updateMatchRecord,
  settleOnchain: (request) =>
    settleMatchOnchain(
      request.matchId,
      request.winnerWallet,
      request.participants,
      request.lootHolderWallet || request.winnerWallet
    ),
  settleOnchainSplit: async (request) => {
    const result = await settleMatchSplitOnchain(
      request.matchId,
      request.winners,
      request.sharesBps,
      request.participants,
      request.lootHolderWallet || request.winners[0]
    );
    // A V1 engine has no `settleMatchSplit`: report it as unsupported so the
    // settlement is recorded as "awaiting payout" instead of failing forever.
    if (!result.success && /is not a function|not a function|CALL_EXCEPTION|missing argument/i.test(result.error || '')) {
      return { ...result, unsupported: true };
    }
    return result;
  },
  // Whitepaper 5.4: replay each steal (burns GAS_PER_STEAL out of the box) so the
  // live HUD value and the contract agree. The holder address only labels the
  // event; `settle` overwrites it with the real final holder.
  stealLootBox: async ({ matchId, holderName }) => {
    const wallet = holderName ? await getPlayerWallet(holderName) : null;
    return lootBoxSteal(matchId, wallet || undefined);
  },
  // Pay the holders the MON they streamed while carrying the box.
  streamLootBox: async ({ matchId, rows }) => {
    const addresses = [];
    const amounts = [];
    for (const row of rows) {
      const wallet = await getPlayerWallet(row.playerName);
      if (!wallet) continue;
      addresses.push(wallet);
      // toFixed(6) keeps parseUnits from choking on float noise.
      amounts.push(Number(row.amountMon).toFixed(6));
    }
    if (addresses.length === 0) return { success: true, txHash: null };
    return batchStreamMON(matchId, addresses, amounts);
  },
  // The box's remaining value is the settle payout, so a failed read must throw
  // rather than report 0 (which would look like a drained box).
  getLootBoxPool: (matchId) => getLootBoxPoolOnchain(matchId),
  log: (message, meta) => {
    if (meta) {
      console.log(`[Settlement] ${message}`, meta);
    } else {
      console.log(`[Settlement] ${message}`);
    }
  }
};

const server = createServer(async (req, res) => {
  const reqUrl = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);

  if (req.method === 'OPTIONS') {
    setCors(res);
    res.writeHead(204);
    res.end();
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/') {
    setCors(res);
    res.writeHead(200, { 'Content-Type': 'text/plain' });
    res.end('Server is alive and healthy!\\n');
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/events') {
    setCors(res);
    res.writeHead(200, {
      'Content-Type': 'application/json',
      'Cache-Control': 'no-store'
    });
    res.end(JSON.stringify({
      type: 'events_snapshot',
      events: eventHistory
    }));
    return;
  }

  // Read-only wiring probe. Answers "is this deploy pointed at the same escrow
  // pair the app shows, and is it the V2 pair?" with public chain data only.
  // Exists because a wrong `MATCH_ENGINE_ADDRESS` is otherwise invisible until a
  // round ends and the payout fails.
  if (req.method === 'GET' && reqUrl.pathname === '/health/contracts') {
    try {
      const status = await getContractStatus();
      sendJson(res, 200, { ok: true, ...status });
    } catch (error) {
      console.error('[Health] contract probe failed:', error);
      sendJson(res, 500, { ok: false, error: 'the contract probe failed' });
    }
    return;
  }

  // Internal control-plane endpoint for the Rust room server. It mirrors the
  // allocated-match list so the room server can refuse to open an arena for a match
  // id no host ever created. The payload is the same match data the app already
  // reads publicly from Firebase; the shared secret just scopes the endpoint. When
  // INTERNAL_SECRET is unset the endpoint stays open (dev convenience); set it on
  // both services to require the header.
  if (req.method === 'GET' && reqUrl.pathname === '/internal/matches') {
    const secret = process.env.INTERNAL_SECRET || '';
    const provided = String(req.headers['x-internal-secret'] || '');
    if (secret && provided !== secret) {
      sendJson(res, 403, { ok: false, error: 'forbidden' });
      return;
    }
    try {
      const all = await getAllMatches();
      const matches = {};
      for (const match of Object.values(all || {})) {
        if (!match || !match.matchId) continue;
        if (match.status === 'cancelled' || match.status === 'settled') continue;
        const rawMin = Number(match.minPlayersToStart);
        const rawMax = match.maxPlayers;
        matches[match.matchId] = {
          minPlayersToStart:
            Number.isFinite(rawMin) && rawMin > 0 ? Math.floor(rawMin) : DEFAULT_MIN_PLAYERS_TO_START,
          maxPlayers:
            rawMax === null || rawMax === undefined || rawMax === '' || rawMax === 'unlimited'
              ? null
              : (Number.isFinite(Number(rawMax)) ? Math.floor(Number(rawMax)) : null),
          // The room server streams this pool in the HUD, so it must be the pool
          // the escrow will pay (0.18 x the gross prize), not a placeholder.
          lootBoxPoolMon: round6(parsePrizeMon(match) * LOOTBOX_POOL_SHARE),
          status: match.status || 'upcoming'
        };
      }
      sendJson(res, 200, { matches });
    } catch (error) {
      console.error('[Internal] /internal/matches failed:', error);
      sendJson(res, 500, { ok: false, error: 'failed to load matches' });
    }
    return;
  }

  // Internal settlement endpoint for the room server. A finished round arrives
  // here once; this turns the result into the ledger (rewards + player totals)
  // and, for a single-winner round, pays the escrow. Idempotent per match id, so
  // the room server can retry without paying twice.
  const resultRoute = req.method === 'POST'
    ? reqUrl.pathname.match(/^\/internal\/matches\/([^/]+)\/result$/)
    : null;
  if (resultRoute) {
    const secret = process.env.INTERNAL_SECRET || '';
    const provided = String(req.headers['x-internal-secret'] || '');
    if (secret && provided !== secret) {
      sendJson(res, 403, { ok: false, error: 'forbidden' });
      return;
    }

    let report;
    try {
      report = await readJsonBody(req);
    } catch (error) {
      sendJson(res, 400, { ok: false, status: 'invalid', error: 'the body must be valid JSON' });
      return;
    }

    try {
      const result = await settleRound({
        matchId: decodeURIComponent(resultRoute[1]),
        report,
        deps: settlementDeps
      });
      sendJson(res, result.httpStatus, { ok: result.httpStatus === 200, ...result });
    } catch (error) {
      console.error('[Internal] settlement failed:', error);
      sendJson(res, 500, { ok: false, status: 'error', error: 'settlement failed' });
    }
    return;
  }

  // Public, read-only match list for clients that are not the React dashboard,
  // notably the Godot in-app dashboard (which used to hardcode placeholder matches).
  // Same source as /internal/matches — Firebase match data that is already public —
  // so no secret. Shaped for direct consumption by the client.
  if (req.method === 'GET' && reqUrl.pathname === '/matches') {
    try {
      const all = await getAllMatches();
      const matches = [];
      const nowSeconds = Math.floor(Date.now() / 1000);
      for (const match of Object.values(all || {})) {
        if (!match || !match.matchId) continue;
        if (match.status === 'cancelled' || match.status === 'settled') continue;
        const displayStatus = deriveMatchStatus(match, nowSeconds);
        if (displayStatus === 'cancelled') continue;
        const rawMin = Number(match.minPlayersToStart);
        const rawMax = match.maxPlayers;
        matches.push({
          match_id: String(match.matchId),
          sponsor: String(match.sponsor || 'Unknown Sponsor'),
          prize: String(match.prize || ''),
          // The Godot dashboard renders this verbatim, so it gets the clock-
          // derived value rather than a stored one the worker may not have
          // refreshed yet (see deriveMatchStatus).
          status: displayStatus,
          start_time: Number(match.startTime || 0),
          description: String(match.description || ''),
          cta_mode: String(match.ctaMode || ''),
          // Godot dashboard can now honour the sponsor's chosen lobby backdrop.
          // `lobby_bg` can be an empty string on older records; the client must
          // fall back to a local default when absent.
          lobby_bg: typeof match.lobbyBg === 'string' ? match.lobbyBg : '',
          min_players_to_start:
            Number.isFinite(rawMin) && rawMin > 0 ? Math.floor(rawMin) : DEFAULT_MIN_PLAYERS_TO_START,
          max_players:
            rawMax === null || rawMax === undefined || rawMax === '' || rawMax === 'unlimited'
              ? null
              : (Number.isFinite(Number(rawMax)) ? Math.floor(Number(rawMax)) : null)
        });
      }
      // Display order: live, then upcoming (soonest first), then everything else.
      const rank = (status) => (status === 'live' ? 0 : status === 'upcoming' ? 1 : 2);
      matches.sort((a, b) => rank(a.status) - rank(b.status) || a.start_time - b.start_time);
      sendJson(res, 200, { ok: true, matches });
    } catch (error) {
      console.error('[Matches] /matches failed:', error);
      sendJson(res, 500, { ok: false, error: 'failed to load matches' });
    }
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/api/party/search') {
    const query = cleanPartyName(reqUrl.searchParams.get('q'));
    if (query.length < 2) {
      sendJson(res, 200, { ok: true, users: [] });
      return;
    }
    try {
      const users = await searchUsers(query, 8);
      sendJson(res, 200, { ok: true, users });
    } catch (error) {
      console.error('[Party] search failed:', error);
      sendJson(res, 500, { ok: false, error: 'search_failed' });
    }
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/api/party/state') {
    const username = cleanPartyName(reqUrl.searchParams.get('username'));
    const now = Date.now();
    partyCleanup(now);
    if (!username) {
      sendJson(res, 400, { ok: false, error: 'username_required' });
      return;
    }
    sendPartyState(res, username, now);
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/api/party/invite') {
    let body;
    try {
      body = await readJsonBody(req);
    } catch (error) {
      sendJson(res, 400, { ok: false, error: 'invalid_json' });
      return;
    }
    const from = cleanPartyName(body.from);
    const to = cleanPartyName(body.to);
    const matchId = cleanMatchId(body.matchId);
    const skin = cleanPartyName(body.skin) || 's-default';
    const now = Date.now();
    partyCleanup(now);
    if (!from || !to || !matchId) {
      partyError(res, 400, 'missing_fields', now, from);
      return;
    }
    if (from === to) {
      partyError(res, 400, 'cannot_invite_self', now, from);
      return;
    }
    let targetPfp = '';
    try {
      const target = await getPlayerProfile(to);
      if (!target) {
        partyError(res, 404, 'unknown_user', now, from);
        return;
      }
      targetPfp = String(target.profilePictureUrl || target.profileImage || target.pfp || target.avatar || '');
    } catch (error) {
      console.error('[Party] invite profile lookup failed:', error);
      partyError(res, 500, 'lookup_failed', now, from);
      return;
    }
    if (partyForUser(to)) {
      partyError(res, 409, 'already_in_party', now, from);
      return;
    }
    const opened = openPartyFor(from, matchId, skin, now);
    if (opened.error) {
      partyError(res, 409, opened.error, now, from);
      return;
    }
    const party = opened.party;
    if (party.members.length >= PARTY_MAX_MEMBERS) {
      partyError(res, 409, 'party_full', now, from);
      return;
    }
    if (party.members.some((member) => member.username === to)) {
      partyError(res, 409, 'already_member', now, from);
      return;
    }
    const existing = [...partyInvites.values()].find(
      (invite) => invite.partyId === party.id && invite.to === to && invite.expiresAt > now
    );
    if (!existing) {
      const invite = {
        id: randomUUID(),
        partyId: party.id,
        from,
        to,
        pfp: targetPfp,
        matchId,
        createdAt: now,
        expiresAt: now + PARTY_INVITE_TTL_MS
      };
      partyInvites.set(invite.id, invite);
    }
    party.updatedAt = now;
    sendPartyState(res, from, now);
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/api/party/respond') {
    let body;
    try {
      body = await readJsonBody(req);
    } catch (error) {
      sendJson(res, 400, { ok: false, error: 'invalid_json' });
      return;
    }
    const username = cleanPartyName(body.username);
    const inviteId = String(body.inviteId || '').trim();
    const accept = body.accept === true || body.accept === 1 || body.accept === 'accept';
    const now = Date.now();
    partyCleanup(now);
    const invite = partyInvites.get(inviteId);
    if (!invite || invite.to !== username) {
      partyError(res, 404, 'invite_not_found', now, username);
      return;
    }
    if (invite.expiresAt <= now) {
      partyInvites.delete(inviteId);
      partyError(res, 410, 'invite_expired', now, username);
      return;
    }
    if (!accept) {
      partyInvites.delete(inviteId);
      sendPartyState(res, username, now);
      return;
    }
    const party = partyStore.get(invite.partyId);
    if (!party) {
      partyInvites.delete(inviteId);
      partyError(res, 404, 'party_closed', now, username);
      return;
    }
    if (party.members.length >= PARTY_MAX_MEMBERS) {
      partyError(res, 409, 'party_full', now, username);
      return;
    }
    const other = partyForUser(username);
    if (other && other.id !== party.id) {
      partyError(res, 409, 'already_in_party', now, username);
      return;
    }
    if (!party.members.some((member) => member.username === username)) {
      let memberPfp = String(invite.pfp || '');
      if (!memberPfp) {
        try {
          const profile = await getPlayerProfile(username);
          memberPfp = String(profile?.profilePictureUrl || profile?.profileImage || profile?.pfp || profile?.avatar || '');
        } catch {}
      }
      party.members.push({
        username,
        ready: false,
        skin: cleanPartyName(body.skin) || 's-default',
        pfp: memberPfp,
        joinedAt: now
      });
      partyMembership.set(username, party.id);
    }
    // Accepting one invite clears the rest, so the player cannot end up in two
    // squads by accepting a stale popup later.
    for (const [id, pending] of partyInvites.entries()) {
      if (pending.to === username) partyInvites.delete(id);
    }
    touchParty(party, now);
    sendPartyState(res, username, now);
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/api/party/ready') {
    let body;
    try {
      body = await readJsonBody(req);
    } catch (error) {
      sendJson(res, 400, { ok: false, error: 'invalid_json' });
      return;
    }
    const username = cleanPartyName(body.username);
    const now = Date.now();
    partyCleanup(now);
    const party = partyForUser(username);
    if (!party) {
      partyError(res, 404, 'not_in_party', now, username);
      return;
    }
    const member = party.members.find((row) => row.username === username);
    if (!member) {
      partyError(res, 404, 'not_in_party', now, username);
      return;
    }
    member.ready = !!body.ready;
    touchParty(party, now);
    sendPartyState(res, username, now);
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/api/party/match') {
    let body;
    try {
      body = await readJsonBody(req);
    } catch (error) {
      sendJson(res, 400, { ok: false, error: 'invalid_json' });
      return;
    }
    const username = cleanPartyName(body.username);
    const matchId = cleanMatchId(body.matchId);
    const now = Date.now();
    partyCleanup(now);
    const party = partyForUser(username);
    if (!party) {
      partyError(res, 404, 'not_in_party', now, username);
      return;
    }
    if (party.host !== username) {
      partyError(res, 403, 'host_only', now, username);
      return;
    }
    if (!matchId) {
      partyError(res, 400, 'missing_match', now, username);
      return;
    }
    party.matchId = matchId;
    resetPartyReady(party);
    party.updatedAt = now;
    sendPartyState(res, username, now);
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/api/party/leave') {
    let body;
    try {
      body = await readJsonBody(req);
    } catch (error) {
      sendJson(res, 400, { ok: false, error: 'invalid_json' });
      return;
    }
    const username = cleanPartyName(body.username);
    const now = Date.now();
    partyCleanup(now);
    const party = partyForUser(username);
    if (!party) {
      sendPartyState(res, username, now);
      return;
    }
    party.members = party.members.filter((member) => member.username !== username);
    partyMembership.delete(username);
    if (party.members.length === 0) {
      deleteParty(party.id);
    } else {
      if (party.host === username) party.host = party.members[0].username;
      resetPartyReady(party);
      party.updatedAt = now;
    }
    sendPartyState(res, username, now);
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/api/matches/players') {
    // Lifetime distinct joiners per match. The dashboard pairs this with the room
    // server's live occupancy ("playing now / ever joined"); the match payload
    // itself carries no player data, and computing it on the client would mean
    // downloading the whole event stream.
    try {
      const counts = await getMatchPlayerCounts();
      sendJson(res, 200, { ok: true, counts });
    } catch (error) {
      console.error('[Matches] /api/matches/players failed:', error);
      sendJson(res, 500, { ok: false, error: 'failed to load player counts' });
    }
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/analytics/events') {
    try {
      const payload = await readJsonBody(req);
      const result = await logAnalyticsEvent(payload);
      if (!result.ok) {
        sendJson(res, 400, { ok: false, error: result.error });
        return;
      }
      sendJson(res, 200, { ok: true, id: result.id, timestamp: result.timestamp });
    } catch (error) {
      sendJson(res, 400, { ok: false, error: 'Invalid JSON payload' });
    }
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/analytics/summary') {
    try {
      const summary = await getAnalyticsSummary({
        start: reqUrl.searchParams.get('start'),
        end: reqUrl.searchParams.get('end')
      });
      sendJson(res, 200, summary);
    } catch (error) {
      console.error('[Analytics] /analytics/summary failed:', error);
      sendJson(res, 500, { ok: false, error: 'failed to load analytics' });
    }
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/analytics/timeseries') {
    try {
      const data = await getAnalyticsTimeseries({
        start: reqUrl.searchParams.get('start'),
        end: reqUrl.searchParams.get('end')
      });
      sendJson(res, 200, data);
    } catch (error) {
      console.error('[Analytics] /analytics/timeseries failed:', error);
      sendJson(res, 500, { ok: false, error: 'failed to load analytics' });
    }
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/analytics/export') {
    try {
      const format = reqUrl.searchParams.get('format') || 'json';
      const exportData = await exportAnalyticsEvents({
        format,
        start: reqUrl.searchParams.get('start'),
        end: reqUrl.searchParams.get('end')
      });
      setCors(res);
      res.writeHead(200, { 'Content-Type': exportData.contentType });
      res.end(exportData.body);
    } catch (error) {
      console.error('[Analytics] /analytics/export failed:', error);
      sendJson(res, 500, { ok: false, error: 'failed to export analytics' });
    }
    return;
  }

  // ─── SKIN METADATA API ───
  if (req.method === 'GET' && reqUrl.pathname === '/api/skins') {
    const skins = await getAllSkins();
    sendJson(res, 200, { ok: true, skins });
    return;
  }

  // The ordered id -> combo index. Clients use it to resolve attachments for
  // numbered ids that have no per-skin document (unminted ids, previews), so
  // appending a combo to skinCombos.json lights it up everywhere at once.
  if (req.method === 'GET' && reqUrl.pathname === '/api/skin-combos') {
    sendJson(res, 200, { ok: true, combos: loadCombos(), defaults: loadDefaults() });
    return;
  }

  // Native inventory: owned on-chain skins and equipped skin for the signed-in
  // account. The web dashboard reads ownership from chain client-side and
  // equipped skin from Firebase; native clients use this endpoint instead.
  if (req.method === 'GET' && reqUrl.pathname === '/api/skins/inventory') {
    const auth = await getAuthenticatedSession({ authorizationHeader: req.headers.authorization });
    if (!auth.ok) {
      sendJson(res, auth.status, { ok: false, error: auth.error });
      return;
    }
    const username = auth.payload?.user?.username || '';
    const walletAddress = auth.payload?.user?.wallet_address || '';
    try {
      const skins = await getAllSkins();
      let equippedSkinId = await getPlayerSkin(username);
      if (!equippedSkinId) {
        const profile = await getPlayerProfile(username);
        equippedSkinId = profile?.skin || profile?.equippedSkinId || profile?.selectedSkin || profile?.selectedSkinId || profile?.skinName || profile?.skinId || 's-default';
      }
      const ownedSkinIds = ['s-default', 's-default-unshaded'];
      const ownedOnChainIds = [];
      if (walletAddress) {
        const onChainSkins = skins.filter((s) => Number(s?.onChainId ?? 0) > 0);
        const balances = await Promise.all(onChainSkins.map(async (s) => {
          try {
            const bal = await getSkinBalance(walletAddress, Number(s.onChainId));
            return { skin: s, balance: Number(bal || 0) };
          } catch {
            return { skin: s, balance: 0 };
          }
        }));
        for (const entry of balances) {
          if (entry.balance > 0) {
            ownedOnChainIds.push(Number(entry.skin.onChainId));
            const skinId = String(entry.skin.id || '');
            if (skinId && !ownedSkinIds.includes(skinId)) {
              ownedSkinIds.push(skinId);
            }
          }
        }
      }
      sendJson(res, 200, {
        ok: true,
        equipped_skin_id: String(equippedSkinId || 's-default'),
        owned_skin_ids: ownedSkinIds,
        owned_on_chain_ids: ownedOnChainIds
      });
    } catch (error) {
      console.error('[Skins] /api/skins/inventory failed:', error);
      sendJson(res, 500, { ok: false, error: 'inventory_failed' });
    }
    return;
  }

  // Equip a skin for the signed-in account (used by native Godot dashboard).
  if (req.method === 'POST' && reqUrl.pathname === '/api/skins/equip') {
    const auth = await getAuthenticatedSession({ authorizationHeader: req.headers.authorization });
    if (!auth.ok) {
      sendJson(res, auth.status, { ok: false, error: auth.error });
      return;
    }
    const username = auth.payload?.user?.username || '';
    try {
      const payload = await readJsonBody(req);
      const skinId = String(payload?.skin_id || payload?.equipped_skin_id || payload?.skinId || '').trim();
      if (!skinId) {
        sendJson(res, 400, { ok: false, error: 'missing_skin_id' });
        return;
      }
      await setPlayerSkin(username, skinId);
      sendJson(res, 200, { ok: true, equipped_skin_id: skinId });
    } catch (error) {
      console.error('[Skins] /api/skins/equip failed:', error);
      sendJson(res, 500, { ok: false, error: 'equip_failed' });
    }
    return;
  }

  // NATIVE WALLET LINK + MINT
  // WONsSkins.mintSkin mints to msg.sender, so an in-app mint has to be signed
  // by the player's own key. The key is linked once (encrypted at rest, see
  // walletService.js); POST /api/skins/mint then signs and broadcasts with it.
  // Both endpoints require a WON session; neither ever returns the key.
  if (req.method === 'POST' && reqUrl.pathname === '/api/wallet/link') {
    const auth = await getAuthenticatedSession({ authorizationHeader: req.headers.authorization });
    if (!auth.ok) {
      sendJson(res, auth.status, { ok: false, error: auth.error });
      return;
    }
    const body = await readOptionalJsonBody(req);
    const result = await linkWalletKey({
      username: auth.payload?.user?.username,
      walletAddress: auth.payload?.user?.wallet_address,
      privateKey: body?.private_key
    });
    sendJson(res, result.status, result.ok
      ? { ok: true, ...result.payload }
      : { ok: false, error: result.error, ...(result.payload || {}) });
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/api/skins/mint') {
    const auth = await getAuthenticatedSession({ authorizationHeader: req.headers.authorization });
    if (!auth.ok) {
      sendJson(res, auth.status, { ok: false, error: auth.error });
      return;
    }
    const body = await readOptionalJsonBody(req);
    const result = await mintSkinForAccount({
      username: auth.payload?.user?.username,
      walletAddress: auth.payload?.user?.wallet_address,
      skinId: body?.skin_id,
      amount: body?.amount
    });
    sendJson(res, result.status, result.ok
      ? { ok: true, ...result.payload }
      : { ok: false, error: result.error, ...(result.payload || {}) });
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/api/player-skin') {
    const username = (reqUrl.searchParams.get('username') || '').trim();
    if (!username) {
      sendJson(res, 400, { ok: false, error: 'username required' });
      return;
    }
    const skin = await getPlayerSkin(username);
    sendJson(res, 200, { ok: true, username, skin: skin || 's-default' });
    return;
  }

  // The dashboard's Rewards tab. Reads what settlement wrote, so a row is only
  // ever the money the ledger already committed - no estimates, no pending MON
  // invented on the client.
  if (req.method === 'GET' && reqUrl.pathname === '/api/rewards') {
    const username = (reqUrl.searchParams.get('username') || '').trim();
    if (!username) {
      sendJson(res, 400, { ok: false, error: 'username required' });
      return;
    }
    try {
      const rewards = await getRewardsForUser(username);
      sendJson(res, 200, { ok: true, username, rewards });
    } catch (error) {
      console.error('[Rewards] fetch failed:', error);
      sendJson(res, 500, { ok: false, error: 'rewards_unavailable' });
    }
    return;
  }

  // Chog Genesis ownership gate. Mainnet only, verified wallet only, and a
  // failure to read the chain is an error rather than an eligibility answer.
  // See `chogNft.js`; the response is deliberately just the boolean.
  if (req.method === 'GET' && reqUrl.pathname === '/api/nft/chog-genesis/ownership') {
    await handleChogOwnership(req, res);
    return;
  }

  // Avatar for a name shown in the events feed. Unauthenticated by design: the
  // game client is rendering public chat, and this returns nothing but a URL.
  if (req.method === 'GET' && reqUrl.pathname === '/api/profile/picture') {
    await handleProfilePicture(req, res);
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname.startsWith('/api/skins/')) {
    const skinId = reqUrl.pathname.slice('/api/skins/'.length);
    if (!skinId) {
      sendJson(res, 400, { ok: false, error: 'Skin ID required' });
      return;
    }
    const skin = await getSkin(skinId);
    if (!skin) {
      sendJson(res, 404, { ok: false, error: 'Skin not found' });
      return;
    }
    sendJson(res, 200, { ok: true, skin });
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/admin/verify-access') {
    try {
      const payload = await readJsonBody(req);
      const code = typeof payload?.code === 'string' ? payload.code.trim() : '';
      const expected = process.env.ADMIN_ACCESS_CODE || 'WONS';
      if (code && code === expected) {
        sendJson(res, 200, { ok: true });
        return;
      }
      sendJson(res, 403, { ok: false, error: 'Invalid access code' });
    } catch (error) {
      sendJson(res, 400, { ok: false, error: 'Invalid JSON payload' });
    }
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/auth/request-token') {
    try {
      const payload = await readJsonBody(req);
      // Usernames are Firebase keys: social handles are short, but a wallet-only
      // account is keyed by its full address (42 chars for EVM), so the bound
      // must not truncate it or the game session would point at another record.
      const username = typeof payload?.username === 'string' ? payload.username.trim().slice(0, 128) : '';
      if (!username) {
        sendJson(res, 400, { ok: false, error: 'username required' });
        return;
      }
      const token = createSessionToken(username);
      sendJson(res, 200, { ok: true, token, username });
    } catch (error) {
      sendJson(res, 400, { ok: false, error: 'Invalid request' });
    }
    return;
  }

  // ---------------------------------------------------------------------------
  // NATIVE DEVICE AUTH (QR / short-code device linking)
  //
  // Privy is the identity authority, this service is the account + session
  // authority, and the native Godot client is treated as untrusted throughout.
  // The web build keeps using Privy directly and never enters this flow.
  // See docs/authentication.md.
  // ---------------------------------------------------------------------------
  if (req.method === 'POST' && reqUrl.pathname === '/auth/device/start') {
    const body = await readOptionalJsonBody(req);
    const result = await startDeviceLogin({
      ip: getClientIp(req),
      platform: body?.platform,
      deviceId: body?.device_id,
      deviceLabel: body?.device_label
    });
    sendAuthResult(res, result);
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/auth/device/status') {
    const result = await getDeviceLoginStatus({ deviceLoginId: reqUrl.searchParams.get('device_login_id') });
    sendAuthResult(res, result);
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/auth/device/lookup') {
    const result = await lookupDeviceLogin({
      code: reqUrl.searchParams.get('code'),
      ip: getClientIp(req)
    });
    sendAuthResult(res, result);
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/auth/device/approve') {
    const body = await readOptionalJsonBody(req);
    const result = await approveDeviceLogin({
      authorizationHeader: req.headers.authorization,
      deviceLoginId: body?.device_login_id,
      code: body?.code
    });
    sendAuthResult(res, result);
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/auth/device/cancel') {
    const body = await readOptionalJsonBody(req);
    const result = await cancelDeviceLogin({ deviceLoginId: body?.device_login_id, secret: body?.secret });
    sendAuthResult(res, result);
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/auth/device/exchange') {
    const body = await readOptionalJsonBody(req);
    const result = await exchangeDeviceLogin({
      deviceLoginId: body?.device_login_id,
      secret: body?.secret,
      platform: body?.platform,
      deviceId: body?.device_id,
      ip: getClientIp(req)
    });
    sendAuthResult(res, result);
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/auth/refresh') {
    const body = await readOptionalJsonBody(req);
    const result = await refreshSession({
      refreshToken: body?.refresh_token,
      deviceId: body?.device_id,
      ip: getClientIp(req)
    });
    sendAuthResult(res, result);
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/auth/logout') {
    const body = await readOptionalJsonBody(req);
    const result = await logoutSession({ refreshToken: body?.refresh_token });
    sendAuthResult(res, result);
    return;
  }

  if (req.method === 'GET' && reqUrl.pathname === '/auth/me') {
    const result = await getAuthenticatedSession({ authorizationHeader: req.headers.authorization });
    sendAuthResult(res, result);
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/admin/update-user-roles') {
    try {
      const payload = await readJsonBody(req);
      const code = typeof payload?.code === 'string' ? payload.code.trim() : '';
      const { username, roles } = payload;
      const expected = process.env.ADMIN_ACCESS_CODE || 'WONS';

      if (code && code === expected) {
        if (!username || !Array.isArray(roles)) {
          sendJson(res, 400, { ok: false, error: 'Invalid payload: username and roles (array) required' });
          return;
        }
        await updateUserRoles(username, roles);
        sendJson(res, 200, { ok: true });
        return;
      }
      sendJson(res, 403, { ok: false, error: 'Invalid access code' });
    } catch (error) {
      console.error('[Admin] Failed to update user roles:', error);
      sendJson(res, 500, { ok: false, error: 'Internal server error' });
    }
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/admin/contract-withdraw') {
    try {
      const payload = await readJsonBody(req);
      const code = typeof payload?.code === 'string' ? payload.code.trim() : '';
      const contractAddress = typeof payload?.contractAddress === 'string' ? payload.contractAddress.trim() : '';
      const expected = process.env.ADMIN_ACCESS_CODE || 'WONS';

      if (!code || code !== expected) {
        sendJson(res, 403, { ok: false, error: 'Invalid access code' });
        return;
      }

      if (!contractAddress || !/^0x[a-fA-F0-9]{40}$/.test(contractAddress)) {
        sendJson(res, 400, { ok: false, error: 'Valid contract address required' });
        return;
      }

      const result = await contractWithdraw(contractAddress);
      if (result.success) {
        sendJson(res, 200, { ok: true, txHash: result.txHash });
      } else {
        sendJson(res, 500, { ok: false, error: result.error });
      }
    } catch (error) {
      console.error('[Admin] Withdraw failed:', error);
      sendJson(res, 500, { ok: false, error: 'Internal server error' });
    }
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/admin/create-skin') {
    try {
      const payload = await readJsonBody(req);
      const code = typeof payload?.code === 'string' ? payload.code.trim() : '';
      const expected = process.env.ADMIN_ACCESS_CODE || 'WONS';

      if (!code || code !== expected) {
        sendJson(res, 403, { ok: false, error: 'Invalid access code' });
        return;
      }

      const { onChainId, name, tier, price, maxSupply, requiredXP, image, skinConfig } = payload;
      if (!name || !skinConfig) {
        sendJson(res, 400, { ok: false, error: 'name and skinConfig are required' });
        return;
      }

      // 1. Predict next on-chain ID and save to Firebase FIRST
      let predictedOnChainId = null;
      if (maxSupply != null) {
        const idResult = await getNextSkinId();
        if (idResult.success) {
          predictedOnChainId = idResult.nextId;
        }
      }
      const skinId = onChainId || String(predictedOnChainId || `s-${Date.now()}`);
      const baseUrl = process.env.RENDER_EXTERNAL_URL || `https://worldofnads.onrender.com`;

      // Numeric ids own a combo in skinCombos.json: fill attachments from the
      // shared index unless the caller pinned them explicitly. Appending a
      // combo to that list is then all it takes for new ids to dress right.
      const resolvedSkinConfig = { ...(skinConfig || {}) };
      if (!Array.isArray(resolvedSkinConfig.attachments)) {
        const indexed = attachmentsForId(skinId);
        if (indexed) resolvedSkinConfig.attachments = indexed;
      }

      await saveSkin(skinId, {
        name,
        tier: tier || 'common',
        price: price || '0 MON',
        maxSupply: maxSupply || null,
        requiredXP: requiredXP || 0,
        image: image || '',
        onChainId: predictedOnChainId || null,
        skinConfig: resolvedSkinConfig
      });

      // 2. Create on-chain with correct URI pointing to Firebase
      let chainResult = null;
      if (maxSupply != null) {
        const priceStr = String(price || '0').replace(/[^0-9.]/g, '');
        const tierIndex = ['common','rare','epic','legendary'].indexOf((tier || 'common').toLowerCase());
        const uri = `${baseUrl}/api/skins/${skinId}`;
        chainResult = await createSkinOnchain(
          maxSupply,
          priceStr,
          requiredXP || 0,
          tierIndex >= 0 ? tierIndex : 0,
          uri
        );
        if (!chainResult.success) {
          // On-chain failed — update Firebase to reflect no on-chain ID
          chainResult = { success: false, skinId: skinId, error: chainResult.error };
        }
      }

      const resultId = chainResult?.skinId || skinId;
      const ok = !chainResult || chainResult.success !== false;
      sendJson(res, ok ? 200 : 500, {
        ok,
        skinId: resultId,
        txHash: chainResult?.txHash || null,
        ...(chainResult && !chainResult.success ? { error: chainResult.error } : {})
      });
    } catch (error) {
      console.error('[Admin] Create skin failed:', error);
      sendJson(res, 500, { ok: false, error: 'Internal server error' });
    }
    return;
  }

  if (req.method === 'POST' && reqUrl.pathname === '/admin/refresh-pfps') {
    try {
      const payload = await readJsonBody(req);
      const code = typeof payload?.code === 'string' ? payload.code.trim() : '';
      const expected = process.env.ADMIN_ACCESS_CODE || 'WONS';

      if (!code || code !== expected) {
        sendJson(res, 403, { ok: false, error: 'Invalid access code' });
        return;
      }

      const force = payload?.force === true;
      const result = await refreshAllUserPfps(force);
      sendJson(res, 200, { ok: true, ...result });
    } catch (error) {
      console.error('[Admin] PFP refresh failed:', error);
      sendJson(res, 500, { ok: false, error: 'Internal server error' });
    }
    return;
  }

  setCors(res);
  res.writeHead(404);
  res.end();
});

const gameWss = new WebSocketServer({ noServer: true });
const eventsWss = new WebSocketServer({ noServer: true });

// Heartbeat: a client that vanishes without a clean WebSocket close (tab killed,
// network drop, proxy timeout) would otherwise linger in `players` and keep being
// broadcast to everyone else at its last position - a frozen player. Ping every
// interval and terminate any socket that missed the previous pong, which fires the
// normal 'close' handler so the player is cleaned up and everyone is told.
// The Godot WebSocketPeer answers ping frames automatically during poll().
const GAME_HEARTBEAT_INTERVAL_MS = 30000;
const gameHeartbeat = setInterval(() => {
  gameWss.clients.forEach((client) => {
    if (client.isAlive === false) {
      client.terminate();
      return;
    }
    client.isAlive = false;
    client.ping();
  });
}, GAME_HEARTBEAT_INTERVAL_MS);
gameWss.on('close', () => clearInterval(gameHeartbeat));

function publishEvent(eventType, message, playerId = '', meta = {}) {
  const event = {
    id: ++eventSequence,
    eventType,
    message,
    playerId,
    timestamp: new Date().toISOString(),
    meta
  };

  eventHistory.push(event);
  if (eventHistory.length > MAX_EVENT_HISTORY) {
    eventHistory.shift();
  }

  const payload = JSON.stringify({ type: 'event', event });
  eventsWss.clients.forEach((client) => {
    if (client.readyState === 1 && client.bufferedAmount < MAX_CLIENT_BUFFERED_BYTES) {
      client.send(payload);
    }
  });
  // Visual replication also goes over the game socket so clients do not miss it
  // when /events is disconnected or on a different room. Client dedupes by id.
  if (eventType === 'fx' || eventType === 'powerup') {
    const gamePayload = mpEncode({ type: 'event', event });
    gameWss.clients.forEach((client) => {
      if (client.readyState === 1 && client.bufferedAmount < MAX_CLIENT_BUFFERED_BYTES) {
        client.send(gamePayload);
      }
    });
  }
}

function getPlayerCount() {
  return Object.keys(players).length;
}

function normalizeAnimId(data) {
  if (data && Number.isFinite(Number(data.anim_id))) {
    const n = Math.floor(Number(data.anim_id));
    if (Object.prototype.hasOwnProperty.call(ANIM_ID_TO_NAME, n)) return n;
  }
  if (data && typeof data.animation === 'string') {
    const key = data.animation.trim().toLowerCase();
    if (Object.prototype.hasOwnProperty.call(ANIM_NAME_TO_ID, key)) return ANIM_NAME_TO_ID[key];
  }
  return 0;
}

function normalizeLimitValue(value, fallback) {
  if (value === null || value === undefined) return fallback;
  if (typeof value === "string") {
    if (value.toLowerCase() === "unlimited") return null;
    const parsed = Number(value);
    return Number.isFinite(parsed) ? parsed : fallback;
  }
  return Number.isFinite(value) ? value : fallback;
}

function updateMatchLimitsFromActiveMatch(activeMatch) {
  if (!activeMatch) {
    currentMinPlayersToStart = DEFAULT_MIN_PLAYERS_TO_START;
    currentMaxPlayers = null;
    // No match, no escrow: practice rooms stream no MON.
    activeLootBoxPoolMon = 0.0;
    return;
  }

  const minPlayers = normalizeLimitValue(activeMatch.minPlayersToStart, DEFAULT_MIN_PLAYERS_TO_START);
  const maxPlayers = normalizeLimitValue(activeMatch.maxPlayers, null);

  currentMinPlayersToStart = Math.max(1, Math.floor(minPlayers));
  if (maxPlayers === null) {
    currentMaxPlayers = null;
  } else {
    const normalizedMax = Math.max(1, Math.floor(maxPlayers));
    currentMaxPlayers = normalizedMax < currentMinPlayersToStart ? currentMinPlayersToStart : normalizedMax;
  }
  // 0.18 x the gross prize, the same split the escrow applies, so the streamed
  // pool is what the winner's lootbox holder will actually be paid.
  activeLootBoxPoolMon = round6(parsePrizeMon(activeMatch) * LOOTBOX_POOL_SHARE);
}

function selectMatchForLimits(matchesMap) {
  if (!matchesMap) return null;
  const now = Math.floor(Date.now() / 1000);
  const matches = Object.values(matchesMap).filter((m) => {
    if (!m || !m.matchId || !m.startTime) return false;
    if (m.status === "cancelled" || m.status === "settled") return false;
    return true;
  });

  if (!matches.length) return null;

  const liveOrStarted = matches.filter((m) => m.status === "live" || (m.status === "upcoming" && m.startTime <= now));
  if (liveOrStarted.length) {
    return liveOrStarted.sort((a, b) => b.startTime - a.startTime)[0];
  }

  const upcoming = matches.filter((m) => m.status === "upcoming" && m.startTime > now);
  if (upcoming.length) {
    return upcoming.sort((a, b) => a.startTime - b.startTime)[0];
  }

  return null;
}

function buildMatchState() {
  return {
    timeLeft: Number(matchTimeLeft.toFixed(2)),
    isRunning: matchRunning,
    durationSeconds: MATCH_DURATION_SECONDS,
    minPlayersToStart: currentMinPlayersToStart,
    maxPlayers: currentMaxPlayers,
    stormRadius: Number(stormRadius.toFixed(4))
  };
}

function encodePlayerForNetwork(player) {
  return {
    id: player.id,
    x: quantizePosition(player.x),
    y: quantizePosition(player.y),
    z: quantizePosition(player.z),
    r: quantizeRotation(player.rotationY),
    a: normalizeAnimId(player),
    skin: player.skin || 'defaultnad'
  };
}

function buildEncodedPlayersMap() {
  const map = new Map();
  for (const player of Object.values(players)) {
    map.set(player.id, encodePlayerForNetwork(player));
  }
  return map;
}

function buildEncodedChicken() {
  return {
    i: chicken.id,
    x: quantizePosition(chicken.x),
    y: quantizePosition(chicken.y),
    z: quantizePosition(chicken.z),
    r: quantizeRotation(chicken.rotationY),
    h: chicken.isHeld ? 1 : 0,
    o: chicken.holderId || ''
  };
}

function buildEncodedLootbox() {
  return {
    i: lootbox.id,
    x: quantizePosition(lootbox.x),
    y: quantizePosition(lootbox.y),
    z: quantizePosition(lootbox.z),
    r: quantizeRotation(lootbox.rotationY),
    h: lootbox.isHeld ? 1 : 0,
    o: lootbox.holderId || ''
  };
}

function buildEncodedItem(item) {
  return {
    i: item.id,
    x: quantizePosition(item.x),
    y: quantizePosition(item.y),
    z: quantizePosition(item.z),
    r: quantizeRotation(item.rotationY),
    h: item.isHeld ? 1 : 0,
    o: item.holderId || ''
  };
}

function buildEncodedPowerUps() {
  const list = [];
  for (const id of POWER_UP_IDS) {
    list.push(buildEncodedItem(powerUps[id]));
  }
  return list;
}

// Radius item spawns are drawn from for the storm's current size. The storm is a
// circle centred on the origin that starts at STORM_START_RADIUS and only shrinks,
// so sampling the whole square map could put an item at a corner ~49m out - well
// outside the safe zone, where the chicken could not be picked up without taking
// storm damage. Mirrors item_spawn_radius() in backend-rust/src/world.rs.
function itemSpawnRadius() {
  const safe = Math.min(stormRadius, STORM_START_RADIUS) - ITEM_SPAWN_MARGIN;
  return Math.min(Math.max(safe, ITEM_SPAWN_MIN_RADIUS), ITEM_SPAWN_RADIUS);
}

function randomItemSpawnPoint() {
  const radius = itemSpawnRadius();
  // sqrt keeps the disc uniform instead of bunching around the centre.
  const distance = radius * Math.sqrt(Math.random());
  const angle = Math.random() * Math.PI * 2;
  return {
    x: distance * Math.cos(angle),
    y: FLOOR_Y,
    z: distance * Math.sin(angle),
    rotationY: Math.random() * Math.PI * 2
  };
}

function placeItemAtRandomSpawn(item) {
  const p = randomItemSpawnPoint();
  item.x = p.x;
  item.y = p.y;
  item.z = p.z;
  item.rotationY = p.rotationY;
  item.vx = 0;
  item.vy = 0;
  item.vz = 0;
}

// Re-rolls every item onto a fresh random spot with no holder. Called at server
// start and at the start of every match, so a new round never starts with last
// round's item positions.
function randomizeAllItemSpawns() {
  for (const id of POWER_UP_IDS) {
    const item = powerUps[id];
    item.isHeld = false;
    item.holderId = null;
    placeItemAtRandomSpawn(item);
  }
  chicken.isHeld = false;
  chicken.holderId = null;
  placeItemAtRandomSpawn(chicken);
  lootbox.isHeld = false;
  lootbox.holderId = null;
  placeItemAtRandomSpawn(lootbox);
  // A fresh round starts with an untouched box.
  activeLootBoxSteals = 0;
}

// Resolves a client item id to the authoritative item object. Power-ups, the
// chicken and the lootbox are all server-tracked now. Returns null for anything
// unknown, so an unknown id can never fall back onto the chicken.
function resolveItemById(itemId) {
  if (itemId === 'Chicken') return chicken;
  if (itemId === 'LootBox') return lootbox;
  if (Object.prototype.hasOwnProperty.call(powerUps, itemId)) return powerUps[itemId];
  return null;
}

function itemEmoji(itemId) {
  if (itemId === 'Chicken') return '🥚';
  if (itemId === 'LootBox') return '📦';
  return '⚡';
}

// Drops every item held by this player at the player's last known position.
// Used on death (client asks for a drop) and on a full disconnect.
function dropHeldItemsAtPlayer(itemHolderId) {
  const holder = players[itemHolderId];
  const items = [chicken, lootbox];
  for (const id of POWER_UP_IDS) {
    items.push(powerUps[id]);
  }
  for (const item of items) {
    if (item.holderId !== itemHolderId) continue;
    // Chicken holder disconnects -> reset their accumulated possession.
    if (item.id === 'Chicken' && playerRewards[itemHolderId]) {
      playerRewards[itemHolderId].accumulatedPossession = 0;
      playerRewards[itemHolderId].isCurrentHolder = false;
      playerRewards[itemHolderId].possessionSinceMs = null;
    }
    item.isHeld = false;
    item.holderId = null;
    if (holder) {
      item.x = holder.x;
      item.y = holder.y;
      item.z = holder.z;
    }
    item.vx = 0;
    item.vy = 0;
    item.vz = 0;
  }
}

// Seed the world so the first pre-match snapshot already has spread-out items.
randomizeAllItemSpawns();

function buildEncodedMatch() {
  const matchState = buildMatchState();
  return {
    t: Math.round(matchState.timeLeft * 100),
    r: matchState.isRunning ? 1 : 0,
    d: Math.round(matchState.durationSeconds * 100),
    min: matchState.minPlayersToStart,
    max: matchState.maxPlayers,
    sr: Math.round(matchState.stormRadius * 100),
    pl: getPlayerCount(),
    c: matchStartCountdown >= 0 ? Math.max(0, Math.ceil(matchStartCountdown)) : 0
  };
}

function getUpdateRateForDistance(distance) {
  if (distance <= NEAR_UPDATE_DISTANCE) {
    return NEAR_UPDATE_RATE;
  }
  if (distance <= MEDIUM_UPDATE_DISTANCE) {
    return MEDIUM_UPDATE_RATE;
  }
  return FAR_UPDATE_RATE;
}

function getUpdateIntervalMsForDistance(distance) {
  return 1000 / getUpdateRateForDistance(distance);
}

function shallowEqualObject(a, b) {
  if (a === b) return true;
  if (!a || !b) return false;
  const aKeys = Object.keys(a);
  const bKeys = Object.keys(b);
  if (aKeys.length !== bKeys.length) return false;
  for (const key of aKeys) {
    if (a[key] !== b[key]) return false;
  }
  return true;
}

// Per-item equality for the power-up snapshot. Both sides are short arrays of
// flat encoded objects, so an element-wise shallow compare is exact and cheap.
function shallowEqualItemArray(a, b) {
  if (a === b) return true;
  if (!a || !b || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) {
    if (!shallowEqualObject(a[i], b[i])) return false;
  }
  return true;
}

function cloneEncodedPlayersMap(currentPlayers) {
  return new Map(Array.from(currentPlayers.entries(), ([id, encoded]) => [id, { ...encoded }]));
}

function getRecipientNetworkState(recipientId) {
  let state = recipientNetworkState.get(recipientId);
  if (!state) {
    state = {
      lastSentPlayers: new Map(),
      lastSentPlayerAt: new Map(),
      lastSentChicken: null,
      lastSentLootbox: null,
      lastSentPowerUps: null,
      lastSentMatch: null,
      lastFullSnapshotAt: 0,
      lastMatchHeartbeatAt: 0
    };
    recipientNetworkState.set(recipientId, state);
  }
  return state;
}

// Drops a disconnected player from every recipient's last-sent bookkeeping, so no
// later delta or full snapshot re-announces them once the removal was broadcast.
function forgetPlayerForAllRecipients(playerId) {
  for (const state of recipientNetworkState.values()) {
    state.lastSentPlayers.delete(playerId);
    state.lastSentPlayerAt.delete(playerId);
  }
}

function buildRecipientPayload(recipientId, currentPlayers, currentChicken, currentLootbox, currentMatch, currentPowerUps, now) {
  const recipient = players[recipientId];
  if (!recipient) {
    return null;
  }

  const state = getRecipientNetworkState(recipientId);
  const shouldSendFullSnapshot = (now - state.lastFullSnapshotAt) >= FULL_SNAPSHOT_INTERVAL_MS;
  const shouldSendMatchHeartbeat = (now - state.lastMatchHeartbeatAt) >= MATCH_HEARTBEAT_INTERVAL_MS;
  const visibleIds = collectVisiblePlayerIds(recipientId);
  const visiblePlayers = new Map();
  for (const id of visibleIds) {
    const encoded = currentPlayers.get(id);
    if (encoded) {
      visiblePlayers.set(id, encoded);
    }
  }

  if (shouldSendFullSnapshot) {
    const fullPlayers = Array.from(visiblePlayers.values()).map((p) => {
      const source = players[p.id];
      return source ? { ...p, u: source.username } : { ...p };
    });

    state.lastSentPlayers = cloneEncodedPlayersMap(visiblePlayers);
    state.lastSentPlayerAt = new Map(Array.from(visiblePlayers.keys(), (id) => [id, now]));
    state.lastSentChicken = { ...currentChicken };
    state.lastSentLootbox = { ...currentLootbox };
    state.lastSentPowerUps = currentPowerUps.map((item) => ({ ...item }));
    state.lastSentMatch = { ...currentMatch };
    state.lastFullSnapshotAt = now;
    state.lastMatchHeartbeatAt = now;

    return {
      type: 'state_full',
      q: 1,
      players: fullPlayers,
      chicken: currentChicken,
      lootbox: currentLootbox,
      items: currentPowerUps,
      match: currentMatch
    };
  }

  const payload = {
    type: 'state_delta',
    q: 1
  };

  const changedPlayers = [];
  for (const [id, encoded] of visiblePlayers.entries()) {
    const currentPos = players[id];
    if (!currentPos) {
      continue;
    }

    const distance = length3(
      currentPos.x - recipient.x,
      currentPos.y - recipient.y,
      currentPos.z - recipient.z
    );
    const lastSentAt = Number(state.lastSentPlayerAt.get(id) || 0);
    const intervalMs = getUpdateIntervalMsForDistance(distance);
    const due = (now - lastSentAt) >= intervalMs;

    if (due) {
      changedPlayers.push(encoded);
      state.lastSentPlayers.set(id, { ...encoded });
      state.lastSentPlayerAt.set(id, now);
    }
  }

  const removedPlayerIds = [];
  for (const id of state.lastSentPlayers.keys()) {
    if (!visiblePlayers.has(id)) {
      removedPlayerIds.push(id);
      state.lastSentPlayers.delete(id);
      state.lastSentPlayerAt.delete(id);
    }
  }

  const chickenChanged = !shallowEqualObject(state.lastSentChicken, currentChicken);
  const lootboxChanged = !shallowEqualObject(state.lastSentLootbox, currentLootbox);
  const powerUpsChanged = !shallowEqualItemArray(state.lastSentPowerUps, currentPowerUps);
  const matchChanged = !shallowEqualObject(state.lastSentMatch, currentMatch);

  if (changedPlayers.length > 0) {
    payload.players = changedPlayers;
  }
  if (removedPlayerIds.length > 0) {
    payload.removed = removedPlayerIds;
  }
  if (chickenChanged || shouldSendMatchHeartbeat) {
    payload.chicken = currentChicken;
    state.lastSentChicken = { ...currentChicken };
  }
  if (lootboxChanged || shouldSendMatchHeartbeat) {
    payload.lootbox = currentLootbox;
    state.lastSentLootbox = { ...currentLootbox };
  }
  if (powerUpsChanged || shouldSendMatchHeartbeat) {
    payload.items = currentPowerUps;
    state.lastSentPowerUps = currentPowerUps.map((item) => ({ ...item }));
  }
  if (matchChanged || shouldSendMatchHeartbeat) {
    payload.match = currentMatch;
    state.lastSentMatch = { ...currentMatch };
    state.lastMatchHeartbeatAt = now;
  }

  if (!payload.players && !payload.removed && !payload.chicken && !payload.lootbox && !payload.items && !payload.match) {
    return null;
  }

  return payload;
}

function broadcastPayload(payload) {
  const body = mpEncode(payload);
  gameWss.clients.forEach((client) => {
    if (client.readyState === 1 && client.bufferedAmount < MAX_CLIENT_BUFFERED_BYTES) {
      client.send(body);
    }
  });
}

function restartMatchIfEligible() {
  matchTimeLeft = MATCH_DURATION_SECONDS;
  // Minimum players to start is 3 (for now)
  matchRunning = getPlayerCount() >= 3;
  if (matchRunning) {
    matchStartedThisRound = true;
  }
}

function resolveRoundWinner() {
  let winnerId = '';
  let winnerName = 'No one';
  let secondId = '';
  let secondName = '';

  if (chicken.isHeld && chicken.holderId) {
    const holder = players[chicken.holderId];
    if (holder) {
      winnerId = holder.id;
      winnerName = holder.username || `player-${holder.id.slice(0, 8)}`;
    }
  }

  if (lootbox.isHeld && lootbox.holderId) {
    const holder = players[lootbox.holderId];
    if (holder) {
      secondId = holder.id;
      secondName = holder.username || `player-${holder.id.slice(0, 8)}`;
    }
  }

  return { winnerId, winnerName, secondId, secondName };
}

function resetChickenState() {
  chicken.x = DEFAULT_CHICKEN_STATE.x;
  chicken.y = DEFAULT_CHICKEN_STATE.y;
  chicken.z = DEFAULT_CHICKEN_STATE.z;
  chicken.rotationY = DEFAULT_CHICKEN_STATE.rotationY;
  chicken.isHeld = false;
  chicken.holderId = null;
  chicken.vx = 0;
  chicken.vy = 0;
  chicken.vz = 0;
}

function resetLootBoxState() {
  lootbox.x = DEFAULT_LOOTBOX_STATE.x;
  lootbox.y = DEFAULT_LOOTBOX_STATE.y;
  lootbox.z = DEFAULT_LOOTBOX_STATE.z;
  lootbox.rotationY = DEFAULT_LOOTBOX_STATE.rotationY;
  lootbox.isHeld = false;
  lootbox.holderId = null;
  lootbox.vx = 0;
  lootbox.vy = 0;
  lootbox.vz = 0;
}

// Accrues XP (proximity to the chicken) and MON (holding the lootbox) once a
// second, then pushes each client its running totals. Runs only while the match
// is live, so a single server tick is the single source of truth for rewards.
// Credits the chicken holder with the REAL time that passed since the last
// accounting point. Possession follows the wall clock, not the 20 Hz simulation
// step: the reward tick only fires once per second, so adding FIXED_DT per tick
// would make a "60 second" hold take 20 real minutes.
function creditPossession(playerId, now) {
  const reward = playerRewards[playerId];
  if (!reward) return;
  if (reward.possessionSinceMs !== null && reward.possessionSinceMs !== undefined) {
    const dt = (now - reward.possessionSinceMs) / 1000;
    if (dt > 0) reward.accumulatedPossession += dt;
  }
  reward.possessionSinceMs = null;
}

// Accrues XP (proximity to the chicken) and MON (holding the lootbox) once a
// second, then pushes each client its running totals. Runs only while the match
// is live, so a single server tick is the single source of truth for rewards.
function runRewardTick() {
  const tickNow = Date.now();
  // Credit the chicken holder with the REAL time that passed since the last
  // accounting point. The reward tick only fires once per second, so crediting
  // FIXED_DT (the 20 Hz simulation step) here would run the possession clock
  // 20x too slow.
  for (const pid of Object.keys(playerRewards)) {
    const reward = playerRewards[pid];
    if (!reward || !reward.isCurrentHolder) continue;
    if (reward.possessionSinceMs !== null && reward.possessionSinceMs !== undefined) {
      const dt = (tickNow - reward.possessionSinceMs) / 1000;
      if (dt > 0) reward.accumulatedPossession += dt;
    }
    reward.possessionSinceMs = tickNow;
  }
  // While the chicken is carried, "near the chicken" means near the CARRIER —
  // chicken.x/z only holds the last place it was set down.
  let chickenX = chicken.x;
  let chickenZ = chicken.z;
  if (chicken.isHeld && chicken.holderId && players[chicken.holderId]) {
    chickenX = players[chicken.holderId].x;
    chickenZ = players[chicken.holderId].z;
  }

  for (const pid of Object.keys(playerRewards)) {
    const player = players[pid];
    const reward = playerRewards[pid];
    if (!player || !reward) continue;

    // XP: the closer to the chicken, the faster it accumulates (0 at the edge).
    const dx = chickenX - player.x;
    const dz = chickenZ - player.z;
    const distToChicken = Math.sqrt(dx * dx + dz * dz);
    if (distToChicken <= XP_CHICKEN_RADIUS) {
      const proximity = 1 - (distToChicken / XP_CHICKEN_RADIUS);
      reward.accumulatedXP += XP_PER_SEC * proximity;
      if (proximity >= 0.999) reward.chickenHoldTime += 1;
    }

    // NEW: Only the current chicken holder accumulates possession time.
    // The time itself was credited above, in real seconds.
    if (reward.isCurrentHolder) {
      // Instant victory check: first to 60 seconds wins.
      if (reward.accumulatedPossession >= VICTORY_POSSESSION_SECONDS) {
        finishRoundWithInstantVictory(pid);
        return;
      }
    }

    // MON: only the lootbox holder earns, streamed from the match's real pool.
    // The holder is actually paid this on-chain at settlement, so it is capped at
    // what the box still holds (pool minus the gas each steal burned).
    if (lootbox.isHeld && lootbox.holderId === pid && activeLootBoxPoolMon > 0) {
      const liveValue = Math.max(
        0,
        activeLootBoxPoolMon - activeLootBoxSteals * LOOTBOX_STEAL_COST_MON
      );
      const monPerSec = (activeLootBoxPoolMon * MON_STREAM_POOL_SHARE) / MATCH_DURATION_SECONDS;
      reward.accumulatedMON = Math.min(liveValue, reward.accumulatedMON + monPerSec);
    }
  }

  // The HUD shows the box's live value: what is left after the streams and the
  // steal burns. That is exactly what `settle` will pay the final holder.
  const streamedMon = Object.values(playerRewards).reduce(
    (sum, reward) => sum + reward.accumulatedMON,
    0
  );
  const poolTotal = Math.max(
    0,
    round6(
      activeLootBoxPoolMon -
        streamedMon -
        activeLootBoxSteals * LOOTBOX_STEAL_COST_MON
    )
  );
  for (const client of gameWss.clients) {
    if (client.readyState !== 1) continue;
    const pid = client.playerId;
    const reward = pid ? playerRewards[pid] : null;
    if (!reward) continue;
    client.send(mpEncode({
      type: 'reward_update',
      xp: Math.floor(reward.accumulatedXP),
      mon: parseFloat(reward.accumulatedMON.toFixed(6)),
      pool: parseFloat(poolTotal.toFixed(6)),
      holdTime: reward.chickenHoldTime,
      possessionTime: Math.floor(reward.accumulatedPossession),
      victoryTarget: VICTORY_POSSESSION_SECONDS
    }));
  }
}

function resetRoundForNextBatch() {
  isBatchResetting = true;

  gameWss.clients.forEach((client) => {
    if (client.readyState === 1) {
      // The round-end notice travels as an ordinary data frame: an HTTP edge
      // proxy (Render's) terminates the WebSocket session itself and swallows
      // the server's close frame, so the client would never learn that the
      // round ended. The Godot client closes its own socket when it sees this.
      client.send(mpEncode({ type: 'round_finished' }));
      client.close(1000, 'round_finished');
    }
  });

  for (const id of Object.keys(players)) {
    delete players[id];
  }
  for (const id of Object.keys(playerRewards)) {
    delete playerRewards[id];
  }
  rewardAccumulator = 0.0;
  playerCellIndex.clear();
  cellOccupants.clear();

  resetChickenState();
  resetLootBoxState();
  randomizeAllItemSpawns();
  matchRunning = false;
  matchTimeLeft = MATCH_DURATION_SECONDS;
  matchStartedThisRound = false;
  matchStartCountdown = -1;

  stormRadius = STORM_START_RADIUS;
  stormShrinkTimer = 0.0;
  stormIsShrinking = false;
  stormShrinkProgress = 0.0;
  stormStartRadius = STORM_START_RADIUS;
  stormTargetRadius = STORM_START_RADIUS;

  setTimeout(() => {
    isBatchResetting = false;
  }, 500);
}

server.on('upgrade', (req, socket, head) => {
  const reqUrl = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);

  if (reqUrl.pathname === '/events') {
    eventsWss.handleUpgrade(req, socket, head, (ws) => {
      eventsWss.emit('connection', ws, req);
    });
    return;
  }

  gameWss.handleUpgrade(req, socket, head, (ws) => {
    gameWss.emit('connection', ws, req);
  });
});

eventsWss.on('connection', (ws) => {
  ws.send(JSON.stringify({
    type: 'events_snapshot',
    events: eventHistory
  }));
});

gameWss.on('connection', (ws, req) => {
  ws.isAlive = true;
  ws.on('pong', () => { ws.isAlive = true; });

  if (currentMaxPlayers !== null && getPlayerCount() >= currentMaxPlayers) {
    ws.close(1008, 'match_full');
    return;
  }

  const playerId = randomUUID();
  // Set when the socket closes, so an in-flight profile fetch cannot resurrect the
  // player after the 'close' cleanup has already removed it.
  let connectionClosed = false;
  const reqUrl = new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);
  const rawParam = (reqUrl.searchParams.get('username') || '').trim();
  const requestedSkin = resolveSkinName(reqUrl.searchParams.get('skin') || reqUrl.searchParams.get('skinId') || '');

  // Extract session token from username param (format: "<token>:<username>")
  let username = `player-${playerId.slice(0, 8)}`;
  if (rawParam !== '') {
    const colonIdx = rawParam.indexOf(':');
    if (colonIdx > 0) {
      const tokenPart = rawParam.slice(0, colonIdx);
      const resolvedUsername = verifySessionToken(tokenPart);
      if (resolvedUsername) {
        username = sanitizeUsername(resolvedUsername);
        ws.authToken = tokenPart;
      } else {
        console.warn(`[Auth] Invalid session token, rejecting`);
        ws.close(1008, 'invalid_token');
        return;
      }
    } else {
      username = sanitizeUsername(rawParam);
    }
  }

  const requestedOrDefaultSkin = requestedSkin || 's-default';

  getPlayerProfile(username).then(async (profile) => {
    const xp = profile?.xp || 0;
    const walletAddress = await getPlayerWallet(username);
    const firebaseSkin = resolveSkinName(profile?.skin || profile?.equippedSkinId || profile?.selectedSkin || profile?.selectedSkinId || profile?.skinName || profile?.skinId || await getPlayerSkin(username) || '');
    const resolvedSkin = firebaseSkin || requestedOrDefaultSkin;

    if (connectionClosed) return; // socket dropped mid-fetch; do not resurrect it

    players[playerId] = {
      id: playerId,
      username,
      walletAddress,
      skin: resolvedSkin,
      x: 0,
      y: 0,
      z: 0,
      rotationY: 0,
      animation: 'idle',
      xp: xp,
      lastUpdateAt: Date.now()
    };
    updatePlayerCellIndex(playerId, players[playerId]);
    playerRewards[playerId] = { accumulatedXP: 0, accumulatedMON: 0, chickenHoldTime: 0, accumulatedPossession: 0, isCurrentHolder: false, possessionSinceMs: null };

    console.log(`🎮 Player connected: ${playerId} (${username}) skin=${resolvedSkin} xp=${xp}`);
    ws.playerId = playerId;
    ws.send(mpEncode({ type: 'connect', id: playerId, username, skin: resolvedSkin, xp }));
    getRecipientNetworkState(playerId);
    // Kick off the pre-start countdown as soon as enough players are in; the sim
    // loop flips matchRunning once MATCH_START_COUNTDOWN_SECONDS elapses.
    if (!matchRunning && matchStartCountdown < 0 && getPlayerCount() >= currentMinPlayersToStart) {
      matchStartCountdown = MATCH_START_COUNTDOWN_SECONDS;
    }
  }).catch((err) => {
    console.error(`[Firebase] Failed to fetch profile for ${username}:`, err);
    if (connectionClosed) return;
    const resolvedSkin = requestedOrDefaultSkin;
    players[playerId] = {
      id: playerId,
      username,
      walletAddress: null,
      skin: resolvedSkin,
      x: 0,
      y: 0,
      z: 0,
      rotationY: 0,
      animation: 'idle',
      xp: 0,
      lastUpdateAt: Date.now()
    };
    updatePlayerCellIndex(playerId, players[playerId]);
    playerRewards[playerId] = { accumulatedXP: 0, accumulatedMON: 0, chickenHoldTime: 0, accumulatedPossession: 0, isCurrentHolder: false, possessionSinceMs: null };
    ws.playerId = playerId;
    ws.send(mpEncode({ type: 'connect', id: playerId, username, skin: resolvedSkin, xp: 0 }));
  });

  ws.on('message', (message) => {
    if (isRateLimited(ws)) return;
    if (message.length > WS_MAX_MESSAGE_SIZE) {
      ws.close(1009, 'message_too_large');
      return;
    }

    try {
      const data = mpDecode(new Uint8Array(message));
      const player = players[playerId];
      if (!player || !data || typeof data.type !== 'string') {
        return;
      }

      if (data.type === 'client_event') {
        const eventType = typeof data.eventType === 'string' ? data.eventType.slice(0, 40) : 'client_event';
        const cleanMessage = sanitizeMessage(data.message);
        if (cleanMessage !== '') {
          publishEvent(eventType, cleanMessage, playerId, sanitizeMeta(data.meta));
        }
        // Handle player elimination (death/respawn) -> reset possession time.
        if (eventType === 'eliminated') {
          if (playerRewards[playerId]) {
            playerRewards[playerId].accumulatedPossession = 0;
            playerRewards[playerId].possessionSinceMs = null;
            if (playerRewards[playerId].isCurrentHolder) {
              playerRewards[playerId].isCurrentHolder = false;
              if (chicken.isHeld && chicken.holderId === playerId) {
                chicken.isHeld = false;
                chicken.holderId = null;
              }
            }
          }
        }
      }

      if (data.type === 'update_state') {
        const hasQuantizedPos = Number.isFinite(Number(data.qx)) && Number.isFinite(Number(data.qy)) && Number.isFinite(Number(data.qz));
        const nx = hasQuantizedPos ? dequantizePosition(Number(data.qx)) : Number(data.x);
        const ny = hasQuantizedPos ? dequantizePosition(Number(data.qy)) : Number(data.y);
        const nz = hasQuantizedPos ? dequantizePosition(Number(data.qz)) : Number(data.z);
        const hasQuantizedRot = Number.isFinite(Number(data.qrot));
        const nrot = hasQuantizedRot ? dequantizeRotation(Number(data.qrot)) : Number(data.rotation_y);
        const animId = normalizeAnimId(data);
        const isSliding = Boolean(data.slide) || animId === 4 || (typeof data.animation === 'string' && data.animation.trim().toLowerCase() === 'runningslide');

        if (!Number.isFinite(nx) || !Number.isFinite(ny) || !Number.isFinite(nz) || !Number.isFinite(nrot)) {
          return;
        }

        const now = Date.now();
        const elapsedSec = Math.min((now - (player.lastUpdateAt || now)) / 1000, 0.5);
        player.lastUpdateAt = now;

        const dx = nx - player.x;
        const dy = ny - player.y;
        const dz = nz - player.z;
        const stepScale = Math.max(elapsedSec, FIXED_DT);
        // Clamp horizontal and vertical independently. Horizontal keeps the tight
        // anti-teleport cap (with the slide allowance), while vertical gets its own
        // larger cap so jumps/falls are not squashed.
        const maxHorizontalStep = MAX_PLAYER_SPEED * stepScale * (isSliding ? 1.75 : 1.0);
        const maxVerticalStep = MAX_PLAYER_VERTICAL_SPEED * stepScale;

        const horizontalDist = Math.sqrt(dx * dx + dz * dz);
        if (horizontalDist <= maxHorizontalStep || horizontalDist === 0) {
          player.x = nx;
          player.z = nz;
        } else {
          const scale = maxHorizontalStep / horizontalDist;
          player.x += dx * scale;
          player.z += dz * scale;
        }

        if (Math.abs(dy) <= maxVerticalStep || dy === 0) {
          player.y = ny;
        } else {
          player.y += Math.sign(dy) * maxVerticalStep;
        }

        player.rotationY = nrot;
        player.animation = ANIM_ID_TO_NAME[animId] || 'idle';
        if (typeof data.skin === 'string') {
          player.skin = resolveSkinName(data.skin);
        }
        updatePlayerCellIndex(playerId, player);

      }

      if (data.type === 'pickup_request') {
        // Server-authoritative hold. The client claims the grab, but the server
        // owns who holds each item (power-ups, chicken, lootbox) and where it is.
        // Last claim wins, so a player can snatch an item off another's back.
        const itemId = typeof data.item_id === 'string' ? data.item_id : '';
        const item = resolveItemById(itemId);
        if (!item) {
          return;
        }
        if (item.isHeld && item.holderId === playerId) {
          return;
        }
        const previousHolder = item.holderId;
        // Chicken holder transfer: stop previous, start new.
        if (itemId === 'Chicken') {
          const now = Date.now();
          if (previousHolder && playerRewards[previousHolder]) {
            // Credit the previous holder for the time they actually held it.
            creditPossession(previousHolder, now);
            playerRewards[previousHolder].isCurrentHolder = false;
          }
          if (playerRewards[playerId]) {
            playerRewards[playerId].isCurrentHolder = true;
            playerRewards[playerId].possessionSinceMs = now;
          }
        }
        item.isHeld = true;
        item.holderId = playerId;
        // A lootbox taken off another player is a steal: it burns gas out of the
        // box (Whitepaper 5.4). Picking it up off the ground is not.
        if (itemId === 'LootBox' && previousHolder && previousHolder !== playerId) {
          activeLootBoxSteals += 1;
        }
        const emoji = itemEmoji(itemId);
        if (previousHolder && previousHolder !== playerId) {
          console.log(`${emoji} ${itemId} stolen by ${playerId} from ${previousHolder}`);
        } else {
          console.log(`${emoji} ${itemId} picked by ${playerId}`);
        }
      }

      if (data.type === 'use_request') {
        // A carried power-up was used: it is consumed and re-rolled to a new
        // random spot on the map. Only the current holder may use it, and only
        // power-ups can be used (the chicken/lootbox are carried, never used).
        const itemId = typeof data.item_id === 'string' ? data.item_id : '';
        const item = resolveItemById(itemId);
        if (!item || !POWER_UP_IDS.includes(itemId) || !item.isHeld || item.holderId !== playerId) {
          return;
        }
        item.isHeld = false;
        item.holderId = null;
        placeItemAtRandomSpawn(item);
        console.log(`${itemEmoji(itemId)} ${itemId} used by ${playerId}`);
      }

      if (data.type === 'drop_request') {
        // Dropped on death or on purpose: it lands where the server last saw the
        // player, so every client sees it in the same spot.
        const itemId = typeof data.item_id === 'string' ? data.item_id : '';
        const item = resolveItemById(itemId);
        if (!item || !item.isHeld || item.holderId !== playerId) {
          return;
        }
        // Chicken holder drop.
        if (itemId === 'Chicken' && playerRewards[playerId]) {
          // The holder keeps the time they already earned; only the running part
          // is settled here.
          creditPossession(playerId, Date.now());
          playerRewards[playerId].isCurrentHolder = false;
          playerRewards[playerId].possessionSinceMs = null;
        }
        item.isHeld = false;
        item.holderId = null;
        item.x = player.x;
        item.y = player.y;
        item.z = player.z;
        item.vx = 0;
        item.vy = 0;
        item.vz = 0;
        console.log(`${itemEmoji(itemId)} ${itemId} dropped by ${playerId}`);
      }

      if (data.type === 'request_full_state') {
        const state = recipientNetworkState.get(playerId);
        if (state) {
          state.lastFullSnapshotAt = 0;
        }
      }
    } catch (error) {
      console.error('Failed to parse message:', error);
    }
  });

  ws.on('close', () => {
    connectionClosed = true;
    rateLimitTracker.delete(ws);

    // Clean up session token
    if (ws.authToken) {
      sessionTokens.delete(ws.authToken);
    }

    console.log(`💀 Player disconnected: ${playerId}`);

    if (!isBatchResetting) {
      publishEvent(
        'player_left',
        `${username} left the game`,
        playerId,
        {}
      );
    }

    // Drop anything this player was carrying where they were last seen, so the
    // items stay in the world instead of vanishing with them.
    dropHeldItemsAtPlayer(playerId);
    delete players[playerId];
    delete playerRewards[playerId];
    removePlayerFromCellIndex(playerId);
    recipientNetworkState.delete(playerId);

    // Tell every remaining client to drop this player now, instead of leaving
    // them frozen at their last broadcast position, and forget them so no later
    // delta or full snapshot re-announces them. Skipped during a batch reset,
    // which closes every client at once and resets the world itself.
    if (!isBatchResetting) {
      forgetPlayerForAllRecipients(playerId);
      broadcastPayload({ type: 'state_delta', q: 1, removed: [playerId] });
    }
    if (!matchStartedThisRound && getPlayerCount() < currentMinPlayersToStart) {
      matchRunning = false;
      matchTimeLeft = MATCH_DURATION_SECONDS;
      matchStartCountdown = -1;
    }
  });
});

async function retry(fn, label, retries = 2) {
  for (let attempt = 1; attempt <= retries; attempt++) {
    try {
      return await fn();
    } catch (error) {
      if (attempt < retries) {
        console.warn(`[Worker] ${label} failed (attempt ${attempt}/${retries}): ${error.message}. Retrying...`);
        await new Promise(r => setTimeout(r, 1000 * attempt));
      } else {
        throw error;
      }
    }
  }
}

const STALE_MATCH_GRACE_SECONDS = 3600; // 1 hour past startTime -> cancel

const statusWorkerInterval = setInterval(() => {
  enqueueBackgroundJob("match-status-worker", async () => {
    const now = Math.floor(Date.now() / 1000);
    const fiveMinutes = 300;
    const matchBuffer = 60;

    let matches;
    try {
      matches = await retry(() => getAllMatches(), "getAllMatches");
    } catch (error) {
      console.error(`[Worker] getAllMatches failed after retries:`, error.message);
      return;
    }

    if (!matches) return;

    for (const match of Object.values(matches)) {
      const { matchId, status, startTime } = match;
      if (!matchId || !startTime) continue;

      try {
        // 1. Upcoming -> Live (5 minutes before startTime)
        if (status === "upcoming" && now >= startTime - fiveMinutes && now < startTime + STALE_MATCH_GRACE_SECONDS) {
          console.log(`[Worker] [${new Date().toISOString()}] Match ${matchId} (Starts: ${new Date(startTime * 1000).toISOString()}) -> LIVE.`);
          await retry(() => updateMatchStatus(matchId, "live"), `updateMatchStatus(${matchId})`);
          await logAnalyticsEvent({
            event_type: 'match_started',
            match_id: matchId,
            sponsor_id: match.sponsor || '',
            value: Number(match.prizeAmount || 0),
            metadata: { startTime, status: 'live' }
          });
        }

        // 2. Live -> Completed (Duration + buffer after startTime)
        if (status === "live" && now >= startTime + MATCH_DURATION_SECONDS + matchBuffer) {
          console.log(`[Worker] [${new Date().toISOString()}] Match ${matchId} (Started: ${new Date(startTime * 1000).toISOString()}) -> COMPLETED.`);
          await retry(() => updateMatchStatus(matchId, "completed"), `updateMatchStatus(${matchId})`);
          await logAnalyticsEvent({
            event_type: 'match_finished',
            match_id: matchId,
            sponsor_id: match.sponsor || '',
            value: Number(match.prizeAmount || 0),
            metadata: { startTime, status: 'completed' }
          });
        }

        // 3. Stale upcoming -> cancelled (well past startTime without going live)
        if (status === "upcoming" && now >= startTime + STALE_MATCH_GRACE_SECONDS) {
          console.log(`[Worker] [${new Date().toISOString()}] Match ${matchId} (Started: ${new Date(startTime * 1000).toISOString()}) -> CANCELLED (stale).`);
          await retry(() => updateMatchStatus(matchId, "cancelled"), `updateMatchStatus(${matchId})`);
          await logAnalyticsEvent({
            event_type: 'match_cancelled',
            match_id: matchId,
            sponsor_id: match.sponsor || '',
            value: Number(match.prizeAmount || 0),
            metadata: { startTime, status: 'cancelled', reason: 'stale' }
          });
        }
      } catch (error) {
        console.error(`[Worker] Failed to process match ${matchId}:`, error.message);
      }
    }
  });
}, 30000); // Run every 30 seconds

setInterval(() => {
  if (matchRunning) {
    matchTimeLeft -= FIXED_DT;

    // Server-authoritative storm shrink
    if (stormIsShrinking) {
      stormShrinkProgress += FIXED_DT;
      const t = Math.min(stormShrinkProgress / STORM_SHRINK_DURATION, 1.0);
      const smoothT = t * t * (3.0 - 2.0 * t);
      stormRadius = stormStartRadius + (stormTargetRadius - stormStartRadius) * smoothT;
      if (stormShrinkProgress >= STORM_SHRINK_DURATION) {
        stormIsShrinking = false;
        stormShrinkTimer = 0.0;
        stormRadius = stormTargetRadius;
      }
    } else {
      stormShrinkTimer += FIXED_DT;
      if (stormShrinkTimer >= STORM_SHRINK_INTERVAL) {
        stormStartRadius = stormRadius;
        stormTargetRadius = Math.max(stormStartRadius - STORM_SHRINK_STEP, STORM_MIN_RADIUS);
        if (stormTargetRadius < stormStartRadius) {
          stormIsShrinking = true;
          stormShrinkProgress = 0.0;
        }
      }
    }


    // Server-authoritative rewards: accrue once per second and push each client
    // its running XP / MON totals.
    rewardAccumulator += FIXED_DT;
    if (rewardAccumulator >= REWARD_TICK_INTERVAL_SEC) {
      rewardAccumulator = 0.0;
      runRewardTick();
    }


    // NEW: Instant victory when a player reaches 60s possession.
function finishRoundWithInstantVictory(victorId) {
  const victor = players[victorId];
  const victorName = victor ? victor.username || `player-${victorId.slice(0, 8)}` : 'Unknown';

  publishEvent('match_winner', `${victorName} reached 60s possession and wins!`, victorId, {
    winnerId: victorId,
    winnerName: victorName,
    secondId: '',
    secondName: '',
    victoryType: 'instant', // 60s possession reached
  });
  resetRoundForNextBatch();
}

// NEW: Buzzer resolution when global timer expires.
function resolveBuzzerWinner() {
  // Current chicken holder.
  let holderId = null;
  let holderName = 'No one';
  let holderPossession = 0;
  if (chicken.isHeld && chicken.holderId && players[chicken.holderId]) {
    holderId = chicken.holderId;
    holderName = players[holderId].username || `player-${holderId.slice(0, 8)}`;
    // Settle the running part of the holder's possession first so the split is
    // based on the most accurate totals.
    creditPossession(holderId, Date.now());
    holderPossession = Math.floor(playerRewards[holderId]?.accumulatedPossession || 0);
  }

  // Find eligible player with highest accumulated possession.
  let bestId = null;
  let bestName = 'No one';
  let bestPossession = 0;
  for (const pid of Object.keys(players)) {
    const player = players[pid];
    const reward = playerRewards[pid];
    if (!player || !reward) continue;
    // In a full implementation, we'd check if player is eliminated.
    // For now, all connected players are eligible.
    const possession = Math.floor(reward.accumulatedPossession || 0);
    if (possession > bestPossession) {
      bestPossession = possession;
      bestId = pid;
      bestName = player.username || `player-${pid.slice(0, 8)}`;
    } else if (possession === bestPossession && possession > 0) {
      // Deterministic tie-break: lower player id wins.
      if (bestId && pid < bestId) {
        bestId = pid;
        bestName = player.username || `player-${pid.slice(0, 8)}`;
      }
    }
  }

  // Determine winner and split.
  // Every outcome carries the holder and progress identity/time, so the client
  // (and the on-chain settlement) can render the buzzer screen without having
  // to guess who held the chicken.
  if (holderId && bestId && holderId === bestId) {
    // Current holder is also highest-progress player.
    return {
      winnerId: holderId,
      winnerName: holderName,
      split: false,
      holderShare: 1.0,
      progressShare: 0.0,
      holderId,
      holderName,
      holderTime: holderPossession,
      progressId: bestId,
      progressName: bestName,
      progressTime: bestPossession,
      victoryType: 'buzzer'
    };
  } else if (holderId && bestId) {
    // Different players: split reward proportionally.
    const holderTime = holderPossession;
    const progressTime = bestPossession;
    const total = holderTime + progressTime;
    const holderShare = total > 0 ? holderTime / total : 0.5;
    const progressShare = total > 0 ? progressTime / total : 0.5;
    return {
      winnerId: holderId, // Event winner is the holder (has the chicken).
      winnerName: holderName,
      split: true,
      holderId,
      holderName,
      holderTime,
      holderShare,
      progressId: bestId,
      progressName: bestName,
      progressTime,
      progressShare,
      victoryType: 'buzzer'
    };
  } else if (holderId) {
    // Holder exists but no other eligible player with possession.
    return {
      winnerId: holderId,
      winnerName: holderName,
      split: false,
      holderShare: 1.0,
      progressShare: 0.0,
      holderId,
      holderName,
      holderTime: holderPossession,
      progressId: '',
      progressName: '',
      progressTime: 0,
      victoryType: 'buzzer'
    };
  } else if (bestId) {
    // No current holder; best possession player wins.
    return {
      winnerId: bestId,
      winnerName: bestName,
      split: false,
      holderShare: 0.0,
      progressShare: 1.0,
      holderId: '',
      holderName: '',
      holderTime: 0,
      progressId: bestId,
      progressName: bestName,
      progressTime: bestPossession,
      victoryType: 'buzzer'
    };
  } else {
    // No holder, no eligible player with possession.
    // Deterministic fallback: first player by id.
    let fallbackId = null;
    let fallbackName = 'No one';
    const playerIds = Object.keys(players).sort();
    for (const pid of playerIds) {
      if (players[pid]) {
        fallbackId = pid;
        fallbackName = players[pid].username || `player-${pid.slice(0, 8)}`;
        break;
      }
    }
    return {
      winnerId: fallbackId,
      winnerName: fallbackName,
      split: false,
      holderShare: 0.0,
      progressShare: 0.0,
      fallback: true,
      holderId: '',
      holderName: '',
      holderTime: 0,
      progressId: '',
      progressName: '',
      progressTime: 0,
      victoryType: 'buzzer'
    };
  }
}

if (matchTimeLeft <= 0) {
  // If instant victory already finished the round, don't double-resolve.
  if (isBatchResetting) {
    return;
  }

  const result = resolveBuzzerWinner();

  // Surface what each player banked this round.
  const rewardSummary = Object.entries(playerRewards)
    .filter(([, r]) => r.accumulatedXP > 0 || r.accumulatedMON > 0)
    .map(([pid, r]) => `${players[pid]?.username || pid}: ${Math.floor(r.accumulatedXP)} XP, ${r.accumulatedMON.toFixed(4)} MON`)
    .join(' | ');
  console.log(`[Rewards] Round totals: ${rewardSummary || 'none'}`);

  if (result.winnerId) {
    const meta = { ...result };
    meta.winnerId = result.winnerId;
    meta.winnerName = result.winnerName;
    publishEvent('match_winner', `${result.winnerName} won the match`, result.winnerId, meta);
  } else {
    publishEvent('match_winner', 'No winner this match', '', {
      winnerId: null,
      winnerName: 'No one',
      victoryType: 'buzzer',
      split: false,
    });
  }
  resetRoundForNextBatch();
}
  } else if (!matchStartedThisRound) {
    matchTimeLeft = MATCH_DURATION_SECONDS;
    if (matchStartCountdown >= 0) {
      matchStartCountdown -= FIXED_DT;
      if (matchStartCountdown <= 0) {
        matchStartCountdown = -1;
        matchRunning = true;
        matchStartedThisRound = true;
        randomizeAllItemSpawns();
        // The chicken is re-spawned at match start, so nobody holds it. Clear the
        // holder flags: a player who grabbed the chicken during the countdown
        // would otherwise keep accruing possession without actually holding it.
        for (const pid of Object.keys(playerRewards)) {
          playerRewards[pid].isCurrentHolder = false;
          playerRewards[pid].possessionSinceMs = null;
        }
      }
    } else if (getPlayerCount() >= currentMinPlayersToStart) {
      matchStartCountdown = MATCH_START_COUNTDOWN_SECONDS;
    }
  }


  const now = Date.now();
  const currentPlayers = buildEncodedPlayersMap();
  const currentChicken = buildEncodedChicken();
  const currentLootbox = buildEncodedLootbox();
  const currentPowerUps = buildEncodedPowerUps();
  const currentMatch = buildEncodedMatch();

  for (const client of gameWss.clients) {
    if (client.readyState !== 1 || client.bufferedAmount >= MAX_CLIENT_BUFFERED_BYTES) {
      continue;
    }
    const recipientId = client.playerId;
    if (!recipientId) {
      continue;
    }
    const payload = buildRecipientPayload(recipientId, currentPlayers, currentChicken, currentLootbox, currentMatch, currentPowerUps, now);
    if (payload) {
      client.send(mpEncode(payload));
    }
  }
}, 1000 / BROADCAST_RATE);

initAnalyticsDb()
  .then(() => {
    updateMatchLimitsFromActiveMatch(null);
    setInterval(async () => {
      try {
        const allMatches = await getAllMatches();
        const matchForLimits = selectMatchForLimits(allMatches);
        updateMatchLimitsFromActiveMatch(matchForLimits);
      } catch (error) {
        console.error("[Match] Failed to refresh match limits:", error);
      }
    }, 15000);

    // Refresh user profile pictures from Privy every 6 hours
    // First run is forced to clean up stale timestamps from previous failed runs
    const SIX_HOURS_MS = 6 * 60 * 60 * 1000;
    refreshAllUserPfps(true).catch((err) => {
      console.error('[PfpRefresh] Initial refresh failed:', err.message);
    });
    setInterval(() => {
      refreshAllUserPfps().catch((err) => {
        console.error('[PfpRefresh] Scheduled refresh failed:', err.message);
      });
    }, SIX_HOURS_MS);

    server.listen(PORT, '0.0.0.0', () => {
      console.log(`✅ Server is live on port ${PORT}`);
    });
  })
  .catch((error) => {
    console.error('[Analytics] Failed to initialize analytics database', error);
    process.exit(1);
  });
