#!/usr/bin/env bash
# 离线自测「测试 XN」workflow（.github/workflows/xn-tests.yml）：
#   1) suite 菜单与上游 `../rust/xn` 的 test.yml 一致（4 tier + 6 category + all + full）；
#   2) 驱动逻辑在 `xn/ci.sh`：workflow 只传 --suite/--shard，不再自己拼 run.sh 参数；
#   3) 布局：本仓库检出在根、上游检出到 .cache/xn-src（与 xn.yml 一致）；
#   4) full 五片在 matrix 里各起一条腿，职能套件仍带 macOS 腿；
#   5) 全套口径的两道硬检查（check-menu / verify）与报告 / artifact 步骤齐全。
#
#   ./xn/tests/workflow-tests.test.sh
#
# 只做静态检查（grep yml），不联网、不跑 action；改 workflow 时的回归网。
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
wf="$here/../../.github/workflows/xn-tests.yml"
ci="$here/../ci.sh"

fail=0
check() { # check <描述> <命令...>
	local what="$1"; shift
	if "$@"; then
		printf '  ok   %s\n' "$what"
	else
		printf '  FAIL %s\n' "$what" >&2
		fail=1
	fi
}
has() { # has <描述> <必须出现的字面串>
	check "$1" grep -qF -- "$2" "$wf"
}
absent() { # absent <描述> <必须不出现的字面串>
	local what="$1" pat="$2"
	if grep -qF -- "$pat" "$wf"; then
		printf '  FAIL %s（workflow 里还有：%s）\n' "$what" "$pat" >&2
		fail=1
	else
		printf '  ok   %s\n' "$what"
	fi
}

[[ -f "$wf" ]] || { echo "找不到 $wf" >&2; exit 2; }
[[ -x "$ci" ]] || { echo "找不到 ${ci}（驱动脚本）" >&2; exit 2; }

printf '== 1) suite 菜单与上游 test.yml 对齐（另有 full）\n'
# options 是 YAML 里唯一的「裸列表项」；matrix include 是 JSON，不会被这条 sed 选中。
opts="$(sed -n 's/^ *- \([a-z][a-z0-9]*\)$/\1/p' "$wf" | sort | tr '\n' ' ')"
check "12 个 suite 选项（all + full + 4 tier + 6 category）" \
	test "$opts" = "all bench e2e full manual nightly perf pgo pr release smoke unit "
has "suite 是 choice" 'type: choice'
has "默认 suite=all" 'default: all'
has "full 描述写明是全量" 'full=全量'
has "keep_going 开关" 'keep_going:'
has "keep_going 默认 true" 'default: true'
# 唯一入口是手动 dispatch：上游 test.yml 也把自动触发全关了。
absent "没有 push 自动触发" '  push:'
absent "没有 pull_request 自动触发" '  pull_request:'
absent "没有 schedule 自动触发" '  schedule:'
absent "旧 mode 菜单已删除" 'inputs.mode'
absent "不再调旧的 all.sh" 'scripts/test/all.sh'

printf '\n== 2) 驱动逻辑在 xn/ci.sh，workflow 只传 suite / shard\n'
has "菜单对拍（registry ↔ xn/ci.sh）" './xn/ci.sh check-menu'
has "统一执行入口" 'args=(test --suite "$SUITE" --shard "$SHARD"'
has "覆盖校验" './xn/ci.sh verify'
has "汇总打印" './xn/ci.sh report'
has "Linux 腿加 --sudo（root 跑 netns / eBPF）" 'args+=(--sudo)'
has "按 RUNNER_OS 区分" 'if [[ "$RUNNER_OS" == "Linux" ]]'
has "keep_going 透传" 'args+=(--keep-going)'
absent "workflow 不再自己拼 --category" 'args+=(--category'
absent "workflow 不再自己算预算" 'budget='
# 注释里可以提 build-tuned，可执行部分不能再自己调。
check "workflow 不再直接跑 build-tuned（在 ci.sh 里）" \
	bash -c '! sed "/^[[:space:]]*#/d" "$1" | grep -qF "build-tuned.sh"' _ "$wf"
absent "不再传已删除的 --fetch-latest 别名" '--fetch-latest'

printf '\n== 3) 布局：上游检出到 .cache/xn-src，本仓库在根\n'
has "检出本仓库（驱动脚本）" 'name: Checkout this repository'
has "上游检出到 .cache/xn-src" 'path: .cache/xn-src'
has "XN_SRC 指向上游 checkout" 'XN_SRC: ${{ github.workspace }}/.cache/xn-src'
has "rust-toolchain 从上游读" '.cache/xn-src/rust-toolchain.toml'
# sudo 跑完会把 target 写成 root 所有，后面的非 root 步骤要能读。
has "root 跑完还回 workspace 所有权" 'sudo chown -R'
has "覆盖校验读 .cache/xn-src 里的结果" '--src "$XN_SRC"'
has "本仓库离线测试仍跑" 'xn/tests/run-all.sh'

printf '\n== 4) full 五片各起一条腿，职能套件带 macOS\n'
# matrix.include 要数组；表达式本身返回 JSON 字符串，少了 fromJSON 会在展开 job 图时
# 直接失败（44483912654：repo tests 正常、upstream job 没被创建）。
has "matrix include 用 fromJSON 解成数组" 'include: ${{ fromJSON('
for shard in core e2e bench perf pgo; do
	has "full matrix 有 $shard 片" "\"shard\":\"$shard\""
done
has "职能套件有 macOS 腿" '"runner":"macos-15","arch":"aarch64","shard":"core"'
has "aarch64 两条分片共用并发组串行" "matrix.arch == 'aarch64' && 'macos' || matrix.shard"
has "smoke / pgo 只起 Linux 腿" "inputs.suite == 'smoke' || inputs.suite == 'pgo'"
# 职能套件分片后实测 ~28min，40 是硬上限；bench / perf / pgo 才要 6h。
has "职能 40min / 其余 360min" '&& 360 || 40'
absent "没有照抄 self-hosted 的 1440" 'timeout-minutes: 1440'
absent "没有照抄 self-hosted runner 标签" 'runs-on: [self-hosted'
has "只给测量类装 iperf3" "matrix.shard == 'bench' || matrix.shard == 'perf'"

printf '\n== 4b) macOS 腿补 Linux 客机环境（qemu + zig + zigbuild）\n'
# 上游 `env:vm-linux` 在 macOS 上是 qemu + Alpine 客机；不装 qemu 时 79 条 Linux-only
# 条目全是 ENV-ERROR。hosted macOS 没有 HVF，linux-vm.sh 会回落 TCG。
has "macOS 腿装 qemu / zig / cargo-zigbuild" 'brew install qemu zig cargo-zigbuild'
has "macOS 腿补 guest 的 aarch64-linux std" \
	'rustup target add --toolchain "$toolchain" aarch64-unknown-linux-gnu'
has "客机工具链只在 macOS 腿装" "if: runner.os == 'macOS'"

printf '\n== 5) 全套口径的两道硬检查\n'
has "清点上游 registry 的 category / tier" 'name: Detect full test suite'
has "结果覆盖校验" 'name: Verify full-suite coverage'
has "unified 失败时只告警（不掩盖首错）" 'RUN_OUTCOME: ${{ steps.unified.outcome }}'
check "check-menu 在测试之前" bash -c '
	awk "/name: Detect full test suite/{a=NR} /name: Run unified tests/{b=NR} END{exit !(a && b && a < b)}" "$1"' _ "$wf"

printf '\n== 6) 报告与 artifact\n'
has "汇总打包再传（带 shard）" \
	'xn-test-logs-${{ inputs.suite }}-${{ matrix.arch }}-${{ matrix.shard }}.tar.gz'
has "打包上游结果目录" '-C .cache/xn-src target/test-runs'
has "上传 artifact" 'uses: actions/upload-artifact'

if [[ "$fail" -ne 0 ]]; then
	printf '\nworkflow-tests: 有检查失败\n' >&2
	exit 1
fi
printf '\nworkflow-tests: 全部通过\n'
