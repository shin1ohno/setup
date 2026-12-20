# ADR 0011: ホスト台帳の一元化 — 設定表の不整合を CI で FAIL にし、台帳スナップショットからの生成へ進む

**Status**: Proposed (2026-09-07)

**Amendment (2026-12-20, role split phase 5)**: the push set now comes from the pinned fleet inventory. `hosts.json` is an empty array and is deleted in phase 6.

## Context

`docs/refactoring/2026-08-hurdle-removal.md` Stream C は「home-monitor の SSM 台帳（`/host-registry/devices`）
から版を識別できるスナップショットを作り、setup 側の表を生成する」計画だが、setup 側の
`bin/render-host-configs` とスナップショットは存在せず、次の 3 表が別々に手編集されている:

| 表 | 用途 | 件数（2026-09-07） |
|---|---|---|
| `cookbooks/auto-mitamae-orchestrator/files/hosts.json` | 自動適用の対象（forced-command で push） | 18 |
| `cookbooks/lxc-monitoring/files/prometheus.yml` の `node-*` job | node-exporter scrape | 17 → 19 |
| `cookbooks/host-profile/default.rb` の FLEET `ip` | オフラインのホスト identity（es-* の transport IP） | 3 |

静的照合で確認した不整合（本 ADR の `bin/check-host-configs` が修正前に 4 件を FAIL として出力）:

- 自動適用対象の dns-resolver（.61）・homebridge（.84）・es-memory（.83）に node-exporter の scrape job が無い。
- #616 で廃止された lxc-memory（CT 107、.72）の `node-memory` job が残っている。

`bin/lint-cookbooks` check 10 は hosts.json ↔ pve/*.rb ↔ FLEET を WARN で照合するが、Prometheus 側は
見ておらず、WARN は CI を落とさない。

**未検証範囲**: この作業ホストから AWS（profile `pve-bootstrap-ssm`）に到達できないため、SSM
`/host-registry/devices` の現行 schema と、上流 home-monitor PR #120（`ip` フィールド追加）の apply 状況は
確認していない。8/3 文書の「承認待ち」を現在の状態とは扱わない。スナップショット形式の確定は SSM を
読める環境での次の段とする。

## Decision

### 1. 3 表の不整合を FAIL にする検査を通常 CI に載せる（本 PR で実装）

`bin/check-host-configs`（Ruby、依存なし）が hosts.json・prometheus.yml の `node-*` static job・FLEET `ip`
を読み、(1) 適用対象で scrape されないホスト、(2) hosts.json に無いホストを scrape する job、(3) `host`
label と hosts.json label の不一致、(4) FLEET ip と hosts.json の不一致、(5) 適用されなくなった policy
エントリ、を FAIL にする。`syntax-check` job で実行する。

### 2. 意図的な除外・別名は `config/host-policy.json` に理由付きで明示する（本 PR で実装）

setup 固有のポリシー（監視のみのホスト、適用のみのホスト、node-exporter を置かないホスト、job 名の別名）
はこのファイルだけに書く。理由の無い除外は許さず、対象が消えた policy は (5) で FAIL する。初期内容は
`nrt-router`（AWS EC2、home-monitor 管理、auto-mitamae 対象外）のみ。ホストデータは持たない（台帳は SSM）。

### 3. prometheus.yml の drift を直す（本 PR で実装）

`node-memory` を削除し、`node-dns-resolver` / `node-homebridge` / `node-es-memory` を既存 job と同じ形
（`honor_labels: true`、`host` label = hosts.json label）で追加する。

### 次の段（本 PR の範囲外、順序付き）

1. SSM を読める環境で `/host-registry/devices` の現行 schema を読み、`contracts/hosts.snapshot.json`
   （SSM parameter の version と取得時刻を含む）の形式を確定する。取得は operator の明示操作
   （`bin/refresh-host-snapshot`）で、通常 apply は snapshot だけを読みオフラインで動く。
2. `bin/render-host-configs` が snapshot + `config/host-policy.json` から hosts.json と Prometheus の
   node-exporter target を生成する。Prometheus 側は per-host static job を `file_sd_configs` 1 job +
   生成 target ファイルに置き換える（Prometheus 標準機構。`host` label は target の labels で渡す）。
   `bin/check-host-configs` は「生成結果 == commit 済み」の diff 検査へ役割を変える。
3. host-profile FLEET の `ip` も同じ snapshot から導出する。

## Consequences

- ホスト追加・削除で 3 表のどれかを忘れると CI が落ちる。除外は理由付きで 1 か所。
- 生成器が無い間は手編集が続くが、不整合は commit 前に見える。
- `file_sd` 化までは Prometheus 設定は static job のまま（アラート・ダッシュボードの `host` label 契約は不変）。

## Rejected alternatives

- **lint check 10 の WARN を FAIL に格上げするだけ**: Prometheus 側を見ない。3 表の照合が必要。
- **SSM を CI から直接読む**: 通常 apply・CI に認証とネットワークの起動時依存を増やす。Stream C の方針
  （版付きローカルスナップショット）を維持。
- **今すぐ file_sd + 生成器を実装する**: snapshot 形式が SSM 未確認のまま確定してしまう。検査を先に置き、
  形式は SSM を読める環境で決める。

## Review（adversarial, codex — `docs/adr/0011-0012-review-design.md`）

| # | 所見 | 採否 | 反映 |
|---|---|---|---|
| F1 | `bin/check-host-configs` の正規表現が最初の 1 target/1 host label しか読まず、二つ目以降の static target・別表記 job 名を検査から漏らす | 採用（次段） | YAML パーサー（Ruby 標準 `YAML`）で scrape_configs → static_configs → targets を全件走査する再実装が必要。本 PR の正規表現ベース実装では閉じない。`TODO.md` に失敗クラスと最初の一歩を記録 |
| F2 | IPv4 抽出に失敗した job を無条件に DNS 扱いにし、target 自体の宛先や存在を読まずに host label だけで合格させる | 採用（次段） | target の構文・ポート検証と「解析不能」/「DNS」の区別が必要。DNS 名はオフラインの明示的対応表で検証し、名前解決や AWS 読み出しは CI に追加しない（home-monitor の IAM 境界は維持）。`TODO.md` に記録 |
| F3 | 理由付き例外（`config/host-policy.json`）は key の有無だけで判定され、空理由文字列・重複分類・alias の job/host label 混在を拒否できない | 採用（次段） | 例外を `{reason, ...}` の型付き構造にし、空理由・未知キー・重複分類を拒否する検証を追加。job 名の別名と host label の別名を分離する。`TODO.md` に記録 |
| F4 | FLEET 抽出が Ruby ソースを評価せず字面（引用符・空白）に依存し、抽出件数ゼロも FAIL にしない | 採用（次段） | IP を持つ identity subset を小さいデータファイルに分離し、host-profile と checker が同じ値を読む形へ移行。SSM snapshot 導入までの間、抽出不能・対応先なし IP を FAIL にする最小強化が必要。`TODO.md` に記録 |
| F5 | snapshot（SSM schema 未確認）と file_sd（移行コスト）の延期理由が同一に書かれており、「一元化」というタイトルと実装範囲が不一致 | 採用（文書） | 両延期理由を分けて明記（本 ADR の該当節を参照）。file_sd は既存 static job のままでも今回の検証 (1)〜(4) を強化できるため、今回は F1〜F4 の静的検査強化を優先する |

FLEET/Prometheus の 3 表照合そのもの（既存検証 (1)〜(4)、`node-memory` 削除・3 job 追加）は継続して green（`./bin/check-host-configs` は現行入力に対し OK — この結果は F1〜F4 の反例が現行入力に存在しないことを意味しない、レビュー本文の実行結果節を参照）。呼び出し側 OS 選択・platform-purity・薄い LXC entry・role 所有・home-monitor との IAM 境界は変更なし。

## 更新: 役割分担 phase 2（Linear SH1-487、2026-12）

「次の段」の 2 は、commit 済み snapshot ではなく CT 111 上の生成で実装した。

- node-exporter の scrape 先は `file_sd` の `node` job 1 本になった。`cookbooks/lxc-monitoring/fleet_sd.rb`
  が converge のたびに SSM `/host-registry/devices`、`roles/*/role.json`、hosts.json（push set）から
  `sd/node.json` を描画する。target は「kind に `node-metrics` の provider を持つ role がある」かつ
  「push set にある」マシンで（owner 決定 Q6-A）、job/host/instance は従来の static job と同じ
  （PVE ホストだけ `node-pve` → `node-pve-host`、Q7-A）。静的に残る `node-*` job は `node-nrt-router` だけ。
- 描画は失敗時に直前のファイルを残し、空のリストを書かない。結果は textfile 指標 `fleet_sd_*` として、
  `sd/node.json` に依存しない static job `fleet-sd-self` で取得する（Q9-A）。
- `bin/check-host-configs` の規則 1〜3 は廃止した。生成された target は退役ホストや誤った label を
  持ち得ない。規則 1 が守っていた「push set にあるのに scrape されないホスト」は、理由
  （missing / kind / no_ip / ip_mismatch）付きで次の 2 か所が報告する。どちらも
  `unmonitored_by_node_exporter` を除外として読む。
  - setup の変更: ssm-validation job の `bin/fleet-plan check-scrape --ssm`（任意チェックのまま、Q10-A）。
  - home-monitor での registry 再公開: CT 111 の指標 `fleet_sd_unscraped` と alert
    `FleetSdPushSetUnscraped`（critical、Alertmanager の email 経路）。再公開は setup の commit ではないので
    CT 111 の次の reconcile（最悪約 7,800 s）で描画され、`for: 30m` を足して約 9,600 s で通知される。
    canary が fleet を止めている間は CT 111 も converge しないので上限はなく、14,400 s + 30 分後に
    `FleetSdRenderFailed`（stale）が出る。公開時点での検査は `TODO.md` に記録した。
- `config/host-policy.json` から `prometheus_only` と `prometheus_job_label_aliases` を削除した
  （規則 2・3 とともに不要）。設計レビューの F1・F2 はこれで閉じ、F3・F4 は `TODO.md` に残る。
- SH1-477（setup `main` の ruleset）は 2026-12-04 に有効になった（読み取りで確認: 04:32Z は 0 件、05:33Z に有効）: ruleset
  `setup-main-guard` が active で、PR を必須とし、required checks は `syntax-check` と `supply-chain`。
  定義は home-monitor の `github-guards.tf`（`140a8fc`）、setup 側の規則文は PR #1333。phase 2 の CI のうち
  AWS を要さないもの（T7–T15）は required の `syntax-check` で動き、AWS を要する `check-scrape --ssm` は
  任意の ssm-validation で動く。ssm-validation を required にする案（Q10-B）は `github-guards.tf` の変更になる。
