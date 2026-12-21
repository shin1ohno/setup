# PVE の役割の置き場所の規則

どの CT にどの役割を置くか、秘密と権限をどこで分けるか、PVE host に何を置くか、誰が運用するかの規則です。役割を足すとき、移すとき、CT を作るときに読みます。決めた理由と、選ばなかった案は [ADR 0018](adr/0018-pve-role-placement.md) にあります。

規則の番号（P1 など）は、検査の出力にも出ます。番号は変えません。

## 例外の扱い

検査は、入れた日から必須です。すぐに直せないものは、例外の一覧に規則の番号、理由、issue、期限を書いて通します。

- 一覧にない違反は失敗にします。
- 期限を過ぎた例外は失敗にします。
- 違反が消えたのに残っている例外も失敗にします。

役割の組の例外は setup の `config/placement-exceptions.json` に、機械の名前が出る例外は home-monitor の `contracts/placement-exceptions.json` に置きます。どちらのファイルも、それを読む検査と一緒に作ります。setup は公開リポジトリなので、機械の名前が出る例外を setup に書きません。

## 新しい役割の置き場所の決め方

1. 役割の信頼区分（`trust`）、状態（`state`）、`needs` を `roles/<name>/role.json` に書きます。
2. P1 と P2 を満たす既存の CT があれば、そこに置きます。
3. なければ、P6 の上限の中で CT を作ります。
4. どちらもできないときは、所有者が例外を決めます。

## 管理者の端末

所有者が fleet を操作する機械を、管理者の端末と呼びます。どの機械が当たるかと、そこに置いてよい鍵は、非公開の home-monitor に書きます。setup の文書、注釈、commit message には書きません。増やすときと外すときは、所有者が決めて home-monitor の記録を改訂します。

この許可は機械に付くもので、役割には付きません。ほかの規則は、管理者の端末にもそのまま当てはまります。合わないものは、home-monitor の例外の一覧に書きます。

## 1. 役割の置き場所

### P1. 同居できる信頼区分の組を限る

1 台に同居できるのは、control どうし、workspace どうし、batch どうし、batch と service、batch と sensitive だけです。baseline は、どの区分とも同居できます。

同居した役割は root と IAM user を共有します。弱いほうが破られると、強いほうの権限も取られます。

| 区分 | 意味 | 役割 |
|---|---|---|
| control | ほかの機械の root になれる鍵か権限を、役割として持つ | dns-watchdog、fleet-orchestrator、pve-hypervisor |
| sensitive | 認証やルーターの秘密を持つ | consent-app、hydra-server、mac-block-tracker、observability-stack |
| service | LAN に向けて待ち受ける | apm-server、dns-resolver、elasticsearch-node、homebridge、kibana、memory-store、roon-mcp、roon-server、samba-server、subnet-router、weave |
| batch | 待ち受けず、決まった時刻に動く | obsidian-sync、s3-backup、self-heal-observer |
| workspace | 人と agent が任意のコードを動かす | cos-ledger-client、dev-workstation、memory-mirror-client、self-heal-loops |
| baseline | 同じ種類の機械のすべてに入る | elastic-agent、lxc-base |

複数に当てはまるときは、control、workspace、sensitive、service、batch の順で、最初に当てはまるものにします。root になれる鍵を持たず、PR の merge で変更を届ける役割は、control に数えません。baseline は、`role.json` に `baseline` を持つ役割だけに使います。

区分は `role.json` の `trust` に書きます。`test/fleet/role_schema_test.rb` が、この表と `role.json` を比べます。

### P2. CT の枠には、役割の `needs` にあるものだけを付ける

対象は mount、特権、nesting、TUN です。余分な mount は、役割に関係のないデータへの書き込みを許します。

### P3. 動いている CT と台帳の CT を一致させる

台帳は home-monitor の `contracts/devices.json` です。台帳にない CT は、収束も更新も監視もされません。

### P4. 移せるのは `movable: true` の役割だけ

`cardinality: "1"` の役割は、同時に 1 台だけが持ちます。番地や名前で参照されている役割を移すと、参照する側が止まります。

### P5. bridge を分離の理由にしない

vmbr0 と vmbr1 は同じ L2 にあります。vmbr1 を選ぶときは、LAN の multicast などの通信の要件を PR に書きます。

### P6. CT の memory の割り当ての合計を、host の memory の 150% までにする

上限を超える CT は作りません。上限は ADR 0018 を決めた日の割り当てです。足すときは、ほかの CT を減らすか、host の memory を増やします。

## 2. 秘密と権限の境界

### S1. 1 台の principal が読める秘密は、その台の役割が `role.json` に書いた秘密の合計と同じにする

1 台が破られたときに漏れる範囲が、役割の表から分かるようになります。役割ごとの割り当ては役割分担の phase 10 で行います。それまでの例外は、home-monitor の例外の一覧に書きます。

### S2. fleet の機械に長期の管理者キーを置くのは、所有者が認めた機械だけにする

管理者キーがあると、ほかの規則で分けた秘密をすべて読めます。認めた機械は home-monitor に書きます。無人の LXC に置かないという決まり（`.claude/rules/cookbook-conventions.md`）は変わりません。

### S3. ほかの機械の root になれる秘密鍵は、control の機械、所有者が認めた端末、機械の外の保管場所だけに置く

control の機械には、その役割が使う鍵だけを置きます。認めた端末は home-monitor に書きます。ほかの機械には置きません。

### S4. 1 本の秘密鍵は、1 台だけが持つ

2 台が同じ鍵を使うと、どちらが使ったか分からず、片方だけを止められません。機械の外の保管場所にある控えは、台数に数えません。

### S5. 手で置く認証情報は、`role.json` の `operator_profile` か `own_user` に書く

役割が外れたら消します。収束は手で置いたものを知らないので、残っていても知らせません。所有者が認めた端末に置く鍵は役割のものではないので、home-monitor 側の機械の項目に書きます。

### S6. setup の cookbook は AWS に書き込まない

[ADR 0003](adr/0003-iam-trust-boundary-equals-repo.md) の不変条件 1 です。例外は、書き込む名前と理由を例外の一覧に書きます。

## 3. PVE host に置いてよいもの

host の root は、すべての CT の root と同じです。この節の規則は、その入口を減らすためのものです。

### H1. host に置ける役割は pve-hypervisor、elastic-agent、dns-watchdog だけ

増やせるのは、CT の中からは見えない故障を見張る役割か、host の kernel を操作する役割だけです。増やすときは、`test/fleet/role_schema_test.rb` の一覧とこの規則を一緒に変えます。

### H2. host の root を開ける鍵を 3 種類に限る

- forced command の orchestrator の鍵
- break-glass の鍵
- 所有者が認めた端末の鍵。S3 の端末と同じ一覧を使います

### H3. host の cookbook に CT の番号を書かない

役割の `needs` から導きます。番号を書いた一覧は、CT を作り直したり移したりすると古くなります。

### H4. host が LAN で待ち受けるのは、SSH、PVE の Web UI と SPICE、node_exporter だけ

container と業務用の daemon は置きません。

### H5. 送信元の IP で許可するなら、その IP を名乗れる機械を host が制限する

### H6. PVE の API token は用途ごとに分け、要る権限だけを付ける

## 4. 運用の担当

| 仕事 | CT | PVE host |
|---|---|---|
| 収束 | fleet-orchestrator | fleet-orchestrator |
| 更新 | `auto` は unattended-upgrades、`observe` は所有者 | 所有者（月 1 回） |
| 監視 | observability-stack の Prometheus。メールは所有者へ | 同じ |
| バックアップ | 役割ごとに、要るデータだけを S3 へ | 同じ |
| 復旧 | 所有者が、役割の `state.restore` の手順で行う | 同じ |

### O1. 収束の経路は fleet-orchestrator からの push だけ

`bin/fleet-apply` は復旧のときだけ使います。経路が 2 つあると、どの版が動いているか分からなくなります。

### O2. セキュリティ更新を、期限を超えて残さない

`auto` の台は 3 日、PVE host と `observe` の CT は 30 日です。更新の方式は台帳に書きます。

### O3. severity が critical の警報は、所有者にメールを送る

送らないものは、理由を例外の一覧に書きます。送る仕組みは [ADR 0017](adr/0017-alertmanager-sns-alert-path.md) にあります。

### O4. 作り直せない状態を持つ役割は、戻し方を `role.json` の `state` に書く

作り直しと収束ですべて戻る役割は `"state": "none"` と書きます。Tailscale の auth key や Roon の認可のように、所有者が同じ操作をもう一度すれば済むものは、状態に数えません。それ以外の役割は、次の 4 つをすべて書きます。

| key | 値 |
|---|---|
| `location` | 状態の場所の一覧。絶対 path、`es:<index>`、`rds:<database>`、`s3:<name>` |
| `backup` | `s3`、`es-snapshot`、`rds-snapshot` のどれか。ADR 0018 で決めた方式 |
| `restore` | 戻す手順 |
| `restore_tested` | 戻す試験をした日（`YYYY-MM-DD`）。記録がなければ `null` |

ほかの機械や AWS に入るための秘密鍵と認証情報は、控えに入れません。戻すときに、所有者が置き直します。

役割が読み取り専用で共有するだけのデータは、その役割の状態に数えません。samba-server が共有する `/mnt/Media` がこれに当たります。このデータの控えが要るかは、所有者が別に決めます。

`backup` は決めた方式で、動いている証拠ではありません。戻せると言えるのは、`restore_tested` に日付があるときだけです。

### O5. 役割や方式をやめたら、残ったサービス、鍵、ファイルを片付ける

残ったものは更新も監視もされず、権限だけが残ります。

## 検査

今ある検査は次のとおりです。ほかの規則の検査は、ADR 0018 の「実装の順」で足します。検査がない間は、PR の review で確かめます。P5 は、書いた理由が正しいかを機械では判定できないので、ずっと review で確かめます。

| 規則 | 検査 |
|---|---|
| P1 | `bin/fleet-catalog` が `trust` のない役割と知らない区分を、`test/fleet/role_schema_test.rb` が上の表との差を失敗にする。同居の組はまだ調べない |
| P2 | home-monitor の `inventory.tf` が、`needs` に足りない枠を失敗にする。余分と TUN はまだ調べない |
| P4 | `test/fleet/role_schema_test.rb`、`bin/fleet-pin`、home-monitor の `inventory.tf` |
| H1 | `test/fleet/role_schema_test.rb` が `platforms` だけを調べる。recipe の中身は review で確かめる |
| O4 | `bin/fleet-catalog` が、`state` のない役割と、4 つの key がそろわない `state`、`location` に合わない `backup`、未来の `restore_tested` を失敗にする。`test/fleet/role_schema_test.rb` が、`"none"` と書いてよい役割の一覧を持つ |
