// コミットメッセージを、プロジェクトの設定（ひな形・ルール）とリポジトリのルールに従って作る
const test = require('node:test');
const assert = require('node:assert');
const fs = require('fs');
const os = require('os');
const path = require('path');
const CommitMessage = require('../src/commit-message');

function tmpRepo(files) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'commit-message-'));
  for (const [rel, text] of Object.entries(files)) {
    fs.mkdirSync(path.dirname(path.join(dir, rel)), { recursive: true });
    fs.writeFileSync(path.join(dir, rel), text);
  }
  return dir;
}

test('ひな形の {title} {issue} {branch} を置き換え、空ならいつもの形', () => {
  assert.strictEqual(CommitMessage.fromTemplate('', { title: 'ログイン' }), 'agent: ログイン');
  assert.strictEqual(CommitMessage.fromTemplate('  ', { title: 'ログイン', issue: '#12' }), 'agent: ログイン (#12)');
  assert.strictEqual(CommitMessage.fromTemplate('feat: {title} ({issue})', { title: 'ログイン', issue: '#12' }), 'feat: ログイン (#12)');
  // Issue がないときは空のかっこを残さない
  assert.strictEqual(CommitMessage.fromTemplate('feat: {title} ({issue})', { title: 'ログイン' }), 'feat: ログイン');
  assert.strictEqual(CommitMessage.fromTemplate('[{issue}] {title}', { title: 'x' }), 'x');
  assert.strictEqual(CommitMessage.fromTemplate('{title}\n\nRefs: {branch}', { title: 'x', branch: 'agent/x' }), 'x\n\nRefs: agent/x');
  assert.strictEqual(CommitMessage.fromTemplate('{issue}', { title: 'x' }), 'agent: x');
});

test('コミットメッセージのルールに触れているドキュメントと commitlint の設定だけを集める', () => {
  const dir = tmpRepo({
    'CONTRIBUTING.md': 'Commit messages must follow Conventional Commits.',
    'CLAUDE.md': 'Open a pull request against main. Run npm test before you commit.',
    'AGENTS.md': 'コミットメッセージは日本語で書く',
    'commitlint.config.js': "module.exports = { extends: ['@commitlint/config-conventional'] };",
  });
  assert.deepStrictEqual(CommitMessage.findCommitRuleDocs(dir).map((d) => d.path), ['CONTRIBUTING.md', 'AGENTS.md', 'commitlint.config.js']);
  assert.deepStrictEqual(CommitMessage.findCommitRuleDocs(tmpRepo({ 'README.md': 'commit message' })), []);
  assert.deepStrictEqual(CommitMessage.findCommitRuleDocs(''), []);
});

test('プロンプトに設定のルール・ひな形・ドキュメント・直近のコミット・変更が入る', () => {
  const p = CommitMessage.buildCommitPrompt({
    rule: '件名は英語',
    template: 'feat: {title}',
    docs: [{ path: 'CONTRIBUTING.md', text: 'Use Conventional Commits' }],
    fallback: 'feat: ログイン',
    title: 'ログイン',
    issue: '#12',
    prompt: 'ログイン画面を作る',
    lastMessage: '作りました',
    recent: 'fix: typo',
    diffStat: ' src/login.js | 10 +',
  });
  for (const s of ['件名は英語', 'feat: {title}', 'feat: ログイン', 'Use Conventional Commits', '#12', 'ログイン画面を作る', '作りました', 'fix: typo', 'src/login.js', '"message"']) assert.ok(p.includes(s), s);
  const none = CommitMessage.buildCommitPrompt({ docs: [], fallback: 'agent: t', title: 't' });
  assert.ok(none.includes('（なし）'));
});

test('返事の JSON からメッセージを取り出す', async () => {
  assert.strictEqual(CommitMessage.parseCommitReply('{"message":"feat: add login\\n\\nbody"}'), 'feat: add login\n\nbody');
  assert.strictEqual(CommitMessage.parseCommitReply('書きました\n```json\n{"message":"fix: x"}\n```'), 'fix: x');
  assert.strictEqual(CommitMessage.parseCommitReply('{"message":"  "}'), null);
  assert.strictEqual(CommitMessage.parseCommitReply('だめ'), null);
  assert.strictEqual(await CommitMessage.draftCommitMessage(async () => '{"message":"feat: x"}', { docs: [], fallback: 'a', title: 't' }), 'feat: x');
  await assert.rejects(CommitMessage.draftCommitMessage(async () => 'no', { docs: [], fallback: 'a', title: 't' }));
});
