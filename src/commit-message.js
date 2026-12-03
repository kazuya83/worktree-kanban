// コミットメッセージを、プロジェクトの設定（ひな形・ルール）とリポジトリのドキュメントのルールに従って作る。
// ルールがなければひな形から作る。ルールがあれば、エージェントに1回だけ聞いて JSON で返してもらう（だめならひな形）
const fs = require('fs');
const path = require('path');
const { RULE_FILES } = require('./pr-message');
const { tr } = require('../renderer/i18n');

// コミットメッセージの書き方に触れているドキュメントだけを使う（「commit」だけでは広すぎるので、書き方に触れている言葉）
const COMMIT_HINT = /commit[ -]?messages?|conventional[ -]?commits?|commitlint|semantic[ -]?commits?|gitmoji|コミット\s*メッセージ|コミットの(?:書き方|メッセージ|ルール|規約)/i;
// commitlint の設定（あればルールとして渡す）
const COMMITLINT_FILES = ['commitlint.config.js', 'commitlint.config.cjs', 'commitlint.config.mjs', 'commitlint.config.ts', '.commitlintrc', '.commitlintrc.json', '.commitlintrc.yml', '.commitlintrc.yaml', '.commitlintrc.js', '.commitlintrc.cjs'];

const DOC_MAX = 6000;
const DOCS_TOTAL_MAX = 14000;
const MESSAGE_MAX = 4000;

function readText(file) {
  try {
    const st = fs.statSync(file);
    if (!st.isFile() || st.size > 512 * 1024) return null;
    return fs.readFileSync(file, 'utf8');
  } catch {
    return null;
  }
}

const clip = (s, n) => (s.length > n ? `${s.slice(0, n)}\n…` : s);

/**
 * コミットメッセージのルールが書かれたドキュメントと commitlint の設定を集める
 * @param {string} dir  worktree（なければリポジトリ）のパス
 * @returns {{ path: string, text: string }[]}
 */
function findCommitRuleDocs(dir) {
  if (!dir) return [];
  const out = [];
  const seen = new Set();
  let total = 0;
  const add = (rel, text) => {
    const file = path.join(dir, rel);
    let real = file;
    try {
      real = fs.realpathSync.native(file).toLowerCase();
    } catch {
      /* そのまま */
    }
    if (seen.has(real)) return;
    const room = DOCS_TOTAL_MAX - total;
    if (room < 500) return;
    seen.add(real);
    const body = clip(text, Math.min(DOC_MAX, room));
    total += body.length;
    out.push({ path: rel, text: body });
  };
  for (const rel of RULE_FILES) {
    const text = readText(path.join(dir, rel));
    if (text && COMMIT_HINT.test(text)) add(rel, text);
  }
  for (const rel of COMMITLINT_FILES) {
    const text = readText(path.join(dir, rel));
    if (text && text.trim()) add(rel, text);
  }
  return out;
}

/**
 * ひな形からコミットメッセージを作る。{title} {issue} {branch} を置き換える
 * ひな形が空なら「agent: タイトル (#12)」
 * @param {string} template
 * @param {{ title: string, issue?: string, branch?: string }} vars
 */
function fromTemplate(template, { title, issue = '', branch = '' }) {
  const t = String(template || '').trim();
  if (!t) return issue ? `agent: ${title} (${issue})` : `agent: ${title}`;
  const vars = { title, issue, branch };
  const out = t
    .replace(/\{(title|issue|branch)\}/g, (_, k) => vars[k] || '')
    // Issue がないときに残る空のかっこ・前後の空白を片付ける
    .replace(/[ \t]*(?:\(\s*\)|\[\s*\])/g, '')
    .split('\n')
    .map((l) => l.replace(/[ \t]+$/, ''))
    .join('\n')
    .trim();
  return out || (issue ? `agent: ${title} (${issue})` : `agent: ${title}`);
}

/**
 * @param {{ rule?: string, template?: string, docs: {path:string,text:string}[], fallback: string, title: string, issue?: string,
 *   prompt?: string, lastMessage?: string, recent?: string, diffStat?: string }} input
 */
function buildCommitPrompt({ rule, template, docs, fallback, title, issue, prompt, lastMessage, recent, diffStat }) {
  const parts = [];
  parts.push(`このリポジトリのコミットメッセージを1つ書いてください。
ファイルの変更・コマンドの実行はしないでください。質問はせず、足りないところは下の情報から妥当に決めてください。
返事は次の形の JSON だけにしてください（説明の文やコードブロックの印は不要です）。
{"message": "コミットメッセージ（1行目が件名。本文が要るときは空行のあとに書く）"}

# 守ること
- 「プロジェクトの設定のルール」があれば、いちばん優先して従う。次にドキュメント・commitlint の設定のルールに従う
- ひな形があれば、その形（接頭辞・かっこ・Issue の書き方など）に合わせる
- ルールで決まっていないところ（言語・接頭辞の付け方など）は、直近のコミットの書き方に合わせる
- 変更の中身は、下のタスク・作業の結果・変更したファイルから書く。分からないことは書かない（でっちあげない）`);
  if (issue) parts.push(`- Issue は ${issue} です。ルールに Issue の書き方があれば従う`);
  parts.push(`\n# プロジェクトの設定のルール\n${rule && rule.trim() ? clip(rule.trim(), 4000) : '（なし）'}`);
  parts.push(`\n# ひな形\n${template && template.trim() ? `${clip(template.trim(), 2000)}\n（{title} はタスクのタイトル、{issue} は Issue、{branch} はブランチ）\nひな形どおりに作ると: ${fallback}` : '（なし）'}`);
  parts.push(`\n# ルールが書かれていそうなファイル\n${docs.length ? docs.map((d) => `## ${d.path}\n\`\`\`\`\n${d.text}\n\`\`\`\``).join('\n\n') : '（なし）'}`);
  parts.push(`\n# このタスク\nタイトル: ${title}`);
  if (prompt && prompt.trim() && prompt.trim() !== String(title).trim()) parts.push(`\n## 依頼の内容\n${clip(prompt.trim(), 3000)}`);
  if (lastMessage && lastMessage.trim()) parts.push(`\n## エージェントの作業の結果（最後の返事）\n${clip(lastMessage.trim(), 4000)}`);
  if (diffStat && diffStat.trim()) parts.push(`\n## このコミットで変更するファイル\n${clip(diffStat.trim(), 3000)}`);
  if (recent && recent.trim()) parts.push(`\n## 直近のコミットの件名（書き方の参考）\n${clip(recent.trim(), 2000)}`);
  return parts.join('\n');
}

/**
 * 返事の文章からコミットメッセージを取り出す
 * @param {string} text
 * @returns {string | null}
 */
function parseCommitReply(text) {
  const s = String(text || '');
  const tryParse = (t) => {
    try {
      const o = JSON.parse(t);
      if (o && typeof o === 'object' && typeof o.message === 'string' && o.message.trim()) {
        return clip(o.message.replace(/\r\n/g, '\n').trim(), MESSAGE_MAX);
      }
    } catch {
      /* 次を試す */
    }
    return null;
  };
  const fence = s.match(/```(?:json)?\s*\n([\s\S]*?)\n```/);
  if (fence) {
    const r = tryParse(fence[1].trim());
    if (r) return r;
  }
  const a = s.indexOf('{');
  const b = s.lastIndexOf('}');
  if (a >= 0 && b > a) return tryParse(s.slice(a, b + 1));
  return null;
}

/**
 * エージェントに聞いて、コミットメッセージを作る
 * @param {(prompt: string) => Promise<string>} ask
 * @param {Parameters<typeof buildCommitPrompt>[0]} input
 */
async function draftCommitMessage(ask, input) {
  const r = parseCommitReply(await ask(buildCommitPrompt(input)));
  if (!r) throw new Error(tr('コミットメッセージが返ってきませんでした'));
  return r;
}

module.exports = { findCommitRuleDocs, fromTemplate, buildCommitPrompt, parseCommitReply, draftCommitMessage, COMMIT_HINT, COMMITLINT_FILES };
