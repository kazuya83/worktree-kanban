// 同時に動かす数を PC から決める・空きメモリが少ないあいだは新しいタスクを待たせる（src/resources.js）
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const R = require('../src/resources');
const { AgentManager } = require('../src/agent');
const { Store } = require('../src/store');

const GB = R.GB;

test('おすすめの数は、メモリ（と CPU のコア数）から決める', () => {
  assert.strictEqual(R.recommendedParallel({ totalBytes: 8 * GB, cpus: 8 }), 1);
  assert.strictEqual(R.recommendedParallel({ totalBytes: 16 * GB, cpus: 12 }), 2);
  assert.strictEqual(R.recommendedParallel({ totalBytes: 32 * GB, cpus: 12 }), 6);
  assert.strictEqual(R.recommendedParallel({ totalBytes: 32 * GB, cpus: 4 }), 2, 'コア数の半分まで');
  assert.strictEqual(R.recommendedParallel({ totalBytes: 128 * GB, cpus: 32 }), 10, '設定の上限まで');
  assert.strictEqual(R.recommendedParallel({ totalBytes: 4 * GB, cpus: 2 }), 1, '少なくても1つは動かす');
});

test('自動ならおすすめの数、手で決めたならその数（1〜10）を使う', () => {
  assert.strictEqual(R.effectiveMaxParallel({ maxParallelAuto: true, maxParallel: 5 }, 2), 2);
  assert.strictEqual(R.effectiveMaxParallel({ maxParallelAuto: false, maxParallel: 5 }, 2), 5, '手で決めた数はおすすめより多くても変えない');
  assert.strictEqual(R.effectiveMaxParallel({ maxParallelAuto: false, maxParallel: 50 }, 2), 10);
  assert.strictEqual(R.effectiveMaxParallel({ maxParallelAuto: false, maxParallel: 'x' }, 2), 1);
  // PC を見ていない（テスト・ライブラリとして使う）ときは、設定の数
  assert.strictEqual(R.effectiveMaxParallel({ maxParallelAuto: true, maxParallel: 3 }), 3);
});

test('新しいボードは「自動」、前の版で数を決めていたボードはその数のまま', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'wtk-res-'));
  assert.strictEqual(new Store(path.join(dir, 'new.json')).settings.maxParallelAuto, true);
  const old = path.join(dir, 'old.json');
  fs.writeFileSync(old, JSON.stringify({ settings: { maxParallel: 1 }, cards: [] }));
  const s = new Store(old).settings;
  assert.strictEqual(s.maxParallelAuto, false);
  assert.strictEqual(s.maxParallel, 1);
  // 一度保存したあとも、手で決めたまま
  const st = new Store(old);
  st.flush();
  assert.strictEqual(new Store(old).settings.maxParallelAuto, false);
});

test('macOS の vm_stat から、使える空きメモリを求める', () => {
  const out = `Mach Virtual Memory Statistics: (page size of 16384 bytes)
Pages free:                                    21530.
Pages active:                                 266458.
Pages inactive:                               262472.
Pages speculative:                              1201.
Pages throttled:                                   0.
Pages wired down:                             164381.
Pages purgeable:                                7170.
`;
  assert.strictEqual(R.parseVmStat(out), (21530 + 262472 + 1201 + 7170) * 16384);
  assert.strictEqual(R.parseVmStat('nope'), null);
});

test('空きメモリの閾値は全体の 10%（1GB〜2GB）', () => {
  assert.strictEqual(R.lowMemoryThreshold(8 * GB), 1 * GB);
  assert.ok(Math.abs(R.lowMemoryThreshold(16 * GB) - 1.6 * GB) < 1);
  assert.strictEqual(R.lowMemoryThreshold(64 * GB), 2 * GB);
});

test('空きメモリが少なくなった・戻ったときだけ知らせる（行ったり来たりしない）', async () => {
  let avail = 4 * GB;
  let critical = false;
  const m = new R.ResourceMonitor({ totalBytes: 16 * GB, cpus: 12, sampler: async () => ({ availableBytes: avail, critical }) });
  const changes = [];
  m.on('change', (s) => changes.push(s.low));
  await m.sample();
  assert.strictEqual(m.lowMemory(), null);
  avail = 1 * GB;
  await m.sample();
  assert.ok(m.lowMemory());
  // 閾値（1.6GB）を少し超えただけでは、まだ少ないまま
  avail = 1.7 * GB;
  await m.sample();
  assert.ok(m.lowMemory());
  avail = 2.5 * GB;
  await m.sample();
  assert.strictEqual(m.lowMemory(), null);
  // OS がメモリの逼迫を「危ない」としているときは、空きの数に関わらず少ない
  critical = true;
  await m.sample();
  assert.ok(m.lowMemory().critical);
  assert.deepStrictEqual(changes, [true, false, true]);
  // 測れなかったときは、前の状態のまま
  m.sampler = async () => {
    throw new Error('x');
  };
  await m.sample();
  assert.ok(m.lowMemory());
  assert.strictEqual(m.info().recommended, 2);
});

// 起動はしないで、どのタスクを始めたかだけを見る
function manager({ settings, low = false, recommended = 2 }) {
  const cards = [];
  const store = { cards, settings: { maxParallel: 3, maxParallelAuto: true, ...settings }, save() {}, card: (id) => cards.find((c) => c.id === id) };
  const agents = Object.create(AgentManager.prototype);
  agents.store = store;
  agents.resources = { recommended: () => recommended, lowMemory: () => (low ? { availableBytes: 0.5 * GB, thresholdBytes: GB } : null) };
  agents.emit = () => {};
  agents.started = [];
  agents.launch = async (c) => agents.started.push(c.id);
  agents.changed = () => {};
  agents.holdForBudget = () => false;
  agents.priorityOf = () => 'normal';
  return { agents, cards };
}

test('自動では、PC のおすすめの数まで始める', () => {
  const { agents, cards } = manager({ settings: {} });
  for (let i = 0; i < 4; i++) cards.push({ id: `t${i}`, status: 'queued', queuedAt: i });
  agents.pump();
  assert.deepStrictEqual(agents.started, ['t0', 't1']);
  assert.strictEqual(agents.maxParallel(), 2);
});

test('手で決めた数なら、おすすめより多くても、その数まで始める', () => {
  const { agents, cards } = manager({ settings: { maxParallelAuto: false, maxParallel: 3 } });
  for (let i = 0; i < 4; i++) cards.push({ id: `t${i}`, status: 'queued', queuedAt: i });
  agents.pump();
  assert.strictEqual(agents.started.length, 3);
});

test('空きメモリが少ないあいだは新しいタスクを始めない（1つも動いていなければ1つは始める・会話は始める）', () => {
  const { agents, cards } = manager({ settings: {}, low: true });
  cards.push({ id: 'a', status: 'queued', queuedAt: 1 }, { id: 'b', status: 'queued', queuedAt: 2 }, { id: 'chat', kind: 'chat', status: 'queued', queuedAt: 3 });
  agents.pump();
  assert.deepStrictEqual(agents.started.sort(), ['a', 'chat']);
  assert.deepStrictEqual(agents.resourceHold().reason, 'memory');
  assert.strictEqual(cards.find((c) => c.id === 'b').status, 'queued', '理由つきで待つ');
  // メモリが空いたら、続きを始める（main.js が ResourceMonitor の change で pump する）
  agents.resources.lowMemory = () => null;
  assert.strictEqual(agents.resourceHold(), null);
  agents.pump();
  assert.ok(agents.started.includes('b'));
});

test('空きメモリが少ないあいだは、優先度「高」のために席を譲らない（自動も「今すぐ始める」も）', () => {
  const { agents, cards } = manager({ settings: { yieldToHigh: true }, low: true });
  cards.push({ id: 'r1', status: 'running' }, { id: 'r2', status: 'running' }, { id: 'hi', status: 'queued', queuedAt: 1 });
  agents.priorityOf = (c) => (c.id === 'hi' ? 'high' : 'low');
  agents.procs = new Map([['r1', {}], ['r2', {}]]);
  const yielded = [];
  agents.yieldRun = (v) => yielded.push(v.id);
  agents.pump();
  assert.deepStrictEqual(yielded, [], '自動で席を譲らない');
  assert.deepStrictEqual(agents.started, []);
  agents.store.card = (id) => cards.find((c) => c.id === id);
  agents.must = (id) => cards.find((c) => c.id === id);
  assert.throws(() => agents.startNow('hi'), /メモリ|memory/);
  assert.deepStrictEqual(yielded, [], '「今すぐ始める」でも止めない');
  // メモリが空けば、今までどおり席を譲ってもらう
  agents.resources.lowMemory = () => null;
  agents.pump();
  assert.strictEqual(yielded.length, 1);
});
