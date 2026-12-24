# ADR 0017: Elasticsearch を通らない警報の経路として Alertmanager から SNS に送る

**Status**: Accepted（2026-12-03、adversarial review の後に所有者が鍵の置き場所と死活の通知を決定）

## Context

2026-12-03 の 00:19〜02:27Z、ES のデータが PVE の rpool を 95% まで埋め、ES が 104 個の index を読み取り専用にした。ccs の ingest と memory MCP への書き込みは、約 2 時間失敗した。その間、人に届いた警報はなかった。

- **通知先がない**: Prometheus には `alerting:` も Alertmanager もなく、rpool の 80% の警報（`PveStorageRpoolHigh`）は発火していたが、どこにも届かなかった。
- **self-heal が黙る**: self-heal の経路は ES に状態を書く。ES が読み取り専用になると書き込みに失敗するが、cycle は ok で終わっていた。
- **block が見えない**: ES の health の色は green のままで、block も disk の使用率も見張っていなかった。

保持期間の対策は、`lxc-elasticsearch` の ILM の policy で別に行った（`bootstrap-init.sh`）。

## Decision

- **経路**: Prometheus の標準の通知の仕組みである Alertmanager を CT 111 に置き、AWS SNS の既存の topic `alerts`（所有者のメール）に送る。ES は通らない。
- **送る警報**: alertname の allowlist（`alertmanager/alertmanager.yml.tmpl`）にあり、`notify="email"` を持つものだけを送る。ES の red、unreachable、health absent、disk の high watermark、index の block、rpool の 93%、`/mnt/data` の 95%。2026-12-24 に、通知先のなかった critical の警報を足した: LAN の DNS resolver と forward path、MCP の認証・initialize・e2e・外部の入口、auto-mitamae の停止・canary の失敗・metric の欠落、node_exporter の停止、PVE の CPU・pve-exporter・host の node_exporter。同日、`PveHostMemoryAllocCritical` は warning に下げた（割り当ての合計は予算の数字で、30 日のほぼ全期間鳴っていた）。正本は allowlist。ほかは null の receiver に送る。
- **内容**: 件名は状態と alertname だけ、本文も alertname と件数だけにする。label、annotation、URL は家の外に出さない。
- **鍵**: home-monitor の IAM user `alertmanager` は、2 つの topic への `sns:Publish` だけを、長期の鍵からの呼び出しに限って持つ（`aws:TokenIssueTime` が null）。鍵は管理者だけが読める SSM に置き、管理者が CT 111 の `/root/.aws/credentials` に profile `[alertmanager]` として 1 回だけ置く（`bin/bootstrap-lxc-creds --profile alertmanager --stdin 111`）。
- **CT 111 の上の file**: `render-alertmanager.sh` が、container 用の file を owner 65534、mode 0400 で作る。account id は STS から取るので、repo にも SSM にも topic の ARN を置かない。
- **到達の範囲**: Alertmanager は prometheus とだけ共有する internal の network と、外に出るための network に置き、basic 認証を付け、HA の gossip を止める。Grafana は外から届くので、どちらの network にも入れない。
- **死活の通知**: heartbeat の警報（`AlertPathHeartbeat`）を 15 分ごとに別の topic に送る。CloudWatch の alarm は、45 分途切れると、別の topic と別の購読で同じメールに知らせる。
- **鍵の監査**: 鍵の作成、更新、削除は EventBridge で `alerts` に通知する。

## Adversarial review

2026-12-03 に、設計を実装の前に sub-agent が読み取りだけで攻めた。結論は「直せば進めてよい」で、merge の前に直すものが 8 件あった。

| id | 所見 | 対応 |
|---|---|---|
| F1 | 経路が止まっても誰も気づかない | heartbeat と CloudWatch の死活の通知（所有者の決定: 別の topic で同じメール） |
| F2 | Prometheus の TSDB と ES の置き場所の関係 | Alertmanager の保存は CT 111 の rootfs。TSDB の停止は heartbeat で知る |
| F3 | 鍵を全 LXC 共有の profile から読めてしまう | 管理者だけが読める SSM に置き、CT 111 に手で置く（所有者の決定） |
| F4 | 認証のない API に Grafana から届く | 専用の network と basic 認証 |
| F5 | HA の gossip が既定で開く | `--cluster.listen-address=` |
| F6 | scrape した label で email に乗せられる | alertname の allowlist、`max()` で label を落とす規則、固定の本文 |
| F7 | secret を config に書くと mode か漏えいのどちらかが崩れる | profile の file を別に置き、container の user の 0400 |
| F8 | 件名が 100 文字を超えると SNS が拒む | 件名と本文を固定 |
| F9 | `.env` の生成に混ぜると無言で取れない、converge が止まる | 別の script、鍵がなければ WARN で飛ばし、STS の失敗でも converge を止めない |

範囲外の所見（全 LXC 共有の profile が CT 111 の既存の secret も読めること、`/mnt/data` の書き込みの範囲など）は、所有者の TODO に残した。

## Consequences

- **管理者の手作業**: 鍵の配置と入れ替えは管理者の手作業で、鍵がない間は Alertmanager は起動しない。cookbook は WARN を出し、ほかの container は今までどおり動く。
- **heartbeat が止まる場合**: CT 111、家の回線、AWS のどれかが止まると heartbeat も止まるので、死活の通知が届く。その通知自体は AWS の上で完結する。
- **新しく警報をメールにする手順**: 規則に `notify: email` を付け、alertname を allowlist に足す。両方がそろわないと送られない。
