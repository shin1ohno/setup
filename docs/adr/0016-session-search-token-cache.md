# ADR 0016: ccs の bearer token を設定ディレクトリに保存して再利用する

**Status**: Accepted（2026-11-09、adversarial review の後に所有者が保存を続けると決定。2026-11-29 に S4 の pro-dev で実 token を確認）

## Context

Python の ccs は access token を process の中だけに持ち、呼び出しのたびに
Hydra の client credentials grant で取り直す。2026-11-28 の pro-dev で測ると、
Python の ccs のオンラインの `ccs search` の p50 は 547 ms だった。Rust への移行
（[ADR 0015](0015-session-search-rust-binaries.md)）で、token を disk に保存して
再利用すると所有者が決めた（2026-11-08）。bearer を host に永続化するので、
実装の前に adversarial review を行った。

## Decision

- 保存場所: 設定ファイルと同じディレクトリの `token.json`（既定は
  `~/.config/session-search/token.json`）。`client.secret` と同じ権限境界に置く。
  `~/.claude/` は transcript の探索や agent の読み取りの対象なので避ける。
- 開き方: ディレクトリは 0700、ファイルは 0600。`/` から
  `O_DIRECTORY|O_NOFOLLOW` で 1 段ずつたどり、root 以外の他人が所有する祖先と、
  group か other が書ける祖先を拒む（root 所有の sticky は許す）。ファイルは
  `O_NOFOLLOW|O_NONBLOCK` で開き、通常ファイル、`uid == euid`、
  `mode & 0o077 == 0` を確かめる。合わなければ使わず、process ごとに 1 回警告する。
- 有効性: cache は 32 KiB、token は 16 KiB まで。寿命は 3,600 秒を上限とし、
  `expires_at - 60` まで使う。JWT の形でない token は保存せず、process の
  中でだけ使う。期限が不明か 60 秒以下の token は保存せず、1 回の送信にだけ使う。
  process の中の寿命は単調時計で測る。
- 無効化の key: endpoint、token_url、client_id、audience、credential
  generation（`client.secret` の内容の digest と dev/ino/uid/mtime/ctime）、
  euid がすべて一致しなければ使わない。secret が読めなければ exit 3。
- 401: API の再試行は 1 回。401 で拒まれた値は、同じ process では二度と
  送らない（D8）。disk の値は、拒まれた値と一致するときだけ消す。
- 並行: 読み取りは lock なし（保存は rename で atomic）。更新は `token.lock` の
  `flock` で直列化し、2 秒まで試す。取れなければ、token は取得するが保存しない。
  `token.lock` は unlink しない。
- 障害: cache の失敗で、取得済みの token を捨てない。保存の一時ファイルは
  失敗時に unlink し、異常終了で残ったものは次の保存で消す。
- 実装は session-search の `crates/ccs/src/token.rs`（main `bf1d5ac`）。

## Adversarial review

2026-11-09 に Codex が read-only で行った。保存すること自体は決まっていたので、
経路、権限、並行、有効性、露出、被害範囲、障害時の振る舞いを攻めさせた。
所見は 13 件（high 1、medium 10、low 2）で、所有者は保存を続け、13 件すべてを
実装の要件にした。

| id | 重さ | 所見 | 対応 |
|---|---|---|---|
| F1 | high | 被害範囲の過小評価。token は他ホストの検索とアーカイブの取得もできる | 被害範囲の記述を「全ホストの読み取り、指定ホストへの書き込み、purge と MCP tool は不可」に直した |
| F2 | medium | 祖先ディレクトリの差し替えで、確認と作成が別のディレクトリを指す | `/` からたどる fd で相対操作する |
| F3 | medium | cache の障害で取得済みの token を捨てる | cache の操作はすべて best effort |
| F4 | medium | 既存の FIFO を開くと止まる | `O_NONBLOCK`。通常ファイル以外は取り直す |
| F5 | medium | 型違い、巨大な値、制御文字、過大な `expires_at` | 大きさ、型、寿命、Bearer の値を検査する |
| F6 | medium | 401 の後、ファイルが消えた・壊れた場合が未定義 | ファイルに別の有効な token があれば、それで 1 回だけ再試行する。消えた、壊れた、期限切れなど、それ以外はすべて cache を迂回して取り直す |
| F7 | medium | 2 回目も 401 の token を保存したまま再送する | 拒まれた値を除外し、一致する disk の値だけ消す。後に D8 として、同じ process では再送しないと明確にした |
| F8 | medium | `client.secret` の更新や削除に気づかない | credential generation を key に入れる |
| F9 | medium | メモリ内の token の期限が決まっていない | 送信の前に毎回、期限と key を確かめる |
| F10 | medium | sudo で作られた root 所有の lock から回復しない | euid を key に入れる |
| F11 | medium | lock の寿命があいまい | lock を永続にし、`flock` だけで排他する |
| F12 | low | 取得後の時計の巻き戻しで、失効した token を使う | process の中は単調時計。process をまたぐ巻き戻しは限界として残す |
| F13 | low | 異常終了で一時ファイルが残る | 失敗時の unlink と、次の保存での掃除 |

## 受け入れたリスク

`token.json` だけが漏れると、最大 1 時間、全ホストの session の読み取りと、
指定ホストへの書き込みができる。purge と MCP tool は使えない。同じディレクトリの
`client.secret` は同じ権限の token を期限なしで発行できるので、影響の種類は増えない。

同じ uid の process と root は、信頼境界の内側として扱う。process をまたぐ時計の
巻き戻しは、完全には検出できない。消せなかった拒否済みの disk の値は、別の process が
1 回だけ送ることがある。実ホストの Time Machine、同期、swap が
`~/.config/session-search` を取り込むかは確かめていない。

## Live Token Round-Trip Gate（S4、2026-11-29、pro-dev、ccs `bf1d5ac`）

- claim: aud `["memory"]`、iss `https://mcp.ohno.be`、client_id と sub は
  `session-search-pro-dev`、`exp - iat` は 3,600 秒。`scp` は空だが、それで正しい。
  server は Hydra の scope の claim を使わず、`SESSION_SCOPE_POLICY` が client id
  から host `pro-dev` と `sessions:ingest`・`sessions:read` を決める
  （[設計書](../design/claude-session-search.md)、`cookbooks/lxc-es-memory/files/generate_env_v2.sh`）。
- ファイル: `token.json` は 0600、ディレクトリは 0700。`expires_at - obtained_at`
  は 3,599 秒。
- 往復: `ccs status` は `server: HTTP 200`、`token: disk`。オンラインの
  `ccs search` 10 回は p50 155 ms、最大 236 ms。10 回の search と 2 回の status の
  後も、同じ `obtained_at` の token を使っていた。切替の後の最初の sweep
  （04:08:11Z）は 6 ファイル、4,234,914 バイトを送り、errors 0、tombstone 0 だった。
- 並存: 新しい grant を取っても、古い JWT は無効にならない。Python の ccs で
  `status`（新しい grant）を実行した後、Rust の `status` が disk の古い token で
  HTTP 200 を受け取った。
- 401 と D8: 実 server では起こさない。`bf1d5ac` の CI で、Rust に対する契約テスト
  225 件が通った。その中に `tests/contract/test_auth.py` の
  `test_401_refreshes_once` と `test_two_401_responses_stop_after_one_retry`、
  `test_auth_cache.py` の `test_401_cache_gone_changed_or_malformed` と
  `test_second_rejected_token_is_removed`、`test_helper_pool.py` の
  `test_concurrent_401_does_not_resend_or_invalidate_replacement` がある。
