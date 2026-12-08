## Kit: analysis

Applies when the task computes or compares metrics, KPIs, funnels or business numbers, or judges a decision's status.

- **Domain term verification before propagation**: a domain definition (KPI, metric formula, business term) from another agent (Slack, sub-agent, web summary) — and a number, outcome, date or identifier from any secondary summary — is backed against the primary source for that same fact before you write it. On divergence take the primary and note it in one line; mark secondary-only items "secondary only". The same holds for a check's expected values (take them from the code or design line that implements the behaviour checked, and mark a value taken from notes or plans `[推測]`) and for a sub-agent's appeal to an existing document's style or precedent (read the cited document before accepting it). Detail: see `~/.claude/docs/agents-md-detail.md#domain-term-verification`.
- **Event mechanism check before computing conversion rates**: in a funnel analysis, verify with the feature team (Slack / Confluence / source) whether each stage is `user-action` (TAP / SCREEN_DISPLAY / form submit) / `passive` / `automatic` (backend) / `policy-driven` (eligibility). A "conversion rate" between non-user-action stages is meaningless. Detail: see `~/.claude/docs/agents-md-detail.md#event-mechanism-check`.
- **Selection bias survey at analysis design time**: before running queries, list each treatment/control cohort's biases — (a) selection on outcome, (b) engagement, (c) treatment contamination, (d) period — each with a mitigation or stated caveat. Detail: see `~/.claude/docs/agents-md-detail.md#selection-bias-survey`.
- **Denominator and claim-source tracking in analysis reports**: カバレッジ・飽和・リーチの主張、および結果を並べて「効く / 効かない」「非対称」と書く場合は、権威あるコホート/experiment テーブルの母集団分母で比率を明示する（並置では各値の分母レベル（面内 / セッション / 全体）を先に並べ、レベル違いの指標を同じ命題の証拠にしない）。絶対数は分母の代わりにならない。説明要因・因果クレームも「実測/仮説」タグを付け、probe 可能な仮説は出荷前にクエリ確認する。**仮定係数（リーチ率・分布・普及率）は表を出す前に実測する**（注記＋後送りは違反）。**増分更新・裏取りパスは前版と行数 diff を取り**、未確認行は種別マーク（確=裏取り済/概=推計/要=要データ）付きで残し、全節の as-of/データ窓も棚卸しする。Detail: see `~/.claude/docs/agents-md-detail.md#denominator-claim-source`.

- **社内サービス・業務システムの「対応済み/未対応・可能/不可・未計測」** — probe はドキュメントでなく該当リポのコード読解（無ければ `~/ManagedProjects/` に clone）＋ Slack/Notion/code search。結論に file:line を添える。Notion/Slack/Jira/PR タイトルは経緯の証拠で実装状況の証拠ではない。
- **「決定済み/導入決定/一次判定の所管」などの決議状況** — probe 先は決定記録ブロック（Design Doc の Status・決定事項欄・決議ログ）。提案節・DRAFT 由来は「提案（未決議）」とタグ付け。
- **決議済みでも「有効範囲」は別に読む** — 適用範囲（対象フェーズ・期限・前提条件）まで読み、恒久方針として書けるのは記録自身がそう書く場合のみ。範囲が読めない決定は「フェーズ限定（範囲未確認）」とタグ付け。

Detail: see `~/.claude/docs/agents-md-detail.md#capability-claims`.


### Kit files

- Detail when needed: ~/.claude/docs/agents-md-detail.md
