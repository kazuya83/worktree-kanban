// この PC のメモリと CPU から、同時に動かすタスクの数を決める・空きメモリが少ないあいだは新しいタスクを待たせる。
// エージェント（claude など）は1つで数百 MB、テストやビルドを動かすと数 GB を使う。メモリの少ない PC で並列にしすぎると、
// スワップが増えてアプリごと落ちるので、「自動」ではメモリに合わせた数にする（docs/adr を参照）
const os = require('os');
const { execFile } = require('child_process');
const { EventEmitter } = require('events');

const GB = 1024 ** 3;
const MAX_PARALLEL = 10; // 設定で選べる上限（main.js の設定の保存と同じ）
const RESERVED_BYTES = 6 * GB; // OS・このアプリ・ブラウザなどに残しておく分
const PER_TASK_BYTES = 4 * GB; // 1つのタスク（エージェント + テスト・ビルド）に見込む分

/**
 * この PC で同時に動かすのにおすすめの数
 * 例: 8GB → 1、16GB → 2、32GB → 6、64GB → 10（CPU のコア数の半分を超えない）
 * @param {{ totalBytes?: number, cpus?: number }} [o]
 */
function recommendedParallel({ totalBytes = os.totalmem(), cpus = os.cpus().length } = {}) {
  const byMemory = Math.floor((Number(totalBytes) - RESERVED_BYTES) / PER_TASK_BYTES);
  const byCpu = Math.max(1, Math.floor((Number(cpus) || 1) / 2));
  return Math.max(1, Math.min(MAX_PARALLEL, byMemory, byCpu));
}

// 手で決めた数（1〜10）
function manualParallel(settings) {
  return Math.min(MAX_PARALLEL, Math.max(1, parseInt(settings && settings.maxParallel, 10) || 1));
}

/**
 * 実際に使う、同時に動かす数の上限。
 * 「自動」（maxParallelAuto）のときは recommended（ResourceMonitor が PC から決めた数）。
 * recommended を渡さない（PC を見ていない: テスト・ライブラリとして使うとき）ときは、手で決めた数を使う
 */
function effectiveMaxParallel(settings, recommended) {
  if (settings && settings.maxParallelAuto && Number.isFinite(recommended) && recommended >= 1) return Math.min(MAX_PARALLEL, Math.floor(recommended));
  return manualParallel(settings);
}

// これより空きメモリが少ないと、新しいタスクを待たせる（全体の 10%。1GB〜2GB の間）
function lowMemoryThreshold(totalBytes) {
  return Math.min(2 * GB, Math.max(1 * GB, Math.floor(Number(totalBytes) * 0.1)));
}

/**
 * macOS の vm_stat の出力から、使える空きメモリ（free + inactive + speculative + purgeable）を求める。
 * os.freemem() は macOS では「まったく使っていないページ」だけを数えるので、実際より大幅に少なく出る
 * @returns {number|null} バイト数。読めなければ null
 */
function parseVmStat(text) {
  const s = String(text || '');
  const ps = /page size of (\d+) bytes/.exec(s);
  if (!ps) return null;
  const page = Number(ps[1]);
  const pages = (name) => {
    const m = new RegExp(`Pages ${name}:\\s+(\\d+)`).exec(s);
    return m ? Number(m[1]) : 0;
  };
  if (!/Pages free:/.test(s)) return null;
  return (pages('free') + pages('inactive') + pages('speculative') + pages('purgeable')) * page;
}

function run(cmd, args) {
  return new Promise((resolve) => {
    execFile(cmd, args, { timeout: 5000 }, (err, out) => resolve(err ? null : String(out || '')));
  });
}

// 今の空きメモリ（バイト）と、OS がメモリの逼迫を「危ない」としているか
async function sampleMemory({ platform = process.platform } = {}) {
  if (platform === 'darwin') {
    const [vm, level] = await Promise.all([run('/usr/bin/vm_stat', []), run('/usr/sbin/sysctl', ['-n', 'kern.memorystatus_vm_pressure_level'])]);
    const available = parseVmStat(vm);
    // 1: ふつう 2: 注意 4: 危ない
    const critical = Number(String(level || '').trim()) >= 4;
    return { availableBytes: available == null ? os.freemem() : available, critical };
  }
  // Linux は MemAvailable、Windows は使える物理メモリを返す
  return { availableBytes: os.freemem(), critical: false };
}

/**
 * PC のメモリを定期的に見る。空きが少なくなった・戻ったら 'change' を出す（main.js がタスクの開始をやり直す）
 */
class ResourceMonitor extends EventEmitter {
  /**
   * @param {{ totalBytes?: number, cpus?: number, sampler?: () => Promise<{ availableBytes: number, critical?: boolean }>, intervalMs?: number }} [o]
   */
  constructor({ totalBytes = os.totalmem(), cpus = os.cpus().length, sampler = sampleMemory, intervalMs = 15000 } = {}) {
    super();
    this.totalBytes = totalBytes;
    this.cpus = cpus;
    this.sampler = sampler;
    this.intervalMs = intervalMs;
    this.thresholdBytes = lowMemoryThreshold(totalBytes);
    this.state = { low: false, availableBytes: null, critical: false, at: 0 };
    this.timer = null;
  }

  recommended() {
    return recommendedParallel({ totalBytes: this.totalBytes, cpus: this.cpus });
  }

  // 空きメモリが少ないときだけ { availableBytes, thresholdBytes }
  lowMemory() {
    return this.state.low ? { availableBytes: this.state.availableBytes, thresholdBytes: this.thresholdBytes, critical: this.state.critical } : null;
  }

  // 画面に出す形
  info() {
    return { totalBytes: this.totalBytes, cpus: this.cpus, recommended: this.recommended(), availableBytes: this.state.availableBytes, thresholdBytes: this.thresholdBytes, lowMemory: this.state.low };
  }

  /**
   * 1回測る。少ない ⇔ 戻ったが変わったら 'change' を出す。
   * 何度も行ったり来たりしないよう、戻ったとみなすのは閾値の 1.25 倍まで空いてから
   */
  async sample() {
    let r;
    try {
      r = await this.sampler();
    } catch {
      return this.state;
    }
    if (!r || !Number.isFinite(r.availableBytes)) return this.state;
    const was = this.state.low;
    const low = !!r.critical || (was ? r.availableBytes < this.thresholdBytes * 1.25 : r.availableBytes < this.thresholdBytes);
    this.state = { low, availableBytes: r.availableBytes, critical: !!r.critical, at: Date.now() };
    if (low !== was) this.emit('change', this.state);
    return this.state;
  }

  start() {
    if (this.timer) return;
    this.sample();
    this.timer = setInterval(() => this.sample(), this.intervalMs);
    if (this.timer.unref) this.timer.unref();
  }

  stop() {
    clearInterval(this.timer);
    this.timer = null;
  }
}

module.exports = { ResourceMonitor, recommendedParallel, manualParallel, effectiveMaxParallel, lowMemoryThreshold, parseVmStat, sampleMemory, MAX_PARALLEL, GB };
