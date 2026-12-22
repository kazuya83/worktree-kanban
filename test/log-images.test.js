// ログの画像を board.json の外のファイルに置く（src/log-images.js・src/store.js）
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { Store } = require('../src/store');
const { LogImages, countEmbedded } = require('../src/log-images');
const { AgentManager } = require('../src/agent');
const gallery = require('../src/gallery');

const PNG = 'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';
const JPG = Buffer.from('fake-jpeg-bytes').toString('base64');

function tmpDir() {
  return fs.mkdtempSync(path.join(os.tmpdir(), 'wtk-logimg-'));
}

// 前の版の board.json（画像をログに埋め込んでいる）
function oldBoard(dir) {
  const file = path.join(dir, 'board.json');
  const board = {
    settings: { maxParallel: 4, language: 'ja' },
    cards: [
      { id: 'c1', title: 'a', logs: [{ t: 1, kind: 'tool_result', text: 'shot', images: [{ mediaType: 'image/png', data: PNG }, { omitted: 'x' }] }, { t: 2, kind: 'text', text: 'hi' }] },
      { id: 'c2', title: 'b', logs: [{ t: 3, kind: 'user', text: 'see', images: [{ mediaType: 'image/jpeg', data: JPG }, { mediaType: 'image/png', data: PNG }] }] },
    ],
  };
  fs.writeFileSync(file, JSON.stringify(board));
  return { file, raw: fs.readFileSync(file, 'utf8') };
}

test('画像をファイルに置き、参照から中身に戻せる（同じ画像は1つだけ）', () => {
  const imgs = new LogImages(path.join(tmpDir(), 'log-images'));
  const a = imgs.put({ mediaType: 'image/png', data: PNG });
  const b = imgs.put({ mediaType: 'image/png', data: PNG });
  assert.match(a.file, /^[0-9a-f]{64}\.png$/);
  assert.deepStrictEqual(a, b);
  assert.strictEqual(fs.readdirSync(imgs.dir).length, 1);
  assert.strictEqual(imgs.read(a), PNG);
  // 知らない形式は置かない（呼び出し側が中身のまま残す）
  assert.strictEqual(imgs.put({ mediaType: 'image/svg+xml', data: PNG }), null);
  // 名前の形が違う参照（フォルダの外を指すなど）は読まない
  assert.strictEqual(imgs.read({ file: '../board.json' }), null);
  const logs = [{ t: 1, kind: 'tool_result', images: [a, { omitted: 'x' }] }, { t: 2, kind: 'text', text: 'x' }];
  const h = imgs.hydrate(logs);
  assert.deepStrictEqual(h[0].images[0], { mediaType: 'image/png', data: PNG });
  assert.ok(logs[0].images[0].file && !logs[0].images[0].data, '元のログは書きかえない');
  assert.strictEqual(h[1], logs[1]);
  // ファイルが無くなっていたら、理由つきで省く
  fs.rmSync(imgs.pathOf(a.file));
  assert.ok(imgs.hydrate(logs)[0].images[0].omitted);
});

test('前の版の board.json を読むと、画像をファイルに移し、移す前の控えを残す', () => {
  const dir = tmpDir();
  const { file, raw } = oldBoard(dir);
  const store = new Store(file);
  assert.deepStrictEqual({ moved: store.imageMigration.moved, failed: store.imageMigration.failed }, { moved: 3, failed: 0 });
  // 控えは元のファイルそのまま
  assert.strictEqual(fs.readFileSync(store.imageMigration.backup, 'utf8'), raw);
  // board.json には中身が入らない
  const saved = fs.readFileSync(file, 'utf8');
  assert.ok(!saved.includes(PNG) && !saved.includes(JPG));
  assert.strictEqual(countEmbedded(JSON.parse(saved).cards), 0);
  // 同じ PNG は1つのファイル（PNG と JPEG の2つ）
  assert.strictEqual(fs.readdirSync(store.images.dir).length, 2);
  // 中身に戻すと、前と同じ画像が見られる
  const back = store.images.hydrate(store.card('c2').logs);
  assert.deepStrictEqual(back[0].images, [{ mediaType: 'image/jpeg', data: JPG }, { mediaType: 'image/png', data: PNG }]);
  assert.deepStrictEqual(store.card('c1').logs[0].images[1], { omitted: 'x' });
  // もう一度起動しても、移すものは無い（控えも増えない）
  const again = new Store(file);
  assert.strictEqual(again.imageMigration, null);
  assert.strictEqual(fs.readdirSync(dir).filter((n) => n.includes('before-log-images')).length, 1);
});

test('控えを作れないときは、画像を移さず埋め込んだまま動かす（元のファイルを壊さない）', (t) => {
  const dir = tmpDir();
  const { file, raw } = oldBoard(dir);
  t.mock.method(fs, 'copyFileSync', () => {
    throw new Error('disk full');
  });
  const store = new Store(file);
  t.mock.restoreAll();
  assert.match(store.imageMigration.error, /disk full/);
  assert.strictEqual(fs.readFileSync(file, 'utf8'), raw, 'board.json はそのまま');
  assert.strictEqual(store.card('c1').logs[0].images[0].data, PNG, '画像は消えない');
});

test('画像のファイルを書けないときは、その画像を埋め込んだまま残す', (t) => {
  const dir = tmpDir();
  const { file } = oldBoard(dir);
  const real = fs.writeFileSync;
  t.mock.method(fs, 'writeFileSync', function (p, ...rest) {
    if (String(p).includes(`${path.sep}log-images${path.sep}`)) throw new Error('EACCES');
    return real.call(this, p, ...rest);
  });
  const store = new Store(file);
  t.mock.restoreAll();
  assert.strictEqual(store.imageMigration.failed, 3);
  assert.strictEqual(store.imageMigration.moved, 0);
  assert.strictEqual(store.card('c2').logs[0].images[0].data, JPG);
});

test('使われなくなった画像のファイルは、次の起動で消す', () => {
  const dir = tmpDir();
  const { file } = oldBoard(dir);
  const store = new Store(file);
  const jpg = store.card('c2').logs[0].images[0].file;
  store.data.cards = store.cards.filter((c) => c.id !== 'c2');
  store.flush();
  fs.writeFileSync(path.join(store.images.dir, 'half.png.1.tmp'), 'x');
  const next = new Store(file);
  const names = fs.readdirSync(next.images.dir);
  assert.ok(!names.includes(jpg), '消したカードだけが使っていた画像は消える');
  assert.ok(!names.some((n) => n.endsWith('.tmp')), '書きかけのファイルも消える');
  assert.strictEqual(names.length, 1, 'まだ使っている画像は残る');
});

test('board.json を読めないときは、別名で残してから空のボードで始める（画像は消さない）', () => {
  const dir = tmpDir();
  const file = path.join(dir, 'board.json');
  fs.writeFileSync(file, '{"cards": [ broken');
  const imgs = new LogImages(path.join(dir, 'log-images'));
  const ref = imgs.put({ mediaType: 'image/png', data: PNG });
  const store = new Store(file);
  assert.ok(store.loadError);
  assert.strictEqual(fs.readFileSync(store.loadError.backup, 'utf8'), '{"cards": [ broken');
  assert.strictEqual(store.cards.length, 0);
  store.flush();
  assert.strictEqual(fs.readFileSync(store.loadError.backup, 'utf8'), '{"cards": [ broken', '保存しても控えは上書きしない');
  assert.ok(fs.existsSync(imgs.pathOf(ref.file)), '読めなかったボードの画像は消さない');
  // 無いだけなら新しいボード（知らせない）
  assert.strictEqual(new Store(path.join(tmpDir(), 'board.json')).loadError, null);
});

test('保存に失敗してもアプリは止めず、知らせて、次の保存でまた試す', (t) => {
  const dir = tmpDir();
  const file = path.join(dir, 'board.json');
  const store = new Store(file);
  const seen = [];
  store.onSaveError = (e) => seen.push(e && e.message);
  const real = fs.renameSync;
  const mock = t.mock.method(fs, 'renameSync', () => {
    throw new Error('ENOSPC');
  });
  assert.strictEqual(store.flush(), false);
  assert.strictEqual(store.flush(), false);
  assert.match(store.saveError.message, /ENOSPC/);
  assert.deepStrictEqual(seen, ['ENOSPC'], '続けて失敗しても、知らせるのは1回');
  assert.ok(!fs.existsSync(`${file}.tmp`), '書きかけのファイルを残さない');
  mock.mock.mockImplementation(real);
  assert.strictEqual(store.flush(), true);
  assert.strictEqual(store.saveError, null);
  assert.deepStrictEqual(seen, ['ENOSPC', null], '保存できるようになったことも知らせる');
});

test('変更が続いても、保存はまとめて1回にする', async () => {
  const store = new Store(path.join(tmpDir(), 'board.json'));
  let n = 0;
  const orig = store.flush.bind(store);
  store.flush = () => {
    n++;
    return orig();
  };
  for (let i = 0; i < 20; i++) store.save();
  await new Promise((r) => setTimeout(r, 400));
  assert.strictEqual(n, 1);
});

test('エージェントのログの画像はファイルに置き、画面に送るログ・ギャラリーでは今までどおり見られる', async () => {
  const dir = tmpDir();
  const store = new Store(path.join(dir, 'board.json'));
  const card = { id: 'c1', title: 't', logs: [], createdAt: 1 };
  store.data.cards.push(card);
  const agents = Object.create(AgentManager.prototype);
  agents.store = store;
  const emitted = [];
  agents.emit = (ev, id, entry) => ev === 'log' && emitted.push(entry);
  agents.log(card, 'tool_result', 'screenshot', { images: [{ mediaType: 'image/png', data: PNG }] });
  // カード（board.json）には参照だけ
  assert.ok(card.logs[0].images[0].file && !card.logs[0].images[0].data);
  store.flush();
  assert.ok(!fs.readFileSync(store.file, 'utf8').includes(PNG));
  // 画面・スマホへその場で送るログには中身が入る
  assert.strictEqual(emitted[0].images[0].data, PNG);
  // card:logs（画面・スマホ・iOS・遠隔操作が使う）も中身つき
  assert.strictEqual(agents.logs('c1')[0].images[0].data, PNG);
  // ギャラリー: 一覧に出て、中身を読める
  const r = await gallery.list(store.cards);
  const item = r.items.find((x) => x.src === 'log');
  assert.ok(item);
  assert.strictEqual(item.size, Buffer.from(PNG, 'base64').length);
  const got = await gallery.read(store.cards, '', item.id, { logImageDir: store.images.dir });
  assert.strictEqual(got.data, PNG);
  assert.strictEqual(gallery.filePath(store.cards, '', item.id, { logImageDir: store.images.dir }), store.images.pathOf(card.logs[0].images[0].file));
});

test('ファイルに置いた画像も、1つのタスクで残すのは 30 枚まで', () => {
  const store = new Store(path.join(tmpDir(), 'board.json'));
  const card = { id: 'c1', logs: [] };
  store.data.cards.push(card);
  const agents = Object.create(AgentManager.prototype);
  agents.store = store;
  agents.emit = () => {};
  for (let i = 0; i < 35; i++) agents.log(card, 'tool_result', '', { images: [{ mediaType: 'image/png', data: PNG }] });
  assert.strictEqual(card.logs.filter((l) => l.images[0].file).length, 30);
  assert.ok(card.logs[0].images[0].omitted);
});

test('読めない board.json を別名で残せなかったときは、保存せず元のファイルを守る', (t) => {
  const dir = tmpDir();
  const file = path.join(dir, 'board.json');
  fs.writeFileSync(file, '{"cards": [ broken');
  const real = fs.renameSync;
  t.mock.method(fs, 'renameSync', function (from, to) {
    if (String(to).includes('.unreadable-')) throw new Error('EPERM');
    return real.call(this, from, to);
  });
  const store = new Store(file);
  t.mock.restoreAll();
  assert.ok(store.saveBlocked);
  assert.strictEqual(store.loadError.backup, '');
  assert.strictEqual(store.flush(), false);
  store.save();
  assert.strictEqual(fs.readFileSync(file, 'utf8'), '{"cards": [ broken', '元のファイルは上書きしない');
  assert.ok(store.saveError);
});

test('読めなかったボードの控えが残っているあいだは、再起動しても、その画像を消さない', () => {
  const dir = tmpDir();
  const { file } = oldBoard(dir);
  // 画像をファイルに移したボードを作ってから、壊す
  const first = new Store(file);
  const names = fs.readdirSync(first.images.dir).sort();
  assert.strictEqual(names.length, 2);
  fs.writeFileSync(file, fs.readFileSync(file, 'utf8').slice(0, 50));
  // 読めないので控えに退けて、空のボードで始めて保存する
  const broken = new Store(file);
  assert.ok(broken.loadError.backup);
  broken.flush();
  // 再起動: 空のボードは画像を使っていないが、控えから戻せるように残す
  new Store(file);
  assert.deepStrictEqual(fs.readdirSync(first.images.dir).sort(), names);
  // 持ち主が控えを片付けたら、次の起動で使っていない画像を消す
  fs.rmSync(broken.loadError.backup);
  new Store(file);
  assert.deepStrictEqual(fs.readdirSync(first.images.dir), []);
});

test('登録する前に保存に失敗していたら、登録したときに知らせる', (t) => {
  const dir = tmpDir();
  const { file } = oldBoard(dir);
  const real = fs.renameSync;
  const mock = t.mock.method(fs, 'renameSync', function (from, to) {
    if (String(from).endsWith('board.json.tmp')) throw new Error('ENOSPC');
    return real.call(this, from, to);
  });
  // 画像を移したあとの保存（コンストラクタの中）が失敗する
  const store = new Store(file);
  assert.match(store.saveError.message, /ENOSPC/);
  const seen = [];
  store.setSaveErrorHandler((e) => seen.push(e && e.message));
  assert.deepStrictEqual(seen, ['ENOSPC']);
  store.flush();
  assert.deepStrictEqual(seen, ['ENOSPC'], '続けて失敗しても重ねて知らせない');
  mock.mock.mockImplementation(real);
  store.flush();
  assert.deepStrictEqual(seen, ['ENOSPC', null]);
});

test('画像を移せなかったまま何度起動しても、中身が同じ控えは増やさない', (t) => {
  const dir = tmpDir();
  const { file, raw } = oldBoard(dir);
  const real = fs.writeFileSync;
  t.mock.method(fs, 'writeFileSync', function (p, ...rest) {
    if (String(p).includes(`${path.sep}log-images${path.sep}`)) throw new Error('EACCES');
    return real.call(this, p, ...rest);
  });
  for (let i = 0; i < 3; i++) {
    const s = new Store(file);
    assert.strictEqual(s.imageMigration.failed, 3);
    assert.strictEqual(s.imageMigration.backup, path.join(dir, 'board.json.before-log-images'), '同じ控えを使う');
  }
  t.mock.restoreAll();
  const backups = fs.readdirSync(dir).filter((n) => n.includes('before-log-images'));
  assert.deepStrictEqual(backups, ['board.json.before-log-images']);
  assert.strictEqual(fs.readFileSync(file, 'utf8'), raw, 'board.json はそのまま');
  // 書けるようになれば移せる（控えはまだ1つ）
  const ok = new Store(file);
  assert.strictEqual(ok.imageMigration.moved, 3);
  assert.strictEqual(fs.readdirSync(dir).filter((n) => n.includes('before-log-images')).length, 1);
});

test('JSON として読めても、ボードの形でない board.json は退けて、画像を消さない', () => {
  for (const text of ['{"cards": {"c1": {}}}', '[1, 2]', '"text"', 'null']) {
    const dir = tmpDir();
    const file = path.join(dir, 'board.json');
    const imgs = new LogImages(path.join(dir, 'log-images'));
    const ref = imgs.put({ mediaType: 'image/png', data: PNG });
    fs.writeFileSync(file, text);
    const store = new Store(file);
    assert.ok(store.loadError && store.loadError.backup, text);
    assert.strictEqual(fs.readFileSync(store.loadError.backup, 'utf8'), text);
    store.flush();
    new Store(file);
    assert.ok(fs.existsSync(imgs.pathOf(ref.file)), `画像は消さない: ${text}`);
  }
  // cards の無いボード（設定だけ）は読めるが、画像は消さない
  const dir = tmpDir();
  const file = path.join(dir, 'board.json');
  const imgs = new LogImages(path.join(dir, 'log-images'));
  const ref = imgs.put({ mediaType: 'image/png', data: PNG });
  fs.writeFileSync(file, JSON.stringify({ settings: { language: 'ja' } }));
  const store = new Store(file);
  assert.strictEqual(store.loadError, null);
  assert.ok(fs.existsSync(imgs.pathOf(ref.file)));
});

test('ファイルに置いたログの画像は、ギャラリーで「フォルダで表示」できる印が付く', async () => {
  const store = new Store(path.join(tmpDir(), 'board.json'));
  const ref = store.images.put({ mediaType: 'image/png', data: PNG });
  const cards = [{ id: 'c1', kind: 'chat', title: 't', logs: [{ t: 5, kind: 'tool_result', text: 'a', images: [ref] }, { t: 6, kind: 'tool_result', text: 'b', images: [{ mediaType: 'image/png', data: PNG }] }] }];
  const r = await gallery.list(cards);
  const byKey = Object.fromEntries(r.items.map((x) => [x.key, x]));
  assert.strictEqual(byKey['5:0'].local, true);
  assert.strictEqual(byKey['6:0'].local, undefined, '埋め込んだままの画像はフォルダに無い');
  const view = fs.readFileSync(path.join(__dirname, '..', 'renderer', 'gallery-view.js'), 'utf8');
  assert.match(view, /x\.src === 'log' && x\.local/);
});

test('控えがあるか調べられなかったときは、使っていない画像も消さない', (t) => {
  const dir = tmpDir();
  const file = path.join(dir, 'board.json');
  const imgs = new LogImages(path.join(dir, 'log-images'));
  const ref = imgs.put({ mediaType: 'image/png', data: PNG });
  fs.writeFileSync(file, JSON.stringify({ settings: {}, cards: [] }));
  const real = fs.readdirSync;
  t.mock.method(fs, 'readdirSync', function (p, ...rest) {
    if (path.resolve(String(p)) === path.resolve(dir)) throw new Error('EACCES');
    return real.call(this, p, ...rest);
  });
  const store = new Store(file);
  t.mock.restoreAll();
  assert.strictEqual(store.unreadableBackups.call({ file: path.join(tmpDir(), 'x', 'board.json') }), null, '読めなければ null');
  assert.ok(fs.existsSync(imgs.pathOf(ref.file)), '画像は残る');
  // 調べられれば、今までどおり消す
  new Store(file);
  assert.ok(!fs.existsSync(imgs.pathOf(ref.file)));
});

test('終了する前の保存に失敗したら、聞いてもう一度試すか、保存せずに終える', (t) => {
  const { saveBeforeQuit } = require('../src/store');
  const dir = tmpDir();
  const file = path.join(dir, 'board.json');
  const store = new Store(file);
  store.data.cards.push({ id: 'c1', title: 'まだ保存していない', logs: [] });
  const real = fs.renameSync;
  let fails = 2;
  t.mock.method(fs, 'renameSync', function (...a) {
    if (fails-- > 0) throw new Error('ENOSPC');
    return real.apply(this, a);
  });
  const asked = [];
  // もう一度試す → 2回失敗したあと保存できる
  const r = saveBeforeQuit(store, (err, tries) => {
    asked.push([err.message, tries]);
    return 'retry';
  });
  assert.deepStrictEqual(r, { saved: true, tries: 3 });
  assert.deepStrictEqual(asked, [['ENOSPC', 1], ['ENOSPC', 2]]);
  assert.strictEqual(JSON.parse(fs.readFileSync(file, 'utf8')).cards[0].id, 'c1');
  // 保存せずに終える
  fails = 99;
  const q = saveBeforeQuit(store, () => 'quit');
  assert.deepStrictEqual(q, { saved: false, tries: 1 });
  // 読めなかったファイルを守るため止めているときは聞かない
  store.saveBlocked = true;
  let n = 0;
  assert.strictEqual(saveBeforeQuit(store, () => (n++, 'retry')).saved, false);
  assert.strictEqual(n, 0);
  t.mock.restoreAll();
  // 保存できるときは聞かない
  store.saveBlocked = false;
  assert.deepStrictEqual(saveBeforeQuit(store, () => assert.fail('聞かない')), { saved: true, tries: 1 });
});
