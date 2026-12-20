// マージのあとに push するか・その値を覚えるか（src/merge-push.js。main.js の card:merge が使う）
const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { Store } = require('../src/store');
const git = require('../src/git');
const { resolveMergePush, mergePushFor } = require('../src/merge-push');

const origin = (has) => {
  const calls = [];
  const fn = async () => {
    calls.push(1);
    return has;
  };
  return Object.assign(fn, { calls });
};

test('resolveMergePush: PC・iPhone アプリは選んだ値で行い、覚える', async () => {
  for (const push of [true, false]) {
    const o = origin(false);
    assert.deepStrictEqual(await resolveMergePush({ push }, { remembered: !push, hasOrigin: o }), { push, save: true });
    assert.strictEqual(o.calls.length, 0, 'origin は調べない（PC は origin が無いと選ばせない）');
  }
});

test('resolveMergePush: rememberPush: false は確認した値で行い、覚えない。origin が無ければ push しない', async () => {
  // 確認した値が優先（PC の設定が途中で変わっても、確認に出した値で行う）
  assert.deepStrictEqual(await resolveMergePush({ push: false, rememberPush: false }, { remembered: true, hasOrigin: origin(true) }), { push: false, save: false });
  assert.deepStrictEqual(await resolveMergePush({ push: true, rememberPush: false }, { remembered: false, hasOrigin: origin(true) }), { push: true, save: false });
  assert.deepStrictEqual(await resolveMergePush({ push: true, rememberPush: false }, { remembered: true, hasOrigin: origin(false) }), { push: false, save: false });
  const broken = async () => {
    throw new Error('git が無い');
  };
  assert.deepStrictEqual(await resolveMergePush({ push: true, rememberPush: false }, { remembered: true, hasOrigin: broken }), { push: false, save: false });
});

test('resolveMergePush: push を渡さないときは、覚えている値（既定は push する）と origin の有無で決め、覚えない', async () => {
  assert.deepStrictEqual(await resolveMergePush({}, { remembered: true, hasOrigin: origin(true) }), { push: true, save: false });
  assert.deepStrictEqual(await resolveMergePush({}, { remembered: undefined, hasOrigin: origin(true) }), { push: true, save: false });
  assert.deepStrictEqual(await resolveMergePush({}, { remembered: true, hasOrigin: origin(false) }), { push: false, save: false });
  const o = origin(true);
  assert.deepStrictEqual(await resolveMergePush({}, { remembered: false, hasOrigin: o }), { push: false, save: false });
  assert.strictEqual(o.calls.length, 0, 'push しないなら origin は調べない');
});

test('mergePushFor: 本物の Store と git で、設定のオン・オフ・origin の有無・覚えている値が変わらないこと', async (t) => {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'merge-push-'));
  t.after(() => fs.rmSync(tmp, { recursive: true, force: true }));
  const g = (cwd, ...args) => execFileSync('git', args, { cwd, stdio: 'pipe' });
  const withOrigin = path.join(tmp, 'with');
  const noOrigin = path.join(tmp, 'without');
  for (const dir of [withOrigin, noOrigin]) {
    fs.mkdirSync(dir);
    g(dir, 'init', '-q');
  }
  g(withOrigin, 'remote', 'add', 'origin', path.join(tmp, 'remote.git'));
  const hasRemote = (dir) => git.hasRemote(dir, 'origin');
  const file = path.join(tmp, 'data', 'board.json');
  const store = new Store(file);
  const saved = () => store.repoSettings(withOrigin).pushAfterMerge;
  let saves = 0;
  const realSave = store.save.bind(store);
  store.save = () => {
    saves += 1;
    realSave();
  };

  // 設定オン: スマホの確認で「push しない」と出したら、push しない。設定はオンのまま
  store.setRepoSettings(withOrigin, { pushAfterMerge: true });
  assert.strictEqual(await mergePushFor(store, withOrigin, { push: false, rememberPush: false }, hasRemote), false);
  assert.strictEqual(saved(), true);
  // 設定オフ: スマホの確認で「push する」と出したら、push する。設定はオフのまま
  store.setRepoSettings(withOrigin, { pushAfterMerge: false });
  assert.strictEqual(await mergePushFor(store, withOrigin, { push: true, rememberPush: false }, hasRemote), true);
  assert.strictEqual(saved(), false);
  // push を渡さない: 覚えている値（オフ）で、設定も変えない
  assert.strictEqual(await mergePushFor(store, withOrigin, {}, hasRemote), false);
  assert.strictEqual(saved(), false);
  // origin が無いリポジトリでは、push すると確認しても push しない
  store.setRepoSettings(noOrigin, { pushAfterMerge: true });
  assert.strictEqual(await mergePushFor(store, noOrigin, { push: true, rememberPush: false }, hasRemote), false);
  assert.strictEqual(await mergePushFor(store, noOrigin, {}, hasRemote), false);
  assert.strictEqual(store.repoSettings(noOrigin).pushAfterMerge, true);
  assert.strictEqual(saves, 0, 'スマホから・push を渡さないときは保存しない');
  // PC から選んだ値は覚える（次のマージの初期値）
  assert.strictEqual(await mergePushFor(store, withOrigin, { push: true }, hasRemote), true);
  assert.strictEqual(saved(), true);
  assert.strictEqual(await mergePushFor(store, withOrigin, { push: false }, hasRemote), false);
  assert.strictEqual(saved(), false);
  assert.strictEqual(saves, 2);
  store.flush();
  assert.strictEqual(new Store(file).repoSettings(withOrigin).pushAfterMerge, false, 'ファイルにも保存される');
});
