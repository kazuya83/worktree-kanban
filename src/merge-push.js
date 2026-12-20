'use strict';
// マージのあとに origin へ push するか、その値をリポジトリの設定（pushAfterMerge）として覚えるかを決める（main.js の card:merge）
//
// - PC・iPhone アプリ: push を選んで渡す。その値を次のマージの初期値として覚える
// - スマホのブラウザ版: 確認の画面に出した値を push に入れ、rememberPush: false を付ける。設定は書き換えず、origin が無ければ push しない
// - push を渡さないとき: 覚えている値を使い（既定は push する）、設定は書き換えない。origin が無ければ push しない
//
// @param {{ push?: boolean, rememberPush?: boolean }} arg  card:merge に渡された値
// @param {{ remembered?: boolean, hasOrigin: () => Promise<boolean> }} env  覚えている pushAfterMerge と、origin があるかを調べる関数
// @returns {Promise<{ push: boolean, save: boolean }>}  save: push の値を設定に書くか
async function resolveMergePush({ push, rememberPush } = {}, { remembered, hasOrigin }) {
  if (push !== undefined && rememberPush !== false) return { push: !!push, save: true };
  const want = push === undefined ? remembered !== false : !!push;
  if (!want) return { push: false, save: false };
  const origin = await Promise.resolve()
    .then(hasOrigin)
    .catch(() => false);
  return { push: !!origin, save: false };
}

module.exports = { resolveMergePush };

// card:merge の push を決め、覚えるときだけリポジトリの設定に書く
// @param {object} store  Store（repoSettings・setRepoSettingsByUser・save）
// @param {string} repo   リポジトリのフォルダ
// @param {{ push?: boolean, rememberPush?: boolean }} arg
// @param {(repo: string) => Promise<boolean>} hasRemote  origin があるか（git.hasRemote）
async function mergePushFor(store, repo, arg, hasRemote) {
  const choice = await resolveMergePush(arg, { remembered: store.repoSettings(repo).pushAfterMerge, hasOrigin: () => !!repo && hasRemote(repo) });
  if (choice.save) {
    store.setRepoSettingsByUser(repo, { pushAfterMerge: choice.push });
    store.save();
  }
  return choice.push;
}

module.exports.mergePushFor = mergePushFor;
