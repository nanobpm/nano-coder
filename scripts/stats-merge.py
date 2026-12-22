#!/usr/bin/env python3
"""Merge `nano-coder stats tools --json` reports from several hosts (issue #488).

Usage: scripts/stats-merge.py host1.json host2.json ... > fleet.json
       scripts/stats-merge.py --self-test

Counts are summed; the result-size and value histograms are summed bucket by
bucket, and the medians and p95s are recomputed from the merged histograms,
so the fleet figures are exact to the same factor of two as each host's.
"""
import json
import sys

SCHEMA = 3


def quantile(hist, permille):
    total = sum(hist.values())
    if not total:
        return 0
    want = (total * permille + 999) // 1000
    seen = 0
    for upper in sorted(hist, key=int):
        seen += hist[upper]
        if seen >= want:
            return int(upper)
    return 0


def add_hist(a, b):
    for k, n in b.items():
        a[k] = a.get(k, 0) + n


def merge_group(a, b):
    a["sessions"] = a.get("sessions", 0) + b.get("sessions", 0)
    a["turns"] = a.get("turns", 0) + b.get("turns", 0)
    tools = a.setdefault("tools", {})
    for name, t in b.get("tools", {}).items():
        m = tools.setdefault(name, {"bytes_hist": {}})
        for k in ("calls", "sessions", "errors", "refusals", "hung"):
            m[k] = m.get(k, 0) + t.get(k, 0)
        add_hist(m.setdefault("bytes_hist", {}), t.get("bytes_hist", {}))
        m["bytes_median"] = quantile(m["bytes_hist"], 500)
        m["bytes_p95"] = quantile(m["bytes_hist"], 950)


def merge_nested(a, b):
    for s, inner in b.items():
        m = a.setdefault(s, {})
        for k, n in inner.items():
            m[k] = m.get(k, 0) + n


def merge(reports):
    out = {"schema": SCHEMA, "hosts": 0, "unreadable": 0, "skipped": 0, "filtered": 0,
           "all": {}, "by_audience": {}, "by_model": {}, "outcomes": {}, "values": {}, "refusals": {}}
    for r in reports:
        if r.get("schema") != SCHEMA:
            raise SystemExit("unsupported schema %r (want %d)" % (r.get("schema"), SCHEMA))
        out["hosts"] += 1
        for k in ("unreadable", "skipped", "filtered"):
            out[k] += r.get(k, 0)
        merge_group(out["all"], r.get("all", {}))
        for key in ("by_audience", "by_model"):
            for name, g in r.get(key, {}).items():
                merge_group(out[key].setdefault(name, {}), g)
        merge_nested(out["outcomes"], r.get("outcomes", {}))
        merge_nested(out["refusals"], r.get("refusals", {}))
        for name, v in r.get("values", {}).items():
            m = out["values"].setdefault(name, {"count": 0, "hist": {}})
            m["count"] += v.get("count", 0)
            add_hist(m["hist"], v.get("hist", {}))
            m["median"] = quantile(m["hist"], 500)
            m["p95"] = quantile(m["hist"], 950)
    return out


def self_test():
    a = {"schema": 3, "all": {"sessions": 1, "turns": 4, "tools": {"bash": {"calls": 2, "sessions": 1, "errors": 1,
         "refusals": 0, "hung": 0, "bytes_hist": {"7": 2}}}}, "outcomes": {"timer_set": {"set": 1}},
         "values": {"timer_set.delay_s": {"count": 1, "hist": {"1023": 1}}}, "refusals": {"a loop body": {"retried": 1}}}
    b = {"schema": 3, "all": {"sessions": 2, "turns": 6, "tools": {"bash": {"calls": 1, "sessions": 1, "errors": 0,
         "refusals": 1, "hung": 1, "bytes_hist": {"1023": 1}}}}, "outcomes": {"timer_set": {"set": 2, "fired": 1}},
         "refusals": {"a loop body": {"retried": 1, "stopped": 1}}}
    m = merge([a, b])
    bash = m["all"]["tools"]["bash"]
    assert m["hosts"] == 2 and m["all"]["sessions"] == 3 and bash["calls"] == 3 and bash["hung"] == 1
    assert bash["bytes_median"] == 7 and bash["bytes_p95"] == 1023
    assert m["outcomes"]["timer_set"] == {"set": 3, "fired": 1}
    assert m["refusals"]["a loop body"] == {"retried": 2, "stopped": 1}
    assert m["values"]["timer_set.delay_s"]["median"] == 1023
    try:
        merge([a, dict(b, schema=1)])
        raise AssertionError("mixed schemas must be rejected")
    except SystemExit:
        pass
    print("stats-merge self-test ok")


def main(argv):
    if argv == ["--self-test"]:
        self_test()
        return
    if not argv:
        raise SystemExit(__doc__)
    reports = []
    for path in argv:
        with open(path) as f:
            reports.append(json.load(f))
    json.dump(merge(reports), sys.stdout, indent=1, sort_keys=True)
    print()


if __name__ == "__main__":
    main(sys.argv[1:])
