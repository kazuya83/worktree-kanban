// iOS アプリ（ios/）の画面の文言: ソースにある日本語の文言が全部 String Catalog に入り、英語の訳がそろっているか。
// シミュレーターが無くても（npm test で）確かめられるようにする。アプリの中でも LocalizationTests が同じことを確かめる。
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const path = require('path');

const IOS = path.join(__dirname, '..', 'ios', 'App');
const JA = /[぀-ヿ㐀-鿿]/;

// Swift のソースから文字列リテラルを取り出す（コメントは飛ばし、\(…) は %@ にする）
function literals(src) {
  const out = [];
  let i = 0;
  const n = src.length;
  while (i < n) {
    if (src.startsWith('//', i)) {
      const j = src.indexOf('\n', i);
      i = j < 0 ? n : j;
      continue;
    }
    if (src.startsWith('/*', i)) {
      const j = src.indexOf('*/', i);
      i = j < 0 ? n : j + 2;
      continue;
    }
    if (src.startsWith('"""', i)) {
      const j = src.indexOf('"""', i + 3);
      i = j < 0 ? n : j + 3;
      continue;
    }
    if (src[i] === '"') {
      i++;
      let buf = '';
      while (i < n && src[i] !== '"') {
        if (src[i] === '\\' && src[i + 1] === '(') {
          let depth = 1;
          i += 2;
          while (i < n && depth) {
            if (src[i] === '(') depth++;
            else if (src[i] === ')') depth--;
            else if (src[i] === '"') {
              i++;
              while (i < n && src[i] !== '"') i += src[i] === '\\' ? 2 : 1;
            }
            i++;
          }
          buf += '%@';
          continue;
        }
        if (src[i] === '\\' && i + 1 < n) {
          buf += { n: '\n', t: '\t' }[src[i + 1]] || src[i + 1];
          i += 2;
          continue;
        }
        buf += src[i++];
      }
      out.push(buf);
      i++;
      continue;
    }
    i++;
  }
  return out;
}

function swiftFiles(dir) {
  return fs.readdirSync(dir, { withFileTypes: true }).flatMap((e) => {
    const p = path.join(dir, e.name);
    return e.isDirectory() ? swiftFiles(p) : e.name.endsWith('.swift') ? [p] : [];
  });
}

const catalog = (name) => JSON.parse(fs.readFileSync(path.join(IOS, 'Resources', `${name}.xcstrings`), 'utf8'));

test('iOS: 画面のソースの日本語の文言は、全部 String Catalog に英語の訳がある', () => {
  const keys = new Set(swiftFiles(path.join(IOS, 'Sources')).flatMap((f) => literals(fs.readFileSync(f, 'utf8'))).filter((s) => JA.test(s)));
  assert.ok(keys.size > 100);
  const strings = catalog('Localizable').strings;
  const missing = [...keys].filter((k) => !strings[k]?.localizations?.en?.stringUnit?.value);
  assert.deepStrictEqual(missing, []);
  const untranslated = [...keys].filter((k) => JA.test(strings[k].localizations.en.stringUnit.value));
  assert.deepStrictEqual(untranslated, []);
  // 使わなくなった文言を残さない
  const unused = Object.keys(strings).filter((k) => !keys.has(k));
  assert.deepStrictEqual(unused, []);
});

test('iOS: 英語の訳は、埋め込み（%@）の数が日本語と同じ', () => {
  for (const [k, v] of Object.entries(catalog('Localizable').strings)) {
    const en = v.localizations.en.stringUnit.value;
    assert.strictEqual(en.split('%').length, k.split('%').length, `${k} → ${en}`);
  }
});

test('iOS: Info.plist の文言（Face ID・ローカルネットワーク）も日本語と英語がある', () => {
  const s = catalog('InfoPlist').strings;
  for (const key of ['NSFaceIDUsageDescription', 'NSLocalNetworkUsageDescription', 'CFBundleDisplayName']) {
    assert.ok(s[key].localizations.ja.stringUnit.value, key);
    assert.ok(s[key].localizations.en.stringUnit.value, key);
    assert.ok(!JA.test(s[key].localizations.en.stringUnit.value), key);
  }
});

test('iOS: 文言の取り出し方（コメントは飛ばし、埋め込みは %@ にする）', () => {
  assert.deepStrictEqual(literals('// "コメント"\nText("最終更新 \\(t)") /* "x" */ Text("「\\(a ?? "")」")'), ['最終更新 %@', '「%@」']);
});
