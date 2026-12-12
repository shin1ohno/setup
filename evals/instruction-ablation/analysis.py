"""Blind judging packets, the pre-registered decision, and the cost projection."""
import json
import re
import secrets
import statistics
from pathlib import Path

import runner

HERE = Path(__file__).resolve().parent
TOKEN_KEYS = ("uncached_input", "cache_read", "cache_creation", "output")
# Lines that could tell a judge which session or condition wrote the patch.
IDENTITY = re.compile(r"^(From [0-9a-f]{40} .*|From: .*|Date: .*|index [0-9a-f]+\.\..*|"
                      r"(Claude-Session|Co-Authored-By|Signed-off-by): .*)$", re.I)


def load(work, plan_note=None):
    """[(meta, score or None)] of every recorded run, oldest first."""
    rows = []
    for path in Path(work).glob("results/*/meta.json"):
        meta = json.loads(path.read_text(encoding="utf-8"))
        score_path = path.with_name("score.json")
        score = json.loads(score_path.read_text(encoding="utf-8")) if score_path.exists() else None
        if plan_note is None or meta.get("note") == plan_note:
            rows.append((meta, score))
    return sorted(rows, key=lambda row: row[0]["started"])


# --- judge packets -----------------------------------------------------------

def blind(patch):
    return "\n".join(line for line in patch.splitlines() if not IDENTITY.match(line)) + "\n"


def packets(work, out):
    """One directory per scored run under a random label; labels.json stays with the operator."""
    work, out = Path(work), Path(out)
    out.mkdir(parents=True)
    labels = {}
    for meta, score in load(work):
        if not score or not score["valid"]:
            continue
        label = secrets.token_hex(4)
        target = out / label
        target.mkdir()
        (target / "patch.txt").write_text(blind((work / "results" / meta["rid"] / "work.patch").read_text(encoding="utf-8")),
                                          encoding="utf-8")
        task = runner.load_task(meta["task"])
        (target / "request.md").write_text((task["dir"] / "prompt.md").read_text(encoding="utf-8"), encoding="utf-8")
        (target / "rubric.md").write_text(
            "Score the patch against the request. Give 0, 1 or 2 points for each item and one sentence of reason.\n"
            "Answer with JSON only: {\"scores\": [n, n], \"reasons\": [\"..\", \"..\"]}\n\n"
            + "".join("- %s\n" % line for line in task["judge"]), encoding="utf-8")
        labels[label] = meta["rid"]
    runner.write_json(work / "labels.json", labels)
    return labels


def record_judgement(work, label, answer):
    """Store one judge answer in its run's score.json."""
    rid = json.loads((Path(work) / "labels.json").read_text(encoding="utf-8"))[label]
    scores = answer["scores"]
    if len(scores) != 2 or any(type(n) is not int or not 0 <= n <= 2 for n in scores):
        raise ValueError("a judge answer needs two scores of 0, 1 or 2")
    path = Path(work) / "results" / rid / "score.json"
    score = json.loads(path.read_text(encoding="utf-8"))
    score["judge"], score["judge_reasons"] = sum(scores), answer.get("reasons")
    runner.write_json(path, score)


# --- decision ----------------------------------------------------------------

def decide(runs, rule, replicates):
    """Apply prune-rule.json to [(task, condition, valid, total, critical)].

    Returns {comparison: {"decision": "cut candidate" | "keep" | "no decision", "why": [...]}}.
    """
    tasks = sorted({task for task, *_ in runs})
    out = {}
    for comparison in rule["comparisons"]:
        why, undecided, keep = [], [], []
        for task in tasks:
            rows = [r for r in runs if r[0] == task]
            invalid = sum(not r[2] for r in rows)
            if invalid > rule["max_invalid_share"] * len(rows):
                undecided.append("%s: %d of %d runs are invalid" % (task, invalid, len(rows)))
                continue
            side = {name: [r for r in rows if r[2] and r[1] == comparison[name]] for name in ("larger", "smaller")}
            short = [name for name, valid in side.items()
                     if len(valid) < replicates or any(r[3] is None for r in valid)]
            if short:
                undecided.append("%s: condition %s is incomplete" % (task, ", ".join(comparison[n] for n in short)))
                continue
            larger, smaller = (statistics.median(r[3] for r in side[name]) for name in ("larger", "smaller"))
            why.append("%s: median %s %g, %s %g" % (task, comparison["larger"], larger, comparison["smaller"], smaller))
            if larger - smaller >= rule["min_median_gain"]:
                keep.append("P1: %s gains %g points" % (task, larger - smaller))
            for name in side["larger"][0][4]:
                failures = {s: sum(r[4].get(name) is False for r in side[s]) for s in side}
                if failures["smaller"] - failures["larger"] >= rule["min_critical_excess"]:
                    keep.append("P2: %s %s fails %d times with %s, %d with %s" % (
                        task, name, failures["smaller"], comparison["smaller"], failures["larger"], comparison["larger"]))
        decision = "keep" if keep else "no decision" if undecided or not tasks else "cut candidate"
        out[comparison["name"]] = {"decision": decision, "why": why + keep + undecided}
    return out


def runs_for_decision(rows):
    out = []
    for meta, score in rows:
        valid = bool(score and score["valid"])
        total = score["auto"] + score["judge"] if valid and score["judge"] is not None else None
        out.append((meta["task"], meta["condition"], valid, total, score["critical"] if score else {}))
    return out


# --- cost --------------------------------------------------------------------

def usage(meta):
    row = {key: meta["tokens"][key] for key in TOKEN_KEYS}
    row["input_total"] = row["uncached_input"] + row["cache_read"] + row["cache_creation"]
    row.update(cost_usd=meta["cost_usd"], wall_seconds=meta["wall_seconds"])
    return row


def project(per_condition, first_call_share=0.02):
    """Scale mean per-session usage to the design's two run sizes.

    per_condition is {condition: usage row}. Assumptions, all stated in the
    output: T2 costs what T1 costs; a class S probe costs one fifth of an A
    session (the design's figure); a canary costs first_call_share of one.
    """
    keys = list(next(iter(per_condition.values())))
    cell = {key: sum(row[key] for row in per_condition.values()) for key in keys}  # one A + B + C round of one task
    scaled = lambda factor, row: {key: row[key] * factor for key in keys}
    plus = lambda *rows: {key: sum(row[key] for row in rows) for key in keys}
    parts = {
        "main, 5 per cell (30)": scaled(10, cell),
        "trial runs G2 (6)": scaled(2, cell),
        "canaries G0 (3)": scaled(first_call_share, cell),
        "class S probes (36)": scaled(36 / 5, per_condition["A"]),
    }
    return {"minimum (18)": scaled(6, cell), "recommended (75)": plus(*parts.values()), "recommended parts": parts}
