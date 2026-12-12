'use strict';
/*
 * AR Laser Tag — authoritative match server.
 * Node >= 18. Serves ./public over HTTPS (self-signed cert auto-generated on
 * first run) and runs the WebSocket match logic:
 *
 *   rooms -> teams -> color-beacon ID assignment -> validated hits -> respawns.
 *
 * Why a server at all: the phone in your hand decides what it *sees*, but the
 * server decides what happened. A shot only lands if:
 *   1. the shooter is alive and inside the cooldown window,
 *   2. the target ID exists in the match roster (so a bystander with no
 *      beacon has no ID to be hit *with*),
 *   3. teams mode says they are enemies,
 *   4. the target is alive.
 * Damage is then computed server-side with range falloff. This is what makes
 * "I shot a random person and they took damage" structurally impossible.
 *
 * Environment:
 *   PORT=8443      listen port
 *   HTTP=1         plain HTTP (desktop testing only; phone cameras need HTTPS)
 */

const https = require('https');
const http = require('http');
const fs = require('fs');
const path = require('path');
const os = require('os');
const { WebSocketServer } = require('ws');

const PORT = Number(process.env.PORT || 8443);
const USE_HTTP = process.env.HTTP === '1';
const PUBLIC_DIR = path.join(__dirname, 'public');

// ---- match tunables -------------------------------------------------------
const BASE_DMG = 34;            // damage at point blank
const MAX_RANGE = 80;           // meters; beyond this falloff is at floor
const DMG_FLOOR = 0.5;          // long shots still do 50% -> 17 dmg
const SHOT_COOLDOWN_MS = 380;   // min time between shots per player
const RESPAWN_MS = 3000;
const MATCH_MS = 5 * 60 * 1000;
const MAX_PLAYERS = 6;

// Beacon palette. Must match public/client.js PALETTE exactly (same order).
const PALETTE = [
  [255, 0, 0],     // 0 red
  [0, 220, 80],    // 1 green
  [30, 90, 255],   // 2 blue
  [0, 230, 230],   // 3 cyan
  [255, 0, 230],   // 4 magenta
  [240, 240, 0],   // 5 yellow
  [255, 130, 0],   // 6 orange
  [170, 0, 255],   // 7 violet
];
const ROOM_ALPHABET = 'ABCDEFGHJKMNPQRSTUVWXYZ23456789';

// ---- state ----------------------------------------------------------------
const rooms = new Map(); // code -> room
let nextPlayerId = 1;

// ---- helpers --------------------------------------------------------------
const now = () => Date.now();
const clamp = (v, lo, hi) => Math.min(hi, Math.max(lo, v));

function shuffle(a) {
  for (let i = a.length - 1; i > 0; i--) {
    const j = Math.floor(Math.random() * (i + 1));
    [a[i], a[j]] = [a[j], a[i]];
  }
  return a;
}

// All distinct-color triples, deduplicated by cyclic rotation, so the decoder
// can never confuse two players even if it starts reading mid-cycle.
function buildTriplePool() {
  const n = PALETTE.length;
  const seen = new Set();
  const pool = [];
  for (let a = 0; a < n; a++) {
    for (let b = 0; b < n; b++) {
      for (let c = 0; c < n; c++) {
        if (a === b || b === c || a === c) continue;
        const rots = [`${a},${b},${c}`, `${b},${c},${a}`, `${c},${a},${b}`];
        if (rots.some((r) => seen.has(r))) continue;
        rots.forEach((r) => seen.add(r));
        pool.push([a, b, c]);
      }
    }
  }
  return shuffle(pool);
}

function makeRoomCode() {
  let code;
  do {
    code = Array.from({ length: 4 }, () =>
      ROOM_ALPHABET[Math.floor(Math.random() * ROOM_ALPHABET.length)]
    ).join('');
  } while (rooms.has(code));
  return code;
}

function sanitizeName(name) {
  const s = String(name || '').replace(/[<>&"'`]/g, '').trim().slice(0, 12);
  return s || 'player';
}

function send(ws, obj) {
  if (ws && ws.readyState === 1) ws.send(JSON.stringify(obj));
}

function rosterPayload(room, youId) {
  return {
    t: 'state',
    you: youId,
    code: room.code,
    mode: room.mode,
    state: room.state,
    hostId: room.hostId,
    endsAt: room.endsAt,
    players: [...room.players.values()].map((p) => ({
      id: p.id,
      name: p.name,
      team: p.team,
      colors: p.colors,
      hp: p.hp,
      alive: p.alive,
      kills: p.kills,
      deaths: p.deaths,
      respawnAt: p.respawnAt || 0,
    })),
  };
}

function broadcastState(room) {
  for (const p of room.players.values()) send(p.ws, rosterPayload(room, p.id));
}

function broadcastFx(room, fx) {
  for (const p of room.players.values()) send(p.ws, { t: 'fx', ...fx });
}

// ---- rooms ----------------------------------------------------------------
function pickTriple(room) {
  for (const triple of room.pool) {
    const key = triple.join(',');
    if (!room.uses.has(key)) {
      room.uses.add(key);
      return triple;
    }
  }
  return [0, 1, 2]; // only reachable if >100 players somehow join
}

function createRoom(ctx, name, mode) {
  leave(ctx);
  const room = {
    code: makeRoomCode(),
    mode: mode === 'teams' ? 'teams' : 'ffa',
    state: 'lobby',
    hostId: null,
    players: new Map(),
    uses: new Set(),
    pool: buildTriplePool(),
    endsAt: 0,
    timer: null,
  };
  rooms.set(room.code, room);
  joinRoom(ctx, room, name);
}

function joinRoom(ctx, room, name) {
  const player = {
    id: nextPlayerId++,
    name: sanitizeName(name),
    team: room.mode === 'teams' ? room.players.size % 2 : 0,
    colors: pickTriple(room),
    hp: 100,
    alive: true,
    kills: 0,
    deaths: 0,
    respawnAt: 0,
    lastShot: 0,
    ws: ctx.ws,
    roomCode: room.code,
  };
  room.players.set(player.id, player);
  ctx.player = player;
  ctx.room = room;
  if (!room.hostId) room.hostId = player.id;

  if (room.state === 'match') {
    // late join: fresh spawn
    player.hp = 100;
    player.alive = true;
  }
  broadcastState(room);
  broadcastFx(room, { kind: 'join', id: player.id, name: player.name });
}

function clearRoom(room) {
  if (room.timer) clearInterval(room.timer);
  for (const p of room.players.values()) p.respawnAt = 0;
  rooms.delete(room.code);
}

function leave(ctx) {
  const room = ctx.room;
  const player = ctx.player;
  ctx.room = null;
  ctx.player = null;
  if (!room || !player) return;

  room.uses.delete(player.colors.join(','));
  room.players.delete(player.id);
  broadcastFx(room, { kind: 'leave', id: player.id, name: player.name });

  if (room.players.size === 0) {
    clearRoom(room);
    return;
  }
  if (room.hostId === player.id) room.hostId = room.players.values().next().value.id;
  broadcastState(room);
}

function startMatch(room, byId) {
  if (!room || room.hostId !== byId) return false;
  if (room.state === 'match') return false;
  if (room.players.size < 2 && room.mode !== 'ffa') return false;

  room.state = 'match';
  room.endsAt = now() + MATCH_MS;
  for (const p of room.players.values()) {
    p.hp = 100;
    p.alive = true;
    p.kills = 0;
    p.deaths = 0;
    p.respawnAt = 0;
    p.lastShot = 0;
  }
  if (room.timer) clearInterval(room.timer);
  room.timer = setInterval(() => {
    if (!rooms.has(room.code)) return;
    if (room.state !== 'match') return;
    if (now() >= room.endsAt) {
      room.state = 'ended';
      clearInterval(room.timer);
      room.timer = null;
      broadcastFx(room, { kind: 'end' });
      broadcastState(room);
      return;
    }
    broadcastState(room);
  }, 1000);
  broadcastFx(room, { kind: 'start' });
  broadcastState(room);
  return true;
}

function backToLobby(room, byId) {
  if (!room || room.hostId !== byId) return;
  if (room.timer) {
    clearInterval(room.timer);
    room.timer = null;
  }
  room.state = 'lobby';
  room.endsAt = 0;
  for (const p of room.players.values()) {
    p.hp = 100;
    p.alive = true;
    p.kills = 0;
    p.deaths = 0;
    p.respawnAt = 0;
  }
  broadcastState(room);
}

// ---- hit resolution -------------------------------------------------------
const REJECT = {
  'not-live': 'match is not running',
  dead: 'you are tagged out',
  cooldown: 'blaster cooling',
  'invalid-target': 'no beacon on that ID',
  self: 'that is your own beacon',
  'target-dead': 'target already tagged out',
  friendly: 'friendly — no damage',
};

function handleShoot(ctx, msg) {
  const room = ctx.room;
  const p = ctx.player;
  if (!room || !p) return;

  const reject = (code) => send(p.ws, { t: 'error', code, text: REJECT[code] || code });

  if (room.state !== 'match') return reject('not-live');
  if (!p.alive) return reject('dead');

  const t = now();
  if (t - p.lastShot < SHOT_COOLDOWN_MS) return reject('cooldown');
  p.lastShot = t;

  const target = room.players.get(Number(msg.target));
  if (!target) return reject('invalid-target'); // bystanders have no ID, period
  if (target.id === p.id) return reject('self');
  if (!target.alive) return reject('target-dead');
  if (room.mode === 'teams' && target.team === p.team) return reject('friendly');

  const range = clamp(Number(msg.range) || 15, 1, MAX_RANGE);
  const falloff = clamp(1 - range / MAX_RANGE, DMG_FLOOR, 1);
  const dmg = Math.max(1, Math.round(BASE_DMG * falloff));

  target.hp = Math.max(0, target.hp - dmg);

  send(p.ws, { t: 'shot-ok', target: target.id, dmg, hp: target.hp, range: Math.round(range) });

  if (target.hp <= 0) {
    target.alive = false;
    p.kills += 1;
    target.deaths += 1;
    target.respawnAt = t + RESPAWN_MS;
    broadcastFx(room, { kind: 'kill', by: p.id, byName: p.name, target: target.id, targetName: target.name });
    const roomCode = room.code;
    const targetId = target.id;
    setTimeout(() => {
      const r = rooms.get(roomCode);
      if (!r) return;
      const tp = r.players.get(targetId);
      if (!tp) return;
      tp.hp = 100;
      tp.alive = true;
      tp.respawnAt = 0;
      broadcastFx(r, { kind: 'respawn', id: tp.id });
      broadcastState(r);
    }, RESPAWN_MS);
  } else {
    broadcastFx(room, { kind: 'hit', by: p.id, target: target.id, dmg, hp: target.hp });
  }
  broadcastState(room);
}

// ---- websocket wiring -----------------------------------------------------
function handle(ctx, msg) {
  switch (msg.t) {
    case 'create': {
      createRoom(ctx, msg.name, msg.mode);
      break;
    }
    case 'join': {
      const code = String(msg.code || '').toUpperCase().replace(/[^A-Z0-9]/g, '').slice(0, 4);
      const room = rooms.get(code);
      if (!room) return send(ctx.ws, { t: 'error', code: 'no-room', text: 'no room with that code' });
      if (ctx.room) leave(ctx);
      if (room.players.size >= MAX_PLAYERS)
        return send(ctx.ws, { t: 'error', code: 'full', text: 'room is full (6 max)' });
      joinRoom(ctx, room, msg.name);
      break;
    }
    case 'start': {
      if (!startMatch(ctx.room, ctx.player?.id)) {
        send(ctx.ws, { t: 'error', code: 'no-host', text: 'only the host can start the match' });
      }
      break;
    }
    case 'lobby': {
      backToLobby(ctx.room, ctx.player?.id);
      break;
    }
    case 'shoot': {
      handleShoot(ctx, msg);
      break;
    }
    case 'leave': {
      leave(ctx);
      send(ctx.ws, { t: 'left' });
      break;
    }
    case 'ping': {
      send(ctx.ws, { t: 'pong', at: msg.at });
      break;
    }
    default:
      break;
  }
}

function serveStatic(req, res) {
  const url = new URL(req.url, 'https://placeholder');
  let p = decodeURIComponent(url.pathname);
  if (p === '/') p = '/index.html';
  const file = path.normalize(path.join(PUBLIC_DIR, p));
  if (!file.startsWith(PUBLIC_DIR)) {
    res.writeHead(403);
    return res.end('forbidden');
  }
  fs.readFile(file, (err, data) => {
    if (err) {
      res.writeHead(404);
      return res.end('not found');
    }
    const ext = path.extname(file).toLowerCase();
    const mime =
      {
        '.html': 'text/html; charset=utf-8',
        '.js': 'text/javascript; charset=utf-8',
        '.css': 'text/css; charset=utf-8',
        '.json': 'application/json',
        '.png': 'image/png',
        '.svg': 'image/svg+xml',
        '.ico': 'image/x-icon',
      }[ext] || 'application/octet-stream';
    res.writeHead(200, { 'Content-Type': mime, 'Cache-Control': 'no-store' });
    res.end(data);
  });
}

function loadCerts() {
  const certPath = path.join(__dirname, 'cert.pem');
  const keyPath = path.join(__dirname, 'key.pem');
  if (fs.existsSync(certPath) && fs.existsSync(keyPath)) {
    return { cert: fs.readFileSync(certPath), key: fs.readFileSync(keyPath) };
  }
  // Phone cameras require a secure context; a self-signed cert works after the
  // user taps through the warning. Generated once, reused afterwards.
  const selfsigned = require('selfsigned');
  const pems = selfsigned.generate([{ name: 'commonName', value: 'ar-laser-tag.local' }], {
    days: 365,
    keySize: 2048,
    algorithm: 'sha256',
  });
  fs.writeFileSync(certPath, pems.cert);
  fs.writeFileSync(keyPath, pems.private);
  return { cert: pems.cert, key: pems.private };
}

function lanAddresses() {
  const out = [];
  for (const [name, addrs] of Object.entries(os.networkInterfaces())) {
    for (const a of addrs || []) {
      if (a.family === 'IPv4' && !a.internal) out.push({ name, address: a.address });
    }
  }
  return out;
}

// ---- boot ------------------------------------------------------------------
function main() {
  let server;
  if (USE_HTTP) {
    server = http.createServer(serveStatic);
    console.log('[ar-laser-tag] WARNING: HTTP mode — phone browsers will block camera access.');
  } else {
    server = https.createServer(loadCerts(), serveStatic);
  }
  const wss = new WebSocketServer({ server, maxPayload: 2048 });

  wss.on('connection', (ws) => {
    ws.isAlive = true;
    const ctx = { ws, player: null, room: null };

    ws.on('pong', () => {
      ws.isAlive = true;
    });

    ws.on('message', (raw) => {
      let msg;
      try {
        msg = JSON.parse(raw.toString());
      } catch {
        return;
      }
      if (!msg || typeof msg.t !== 'string') return;
      try {
        handle(ctx, msg);
      } catch (err) {
        console.error('[handler]', err && err.message);
      }
    });

    ws.on('close', () => leave(ctx));
    ws.on('error', () => leave(ctx));
  });

  const heartbeat = setInterval(() => {
    for (const ws of wss.clients) {
      if (ws.isAlive === false) {
        ws.terminate();
        continue;
      }
      ws.isAlive = false;
      ws.ping();
    }
  }, 30000);
  wss.on('close', () => clearInterval(heartbeat));

  const proto = USE_HTTP ? 'http' : 'https';
  server.listen(PORT, () => {
    console.log(`[ar-laser-tag] listening on ${proto}://localhost:${PORT}`);
    for (const { name, address } of lanAddresses()) {
      console.log(`[ar-laser-tag]   phones on ${name}: ${proto}://${address}:${PORT}`);
    }
    console.log('[ar-laser-tag] open the LAN URL on each phone, accept the cert warning, then join.');
  });
}

if (require.main === module) main();

module.exports = { rooms, PALETTE };
