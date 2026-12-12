'use strict';
/*
 * Server smoke test: words-only clients, no camera.
 * Verifies the parts that matter for the three reported bugs:
 *   1. damage registers and matches the falloff formula,
 *   2. cooldown is enforced,
 *   3. unknown / bystander IDs are structurally invalid targets,
 *   4. friendly fire in teams mode is rejected,
 *   5. self-shots are rejected.
 *
 * Run: node test/smoke.js   (server must be running on :8443)
 */

const WebSocket = require('ws');

const URL = process.env.URL || 'wss://localhost:8443';
const results = [];

function connect() {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(URL, { rejectUnauthorized: false });
    const inbox = [];
    ws.inbox = inbox;
    ws.on('message', (raw) => inbox.push(JSON.parse(raw.toString())));
    ws.on('open', () => resolve(ws));
    ws.on('error', reject);
  });
}

// Wait for the first message matching pred. Scans messages that already arrived.
function waitFor(ws, pred, timeout = 3000) {
  return new Promise((resolve, reject) => {
    const deadline = Date.now() + timeout;
    const tick = () => {
      const idx = ws.inbox.findIndex(pred);
      if (idx !== -1) {
        const [m] = ws.inbox.splice(idx, 1);
        return resolve(m);
      }
      if (Date.now() > deadline) return reject(new Error('timeout waiting for message'));
      setTimeout(tick, 15);
    };
    tick();
  });
}

async function waitState(ws, pred) {
  return waitFor(ws, (m) => m.t === 'state' && (!pred || pred(m)));
}

function record(name, ok, detail = '') {
  results.push({ name, ok, detail });
  console.log(`${ok ? 'PASS' : 'FAIL'}  ${name}${detail ? '  (' + detail + ')' : ''}`);
}

async function main() {
  // --- room A: free-for-all ------------------------------------------------
  const a = await connect();
  a.send(JSON.stringify({ t: 'create', name: 'alice', mode: 'ffa' }));
  const s1 = await waitState(a, (m) => m.players.length === 1);
  record('create room', /^[A-Z0-9]{4}$/.test(s1.code), `code ${s1.code}`);
  record('beacon triple assigned', Array.isArray(s1.players[0].colors) && s1.players[0].colors.length === 3);

  const b = await connect();
  b.send(JSON.stringify({ t: 'join', name: 'bob', code: s1.code }));
  const s2 = await waitState(b, (m) => m.players.length === 2);
  const alice = s2.players.find((p) => p.name === 'alice');
  const bob = s2.players.find((p) => p.name === 'bob');
  record('join room', !!bob);
  record('distinct beacon codes', alice.colors.join() !== bob.colors.join(),
    `${alice.colors.join('-')} vs ${bob.colors.join('-')}`);

  // --- match start ---------------------------------------------------------
  a.send(JSON.stringify({ t: 'start' }));
  const s3 = await waitState(a, (m) => m.state === 'match');
  record('match starts', s3.state === 'match');

  // --- hit registers with falloff -----------------------------------------
  a.send(JSON.stringify({ t: 'shoot', target: bob.id, range: 10 }));
  const okA = await waitFor(a, (m) => m.t === 'shot-ok');
  const expect10m = Math.round(34 * Math.min(1, Math.max(0.5, 1 - 10 / 80)));
  record('hit registers', okA.dmg > 0, `dmg ${okA.dmg}`);
  record('falloff matches formula', okA.dmg === expect10m, `expected ${expect10m}, got ${okA.dmg}`);
  record('target hp dropped', okA.hp === 100 - okA.dmg, `hp ${okA.hp}`);

  // --- cooldown ------------------------------------------------------------
  a.send(JSON.stringify({ t: 'shoot', target: bob.id, range: 10 }));
  const cooldown = await waitFor(a, (m) => m.t === 'error');
  record('cooldown enforced', cooldown.code === 'cooldown', cooldown.code);

  await new Promise((r) => setTimeout(r, 420));

  // --- bystander / bogus target -------------------------------------------
  a.send(JSON.stringify({ t: 'shoot', target: 99999, range: 10 }));
  const invalid = await waitFor(a, (m) => m.t === 'error');
  record('unknown target rejected', invalid.code === 'invalid-target', invalid.code);

  await new Promise((r) => setTimeout(r, 420));

  // --- self shot -----------------------------------------------------------
  a.send(JSON.stringify({ t: 'shoot', target: alice.id, range: 5 }));
  const selfShot = await waitFor(a, (m) => m.t === 'error');
  record('self shot rejected', selfShot.code === 'self', selfShot.code);

  // --- three hits kill, kill event + respawn ------------------------------
  await new Promise((r) => setTimeout(r, 420));
  a.send(JSON.stringify({ t: 'shoot', target: bob.id, range: 1 }));
  await waitFor(a, (m) => m.t === 'shot-ok');
  await new Promise((r) => setTimeout(r, 420));
  a.send(JSON.stringify({ t: 'shoot', target: bob.id, range: 1 }));
  await waitFor(a, (m) => m.t === 'shot-ok');
  await new Promise((r) => setTimeout(r, 420));
  a.send(JSON.stringify({ t: 'shoot', target: bob.id, range: 1 }));
  const kill = await waitFor(a, (m) => m.t === 'fx' && m.kind === 'kill', 4000);
  record('three hits tag the target', kill.target === bob.id);
  const respawn = await waitFor(b, (m) => m.t === 'fx' && m.kind === 'respawn', 6000);
  record('respawn fires', respawn.id === bob.id);

  // --- teams room: friendly fire ------------------------------------------
  const c = await connect();
  c.send(JSON.stringify({ t: 'create', name: 'carol', mode: 'teams' }));
  const t1 = await waitState(c, (m) => m.players.length === 1);
  const d = await connect();
  d.send(JSON.stringify({ t: 'join', name: 'dave', code: t1.code }));
  const e = await connect();
  e.send(JSON.stringify({ t: 'join', name: 'erin', code: t1.code }));
  const t2 = await waitState(e, (m) => m.players.length === 3);
  const carol = t2.players.find((p) => p.name === 'carol');
  const dave = t2.players.find((p) => p.name === 'dave');
  const erin = t2.players.find((p) => p.name === 'erin');
  record('teams alternate', carol.team !== dave.team && carol.team === erin.team,
    `teams ${carol.team}/${dave.team}/${erin.team}`);

  c.send(JSON.stringify({ t: 'start' }));
  await waitState(c, (m) => m.state === 'match');
  c.send(JSON.stringify({ t: 'shoot', target: erin.id, range: 5 }));
  const friendly = await waitFor(c, (m) => m.t === 'error');
  record('friendly fire rejected', friendly.code === 'friendly', friendly.code);

  await new Promise((r) => setTimeout(r, 420));
  c.send(JSON.stringify({ t: 'shoot', target: dave.id, range: 5 }));
  const teamHit = await waitFor(c, (m) => m.t === 'shot-ok');
  record('enemy team hit lands', teamHit.dmg > 0, `dmg ${teamHit.dmg}`);

  // --- summary -------------------------------------------------------------
  const failed = results.filter((r) => !r.ok);
  console.log(`\n${results.length - failed.length}/${results.length} passed`);
  for (const ws of [a, b, c, d, e]) ws.close();
  process.exit(failed.length ? 1 : 0);
}

main().catch((err) => {
  console.error('smoke test error:', err.message);
  process.exit(2);
});
