// iOS アプリ（KanbanCore の BoardRules）から、同梱した PC 版の JS を呼ぶためのつなぎ。
// 決まり（列の振り分け・バッジ・会話の並べ方・差分の読み方）はここに書かず、既存の JS を呼ぶだけにする。
// 読み込む順: renderer/i18n.js → renderer/board-columns.js → renderer/diff-parse.js
//            → mobile/assets/board-model.js → mobile/assets/chat-model.js →（必要なら renderer/locales/*.js）→ このファイル
// Swift とは JSON の文字列でやり取りする（JSValue の変換の違いを持ち込まないため）。
// ios/scripts/board-rules-golden.js が Node でも同じこのファイルを動かし、結果を比べる。
(function (root) {
  'use strict';

  // ---- JavaScriptCore に無いもの（diff-parse.js の unquote が使う） ----
  if (typeof root.TextEncoder === 'undefined') {
    root.TextEncoder = function TextEncoder() {};
    root.TextEncoder.prototype.encode = function (s) {
      const bytes = unescape(encodeURIComponent(String(s)));
      const out = new Uint8Array(bytes.length);
      for (let i = 0; i < bytes.length; i++) out[i] = bytes.charCodeAt(i);
      return out;
    };
  }
  if (typeof root.TextDecoder === 'undefined') {
    root.TextDecoder = function TextDecoder() {};
    root.TextDecoder.prototype.decode = function (u8) {
      let s = '';
      const a = u8 || [];
      for (let i = 0; i < a.length; i++) s += String.fromCharCode(a[i]);
      try {
        return decodeURIComponent(escape(s));
      } catch (e) {
        return s;
      }
    };
  }
  if (typeof root.console === 'undefined') root.console = { log() {}, warn() {}, error() {}, info() {} };

  const I18n = () => root.I18n;
  const BC = () => root.BoardColumns;
  const BM = () => root.BoardModel;
  const Chat = () => root.MobileChat;
  const Diff = () => root.DiffParse;
  const parse = (s, fallback) => {
    if (s == null || s === '') return fallback;
    try {
      return JSON.parse(s);
    } catch (e) {
      return fallback;
    }
  };
  const out = (v) => JSON.stringify(v === undefined ? null : v);
  const config = (c) => (c && Array.isArray(c.columns) && c.columns.length ? c : null);

  root.KanbanBridge = {
    setLanguage(code) {
      return I18n().setLanguage(String(code || ''));
    },
    getLanguage() {
      return I18n().getLanguage();
    },
    tr(key, varsJSON) {
      return I18n().tr(String(key), parse(varsJSON, undefined));
    },

    /**
     * ボードの列とカードの置き場所（スマホの画面と同じ board-model.js の model を使う）
     * @returns JSON: { columns: [{ key, label, stage, description, lanes: [{id,name}], cards: [{id, lane}] }],
     *                  cards: { [id]: { column, lane, badge: [kind, text], needsYou, composer, hidden, moves: [stage…] } } }
     */
    layout(cardsJSON, configJSON) {
      const cards = parse(cardsJSON, []);
      const m = BM().model(cards, config(parse(configJSON, null)));
      const columns = m.columns().map((c) => ({
        key: c.key,
        label: c.label(),
        stage: c.stage,
        description: c.description,
        lanes: c.lanes.map((l) => ({ id: l.id, name: l.name })),
        cards: m.columnCards(c.key).map((k) => ({ id: k.id, lane: m.laneOf(k) })),
      }));
      const info = {};
      for (const c of cards) {
        if (!c || typeof c !== 'object' || !c.id) continue;
        info[c.id] = {
          column: m.columnOf(c),
          lane: m.laneOf(c),
          badge: m.badge(c),
          needsYou: !!m.needsYou(c),
          composer: BM().composerMode(c),
          hidden: !!m.isHiddenSubtask(c),
          moves: BC().STAGES.filter((s) => m.canMove(c, s)),
        };
      }
      return out({ columns, cards: info });
    },

    /** カードごとの置き場所（board-columns.js の placeOf。PC 版の画面・メインプロセスと同じ） */
    places(cardsJSON, configJSON) {
      const cards = parse(cardsJSON, []);
      const raw = config(parse(configJSON, null));
      const cfg = BC().withProposals(BC().cleanConfig(raw || BC().defaultConfig()), cards);
      const res = {};
      for (const c of cards) if (c && c.id) res[c.id] = BC().placeOf(cfg, c);
      return out(res);
    },

    /** 会話の項目（mode: 'final' はチャットの表示、'build' はツールも含むログの表示） */
    chat(logsJSON, defaultAgent, mode) {
      const logs = parse(logsJSON, []);
      const items = mode === 'build' ? Chat().build(logs, defaultAgent || 'claude') : Chat().final(logs, defaultAgent || 'claude');
      return out(items);
    },

    /** ツールの呼び出し「名前  引数」を分ける */
    splitTool(text) {
      return out(Chat().splitTool(text));
    },

    /** git diff の文字列を、ファイルごとに分ける（フォルダの順に並べ、左右に並べる行の組も付ける） */
    parseDiff(text) {
      const files = Diff().parseDiff(String(text || ''));
      const order = Diff().treeOrder(Diff().buildTree(files));
      const sorted = order.map((i) => files[i]).filter(Boolean);
      return out(sorted.map((f) => ({ ...f, hunks: f.hunks.map((h) => ({ ...h, rows: Diff().splitRows(h) })) })));
    },

    /** 下の入力欄で何をするか: 'btw' / 'send' / 'off' */
    composerMode(cardJSON) {
      return BM().composerMode(parse(cardJSON, null));
    },

    /** タスクを作るときのエージェントの選択肢（settings は board.settings） */
    agentChoices(settingsJSON) {
      return out(BM().agentChoices(parse(settingsJSON, {})));
    },

    /** 仕様の確認フォームの答えを、エージェントに送る文章にする */
    specAnswerMessage(questionsJSON, answersJSON, note, auto) {
      return BM().specAnswerMessage(parse(questionsJSON, []), parse(answersJSON, {}), note || '', !!auto);
    },

    /** 段階の名前（Todo・実行中・レビュー・完了） */
    stageLabel(stage) {
      return BC().stageLabel(String(stage || ''));
    },
  };
})(typeof globalThis !== 'undefined' ? globalThis : this);
