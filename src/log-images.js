// ログに残す画像（ツールの結果のスクリーンショット・指示に添付した画像）を、board.json の外のファイルに置く。
// board.json には { mediaType, file, size } の参照だけを入れ、画面・スマホ・遠隔操作に渡すときに中身を読み戻す（hydrate）。
// 画像を board.json に base64 のまま入れていたころは、ファイルが数百 MB になり、保存のたびに全体を文字列にして
// メモリが足りなくなってアプリが落ちていた（docs/adr を参照）。
//
// ファイル名は中身の sha256（同じ画像は1つだけ置く）。どのカードからも使われなくなったファイルは、起動時に gc() で消す。
const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const { tr } = require('../renderer/i18n');

const EXT = { 'image/png': 'png', 'image/jpeg': 'jpg', 'image/gif': 'gif', 'image/webp': 'webp' };
const NAME_RE = /^[0-9a-f]{64}\.(png|jpg|gif|webp)$/;

// 置き場所の中のファイルの絶対パス（名前の形が違うもの・フォルダの外を指すものは null）
function pathIn(dir, file) {
  return dir && typeof file === 'string' && NAME_RE.test(file) ? path.join(dir, file) : null;
}

// 中身（base64）を持っている画像か
const hasData = (im) => !!im && typeof im.data === 'string' && !!im.data;
// ファイルの参照か
const isRef = (im) => !!im && typeof im.file === 'string' && !im.data;

class LogImages {
  constructor(dir) {
    this.dir = dir;
  }

  pathOf(file) {
    return pathIn(this.dir, file);
  }

  /**
   * 画像を1つファイルに置き、参照を返す。置けないとき（知らない形式・書けない）は null（呼び出し側で中身のまま残す）
   * @param {{ mediaType: string, data: string }} im
   * @returns {{ mediaType: string, file: string, size: number } | null}
   */
  put(im) {
    const ext = EXT[im && im.mediaType];
    if (!ext || !hasData(im)) return null;
    try {
      const buf = Buffer.from(im.data, 'base64');
      if (!buf.length) return null;
      const file = `${crypto.createHash('sha256').update(buf).digest('hex')}.${ext}`;
      const p = path.join(this.dir, file);
      if (!fs.existsSync(p)) {
        fs.mkdirSync(this.dir, { recursive: true });
        // 途中で止まっても半端なファイルを残さない
        const tmp = `${p}.${process.pid}.tmp`;
        fs.writeFileSync(tmp, buf);
        fs.renameSync(tmp, p);
      }
      return { mediaType: im.mediaType, file, size: buf.length };
    } catch {
      return null;
    }
  }

  // 参照の画像の中身（base64）。読めなければ null
  read(ref) {
    const p = this.pathOf(ref && ref.file);
    if (!p) return null;
    try {
      return fs.readFileSync(p).toString('base64');
    } catch {
      return null;
    }
  }

  // 画像の並びの参照を、中身を持つ形（今までと同じ { mediaType, data }）に戻す
  hydrateImages(images) {
    if (!Array.isArray(images) || !images.some(isRef)) return images;
    return images.map((im) => {
      if (!isRef(im)) return im;
      const data = this.read(im);
      return data ? { mediaType: im.mediaType, data } : { omitted: tr('画像のファイルが見つかりません') };
    });
  }

  hydrateEntry(e) {
    return e && Array.isArray(e.images) && e.images.some(isRef) ? { ...e, images: this.hydrateImages(e.images) } : e;
  }

  // ログの並び全体（画面・スマホ・遠隔操作に渡す形）
  hydrate(logs) {
    return Array.isArray(logs) ? logs.map((e) => this.hydrateEntry(e)) : logs;
  }

  /**
   * ログに埋め込まれた画像をファイルに移す（前の版の board.json を読んだとき）。ログはその場で書きかえる
   * @returns {{ moved: number, failed: number }}
   */
  externalize(logs) {
    let moved = 0;
    let failed = 0;
    for (const e of Array.isArray(logs) ? logs : []) {
      if (!e || !Array.isArray(e.images)) continue;
      for (let j = 0; j < e.images.length; j++) {
        if (!hasData(e.images[j])) continue;
        const ref = this.put(e.images[j]);
        if (ref) {
          e.images[j] = ref;
          moved++;
        } else failed++; // 移せなかった画像は中身のまま残す（消さない）
      }
    }
    return { moved, failed };
  }

  /**
   * どのカードのログからも使われていないファイルを消す
   * @param {object[]} cards
   * @returns {number} 消した数
   */
  gc(cards) {
    let names;
    try {
      names = fs.readdirSync(this.dir);
    } catch {
      return 0;
    }
    const used = new Set();
    for (const c of cards || []) for (const e of (c && Array.isArray(c.logs) ? c.logs : [])) for (const im of (e && Array.isArray(e.images) ? e.images : [])) if (isRef(im)) used.add(im.file);
    let removed = 0;
    for (const n of names) {
      // 書いている途中で止まった一時ファイルも消す
      if (!(NAME_RE.test(n) && !used.has(n)) && !/\.tmp$/.test(n)) continue;
      try {
        fs.unlinkSync(path.join(this.dir, n));
        removed++;
      } catch {
        /* 消せなければ次の起動で */
      }
    }
    return removed;
  }
}

// ログに、中身を埋め込んだ画像がいくつあるか
function countEmbedded(cards) {
  let n = 0;
  for (const c of cards || []) for (const e of (c && Array.isArray(c.logs) ? c.logs : [])) for (const im of (e && Array.isArray(e.images) ? e.images : [])) if (hasData(im)) n++;
  return n;
}

module.exports = { LogImages, pathIn, hasData, isRef, countEmbedded, EXT };
