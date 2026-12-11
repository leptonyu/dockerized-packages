#!/usr/bin/env bash
#
# 全量 CI 驱动：suite / shard → 上游统一入口 `scripts/test/run.sh` 的参数，
# 外加 PGO 预处理、结果覆盖校验和构建入口。**口径只有这一处**。
#
# 为什么有这个脚本：xn-tests.yml 以前把「哪个 suite 跑哪些 category / tier、预算多少」
# 写在 YAML 的 case 里，改一次 CI 就得改 470 行 YAML，还没法离线测。现在两个
# workflow 都只调本脚本（`xn-tests.yml` 跑测试、`xn.yml` 走 `build`），
# suite 菜单漂移由 `xn/ci_checks.py` 对拍上游 registry。
#
# 用法：
#   ./xn/ci.sh suites
#   ./xn/ci.sh plan [--suite SUITE] [--shard SHARD] [--json]
#   ./xn/ci.sh test --suite SUITE [--shard SHARD] [--src DIR] [--sudo]
#                   [--keep-going] [--offline] [--strict-env]
#                   [--deadline-minutes N] [--skip-checks] [--skip-pgo-artifacts]
#                   [--dry-run]
#   ./xn/ci.sh check-menu --suite SUITE [--src DIR]
#   ./xn/ci.sh verify --suite SUITE [--shard SHARD] [--src DIR]
#                      [--outcome success|failure|cancelled|skipped]
#   ./xn/ci.sh report [--src DIR]
#   ./xn/ci.sh upstream-path [--src DIR] NAME   # 解析上游脚本（cargo-env.sh 等）的绝对路径
#   ./xn/ci.sh build [--target TRIPLE] [--flavor LIST] [--src DIR] [--publish]
#                    [--tag TAG] [--features LIST] [--dry-run] [-- <透传给 build.sh>]
#   ./xn/ci.sh repo [过滤词]
#
# suite 语义（与上游 `.github/workflows/test.yml` 的菜单一致）：
#   all       职能套件：core = unit+smoke，e2e = e2e（**不含** bench/perf/pgo）
#   full      全量：core / e2e / bench / perf / pgo 五片，覆盖 registry 全部 active 条目
#   nightly   按 tier=nightly 跑，分 core / e2e 两片
#   pr / release / manual   按 tier 跑（单片 all）
#   unit / smoke / e2e / bench / perf / pgo   按 category 跑（单片 all；pgo 先编产物）
#
# 每片的预算（`--deadline-minutes`，到点后未执行的条目记 skip）：
#   core / e2e / 职能单片 35 分钟；bench / perf 330；pgo 240（PGO 构建在预算之外，
#   job 的 6h 上限内最多再给 ~2h）。
#
# 环境约定：
#   * 上游 checkout 默认找 `xn/.cache/xn-src`（本地）或 `.cache/xn-src`（CI），
#     也可以用 `--src` / `XN_SRC` 指定；必须含 `scripts/test/run.sh`。
#   * hosted Linux 上 netns / TUN / eBPF 要 root：`--sudo` 用 `sudo -E` 跑统一入口，
#     并放行 git safe.directory（checkout 属于 runner 用户）。
#   * 默认 `--fetch`（dlc 跟 releases/latest）与 `--skip-env-error`（缺环境记 skip），
#     与 hosted runner 的口径一致；`--offline` / `--strict-env` 可改回严格模式。
#
# 退出码：0 = 通过（含「全部因环境跳过」降级为告警）；1 = 有条目失败；
#         2 = 用法 / 环境错误；其余透传上游 run.sh。
set -euo pipefail

self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$self_dir/.." && pwd)"
# 上游脚本路径解析（scripts/{base,ci,test}/ 与老布局兼容；见 xn/lib.sh）。
# shellcheck source=xn/lib.sh
source "$self_dir/lib.sh"

MENU_CATEGORIES="unit smoke e2e bench perf pgo"
MENU_TIERS="pr nightly release manual"
FUNCTIONAL_CATEGORIES="unit smoke e2e"
ALL_SUITES="all full nightly pr release manual unit smoke e2e bench perf pgo"

note() { printf 'xn/ci.sh: %s\n' "$*" >&2; }
die() { printf 'xn/ci.sh: %s\n' "$*" >&2; exit 2; }

usage() {
	# 文件头的注释块（到第一条非注释行为止）：不用维护行号范围。
	awk 'NR > 1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print; next } exit }' "${BASH_SOURCE[0]}"
}

# ---------------------------------------------------------------- suite 口径
suite_known() {
	case " $ALL_SUITES " in *" $1 "*) return 0 ;; esac
	return 1
}

shards_of() { # suite → shard 列表（每行一个）
	case "$1" in
		all|nightly) printf 'core\ne2e\n' ;;
		full) printf 'core\ne2e\nbench\nperf\npgo\n' ;;
		pr|release|manual|unit|smoke|e2e|bench|perf|pgo) printf 'all\n' ;;
		*) return 1 ;;
	esac
}

shard_valid() { # suite shard
	case " $(shards_of "$1" | tr '\n' ' ') " in
		*" $2 "*) return 0 ;;
	esac
	return 1
}

shard_categories() { # suite shard → 空格分隔（空 = 不限）
	case "$1:$2" in
		all:core|nightly:core|full:core) printf 'unit smoke\n' ;;
		all:e2e|nightly:e2e|full:e2e) printf 'e2e\n' ;;
		full:bench) printf 'bench\n' ;;
		full:perf) printf 'perf\n' ;;
		full:pgo) printf 'pgo\n' ;;
		unit:all|smoke:all|e2e:all|bench:all|perf:all|pgo:all) printf '%s\n' "$1" ;;
		*) printf '\n' ;;
	esac
}

shard_tiers() { # suite shard → 空格分隔（空 = 不限）
	case "$1:$2" in
		nightly:*) printf 'nightly\n' ;;
		pr:all|release:all|manual:all) printf '%s\n' "$1" ;;
		*) printf '\n' ;;
	esac
}

shard_budget() { # suite shard → 整轮预算（分钟）
	case "$2" in
		bench|perf) printf '330\n' ; return 0 ;;
		pgo) printf '240\n' ; return 0 ;;
		core|e2e) printf '35\n' ; return 0 ;;
	esac
	case "$1" in
		manual|bench|perf) printf '330\n' ;;
		pgo) printf '240\n' ;;
		*) printf '35\n' ;;
	esac
}

needs_pgo_artifacts() { # suite shard
	case " $(shard_categories "$1" "$2") " in
		*" pgo "*) return 0 ;;
	esac
	return 1
}

# ---------------------------------------------------------------- plan
json_list() {
	local out="" item
	for item in "$@"; do
		out="${out:+$out, }\"$item\""
	done
	printf '[%s]' "$out"
}

plan_json() {
	local suite shard first_suite=1 first_shard
	printf '{\n'
	printf '  "schema_version": 1,\n'
	printf '  "default_suite": "all",\n'
	printf '  "menus": {"tiers": %s, "categories": %s},\n' \
		"$(json_list $MENU_TIERS)" "$(json_list $MENU_CATEGORIES)"
	printf '  "functional": %s,\n' "$(json_list $FUNCTIONAL_CATEGORIES)"
	printf '  "suites": {'
	for suite in $ALL_SUITES; do
		[ "$first_suite" -eq 1 ] || printf ','
		first_suite=0
		printf '\n    "%s": {"shards": {' "$suite"
		first_shard=1
		for shard in $(shards_of "$suite"); do
			[ "$first_shard" -eq 1 ] || printf ','
			first_shard=0
			printf '\n      "%s": {"categories": %s, "tiers": %s, "budget_minutes": %s}' \
				"$shard" "$(json_list $(shard_categories "$suite" "$shard"))" \
				"$(json_list $(shard_tiers "$suite" "$shard"))" \
				"$(shard_budget "$suite" "$shard")"
		done
		printf '\n    }}'
	done
	printf '\n  }\n}\n'
}

cmd_plan() {
	local suite="" shard="" json=false cats tiers
	while [ $# -gt 0 ]; do
		case "$1" in
			--suite) suite="$2"; shift 2 ;;
			--shard) shard="$2"; shift 2 ;;
			--json) json=true; shift ;;
			-h|--help) usage; exit 0 ;;
			*) die "plan: 未知参数 $1" ;;
		esac
	done
	if $json; then
		plan_json
		return 0
	fi
	if [ -n "$suite" ]; then
		suite_known "$suite" || die "plan: 未知 suite：${suite}（见 ./xn/ci.sh suites）"
		if [ -n "$shard" ]; then
			shard_valid "$suite" "$shard" || die "plan: suite=$suite 没有 shard=$shard"
		fi
	fi
	printf '%-8s %-6s %s\n' suite shard '口径（每行 = 一个 job 分片）'
	for s in $ALL_SUITES; do
		if [ -n "$suite" ] && [ "$s" != "$suite" ]; then continue; fi
		for sh in $(shards_of "$s"); do
			if [ -n "$shard" ] && [ "$sh" != "$shard" ]; then continue; fi
			cats="$(shard_categories "$s" "$sh")"
			tiers="$(shard_tiers "$s" "$sh")"
			printf '%-8s %-6s categories=%s tiers=%s budget=%smin\n' \
				"$s" "$sh" "${cats:-不限}" "${tiers:-不限}" \
				"$(shard_budget "$s" "$sh")"
		done
	done
}

cmd_suites() {
	printf 'suite 菜单（与上游 test.yml 一致，另有本仓的 full / all 口径）：\n'
	printf '  all      职能套件：unit + smoke + e2e（不含 bench / perf / pgo）\n'
	printf '  full     全量：registry 全部 active 条目（unit+smoke / e2e / bench / perf / pgo）\n'
	printf '  nightly  按 tier=nightly 跑（core / e2e 两片）\n'
	printf '  pr       pr 档（单片）\n'
	printf '  release  release 档（单片）\n'
	printf '  manual   manual 档（单片，含 perf / bench 测量台）\n'
	printf '  unit / smoke / e2e / bench / perf / pgo  按 category 跑（单片）\n'
	printf '\n'
	cmd_plan
}

# ---------------------------------------------------------------- src / 报告
resolve_src() { # [--src] → 绝对路径
	local s="${1:-${XN_SRC:-}}"
	if [ -z "$s" ]; then
		if [ -f "$self_dir/.cache/xn-src/scripts/test/run.sh" ]; then
			s="$self_dir/.cache/xn-src"
		elif [ -f "$repo_root/.cache/xn-src/scripts/test/run.sh" ]; then
			s="$repo_root/.cache/xn-src"
		fi
	fi
	[ -n "$s" ] || die "找不到上游 xn checkout：用 --src 或 XN_SRC 指定（本地默认 xn/.cache/xn-src）"
	[ -f "$s/scripts/test/run.sh" ] || die "$s 里没有 scripts/test/run.sh（不是上游 xn checkout？）"
	( cd "$s" && pwd -P )
}

print_report() { # $1 = src
	local report="$1/target/test-runs/last-report.md"
	if [ ! -f "$report" ]; then
		echo "没有 ${report}（测试没跑到汇总就退出了）"
		return 0
	fi
	echo "::group::$report"
	cat "$report"
	echo "::endgroup::"
}

cmd_report() {
	local src_arg=""
	while [ $# -gt 0 ]; do
		case "$1" in
			--src) src_arg="$2"; shift 2 ;;
			-h|--help) usage; exit 0 ;;
			*) die "report: 未知参数 $1" ;;
		esac
	done
	print_report "$(resolve_src "$src_arg")"
}

# ---------------------------------------------------------------- PGO 产物
prepare_pgo_artifacts() { # $1 = src
	local src="$1" tuned run_dir workload workload_rel
	tuned="$(xn_build_tuned "$src")" || die "上游 checkout 里没有 build-tuned.sh（找过 scripts/ci/ 与 scripts/）"
	workload_rel="$(xn_upstream_find "$src" tune-workload.sh scripts/test scripts)" || \
		die "上游 checkout 里没有 tune-workload.sh（找过 scripts/test/ 与 scripts/）"
	workload="$src/$workload_rel --profile --dns"
	note "== PGO 预处理：build-tuned（control + 优化产物）"
	# llvm-profdata 用 rustup 的 llvm-tools，版本与 rustc 一致。
	( cd "$src" && rustup component add llvm-tools-preview )
	# 用运行期负载采 profile（与 release.sh --tuned 同链路）；**不用 --tests**：
	# nextest 每个用例一个进程，core 子集实测 1875 个 10 MB 的 profraw ≈ 18 GB，
	# hosted runner 的盘放不下。pgo.tests.* 仍会在同一片里跑正确性。
	( cd "$src" && "./$tuned" all --profile pgo --no-bolt --control --workload "$workload" )
	run_dir="$(ls -dt "$src"/target/tune/*/ 2>/dev/null | head -1 || true)"
	[ -n "$run_dir" ] || die "build-tuned 没有产出 target/tune/<run>/"
	[ -f "${run_dir%/}/02-optimize/xn.control" ] || \
		die "PGO 产物不完整：缺 ${run_dir%/}/02-optimize/xn.control"
	export XN_PGO_RUN_DIR="${run_dir%/}"
	note "PGO 产物：$XN_PGO_RUN_DIR"
}

# ---------------------------------------------------------------- test
cmd_test() {
	local suite="" shard="" src_arg="" use_sudo=false keep_going=false offline=false
	local strict=false deadline="" dry=false skip_checks=false skip_pgo=false
	while [ $# -gt 0 ]; do
		case "$1" in
			--suite) suite="$2"; shift 2 ;;
			--shard) shard="$2"; shift 2 ;;
			--src) src_arg="$2"; shift 2 ;;
			--sudo) use_sudo=true; shift ;;
			--keep-going) keep_going=true; shift ;;
			--offline) offline=true; shift ;;
			--strict-env) strict=true; shift ;;
			--deadline-minutes) deadline="$2"; shift 2 ;;
			--dry-run) dry=true; shift ;;
			--skip-checks) skip_checks=true; shift ;;
			--skip-pgo-artifacts) skip_pgo=true; shift ;;
			-h|--help) usage; exit 0 ;;
			*) die "test: 未知参数 $1" ;;
		esac
	done
	[ -n "$suite" ] || die "test: 需要 --suite（见 ./xn/ci.sh suites）"
	suite_known "$suite" || die "test: 未知 suite：$suite"
	[ -n "$shard" ] || shard="$(shards_of "$suite" | sed -n 1p)"
	shard_valid "$suite" "$shard" || \
		die "test: suite=$suite 没有 shard=${shard}（有：$(shards_of "$suite" | tr '\n' ' ')）"
	[ -n "$deadline" ] || deadline="$(shard_budget "$suite" "$shard")"

	local src runsh cats tiers args
	src="$(resolve_src "$src_arg")"
	runsh="$src/scripts/test/run.sh"
	cats="$(shard_categories "$suite" "$shard")"
	tiers="$(shard_tiers "$suite" "$shard")"

	args=(run)
	local c t
	for c in $cats; do args+=(--category "$c"); done
	for t in $tiers; do args+=(--tier "$t"); done
	args+=(--deadline-minutes "$deadline")
	$offline || args+=(--fetch)
	$strict || args+=(--skip-env-error)
	$keep_going && args+=(--keep-going)

	note "suite=$suite shard=$shard 预算=${deadline}min"
	note "src=$src"
	if $dry; then
		printf '[dry-run] suite=%s shard=%s budget=%s\n' "$suite" "$shard" "$deadline"
		printf '[dry-run] categories=%s tiers=%s\n' "${cats:-（不限）}" "${tiers:-（不限）}"
		$skip_checks || printf '[dry-run] %s check\n[dry-run] %s doctor\n' "$runsh" "$runsh"
		if needs_pgo_artifacts "$suite" "$shard" && ! $skip_pgo; then
			printf '[dry-run] build-tuned all --profile pgo --no-bolt --control\n'
		fi
		if $use_sudo; then
			printf '[dry-run] sudo -E env ... %s %s\n' "$runsh" "${args[*]}"
		else
			printf '[dry-run] %s %s\n' "$runsh" "${args[*]}"
		fi
		return 0
	fi

	# 自检与真跑共用的身份前缀：hosted Linux 上的 netns / TUN / eBPF / perf rig 只有 root
	# 能做；eBPF 条目会由 run.sh 解析到 env:vm-linux（特权 Alpine 容器）。checkout 属于
	# runner 用户，root 跑 git（result.json 的 git_sha 等）要先放行 safe.directory。
	# 空数组用 ${prefix[@]+...} 展开：macOS 的 bash 3.2 在 set -u 下会报 unbound。
	local prefix=()
	if $use_sudo; then
		prefix=(sudo -E env "PATH=$PATH" "HOME=$HOME" "XN_SCCACHE=${XN_SCCACHE:-off}"
			"GIT_CONFIG_COUNT=1"
			"GIT_CONFIG_KEY_0=safe.directory" "GIT_CONFIG_VALUE_0=$src")
	fi

	if ! $skip_checks; then
		note "== 上游自检：run.sh check / doctor"
		( cd "$src" && "$runsh" check )
		# doctor 必须与真跑**同身份、同范围**：
		#   * 身份：非 root 的 Linux 上 netns / veth / TUN / tc / eBPF 条目全被算成缺环境
		#     （2026-12-11 run 48704127890 的日志因此是「26 条可跑 / 93 条缺环境」，而统一
		#     入口其实是 `sudo -E` 跑的，真跑时它们大多能跑）；
		#   * 范围：不分片会把 pgo / perf / bench 的缺环境算进 core 片的小结里。
		# 老版本上游的 doctor 没有 --category / --tier（探测后再传，别把自检搞红）。
		local docargs=(doctor)
		if "$runsh" doctor --help 2>/dev/null | grep -q -- '--category'; then
			for c in $cats; do docargs+=(--category "$c"); done
			for t in $tiers; do docargs+=(--tier "$t"); done
		fi
		( cd "$src" && ${prefix[@]+"${prefix[@]}"} "$runsh" "${docargs[@]}" )
	fi

	if needs_pgo_artifacts "$suite" "$shard" && ! $skip_pgo; then
		prepare_pgo_artifacts "$src"
	fi

	local cmd log_file code
	if $use_sudo; then
		cmd=("${prefix[@]}" "$runsh" "${args[@]}")
	else
		cmd=("$runsh" "${args[@]}")
	fi

	log_file="$(mktemp)"
	note "== 执行：${cmd[*]}"
	set +e
	( cd "$src" && "${cmd[@]}" ) 2>&1 | tee "$log_file"
	code=${PIPESTATUS[0]}
	set -e

	# 整类都因环境不满足被跳过是 hosted runner 的正常情况（没有 apk / qemu）；
	# 脚本退 2 是为了防假绿，这里降级成告警。但参数 / 用法错误也退 2，必须先确认
	# 输出里确实有「全部跳过」，否则会把「一条没跑」吞成绿色。
	if [ "$code" -eq 2 ]; then
		if grep -q '全部 .* 条因环境不满足被跳过' "$log_file"; then
			echo "::warning::$suite/$shard 的条目全部因环境不满足被跳过（hosted runner 没有 apk/qemu）"
			code=0
		else
			echo "::error::run.sh 退 2，但不是「全部跳过」（多半是参数/用法错误），按失败处理"
		fi
	fi

	print_report "$src"
	rm -f "$log_file"
	exit "$code"
}

# ---------------------------------------------------------------- check-menu
cmd_check_menu() {
	local suite="" src_arg=""
	while [ $# -gt 0 ]; do
		case "$1" in
			--suite) suite="$2"; shift 2 ;;
			--src) src_arg="$2"; shift 2 ;;
			-h|--help) usage; exit 0 ;;
			*) die "check-menu: 未知参数 $1" ;;
		esac
	done
	local src; src="$(resolve_src "$src_arg")"
	local registry plan rc=0
	registry="$(mktemp)"
	plan="$(mktemp)"
	( cd "$src" && "$src/scripts/test/run.sh" list --json ) > "$registry"
	plan_json > "$plan"
	python3 "$self_dir/ci_checks.py" menu --registry "$registry" --plan "$plan" \
		--suite "$suite" || rc=$?
	rm -f "$registry" "$plan"
	return $rc
}

# ---------------------------------------------------------------- upstream-path
cmd_upstream_path() {
	local src_arg="" name=""
	while [ $# -gt 0 ]; do
		case "$1" in
			--src) src_arg="$2"; shift 2 ;;
			--) shift; break ;;
			-h|--help) usage; exit 0 ;;
			-*) die "upstream-path: 未知参数 $1" ;;
			*) name="$1"; shift ;;
		esac
	done
	[ -n "$name" ] || die "upstream-path: 需要脚本名（如 cargo-env.sh）"
	local src rel
	src="$(resolve_src "$src_arg")"
	rel="$(xn_upstream_find "$src" "$name" scripts/ci scripts/test scripts/base scripts "")" || \
		die "上游 checkout 里没有 ${name}（找过 scripts/{ci,test,base}/、scripts/、仓库根）：$src"
	printf '%s\n' "$src/$rel"
}

# ---------------------------------------------------------------- verify
cmd_verify() {
	local suite="" shard="" src_arg="" outcome="success"
	while [ $# -gt 0 ]; do
		case "$1" in
			--suite) suite="$2"; shift 2 ;;
			--shard) shard="$2"; shift 2 ;;
			--src) src_arg="$2"; shift 2 ;;
			--outcome) outcome="$2"; shift 2 ;;
			-h|--help) usage; exit 0 ;;
			*) die "verify: 未知参数 $1" ;;
		esac
	done
	[ -n "$suite" ] || die "verify: 需要 --suite"
	suite_known "$suite" || die "verify: 未知 suite：$suite"
	[ -n "$shard" ] || shard="$(shards_of "$suite" | sed -n 1p)"
	shard_valid "$suite" "$shard" || die "verify: suite=$suite 没有 shard=$shard"
	local src registry plan rc=0
	src="$(resolve_src "$src_arg")"
	registry="$(mktemp)"
	plan="$(mktemp)"
	( cd "$src" && "$src/scripts/test/run.sh" list --json ) > "$registry"
	plan_json > "$plan"
	python3 "$self_dir/ci_checks.py" results --registry "$registry" --plan "$plan" \
		--suite "$suite" --shard "$shard" --runs "$src/target/test-runs" \
		--outcome "$outcome" || rc=$?
	rm -f "$registry" "$plan"
	return $rc
}

# ---------------------------------------------------------------- build
cmd_build() {
	local src_arg="" target="" flavor="" publish=false tag="${INPUT_TAG:-}"
	local features="${INPUT_FEATURES:-}" dry=false
	while [ $# -gt 0 ]; do
		case "$1" in
			--src) src_arg="$2"; shift 2 ;;
			--target) target="$2"; shift 2 ;;
			--flavor|--flavors) flavor="$2"; shift 2 ;;
			--publish) publish=true; shift ;;
			--tag) tag="$2"; shift 2 ;;
			--features) features="$2"; shift 2 ;;
			--dry-run) dry=true; shift ;;
			--) shift; break ;;
			-h|--help) usage; exit 0 ;;
			*) die "build: 未知参数 $1" ;;
		esac
	done
	local src args cmd extra
	src="$(resolve_src "$src_arg")"
	args=(--src "$src")
	[ -n "$target" ] && args+=(--target "$target")
	[ -n "$flavor" ] && args+=(--flavors "$flavor")
	[ -n "$tag" ] && args+=(--tag "$tag")
	[ -n "$features" ] && args+=(--features "$features")
	$publish && args+=(--publish)
	for extra in "$@"; do args+=("$extra"); done
	cmd=(bash "$self_dir/build.sh" "${args[@]}")
	if $dry; then
		printf '[dry-run]'
		printf ' %q' "${cmd[@]}"
		printf '\n'
		return 0
	fi
	( cd "$repo_root" && "${cmd[@]}" )
}

# ---------------------------------------------------------------- repo
cmd_repo() {
	bash "$self_dir/tests/run-all.sh" "$@"
}

# ---------------------------------------------------------------- dispatch
[ $# -gt 0 ] || { usage; exit 2; }
sub="$1"
shift
case "$sub" in
	suites) cmd_suites "$@" ;;
	plan) cmd_plan "$@" ;;
	test) cmd_test "$@" ;;
	check-menu) cmd_check_menu "$@" ;;
	verify) cmd_verify "$@" ;;
	upstream-path) cmd_upstream_path "$@" ;;
	report) cmd_report "$@" ;;
	build) cmd_build "$@" ;;
	repo) cmd_repo "$@" ;;
	-h|--help|help) usage ;;
	*) die "未知子命令：${sub}（见 ./xn/ci.sh --help）" ;;
esac
