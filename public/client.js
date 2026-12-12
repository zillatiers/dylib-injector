'use strict';
/*
 * AR Laser Tag — client.
 *
 * Aiming model: the phone camera IS the sight. The reticle is screen center,
 * you turn your body. No gyro math needed.
 *
 * Identity model: every player's screen shows a flashing 3-color border
 * (their beacon). The client samples the camera at ~12 Hz, quantizes saturated
 * pixels against the beacon palette, compresses the color history into runs,
 * and matches a run triple against the room roster (all cyclic rotations).
 * A shot is only sent with a freshly decoded player ID — so a person who is
 * not playing has no beacon and cannot be hit. This is the fix for
 * "shoots at a random guy and he takes damage".
 *
 * Range model: apparent beacon area -> distance estimate -> server falloff.
 * Damage is computed server-side; the client estimate only feeds range.
 *
 * PALETTE must match server.js exactly.
 */

const PALETTE = [
  [255, 0, 0],   // 0 red
  [0, 220, 80],  // 1 green
  [30, 90, 255], // 2 blue
  [0, 230, 230], // 3 cyan
  [255, 0, 230], // 4 magenta
  [240, 240, 0], // 5 yellow
  [255, 130, 0], // 6 orange
  [170, 0, 255], // 7 violet
];
const PALETTE_HUES = PALETTE.map(([r, g, b]) => hueOf(r, g, b));

const PALETTE_CSS = PALETTE.map(([r, g, b]) => `rgb(${r},${g},${b})`);

// ---- tunables -------------------------------------------------------------
const SAMPLE_W = 160;
const SAMPLE_H = 90;
const CELL_PX = 10;               // 16 x 9 cells
const CELLS_X = SAMPLE_W / CELL_PX;
const CELLS_Y = SAMPLE_H / CELL_PX;
const SAMPLE_INTERVAL_MS = 80;    // ~12 Hz sample -> 4 samples per 300ms color step
const MIN_CELL_PIXELS = 10;       // saturated pixels needed before a cell counts
const LOCK_MAX_AGE_MS = 1000;     // decoded ID is good for one second
const COOLDOWN_MS = 380;          // mirrors server
const RANGE_K = 1.0;              // calibration: meters = RANGE_K / sqrt(areaFrac)
const ZOOM_STEPS = [1, 1.5, 2, 3, 4];

const $ = (sel) => document.querySelector(sel);

const el = {
  home: $('#home'),
  lobby: $('#lobby'),
  match: $('#match'),
  name: $('#name'),
  code: $('#code'),
  lobbyCode: $('#lobby-code'),
  lobbyMode: $('#lobby-mode'),
  lobbyPlayers: $('#lobby-players'),
  btnStart: $('#btn-start'),
  homeHint: $('#home-hint'),
  video: $('#video'),
  view: $('#view'),
  hud: $('#hud'),
  timer: $('#timer'),
  matchCode: $('#match-code'),
  hpbar: $('#hpbar'),
  hplabel: $('#hplabel'),
  feed: $('#feed'),
  toast: $('#toast'),
  respawn: $('#respawn'),
  respawnSub: $('#respawn-sub'),
  over: $('#over'),
  ranking: $('#ranking'),
  camfail: $('#camfail'),
  fire: $('#fire'),
  beacon: $('#beacon'),
  zoomval: $('#zoomval'),
  zoomIn: $('#zoom-in'),
  zoomOut: $('#zoom-out'),
};

const viewCtx = el.view.getContext('2d', { alpha: false });
const hudCtx = el.hud.getContext('2d');

// offscreen sampler
const sampler = document.createElement('canvas');
sampler.width = SAMPLE_W;
sampler.height = SAMPLE_H;
const samplerCtx = sampler.getContext('2d', { willReadFrequently: true });

let ws = null;
let connected = false;
let room = null;          // last server state payload
let stream = null;
let videoReady = false;
let zoom = 1;
let zoomIndex = 0;
let lastShotAt = 0;
let history = [];         // beacon color samples
let lock = null;          // { id, t, cx, cy, area, friendly }
let presentMode = false;
let lastSampleAt = 0;
let lastEndedHandled = false;

const fxQueue = [];       // tracers, hitmarkers, damage numbers
let toastTimer = 0;

// ===========================================================================
// networking
// ===========================================================================
function connect() {
  const proto = location.protocol === 'https:' ? 'wss' : 'ws';
  ws = new WebSocket(`${proto}://${location.host}`);
  ws.onopen = () => {
    connected = true;
    el.homeHint.textContent = 'connected. create or join a room.';
  };
  ws.onclose = () => {
    connected = false;
    if (room) toast('connection lost — reload to rejoin');
  };
  ws.onerror = () => {};
  ws.onmessage = (ev) => {
    let m;
    try {
      m = JSON.parse(ev.data);
    } catch {
      return;
    }
    onMessage(m);
  };
}

function send(obj) {
  if (ws && ws.readyState === 1) ws.send(JSON.stringify(obj));
}

function onMessage(m) {
  switch (m.t) {
    case 'state':
      room = m;
      if (m.state !== 'ended') lastEndedHandled = false;
      render();
      break;
    case 'fx':
      onFx(m);
      break;
    case 'shot-ok':
      onShotOk(m);
      break;
    case 'error':
      toast(m.text || m.code || 'rejected');
      break;
    case 'left':
      leaveLocal();
      break;
    default:
      break;
  }
}

// ===========================================================================
// players / room derived state
// ===========================================================================
function me() {
  return room ? room.players.find((p) => p.id === room.you) : null;
}

function inMatch() {
  return room && (room.state === 'match' || room.state === 'ended');
}

function playerById(id) {
  return room ? room.players.find((p) => p.id === id) : null;
}

// ===========================================================================
// screens
// ===========================================================================
function show(screen) {
  el.home.hidden = screen !== 'home';
  el.lobby.hidden = screen !== 'lobby';
  el.match.hidden = screen !== 'match';
}

function render() {
  if (!room) {
    show('home');
    return;
  }
  if (room.state === 'lobby') {
    show('lobby');
    renderLobby();
    return;
  }
  show('match');
  el.matchCode.textContent = room.code;
  if (room.state === 'match') startCamera();

  const m = me();
  if (m) {
    const hp = Math.max(0, Math.min(100, m.hp));
    el.hpbar.style.width = `${hp}%`;
    el.hpbar.style.background = hp > 60 ? '#29e0a0' : hp > 30 ? '#ffb020' : '#ff3b4d';
    el.hplabel.textContent = String(hp);
    el.respawn.hidden = m.alive;
    if (!m.alive) el.beacon.classList.add('on');
  }

  if (room.state === 'ended' && !lastEndedHandled) {
    lastEndedHandled = true;
    showResults();
  }
  if (room.state !== 'ended') {
    el.over.hidden = true;
  }
}

function renderLobby() {
  el.lobbyCode.textContent = room.code;
  el.lobbyMode.textContent = room.mode === 'teams' ? 'Teams 3v3' : 'Free-for-all';
  const m = me();
  el.btnStart.hidden = !(m && m.id === room.hostId);

  el.lobbyPlayers.innerHTML = '';
  for (const p of room.players) {
    const li = document.createElement('li');
    const dot = document.createElement('div');
    dot.className = 'dot';
    dot.style.background = p.team === 0 ? '#29e0a0' : '#ff8a3d';
    const nm = document.createElement('span');
    nm.className = 'pname';
    nm.textContent = p.name;
    li.append(dot, nm);
    if (p.id === room.you) {
      const you = document.createElement('span');
      you.className = 'you';
      you.textContent = 'YOU';
      li.append(you);
    }
    if (p.id === room.hostId) {
      const host = document.createElement('span');
      host.className = 'you';
      host.textContent = 'HOST';
      li.append(host);
    }
    const sw = document.createElement('div');
    sw.className = 'swatches';
    for (const c of p.colors) {
      const i = document.createElement('i');
      i.style.background = PALETTE_CSS[c];
      sw.append(i);
    }
    li.append(sw);
    el.lobbyPlayers.append(li);
  }
}

function showResults() {
  const ranked = [...room.players].sort(
    (a, b) => b.kills - a.kills || a.deaths - b.deaths || a.name.localeCompare(b.name)
  );
  el.ranking.innerHTML = '';
  for (const p of ranked) {
    const li = document.createElement('li');
    li.textContent = `${p.name} — ${p.kills} tagged, ${p.deaths} down`;
    el.ranking.append(li);
  }
  el.over.hidden = false;
  const self = me();
  $('#btn-lobby').hidden = !(self && self.id === room.hostId);
  stopCamera();
}

function leaveLocal() {
  room = null;
  lock = null;
  history = [];
  stopCamera();
  show('home');
}

// ===========================================================================
// camera
// ===========================================================================
async function startCamera() {
  if (stream || !navigator.mediaDevices?.getUserMedia) {
    if (!stream) el.camfail.hidden = false;
    return;
  }
  try {
    stream = await navigator.mediaDevices.getUserMedia({
      audio: false,
      video: {
        facingMode: { ideal: 'environment' },
        width: { ideal: 1920 },
        height: { ideal: 1080 },
      },
    });
    el.video.srcObject = stream;
    await el.video.play();
    el.camfail.hidden = true;
  } catch (err) {
    el.camfail.hidden = false;
    console.error('camera:', err);
  }
}

function stopCamera() {
  if (stream) {
    for (const track of stream.getTracks()) track.stop();
    stream = null;
  }
  videoReady = false;
}

el.video.addEventListener('loadeddata', () => {
  videoReady = true;
  resizeCanvases();
});

function resizeCanvases() {
  const dpr = Math.min(window.devicePixelRatio || 1, 2);
  const w = Math.floor(window.innerWidth * dpr);
  const h = Math.floor(window.innerHeight * dpr);
  for (const c of [el.view, el.hud]) {
    if (c.width !== w || c.height !== h) {
      c.width = w;
      c.height = h;
    }
  }
}

window.addEventListener('resize', resizeCanvases);

// ===========================================================================
// rendering loop
// ===========================================================================
function loop(ts) {
  requestAnimationFrame(loop);
  if (!inMatch() || el.video.readyState < 2 || !el.video.videoWidth) return;

  drawView();
  if (ts - lastSampleAt >= SAMPLE_INTERVAL_MS) {
    lastSampleAt = ts;
    sampleFrame(ts);
  }
  drawHud(ts);
}

function drawView() {
  const vw = el.video.videoWidth;
  const vh = el.video.videoHeight;
  if (!vw || !vh) return;

  const sw = vw / zoom;
  const sh = vh / zoom;
  const sx = (vw - sw) / 2;
  const sy = (vh - sh) / 2;

  viewCtx.drawImage(el.video, sx, sy, sw, sh, 0, 0, el.view.width, el.view.height);
}

// ===========================================================================
// beacon detection
// ===========================================================================
function hueOf(r, g, b) {
  const max = Math.max(r, g, b);
  const min = Math.min(r, g, b);
  if (max === min) return 0;
  const d = max - min;
  let h;
  if (max === r) h = ((g - b) / d) % 6;
  else if (max === g) h = (b - r) / d + 2;
  else h = (r - g) / d + 4;
  h *= 60;
  if (h < 0) h += 360;
  return h;
}

function nearestPaletteIndex(hue) {
  let best = 0;
  let bestD = 999;
  for (let i = 0; i < PALETTE_HUES.length; i++) {
    let d = Math.abs(hue - PALETTE_HUES[i]);
    if (d > 180) d = 360 - d;
    if (d < bestD) {
      bestD = d;
      best = i;
    }
  }
  return bestD <= 34 ? best : -1; // a color that is not beacon-like is ignored
}

function sampleFrame(ts) {
  samplerCtx.drawImage(el.view, 0, 0, SAMPLE_W, SAMPLE_H);
  let img;
  try {
    img = samplerCtx.getImageData(0, 0, SAMPLE_W, SAMPLE_H);
  } catch {
    return;
  }
  const data = img.data;

  // per-cell palette histogram
  const counts = new Uint16Array(CELLS_X * CELLS_Y * PALETTE.length);
  const sums = new Float32Array(CELLS_X * CELLS_Y * 2); // centroid x,y sums
  const totals = new Uint16Array(CELLS_X * CELLS_Y);

  for (let y = 0; y < SAMPLE_H; y++) {
    for (let x = 0; x < SAMPLE_W; x++) {
      const i = (y * SAMPLE_W + x) * 4;
      const r = data[i];
      const g = data[i + 1];
      const b = data[i + 2];
      const max = Math.max(r, g, b);
      const min = Math.min(r, g, b);
      if (max < 110) continue;
      const sat = max === 0 ? 0 : (max - min) / max;
      if (sat < 0.55) continue;
      const pi = nearestPaletteIndex(hueOf(r, g, b));
      if (pi < 0) continue;
      const cx = (x / CELL_PX) | 0;
      const cy = (y / CELL_PX) | 0;
      const cell = cy * CELLS_X + cx;
      counts[cell * PALETTE.length + pi] += 1;
      sums[cell * 2] += x;
      sums[cell * 2 + 1] += y;
      totals[cell] += 1;
    }
  }

  // dominant palette color per cell, then pick the strongest cell nearest center
  let chosen = -1;
  let chosenScore = 0;
  let chosenDist = Infinity;
  const cellPal = new Int8Array(CELLS_X * CELLS_Y).fill(-1);
  const cellScore = new Uint16Array(CELLS_X * CELLS_Y);

  for (let cell = 0; cell < CELLS_X * CELLS_Y; cell++) {
    let bestPi = -1;
    let bestCount = 0;
    for (let pi = 0; pi < PALETTE.length; pi++) {
      const c = counts[cell * PALETTE.length + pi];
      if (c > bestCount) {
        bestCount = c;
        bestPi = pi;
      }
    }
    if (bestCount < MIN_CELL_PIXELS) continue;
    cellPal[cell] = bestPi;
    cellScore[cell] = bestCount;
    const cx = (cell % CELLS_X) + 0.5;
    const cy = ((cell / CELLS_X) | 0) + 0.5;
    const dist = Math.hypot(cx - CELLS_X / 2, cy - CELLS_Y / 2);
    if (bestCount > chosenScore * 1.6 || (bestCount >= chosenScore && dist < chosenDist)) {
      chosen = cell;
      chosenScore = bestCount;
      chosenDist = dist;
    }
  }

  if (chosen < 0) {
    // no beacon in view; a long gap breaks the color sequence
    if (history.length && ts - history[history.length - 1].t > 400) history = [];
    return;
  }

  const pal = cellPal[chosen];
  const total = totals[chosen];
  const sample = {
    t: ts,
    pal,
    cx: sums[chosen * 2] / total / SAMPLE_W,
    cy: sums[chosen * 2 + 1] / total / SAMPLE_H,
    area: blobCells(cellScore, chosen, 4),
  };

  if (history.length && ts - history[history.length - 1].t > 400) history = [];
  history.push(sample);
  if (history.length > 40) history.shift();

  tryDecode(ts);
}

function blobCells(cellScore, startCell, minCount) {
  const seen = new Set([startCell]);
  const queue = [startCell];
  let size = 0;
  while (queue.length) {
    const cell = queue.pop();
    if (cellScore[cell] < minCount) continue;
    size += 1;
    const x = cell % CELLS_X;
    const y = (cell / CELLS_X) | 0;
    for (const [dx, dy] of [[1, 0], [-1, 0], [0, 1], [0, -1]]) {
      const nx = x + dx;
      const ny = y + dy;
      if (nx < 0 || ny < 0 || nx >= CELLS_X || ny >= CELLS_Y) continue;
      const n = ny * CELLS_X + nx;
      if (!seen.has(n)) {
        seen.add(n);
        queue.push(n);
      }
    }
  }
  return size;
}

function compressRuns(samples) {
  const runs = [];
  for (const s of samples) {
    const last = runs[runs.length - 1];
    if (!last || last.pal !== s.pal) {
      runs.push({ pal: s.pal, t0: s.t, t1: s.t, cx: s.cx, cy: s.cy, area: s.area, n: 1 });
    } else {
      last.t1 = s.t;
      last.cx = (last.cx * last.n + s.cx) / (last.n + 1);
      last.cy = (last.cy * last.n + s.cy) / (last.n + 1);
      last.area = Math.max(last.area, s.area);
      last.n += 1;
    }
  }
  return runs;
}

function tryDecode(ts) {
  if (!room) return;
  const runs = compressRuns(history);
  if (runs.length < 3) return;

  const last3 = runs.slice(-3);
  if (ts - last3[2].t1 > 500) return;
  if (last3[2].t1 - last3[0].t0 > 1600) return;
  if (last3[0].pal === last3[1].pal || last3[1].pal === last3[2].pal) return;

  const self = me();
  for (const p of room.players) {
    if (self && p.id === self.id) continue;
    const code = p.colors;
    for (let rot = 0; rot < 3; rot++) {
      if (
        last3[0].pal === code[rot % 3] &&
        last3[1].pal === code[(rot + 1) % 3] &&
        last3[2].pal === code[(rot + 2) % 3]
      ) {
        lock = {
          id: p.id,
          name: p.name,
          t: last3[2].t1,
          cx: last3[2].cx,
          cy: last3[2].cy,
          area: last3[2].area,
          friendly: !!(room.mode === 'teams' && self && p.team === self.team),
        };
        return;
      }
    }
  }
}

// ===========================================================================
// firing
// ===========================================================================
function currentLock() {
  if (!lock) return null;
  if (performance.now() - lock.t > LOCK_MAX_AGE_MS) return null;
  return lock;
}

function fire() {
  if (!inMatch() || room.state !== 'match') return;
  const self = me();
  if (!self || !self.alive) return;

  const t = performance.now();
  if (t - lastShotAt < COOLDOWN_MS) return;
  lastShotAt = t;
  el.fire.classList.add('cool');
  setTimeout(() => el.fire.classList.remove('cool'), COOLDOWN_MS);

  audioBlip(220, 0.05, 'square', 0.05);

  const lk = currentLock();
  if (!lk) {
    toast('no beacon — center a player');
    return;
  }
  const tol = 0.17 / zoom + 0.03;
  const off = Math.hypot(lk.cx - 0.5, lk.cy - 0.5);
  if (off > tol) {
    toast('beacon off-center — aim');
    return;
  }
  if (lk.friendly) {
    toast(`${lk.name} is on your team`);
    return;
  }

  const areaFrac = Math.sqrt((lk.area + 0.5) / (CELLS_X * CELLS_Y));
  const range = Math.min(80, Math.max(1, RANGE_K / Math.max(areaFrac, 0.02)));

  fxQueue.push({
    kind: 'tracer',
    t0: t,
    x1: lk.cx * el.hud.width,
    y1: lk.cy * el.hud.height,
  });
  send({ t: 'shoot', target: lk.id, range });
}

function onShotOk(m) {
  const t = performance.now();
  fxQueue.push({ kind: 'hit', t0: t, dmg: m.dmg });
  const p = playerById(m.target);
  feed(`YOU → ${p ? p.name : m.target}`, 'tag');
  audioBlip(880, 0.06, 'triangle', 0.06);
  vibrate(30);
}

// ===========================================================================
// fx
// ===========================================================================
function onFx(m) {
  const self = me();
  if (!self) return;
  if (m.kind === 'hit') {
    if (m.target === self.id) {
      toast('hit!');
      vibrate([50, 40, 50]);
      audioBlip(140, 0.08, 'sawtooth', 0.06);
      if (room && room.state === 'match' && self.alive) {
        // server will push fresh HP in the state message that follows
      }
    }
    if (m.by === self.id) audioBlip(660, 0.05, 'triangle', 0.04);
  } else if (m.kind === 'kill') {
    const target = playerById(m.target);
    feed(`${m.byName} tagged ${m.targetName || (target && target.name) || 'player'}`, 'out');
    if (m.target === self.id) {
      toast('TAGGED — respawning');
      vibrate([120, 60, 120, 60, 200]);
    }
    if (m.by === self.id) {
      audioBlip(1000, 0.1, 'square', 0.05);
    }
  } else if (m.kind === 'respawn') {
    if (m.id === self.id) {
      presentMode = false;
      toast('back in');
    }
  } else if (m.kind === 'end') {
    audioBlip(520, 0.12, 'triangle', 0.06);
  }
}

function feed(text, cls) {
  const div = document.createElement('div');
  div.textContent = text;
  if (cls) div.className = cls;
  el.feed.append(div);
  while (el.feed.children.length > 4) el.feed.firstChild.remove();
  setTimeout(() => div.remove(), 5000);
}

function toast(text) {
  el.toast.textContent = text;
  el.toast.classList.add('on');
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => el.toast.classList.remove('on'), 1400);
}

function vibrate(pattern) {
  if (navigator.vibrate) navigator.vibrate(pattern);
}

let audioCtx = null;
function audioBlip(freq, dur, type, gain) {
  try {
    if (!audioCtx) audioCtx = new (window.AudioContext || window.webkitAudioContext)();
    const o = audioCtx.createOscillator();
    const g = audioCtx.createGain();
    o.type = type;
    o.frequency.value = freq;
    g.gain.value = gain;
    g.gain.exponentialRampToValueAtTime(0.0001, audioCtx.currentTime + dur);
    o.connect(g).connect(audioCtx.destination);
    o.start();
    o.stop(audioCtx.currentTime + dur);
  } catch {
    /* audio is optional */
  }
}

// ===========================================================================
// HUD
// ===========================================================================
function drawHud(ts) {
  const W = el.hud.width;
  const H = el.hud.height;
  hudCtx.clearRect(0, 0, W, H);

  const self = me();
  if (!self) return;

  const wasAlive = self.alive;
  const showBeaconFull = presentMode || !wasAlive;

  const cyc = Math.floor(Date.now() / 300) % 3;
  const col = PALETTE_CSS[self.colors[cyc]];

  if (showBeaconFull) {
    hudCtx.fillStyle = col;
    hudCtx.fillRect(0, 0, W, H);
    // dark plate so the wearer can still read info
    hudCtx.fillStyle = 'rgba(0,0,0,0.45)';
    const pw = W * 0.46;
    const ph = H * 0.1;
    hudCtx.fillRect((W - pw) / 2, H * 0.45, pw, ph);
    hudCtx.fillStyle = '#fff';
    hudCtx.textAlign = 'center';
    hudCtx.font = `${Math.round(W * 0.035)}px system-ui, sans-serif`;
    hudCtx.fillText(presentMode ? 'BEACON UP — TAP BEACON TO AIM' : 'RESPAWNING', W / 2, H * 0.45 + ph * 0.65);
    return;
  }

  // beacon border
  const band = Math.min(W, H) * 0.055;
  hudCtx.strokeStyle = col;
  hudCtx.lineWidth = band;
  hudCtx.strokeRect(band / 2, band / 2, W - band, H - band);

  // crosshair
  const cx = W / 2;
  const cy = H / 2;
  const r = Math.max(18, W * 0.02);
  hudCtx.strokeStyle = 'rgba(255,255,255,0.85)';
  hudCtx.lineWidth = Math.max(2, W * 0.003);
  hudCtx.beginPath();
  hudCtx.arc(cx, cy, r, 0, Math.PI * 2);
  hudCtx.stroke();
  hudCtx.beginPath();
  hudCtx.moveTo(cx - r * 1.8, cy);
  hudCtx.lineTo(cx - r * 0.4, cy);
  hudCtx.moveTo(cx + r * 0.4, cy);
  hudCtx.lineTo(cx + r * 1.8, cy);
  hudCtx.moveTo(cx, cy - r * 1.8);
  hudCtx.lineTo(cx, cy - r * 0.4);
  hudCtx.moveTo(cx, cy + r * 0.4);
  hudCtx.lineTo(cx, cy + r * 1.8);
  hudCtx.stroke();

  // target lock brackets
  const lk = currentLock();
  if (lk) {
    const bx = lk.cx * W;
    const by = lk.cy * H;
    const s = Math.max(30, Math.sqrt((lk.area + 1) / (CELLS_X * CELLS_Y)) * W * 1.4);
    hudCtx.strokeStyle = lk.friendly ? 'rgba(255,176,32,0.95)' : 'rgba(41,224,160,0.95)';
    hudCtx.lineWidth = Math.max(2, W * 0.004);
    const half = s / 2;
    const arm = s * 0.25;
    for (const [sx, sy] of [[-1, -1], [1, -1], [-1, 1], [1, 1]]) {
      hudCtx.beginPath();
      hudCtx.moveTo(bx + sx * half, by + sy * half - sy * arm);
      hudCtx.lineTo(bx + sx * half, by + sy * half);
      hudCtx.lineTo(bx + sx * half - sx * arm, by + sy * half);
      hudCtx.stroke();
    }
    hudCtx.fillStyle = lk.friendly ? 'rgba(255,176,32,0.95)' : 'rgba(41,224,160,0.95)';
    hudCtx.font = `${Math.round(W * 0.032)}px system-ui, sans-serif`;
    hudCtx.textAlign = 'center';
    hudCtx.fillText(lk.friendly ? `${lk.name} · FRIENDLY` : lk.name, bx, by - half - W * 0.015);
  }

  // tracers + hitmarks
  for (let i = fxQueue.length - 1; i >= 0; i--) {
    const fx = fxQueue[i];
    const age = ts - fx.t0;
    if (fx.kind === 'tracer') {
      if (age > 120) {
        fxQueue.splice(i, 1);
        continue;
      }
      const k = 1 - age / 120;
      hudCtx.strokeStyle = `rgba(41,224,160,${0.85 * k})`;
      hudCtx.lineWidth = Math.max(3, W * 0.006);
      hudCtx.beginPath();
      hudCtx.moveTo(W * 0.82, H * 0.94);
      hudCtx.lineTo(fx.x1, fx.y1);
      hudCtx.stroke();
    } else if (fx.kind === 'hit') {
      if (age > 220) {
        fxQueue.splice(i, 1);
        continue;
      }
      const k = 1 - age / 220;
      hudCtx.strokeStyle = `rgba(255,59,77,${k})`;
      hudCtx.lineWidth = Math.max(3, W * 0.005);
      const s = W * 0.035;
      for (const a of [Math.PI / 4, -Math.PI / 4]) {
        hudCtx.beginPath();
        hudCtx.moveTo(cx + Math.cos(a) * s * 0.4, cy + Math.sin(a) * s * 0.4);
        hudCtx.lineTo(cx + Math.cos(a) * s, cy + Math.sin(a) * s);
        hudCtx.moveTo(cx - Math.cos(a) * s * 0.4, cy - Math.sin(a) * s * 0.4);
        hudCtx.lineTo(cx - Math.cos(a) * s, cy - Math.sin(a) * s);
        hudCtx.stroke();
      }
      hudCtx.fillStyle = `rgba(255,255,255,${k})`;
      hudCtx.font = `bold ${Math.round(W * 0.045)}px system-ui, sans-serif`;
      hudCtx.textAlign = 'center';
      hudCtx.fillText(`-${fx.dmg}`, cx, cy - W * 0.06);
    }
  }

  // timer / respawn
  const m = me();
  if (m && !m.alive && m.respawnAt) {
    const left = Math.max(0, m.respawnAt - Date.now());
    el.respawnSub.textContent = `respawning in ${(left / 1000).toFixed(1)}s`;
  }
  if (room.endsAt) {
    const left = Math.max(0, room.endsAt - Date.now());
    const mm = Math.floor(left / 60000);
    const ss = Math.floor((left % 60000) / 1000);
    el.timer.textContent = `${mm}:${String(ss).padStart(2, '0')}`;
  }
}

// ===========================================================================
// ui wiring
// ===========================================================================
function localName() {
  return el.name.value.trim() || localStorage.getItem('arlt.name') || 'operator';
}

el.name.value = localStorage.getItem('arlt.name') || '';
el.name.addEventListener('change', () => localStorage.setItem('arlt.name', localName()));

$('#btn-create-ffa').addEventListener('click', () => {
  localStorage.setItem('arlt.name', localName());
  send({ t: 'create', name: localName(), mode: 'ffa' });
});
$('#btn-create-teams').addEventListener('click', () => {
  localStorage.setItem('arlt.name', localName());
  send({ t: 'create', name: localName(), mode: 'teams' });
});
$('#btn-join').addEventListener('click', () => {
  localStorage.setItem('arlt.name', localName());
  const code = el.code.value.trim().toUpperCase();
  if (code.length !== 4) return toast('enter the 4-letter code');
  send({ t: 'join', name: localName(), code });
});

el.btnStart.addEventListener('click', () => {
  send({ t: 'start' });
  try {
    document.documentElement.requestFullscreen?.().catch(() => {});
  } catch {
    /* optional */
  }
});
$('#btn-leave').addEventListener('click', () => {
  send({ t: 'leave' });
  leaveLocal();
});
$('#btn-quit').addEventListener('click', () => {
  send({ t: 'leave' });
  leaveLocal();
});
$('#btn-lobby').addEventListener('click', () => {
  send({ t: 'lobby' });
});

el.fire.addEventListener('pointerdown', (e) => {
  e.preventDefault();
  fire();
});

el.beacon.addEventListener('click', () => {
  presentMode = !presentMode;
  el.beacon.classList.toggle('on', presentMode);
});

function setZoom(index) {
  zoomIndex = Math.max(0, Math.min(ZOOM_STEPS.length - 1, index));
  zoom = ZOOM_STEPS[zoomIndex];
  el.zoomval.textContent = `${zoom}x`;
}
el.zoomIn.addEventListener('click', () => setZoom(zoomIndex + 1));
el.zoomOut.addEventListener('click', () => setZoom(zoomIndex - 1));

window.addEventListener('wheel', (e) => {
  if (!inMatch()) return;
  setZoom(zoomIndex + (e.deltaY < 0 ? 1 : -1));
});

window.addEventListener('keydown', (e) => {
  if (!inMatch()) return;
  if (e.code === 'Space') {
    e.preventDefault();
    fire();
  } else if (e.key === '+' || e.key === '=') setZoom(zoomIndex + 1);
  else if (e.key === '-') setZoom(zoomIndex - 1);
  else if (e.key.toLowerCase() === 'b') el.beacon.click();
});

document.addEventListener('visibilitychange', () => {
  if (document.hidden) history = [];
});

// ===========================================================================
// boot
// ===========================================================================
connect();
resizeCanvases();
requestAnimationFrame(loop);
setInterval(resizeCanvases, 2000);
