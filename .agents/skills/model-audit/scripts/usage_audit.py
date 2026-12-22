#!/usr/bin/env python3
"""Read-only spend and prompt-size audit over OpenCode SQLite databases.

Groups assistant messages by provider/model and by prompt-size bucket.
Messages copied into forked sessions are skipped by counting only messages
created at or after their session's own creation time. Reads the current
session tables and falls back to the older message tables.
"""
import argparse
import json
import sqlite3
import sys
import time
from collections import defaultdict

BUCKETS = (
    ("<=100K", 100_000),
    ("100K-200K", 200_000),
    ("200K-272K", 272_000),
    (">272K", None),
)

QUERIES = {
    "v2": """
SELECT json_extract(m.data, '$.model.providerID'),
       json_extract(m.data, '$.model.id'),
       COALESCE(json_extract(m.data, '$.cost'), 0),
       COALESCE(json_extract(m.data, '$.tokens.input'), 0),
       COALESCE(json_extract(m.data, '$.tokens.output'), 0),
       COALESCE(json_extract(m.data, '$.tokens.reasoning'), 0),
       COALESCE(json_extract(m.data, '$.tokens.cache.read'), 0),
       COALESCE(json_extract(m.data, '$.tokens.cache.write'), 0)
FROM session_message m
JOIN session_v2 s ON s.id = m.session_id
WHERE m.type = 'assistant'
  AND json_extract(m.data, '$.tokens') IS NOT NULL
  AND m.time_created >= s.time_created
  AND m.time_created >= ?
""",
    "legacy": """
SELECT json_extract(m.data, '$.providerID'),
       json_extract(m.data, '$.modelID'),
       COALESCE(json_extract(m.data, '$.cost'), 0),
       COALESCE(json_extract(m.data, '$.tokens.input'), 0),
       COALESCE(json_extract(m.data, '$.tokens.output'), 0),
       COALESCE(json_extract(m.data, '$.tokens.reasoning'), 0),
       COALESCE(json_extract(m.data, '$.tokens.cache.read'), 0),
       COALESCE(json_extract(m.data, '$.tokens.cache.write'), 0)
FROM message m
JOIN session s ON s.id = m.session_id
WHERE json_extract(m.data, '$.role') = 'assistant'
  AND m.time_created >= s.time_created
  AND m.time_created >= ?
""",
}


def schema_for(con):
    tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type = 'table'")}
    if {"session_message", "session_v2"} <= tables:
        return "v2"
    if {"message", "session"} <= tables:
        return "legacy"
    raise sqlite3.DatabaseError("no recognized OpenCode message tables")


def bucket(prompt_tokens):
    for name, limit in BUCKETS:
        if limit is None or prompt_tokens <= limit:
            return name


def new_row():
    return {"messages": 0, "cost": 0.0, "input": 0, "output": 0, "reasoning": 0,
            "cache_read": 0, "cache_write": 0}


def add(row, cost, inp, out, rea, cr, cw):
    row["messages"] += 1
    row["cost"] += cost
    row["input"] += inp
    row["output"] += out
    row["reasoning"] += rea
    row["cache_read"] += cr
    row["cache_write"] += cw


def collect(paths, days):
    since_ms = int((time.time() - days * 86400) * 1000)
    by_model = defaultdict(new_row)
    by_bucket = defaultdict(lambda: defaultdict(new_row))
    for path in paths:
        con = sqlite3.connect(f"file:{path}?mode=ro", uri=True)
        try:
            for prov, model, cost, inp, out, rea, cr, cw in con.execute(QUERIES[schema_for(con)], (since_ms,)):
                key = f"{prov}/{model}"
                prompt = inp + cr + cw
                add(by_model[key], cost, inp, out, rea, cr, cw)
                add(by_bucket[key][bucket(prompt)], cost, inp, out, rea, cr, cw)
        finally:
            con.close()
    return by_model, by_bucket


def load_catalog(path):
    with open(path, encoding="utf-8") as fh:
        raw = json.load(fh)
    rates = {}
    for prov_id, prov in raw.items():
        if not isinstance(prov, dict):
            continue
        for model_id, model in (prov.get("models") or {}).items():
            cost = model.get("cost") if isinstance(model, dict) else None
            if isinstance(cost, dict):
                rates[f"{prov_id}/{model_id}"] = cost
    return rates


def base_cost(row, rates):
    if not rates:
        return None
    return (
        row["input"] * rates.get("input", 0)
        + (row["output"] + row["reasoning"]) * rates.get("output", 0)
        + row["cache_read"] * rates.get("cache_read", 0)
        + row["cache_write"] * rates.get("cache_write", 0)
    ) / 1_000_000


def enrich_buckets(by_model, by_bucket, catalog=None):
    out = {}
    for key, buckets in by_bucket.items():
        total_cost = by_model[key]["cost"]
        rates = catalog.get(key) if catalog else None
        out[key] = {}
        for name, b in buckets.items():
            entry = dict(b)
            entry["share"] = (b["cost"] / total_cost) if total_cost else 0.0
            entry["avg_cost"] = (b["cost"] / b["messages"]) if b["messages"] else 0.0
            if catalog is not None:
                bc = base_cost(b, rates)
                entry["actual_over_base"] = (b["cost"] / bc) if bc else None
            out[key][name] = entry
    return out


def render_markdown(days, by_model, enriched, has_catalog=False):
    lines = [f"# Model usage, last {days} days", "",
             "| Model | Messages | Cost | Input | Output | Reasoning | Cache read | Cache write |",
             "|---|---|---|---|---|---|---|---|"]
    for key, r in sorted(by_model.items(), key=lambda kv: -kv[1]["cost"]):
        lines.append(f"| {key} | {r['messages']} | ${r['cost']:.2f} | {r['input']} | {r['output']} "
                     f"| {r['reasoning']} | {r['cache_read']} | {r['cache_write']} |")
    cols = ["Model", "Bucket", "Messages", "Cost", "Share", "Avg $/msg"]
    if has_catalog:
        cols.append("Actual/Base")
    lines += ["", "## Prompt-size buckets (input + cache read + cache write)", "",
              "| " + " | ".join(cols) + " |",
              "|" + "|".join("---" for _ in cols) + "|"]
    for key, _ in sorted(by_model.items(), key=lambda kv: -kv[1]["cost"]):
        for name, _ in BUCKETS:
            b = enriched[key].get(name)
            if b:
                row = [
                    key,
                    name,
                    str(b["messages"]),
                    f"${b['cost']:.2f}",
                    f"{b['share'] * 100:.0f}%",
                    f"${b['avg_cost']:.4f}",
                ]
                if has_catalog:
                    ratio = b.get("actual_over_base")
                    row.append(f"{ratio:.2f}x" if ratio is not None else "n/a")
                lines.append("| " + " | ".join(row) + " |")
    return "\n".join(lines)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--db", action="append", required=True, help="SQLite database path (repeatable)")
    ap.add_argument("--days", type=int, default=30, help="Lookback window in days (default 30)")
    ap.add_argument("--catalog", help="Optional models.dev api.json path to compute Actual/Base cost ratio")
    ap.add_argument("--format", choices=("markdown", "json"), default="markdown")
    args = ap.parse_args()
    try:
        catalog = load_catalog(args.catalog) if args.catalog else None
        by_model, by_bucket = collect(args.db, args.days)
    except (sqlite3.Error, OSError, json.JSONDecodeError) as err:
        print(f"error: {err}", file=sys.stderr)
        return 1
    enriched = enrich_buckets(by_model, by_bucket, catalog)
    if args.format == "json":
        print(json.dumps({"days": args.days, "models": by_model, "buckets": enriched}, indent=2))
    else:
        print(render_markdown(args.days, by_model, enriched, has_catalog=catalog is not None))
    return 0


if __name__ == "__main__":
    sys.exit(main())
