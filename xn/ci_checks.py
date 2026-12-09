#!/usr/bin/env python3
"""`xn/ci.sh` 的两道硬检查（只读文件、不联网，本地与 CI 同一份）。

  menu     上游 registry 与本仓的 suite 菜单对拍
  results  本次应跑的条目与 `target/test-runs/*/result.json` 对拍

为什么单独一个文件：这两道检查以前是 workflow 里的两段内联 Python，改一次 CI 就得
在 YAML 里改代码，也没法离线测。现在口径（哪些 suite、哪一片跑什么）只有
`xn/ci.sh` 一处，这里只负责「对拍 + 报错」，`xn/tests/ci.test.sh` 用假 registry
直接跑真代码。

退出码：0 = 通过（含「没有结果可校验」的提示）；1 = 对拍失败；2 = 用法 / 文件错。
"""

from __future__ import annotations

import argparse
import collections
import glob
import json
import os
import sys

SCHEMA_VERSION = 1


# ---------------------------------------------------------------- 读取与选择
def load_json(path):
    try:
        with open(path, encoding="utf-8") as fh:
            return json.load(fh)
    except (OSError, ValueError) as err:
        raise SystemExit("读不了 %s：%s" % (path, err))


def active_tests(path):
    """registry（`run.sh list --json`）里的 active 条目。"""
    entries = load_json(path)
    if isinstance(entries, dict):  # 兼容 {tests: [...]} 的包装
        entries = entries.get("tests", [])
    if not isinstance(entries, list):
        raise SystemExit("%s 不是 registry JSON 数组" % path)
    return [e for e in entries if isinstance(e, dict) and e.get("status") == "active"]


def suite_shards(plan, suite):
    suites = plan.get("suites") or {}
    if suite not in suites:
        raise SystemExit("plan 里没有 suite %r（有：%s）"
                         % (suite, ", ".join(sorted(suites)) or "无"))
    return (suites[suite] or {}).get("shards") or {}


def shard_spec(plan, suite, shard):
    shards = suite_shards(plan, suite)
    if shard not in shards:
        raise SystemExit("suite=%s 里没有 shard %r（有：%s）"
                         % (suite, shard, ", ".join(sorted(shards)) or "无"))
    return shards[shard] or {}


def select(entries, spec):
    """shard 的 categories / tiers 都是「空 = 不限」，两个条件是交集。"""
    cats = set(spec.get("categories") or [])
    tiers = set(spec.get("tiers") or [])
    return [e for e in entries
            if (not cats or e.get("category") in cats)
            and (not tiers or e.get("tier") in tiers)]


# ---------------------------------------------------------------- 输出辅助
def append_summary(text):
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    if not path:
        return
    try:
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(text)
    except OSError:
        pass  # summary 写不进去不影响判定


def show(ids, limit=12):
    ids = list(ids)
    if len(ids) <= limit:
        return ", ".join(ids)
    return "%s …（共 %d 条）" % (", ".join(ids[:limit]), len(ids))


# ---------------------------------------------------------------- menu
def check_plan(plan, want_cats, want_tiers, problems):
    """plan 自身的不变量：菜单里的每个类目 / 档位都得有入口，预算为正。"""
    suites = plan.get("suites") or {}
    if not suites:
        problems.append("plan 里没有任何 suite")
        return
    covered = set()
    for suite, body in suites.items():
        shards = (body or {}).get("shards") or {}
        if not shards:
            problems.append("suite %s 没有 shard" % suite)
        for shard, spec in shards.items():
            cats = spec.get("categories") or []
            tiers = spec.get("tiers") or []
            for c in cats:
                if c not in want_cats:
                    problems.append("suite %s/%s 的 category %r 不在菜单里"
                                    % (suite, shard, c))
            for t in tiers:
                if t not in want_tiers:
                    problems.append("suite %s/%s 的 tier %r 不在菜单里"
                                    % (suite, shard, t))
            budget = spec.get("budget_minutes") or 0
            if not isinstance(budget, int) or budget <= 0:
                problems.append("suite %s/%s 的 budget_minutes 非正数：%r"
                                % (suite, shard, budget))
            if suite == "full":
                covered |= set(cats)
    full = (suites.get("full") or {}).get("shards") or {}
    if not full:
        problems.append("plan 里没有 suite=full")
    else:
        missing = sorted(set(want_cats) - covered)
        if missing:
            problems.append("suite=full 没覆盖这些类目：%s" % ", ".join(missing))


def cmd_menu(args):
    plan = load_json(args.plan)
    entries = active_tests(args.registry)
    if (plan.get("schema_version") or SCHEMA_VERSION) != SCHEMA_VERSION:
        print("::error::xn/ci.sh 的 plan schema_version=%r，本检查认 %d"
              % (plan.get("schema_version"), SCHEMA_VERSION))
        return 1

    menus = plan.get("menus") or {}
    want_cats = list(menus.get("categories") or [])
    want_tiers = list(menus.get("tiers") or [])
    suites = plan.get("suites") or {}
    suite = args.suite or plan.get("default_suite") or "all"

    cats = sorted({e["category"] for e in entries})
    tiers = sorted({e["tier"] for e in entries})
    counts = collections.Counter((e["category"], e["tier"]) for e in entries)

    problems = []
    unknown = [c for c in cats if c not in want_cats]
    missing = [c for c in want_cats if c not in cats]
    unknown_t = [t for t in tiers if t not in want_tiers]
    missing_t = [t for t in want_tiers if t not in tiers]
    if suite not in suites:
        problems.append("suite %r 不在 plan 里" % suite)
    check_plan(plan, want_cats, want_tiers, problems)

    rows = ["", "### 全套测试清单（上游 registry）", "",
            "| category | " + " | ".join(want_tiers) + " | 合计 |",
            "|---|" + "---|" * (len(want_tiers) + 1)]
    for c in want_cats:
        row = [counts.get((c, t), 0) for t in want_tiers]
        rows.append("| `%s` | %s | %d |" % (c, " | ".join(str(n) for n in row), sum(row)))
    append_summary("\n".join(rows) + "\n")

    if suite in suites:
        shards = (suites[suite] or {}).get("shards") or {}
        total = sum(len(select(entries, s)) for s in shards.values())
        append_summary("- suite `%s`：%d 片、应跑 **%d** 条（active 合计 %d）\n"
                       % (suite, len(shards), total, len(entries)))
        print("suite=%s：%d 片、应跑 %d 条" % (suite, len(shards), total))

    print("registry category：%s" % ", ".join(cats))
    print("registry tier    ：%s" % ", ".join(tiers))
    print("active 条目      ：%d" % len(entries))

    for label, vals in (("工作流没接的 category", unknown),
                        ("registry 里消失的 category", missing),
                        ("工作流没接的 tier", unknown_t),
                        ("registry 里消失的 tier", missing_t)):
        if vals:
            problems.append("%s：%s" % (label, ", ".join(vals)))

    if problems:
        print("::error::上游 registry 与本仓的 suite 菜单不一致；"
              "同步 .github/workflows/xn-tests.yml 与 xn/ci.sh")
        for p in problems:
            print("  - %s" % p)
        return 1
    print("菜单对拍通过：%s" % ", ".join(sorted(suites)))
    return 0


# ---------------------------------------------------------------- results
def cmd_results(args):
    plan = load_json(args.plan)
    entries = active_tests(args.registry)
    spec = shard_spec(plan, args.suite, args.shard)
    expected = select(entries, spec)
    expected_ids = {e["id"] for e in expected}

    runs = args.runs
    if not os.path.isdir(runs):
        print("没有 %s（unified 一条都没跑起来）；跳过覆盖校验" % runs)
        return 0
    if not os.path.exists(os.path.join(runs, "last-report.md")):
        print("有 %s 但没有 last-report.md（unified 被硬杀 / 没跑到汇总）；"
              "跳过覆盖校验" % runs)
        return 0

    actual = {}
    for path in glob.glob(os.path.join(runs, "*", "result.json")):
        try:
            with open(path, encoding="utf-8") as fh:
                result = json.load(fh)
        except (OSError, ValueError):
            continue
        tid = (result.get("test") or {}).get("id")
        if tid:
            actual[tid] = (result.get("run") or {}).get("status")

    missing = sorted(expected_ids - set(actual))
    extra = sorted(set(actual) - expected_ids)
    statuses = collections.Counter(actual.values())

    print("suite=%s/%s：应跑 %d 条，实际产出结果 %d 条（%s）" % (
        args.suite, args.shard, len(expected_ids), len(actual),
        "，".join("%s=%d" % kv for kv in sorted(statuses.items())) or "无"))

    failed = False
    if missing:
        msg = "以下条目被选中却没有 result.json：" + show(missing)
        if args.outcome == "success":
            print("::error::" + msg)
            failed = True
        else:
            print("::warning::" + msg)
    if extra:
        print("::warning::结果里有不在本次选择内的条目：" + show(extra))
    if not statuses or set(statuses) <= {"skip", "env-error"}:
        print("::warning::本次没有任何一条真正执行（hosted runner 缺环境 / 预算耗尽）")
    return 1 if failed else 0


# ---------------------------------------------------------------- 入口
def build_parser():
    parser = argparse.ArgumentParser(prog="ci_checks.py")
    sub = parser.add_subparsers(dest="cmd")

    p = sub.add_parser("menu", help="registry 与 suite 菜单对拍")
    p.add_argument("--registry", required=True)
    p.add_argument("--plan", required=True)
    p.add_argument("--suite", default="")
    p.set_defaults(func=cmd_menu)

    p = sub.add_parser("results", help="应跑条目与 result.json 对拍")
    p.add_argument("--registry", required=True)
    p.add_argument("--plan", required=True)
    p.add_argument("--suite", required=True)
    p.add_argument("--shard", required=True)
    p.add_argument("--runs", required=True)
    p.add_argument("--outcome", default="success",
                   choices=("success", "failure", "cancelled", "skipped"))
    p.set_defaults(func=cmd_results)
    return parser


def main(argv=None):
    parser = build_parser()
    args = parser.parse_args(argv)
    if not getattr(args, "func", None):
        parser.print_help()
        return 2
    try:
        return int(args.func(args))
    except SystemExit as exc:
        return int(exc.code or 0)


if __name__ == "__main__":
    sys.exit(main())
