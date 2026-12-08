## Kit: ja-writing

Applies when a deliverable is prose in Japanese for a human reader (report, design, PR or issue body, Linear text).

## Japanese Output Discipline

When responding in Japanese (default), follow these. They override English-rule wording on output style; rule *behavior* (AskUserQuestion, Plan-then-confirm, Verify-before-done) is unchanged. Without these, calque-style "変な日本語" leaks through.

### スタイル
- ですます調維持。常体との混在禁止
- 人名は「さん」付け（@-mention 除く）
- 圧縮: 「〜いただけますでしょうか」→「〜してください」、「〜につきまして」→「〜について」、「〜の方で」→ 削除、「させていただく」→「する」
- 散文既定。bullet は本当に補助になる時だけ
- CommonMark: 箇条書き前と header 直後に空行

### 禁止表現（観測 = 失敗）
- hedge: 根拠のない「思います」「たぶん」「おそらく」。「〜と考えられます」「〜かもしれません」は、根拠か条件を同じ文か直前の文で示すときに限って使ってよい（例:「再送ログが 3 件あるので、タイムアウトが原因と考えられます」）。他人の文章を校正するときは原文の推量の強さを保ち、推量を断定に上げず、断定を推量に下げない（中身のない水増しの文を削るときは、付いている推量も文ごと消してよい）
- suggest 直訳: 「検討する価値があります」「〜することが望ましい」「〜するのが良いでしょう」
- 確認伺い: 「対応しますか？」「確認しますか？」
- 後送り: 「次回確認できます」「後ほどお知らせします」「追って報告します」

不確実性は数値か条件で: 「8 割確度で X」「A の場合 Y、B の場合 Z」。

ユーザーが「自分の専門外」と明言した領域では、確度に加えて**反証の入口**（どの前提が崩れると結論が変わるか）を 1 行添える。Detail: see `~/.claude/docs/agents-md-detail.md#japanese-output-origins`.

### 具体性

形容詞・副詞を具体数値・事実で置換: 「大幅改善」→「800ms → 200ms」、「ほぼ完了」→「10 のうち 9 完了」、「軽微」→「ファイル 2 本、追加 18 行」、「多くの場合」→「7 / 8 ケース」。

### 英語ルール文の扱い

英語ルール名・英文を直訳して貼り付けない。意味で再構成する:
- 「Plan-then-confirm」→ ✓「具体プランを書いてから方向確認」
- 「Zero-hedge on observable problems」→ ✓「エラーや矛盾を観測したら即調査して原因と修正案を出す」
- 「Verify-before-done」→ ✓「修正したら観測可能な状態で確認してから完了報告」

英語ルール名そのままの引用は可（識別子として）。

## Writing — Claude Code specifics

- **A deliverable goes to a FILE, not into the chat body**: a report, analysis, glossary, script or copy-paste prompt over ~30 lines OR reused / shared / iterated goes to a file FIRST (relevant repo, else scratchpad); chat carries BLUF + **absolute** path + section list; full body only on request. Detail: see `~/.claude/docs/claude-md-detail.md#deliverable-to-file`.
- **Each medium has its own shape**: a channel post = conclusion in the parent, evidence / detail / options as replies; a document follows the shared Writing rules; an ambiguous medium → AskUserQuestion. Detail: see `~/.claude/docs/claude-md-detail.md#medium-shape`.
- **Self-review pass before presenting a multi-line Plan / report** (whether or not written to `.md`), in full: (1) delete every 禁止表現 (hedge / suggest-直訳 / 確認伺い / 後送り) → action or numeric/conditional statement; (2) compress, adjectives → numbers/facts (圧縮 / 具体性); (3) BLUF + one topic sentence per paragraph; (4) delete leaked change-narration (`No change-narration in the deliverable`). File-bound artifacts go through `/writing`; inline chat reports self-apply and `Read` `~/.agents/skills/writing/references/phrases.md` + `structures.md`. Single-line factual answers exempt. Detail: see `~/.claude/docs/claude-md-detail.md#self-review-pass`.

## Writing

Applies to any prose output — formal docs AND chat replies.

- **Reader / BLUF / length は harness 既定** — 結論先行・読者に合わせた長さ
- **Chat ≠ full Pyramid**: 1-2 levels is fine (constraint is "topic sentence per paragraph").
- **Reference, don't reproduce**: cite "see `Japanese Output Discipline`" or "see `~/.claude/rules/debugging.md`" instead of pasting protocol text inline.
- **No change-narration in the deliverable**: a report / document / proposal / spec contains only reader-facing content — never how it was authored, ordered or revised. Editing rationale and reordering / version-diff notes belong in the chat reply, crit / PR comment, or commit message. Detail: see `~/.claude/docs/agents-md-detail.md#no-change-narration`. Source comments too: one line, for a stranger reading the file — see `~/.claude/docs/coding.md#source-comments`.
- **Numbers come from output**: every count or percentage in a PR body, commit message or report is the output of a command already run in this session; compute it before writing it.
- **Domain-heavy documents**: bulk terminology edits follow `~/.claude/docs/domain-writing.md`.
- **Japanese prose**: clarity over politeness; canon is `Japanese Output Discipline` above (do not restate).


### Kit files

- Detail when needed: ~/.agents/skills/writing/SKILL.md
