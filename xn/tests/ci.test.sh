#!/usr/bin/env bash
# 离线自测全量 CI 驱动（`xn/ci.sh`）与两道硬检查（`xn/ci_checks.py`）。
#
#   ./xn/tests/ci.test.sh
#
# 不联网、不跑上游测试：用一个假的 upstream checkout（只有 `scripts/test/run.sh`
# 会 cat 一份假 registry）验证
#   1) suite 菜单 / shard 表 / 预算（full 覆盖六个 category，pgo 先编产物）；
#   2) suite → `run.sh` 参数的拼装（--category / --tier / --deadline-minutes /
#      --fetch / --skip-env-error / --sudo / --keep-going）；
#   3) 菜单与 `.github/workflows/xn-tests.yml` 的 options / matrix 不漂移；
#   4) check-menu / verify 的判定（少跑一条 → 红；unified 已失败 → 只告警）；
#   5) build 入口与 `xn.yml` 的调用名一致。
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"
ci="$root/xn/ci.sh"
wf="$root/.github/workflows/xn-tests.yml"
rel_wf="$root/.github/workflows/xn.yml"

fail=0
ok() { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1" >&2; fail=1; }
check() { # check <描述> <命令...>
	local what="$1"; shift
	if "$@"; then ok "$what"; else bad "$what"; fi
}
has() { # has <描述> <文件> <必须出现的字面串>
	check "$1" grep -qF -- "$3" "$2"
}
absent() { # absent <描述> <文件> <必须不出现的字面串>
	if grep -qF -- "$3" "$2"; then
		bad "$1（还出现：$3）"
	else
		ok "$1"
	fi
}

[[ -f "$ci" ]] || { echo "找不到 $ci" >&2; exit 2; }
[[ -f "$wf" ]] || { echo "找不到 $wf" >&2; exit 2; }
if ! command -v python3 >/dev/null 2>&1; then
	echo "ci.test.sh: 需要 python3（xn/ci_checks.py 与 JSON 断言）" >&2
	exit 2
fi

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
src="$tmp/src"
mkdir -p "$src/scripts/test"

# 假 registry：六个 category × 四个 tier 都有 active 条目（与上游 registry 同形）。
cat > "$tmp/registry.json" <<'JSON'
[
 {"id":"unit.a","category":"unit","tier":"pr","status":"active"},
 {"id":"unit.b","category":"unit","tier":"nightly","status":"active"},
 {"id":"smoke.a","category":"smoke","tier":"nightly","status":"active"},
 {"id":"e2e.a","category":"e2e","tier":"pr","status":"active"},
 {"id":"e2e.b","category":"e2e","tier":"nightly","status":"active"},
 {"id":"e2e.c","category":"e2e","tier":"manual","status":"active"},
 {"id":"bench.a","category":"bench","tier":"manual","status":"active"},
 {"id":"perf.a","category":"perf","tier":"manual","status":"active"},
 {"id":"perf.b","category":"perf","tier":"release","status":"active"},
 {"id":"pgo.a","category":"pgo","tier":"manual","status":"active"},
 {"id":"pgo.b","category":"pgo","tier":"release","status":"active"},
 {"id":"gone.x","category":"unit","tier":"pr","status":"archived"}
]
JSON
cat > "$src/scripts/test/run.sh" <<EOF
#!/usr/bin/env bash
cat "$tmp/registry.json"
EOF
chmod +x "$src/scripts/test/run.sh"

printf '== 1) suite 菜单与 shard 表\n'
menu="$("$ci" suites)"
for s in all full nightly pr release manual unit smoke e2e bench perf pgo; do
	if grep -qE "^$s[[:space:]]" <<<"$menu"; then
		ok "菜单里有 $s"
	else
		bad "菜单里没有 $s"
	fi
done
check "full 的 pgo 片预算 240（PGO 构建在预算之外）" \
	grep -qE '^full +pgo +categories=pgo tiers=不限 budget=240min' <<<"$menu"
check "full 的 perf 片预算 330" \
	grep -qE '^full +perf +categories=perf tiers=不限 budget=330min' <<<"$menu"
check "all 只有 core / e2e 两片（不含 bench/perf/pgo）" \
	test "$(grep -cE '^all +' <<<"$menu")" -eq 2

printf '\n== 2) plan：全量口径覆盖六个 category，菜单与 workflow 不漂移\n'
plan_json="$("$ci" plan --json)"
if PLAN="$plan_json" WF="$wf" python3 - <<'PY'
import json
import os
import re
import sys

plan = json.loads(os.environ["PLAN"])
wf = open(os.environ["WF"], encoding="utf-8").read()
ok = True


def check(cond, what):
    global ok
    print(("  ok   " if cond else "  FAIL ") + what)
    ok = ok and bool(cond)


suites = plan["suites"]
menus = plan["menus"]
check(sorted(suites) == sorted(
    "all full nightly pr release manual unit smoke e2e bench perf pgo".split()),
    "plan 有 12 个 suite")
check(suites["full"]["shards"].keys() == {
    "core", "e2e", "bench", "perf", "pgo"}, "full = core/e2e/bench/perf/pgo")
covered = set()
for shard in suites["full"]["shards"].values():
    covered |= set(shard["categories"])
check(covered == set(menus["categories"]),
      "full 覆盖 menus.categories 全部 %d 类" % len(menus["categories"]))
check(suites["all"]["shards"]["core"]["categories"] == ["unit", "smoke"],
      "all/core = unit + smoke")
check(suites["all"]["shards"]["e2e"]["categories"] == ["e2e"], "all/e2e = e2e")
check(suites["nightly"]["shards"]["core"]["tiers"] == ["nightly"],
      "nightly 按 tier 过滤")
check(suites["manual"]["shards"]["all"]["budget_minutes"] == 330,
      "manual 预算 330")
check(suites["pgo"]["shards"]["all"]["budget_minutes"] == 240, "pgo 预算 240")

# plan 里每个 shard 的类目 / 档位都得在菜单里，预算为正。
bad_specs = []
for suite, body in suites.items():
    for shard, spec in body["shards"].items():
        for c in spec["categories"]:
            if c not in menus["categories"]:
                bad_specs.append("%s/%s category %s" % (suite, shard, c))
        for t in spec["tiers"]:
            if t not in menus["tiers"]:
                bad_specs.append("%s/%s tier %s" % (suite, shard, t))
        if spec["budget_minutes"] <= 0:
            bad_specs.append("%s/%s budget" % (suite, shard))
check(not bad_specs, "plan 的类目 / 档位 / 预算都合法 %s" % (bad_specs or ""))

# workflow 的 options 与 plan 的 suite 一一对应。
opts = sorted(re.findall(r"^ {10}- ([a-z][a-z0-9]*)$", wf, re.M))
check(opts == sorted(suites),
      "xn-tests.yml 的 suite options == plan 的 suite 菜单（%s）" % " ".join(opts))
# full 的每一片都得在 matrix 里真的起 job，否则「全量」只跑一半。
for shard in suites["full"]["shards"]:
    check(('"shard":"%s"' % shard) in wf, "matrix 里有 full/%s 这条腿" % shard)

sys.exit(0 if ok else 1)
PY
then :; else fail=1; fi

printf '\n== 3) suite → run.sh 参数\n'
out="$("$ci" test --suite full --shard perf --src "$src" --dry-run)"
check "full/perf 走 --category perf" grep -q -- '--category perf' <<<"$out"
check "full/perf 预算 330" grep -q -- '--deadline-minutes 330' <<<"$out"
check "默认跟 latest（--fetch）" grep -q -- '--fetch' <<<"$out"
check "默认缺环境记 skip" grep -q -- '--skip-env-error' <<<"$out"
check "不带 --sudo 时是普通用户" grep -q 'run.sh run' <<<"$out"
out="$("$ci" test --suite full --shard pgo --src "$src" --sudo --keep-going --dry-run)"
check "pgo 片先编 control 产物" grep -q 'build-tuned all --profile pgo' <<<"$out"
check "pgo 片预算 240" grep -q -- '--deadline-minutes 240' <<<"$out"
check "加 --sudo 时套 sudo -E" grep -q 'sudo -E env' <<<"$out"
check "keep_going 透传" grep -q -- '--keep-going' <<<"$out"
out="$("$ci" test --suite manual --src "$src" --offline --strict-env --dry-run)"
check "manual 走 --tier manual" grep -q -- '--tier manual' <<<"$out"
check "--offline 不传 --fetch" bash -c '! grep -q -- "--fetch" <<<"$1"' _ "$out"
check "--strict-env 不传 --skip-env-error" \
	bash -c '! grep -q -- "--skip-env-error" <<<"$1"' _ "$out"
out="$("$ci" test --suite unit --src "$src" --dry-run)"
check "单片的 suite 默认 shard=all" grep -q 'shard=all' <<<"$out"

printf '\n== 4) 用法错误直接退 2\n'
rc=0; "$ci" test --suite nope --src "$src" --dry-run >/dev/null 2>&1 || rc=$?
check "未知 suite 退 2" test "$rc" -eq 2
rc=0; "$ci" test --suite full --shard nope --src "$src" --dry-run >/dev/null 2>&1 || rc=$?
check "未知 shard 退 2" test "$rc" -eq 2
rc=0; "$ci" test --suite full --src "$tmp/no-such-src" --dry-run >/dev/null 2>&1 || rc=$?
check "找不到上游 checkout 退 2" test "$rc" -eq 2

printf '\n== 5) check-menu：菜单漂移就红\n'
rc=0; "$ci" check-menu --suite full --src "$src" >/dev/null 2>&1 || rc=$?
check "registry 与菜单一致时退 0" test "$rc" -eq 0
cp "$tmp/registry.json" "$tmp/registry.ok"
python3 - "$tmp/registry.json" <<'PY'
import json, sys
path = sys.argv[1]
data = [e for e in json.load(open(path, encoding="utf-8")) if e["category"] != "pgo"]
json.dump(data, open(path, "w", encoding="utf-8"))
PY
rc=0; "$ci" check-menu --suite full --src "$src" >/dev/null 2>&1 || rc=$?
check "registry 少一个 category 时退 1" test "$rc" -eq 1
cp "$tmp/registry.ok" "$tmp/registry.json"

printf '\n== 6) verify：选中却没跑 → 红；unified 已失败 → 只告警\n'
runs="$src/target/test-runs"
mkdir -p "$runs/run-perf-a" "$runs/run-perf-b"
printf '# report\n' > "$runs/last-report.md"
printf '{"test":{"id":"perf.a"},"run":{"status":"pass"}}\n' > "$runs/run-perf-a/result.json"
printf '{"test":{"id":"perf.b"},"run":{"status":"skip"}}\n' > "$runs/run-perf-b/result.json"
rc=0; "$ci" verify --suite full --shard perf --src "$src" --outcome success >/dev/null 2>&1 || rc=$?
check "全跑齐时退 0" test "$rc" -eq 0
rc=0; "$ci" verify --suite full --shard core --src "$src" --outcome success >/dev/null 2>&1 || rc=$?
check "少跑条目 + unified 成功 → 退 1" test "$rc" -eq 1
rc=0; "$ci" verify --suite full --shard core --src "$src" --outcome failure >/dev/null 2>&1 || rc=$?
check "少跑条目 + unified 失败 → 退 0（不掩盖首错）" test "$rc" -eq 0
mv "$runs/last-report.md" "$tmp/last-report.md"
rc=0; "$ci" verify --suite full --shard core --src "$src" >/dev/null 2>&1 || rc=$?
check "没有 last-report.md 时跳过校验（退 0）" test "$rc" -eq 0
mv "$tmp/last-report.md" "$runs/last-report.md"

printf '\n== 7) build 入口（xn.yml 的调用名）\n'
out="$(INPUT_TAG=v1.2.3 INPUT_FEATURES=quic "$ci" build --src "$src" \
	--target x86_64-unknown-linux-gnu --flavor release --publish --dry-run)"
check "build 调 build.sh --flavors release" grep -q -- '--flavors release' <<<"$out"
check "build 透传 --publish" grep -q -- '--publish' <<<"$out"
check "build 从环境读 INPUT_TAG" grep -q -- '--tag v1.2.3' <<<"$out"
check "build 从环境读 INPUT_FEATURES" grep -q -- '--features quic' <<<"$out"
check "xn.yml 用同一个构建入口" grep -qF './xn/ci.sh build' "$rel_wf"
check "xn.yml 不再自己拼 build.sh 参数" \
	bash -c '! grep -qF "\"./xn/build.sh\" \"\${args[@]}\"" "$1"' _ "$rel_wf"

printf '\n== 8) test 的退出码：全部跳过降级、参数错误不吞\n'
runtime="$tmp/runtime-src"
mkdir -p "$runtime/scripts/test" "$runtime/target/test-runs/r"
printf '# report\n' > "$runtime/target/test-runs/last-report.md"
cat > "$runtime/scripts/test/run.sh" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
	check|doctor) exit 0 ;;
	run)
		printf '%s\n' "${XN_TEST_MSG:-}" >&2
		exit "${XN_TEST_EXIT:-0}"
		;;
esac
EOF
chmod +x "$runtime/scripts/test/run.sh"
rc=0
XN_TEST_EXIT=2 XN_TEST_MSG='run.sh run: 全部 3 条因环境不满足被跳过（换机器 / 装齐依赖后重跑）' \
	"$ci" test --suite unit --src "$runtime" --offline >/dev/null 2>&1 || rc=$?
check "退 2 且「全部跳过」→ 降级为 0" test "$rc" -eq 0
rc=0
XN_TEST_EXIT=2 XN_TEST_MSG='run.sh run: 未知选项 --nope' \
	"$ci" test --suite unit --src "$runtime" --offline >/dev/null 2>&1 || rc=$?
check "退 2 但不是「全部跳过」→ 仍按失败（2）" test "$rc" -eq 2
rc=0
XN_TEST_EXIT=1 XN_TEST_MSG='一条失败' \
	"$ci" test --suite unit --src "$runtime" --offline >/dev/null 2>&1 || rc=$?
check "有条目失败 → 退 1" test "$rc" -eq 1

printf '\n== 9) 自检 doctor 与真跑同范围（--category / --tier）\n'
# 不分片的 doctor 会把 pgo / perf 的缺环境算进 core 片的小结（2026-12-11 run 48704127890
# 的「26 条可跑 / 93 条缺环境」就是非 root + 全量口径叠加出来的）。
argvlog="$tmp/argv.log"
dsrc="$tmp/doctor-src"
mkdir -p "$dsrc/scripts/test" "$dsrc/target/test-runs/r"
printf '# report\n' > "$dsrc/target/test-runs/last-report.md"
cat > "$dsrc/scripts/test/run.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$XN_TEST_ARGV_LOG"
case "${1:-}" in
	doctor)
		if [ "${2:-}" = "--help" ]; then
			printf 'usage: run.sh doctor [--category {unit,smoke,e2e,bench,perf,pgo}] [--tier {...}]\n'
		fi
		;;
esac
exit 0
EOF
chmod +x "$dsrc/scripts/test/run.sh"
: > "$argvlog"
XN_TEST_ARGV_LOG="$argvlog" "$ci" test --suite all --shard core --src "$dsrc" --offline >/dev/null 2>&1
check "all/core 的 doctor 带 --category unit / smoke" \
	grep -qx -- 'doctor --category unit --category smoke' "$argvlog"
: > "$argvlog"
XN_TEST_ARGV_LOG="$argvlog" "$ci" test --suite manual --src "$dsrc" --offline >/dev/null 2>&1
check "manual 的 doctor 带 --tier manual" grep -qx -- 'doctor --tier manual' "$argvlog"
# 老上游的 doctor 没有 --category：不能因此把自检搞红。
: > "$argvlog"
mkdir -p "$tmp/old-src/scripts/test" "$tmp/old-src/target/test-runs/r"
printf '# report\n' > "$tmp/old-src/target/test-runs/last-report.md"
cat > "$tmp/old-src/scripts/test/run.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$XN_TEST_ARGV_LOG"
exit 0
EOF
chmod +x "$tmp/old-src/scripts/test/run.sh"
rc=0
XN_TEST_ARGV_LOG="$argvlog" "$ci" test --suite all --shard core --src "$tmp/old-src" --offline >/dev/null 2>&1 || rc=$?
check "上游 doctor 不认 --category 时退 0 且只调 doctor" test "$rc" -eq 0
check "老上游的 doctor 不带过滤器" grep -qx -- 'doctor' "$argvlog"

if ((fail)); then
	printf '\nci.test.sh: 有检查失败\n' >&2
	exit 1
fi
printf '\nci.test.sh: 全部通过\n'
