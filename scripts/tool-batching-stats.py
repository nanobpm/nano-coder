#!/usr/bin/env python3
"""Measure how often models batch tool calls, before vs after the batching hint.

Usage: scripts/tool-batching-stats.py [--since YYYY-MM-DD] [SESSION_DIR_OR_FILES...]
       scripts/tool-batching-stats.py --self-test
       (default: ~/Library/Application Support/nano-coder/sessions or
        ~/.local/share/nano-coder/sessions)

This is the session-log method of issue #189, used for issue #521 to check
the `batch_tool_calls_hint` instruction. Sessions are grouped by model and by
whether the hint was in the system prompt (detected from its text, so it
works whatever the config said). Per group it reports:

- tool-calling replies, and the share of them carrying more than one call
  (with the 2-call and 3+-call counts);
- model replies per user turn (assistant messages / user messages);
- the median model round trip: the gap from the last tool result to the next
  assistant message. Gaps of 10 minutes or more are excluded.

Run it over the same session directory before and after the hint ships; the
"hint" column splits the two populations within one directory.
"""
import json
import sys
import tempfile
from collections import defaultdict
from datetime import datetime
from pathlib import Path

HINT_MARKER = "make them all in the same reply"
MAX_GAP_S = 600


def default_dirs():
    home = Path.home()
    return [home / base / "nano-coder" / "sessions"
            for base in ("Library/Application Support", ".local/share")]


def session_files(args):
    paths = [Path(a).expanduser() for a in args] or [d for d in default_dirs() if d.is_dir()]
    for path in paths:
        if path.is_dir():
            yield from sorted(path.glob("*.jsonl"))
        elif path.is_file():
            yield path


def parse_time(value):
    try:
        return datetime.fromisoformat(str(value))
    except ValueError:
        return None


def is_summary(m):
    return str(m.get("content") or "").startswith("[") and (
        isinstance(m.get("usage"), dict) or isinstance(m.get("duration_ms"), (int, float)))


def new_stats():
    return {"sessions": 0, "replies": 0, "tool_replies": 0, "multi": 0, "two": 0, "three_plus": 0,
            "user_turns": 0, "round_trips": []}


def scan(path, since=None):
    """Return (model, hint, stats) for one session log, or None to skip it."""
    model, hint, created = "unknown", False, None
    stats = new_stats()
    last_tool = None
    with open(path, encoding="utf-8") as f:
        for line in f:
            try:
                record = json.loads(line)
            except json.JSONDecodeError:
                continue
            kind, data = record.get("type"), record.get("data") or {}
            if kind == "session":
                model = data.get("model") or model
                created = parse_time(data.get("created_at"))
                continue
            if kind != "message":
                continue
            role = data.get("role")
            if role == "system":
                hint = hint or HINT_MARKER in str(data.get("content") or "")
            elif role == "user" and not is_summary(data):
                stats["user_turns"] += 1
                last_tool = None
            elif role == "tool":
                last_tool = parse_time(data.get("timestamp"))
            elif role == "assistant":
                stats["replies"] += 1
                calls = len(data.get("tool_calls") or [])
                if calls:
                    stats["tool_replies"] += 1
                if calls >= 2:
                    stats["multi"] += 1
                    stats["two" if calls == 2 else "three_plus"] += 1
                now = parse_time(data.get("timestamp"))
                if last_tool and now:
                    gap = (now - last_tool).total_seconds()
                    if 0 <= gap < MAX_GAP_S:
                        stats["round_trips"].append(gap)
                last_tool = None
    if since and created and created.date() < since:
        return None
    if stats["replies"] == 0:
        return None
    stats["sessions"] = 1
    return model, hint, stats


def collect(files, since=None):
    groups = defaultdict(new_stats)
    for path in files:
        result = scan(path, since)
        if not result:
            continue
        model, hint, stats = result
        group = groups[(model, hint)]
        for key, value in stats.items():
            group[key] += value
    return groups


def median(values):
    if not values:
        return 0.0
    values = sorted(values)
    mid = len(values) // 2
    return values[mid] if len(values) % 2 else (values[mid - 1] + values[mid]) / 2


def report(groups):
    lines = [f"{'model':<40} {'hint':<4} {'sess':>5} {'tool replies':>12} {'multi %':>8} "
             f"{'2':>6} {'3+':>6} {'replies/turn':>12} {'median rt s':>11}"]
    for (model, hint), s in sorted(groups.items(), key=lambda kv: (kv[0][0], kv[0][1])):
        share = 100.0 * s["multi"] / s["tool_replies"] if s["tool_replies"] else 0.0
        per_turn = s["replies"] / s["user_turns"] if s["user_turns"] else 0.0
        lines.append(f"{model:<40} {'on' if hint else 'off':<4} {s['sessions']:>5} {s['tool_replies']:>12} "
                     f"{share:>7.1f}% {s['two']:>6} {s['three_plus']:>6} {per_turn:>12.2f} "
                     f"{median(s['round_trips']):>11.1f}")
    return "\n".join(lines)


def self_test():
    def msg(**data):
        return json.dumps({"type": "message", "data": data})

    def session(model, hint, replies):
        rows = [json.dumps({"type": "session", "data": {"model": model, "created_at": "2026-12-01T00:00:00+00:00"}}),
                msg(role="system", content="You are helpful." + (" Please " + HINT_MARKER + "." if hint else "")),
                msg(role="user", content="do it", timestamp="2026-12-01T00:00:00+00:00")]
        for i, calls in enumerate(replies):
            rows.append(msg(role="assistant", timestamp=f"2026-12-01T00:{i:02d}:10+00:00",
                            tool_calls=[{"name": "bash"}] * calls))
            for _ in range(calls):
                rows.append(msg(role="tool", timestamp=f"2026-12-01T00:{i:02d}:12+00:00"))
        rows.append(msg(role="user", content="[summary]", usage={}))  # a compaction summary is not a turn
        rows.append('not json')
        return "\n".join(rows) + "\n"

    with tempfile.TemporaryDirectory() as tmp:
        d = Path(tmp)
        (d / "a.jsonl").write_text(session("m1", False, [1, 1, 1, 0]))
        (d / "b.jsonl").write_text(session("m1", True, [2, 3, 0]))
        (d / "empty.jsonl").write_text(json.dumps({"type": "session", "data": {"model": "m1"}}) + "\n")
        groups = collect(session_files([str(d)]))
    assert set(groups) == {("m1", False), ("m1", True)}, groups
    off, on = groups[("m1", False)], groups[("m1", True)]
    assert (off["sessions"], off["tool_replies"], off["multi"], off["replies"], off["user_turns"]) == (1, 3, 0, 4, 1), off
    assert (on["tool_replies"], on["multi"], on["two"], on["three_plus"]) == (2, 2, 1, 1), on
    # Each round trip: tool result at :12, next reply at next minute's :10 -> 58 s.
    assert off["round_trips"] == [58.0] * 3 and on["round_trips"] == [58.0] * 2, (off, on)
    text = report(groups)
    assert "100.0%" in text and "0.0%" in text and "4.00" in text, text
    print("tool-batching-stats self-test: ok")


def main(argv):
    if argv[:1] == ["--self-test"]:
        self_test()
        return 0
    since = None
    if argv[:1] == ["--since"] and len(argv) > 1:
        since = datetime.strptime(argv[1], "%Y-%m-%d").date()
        argv = argv[2:]
    groups = collect(session_files(argv), since)
    if not groups:
        print("no sessions found", file=sys.stderr)
        return 1
    print(report(groups))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
