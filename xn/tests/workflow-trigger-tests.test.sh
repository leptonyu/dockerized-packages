#!/usr/bin/env bash
# 离线自测「发布 XN」workflow 到「测试 XN」的接力：
#   本轮真的编东西（check 判定 changed=true）时，`trigger-tests` 用同仓库
#   `workflow_dispatch`（GITHUB_TOKEN + actions: write）并发派发 xn-tests.yml（suite=all）。
#
#   ./xn/tests/workflow-trigger-tests.test.sh
#
# 只做静态检查（grep yml），不联网、不跑 action；改 workflow 时的回归网。
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
wf="$here/../../.github/workflows/xn.yml"
tests_wf="$here/../../.github/workflows/xn-tests.yml"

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
has() { # has <文件> <描述> <必须出现的字面串>
	local f="$1" what="$2" pat="$3"
	check "$what" grep -qF -- "$pat" "$f"
}
has_in() { # has_in <块> <描述> <必须出现的字面串>
	local block="$1" what="$2" pat="$3"
	check "$what" grep -qF -- "$pat" <<<"$block"
}
absent_in() { # absent_in <块> <描述> <必须不出现的字面串>
	local block="$1" what="$2" pat="$3"
	if grep -qF -- "$pat" <<<"$block"; then
		printf '  FAIL %s（块里还有：%s）\n' "$what" "$pat" >&2
		fail=1
	else
		printf '  ok   %s\n' "$what"
	fi
}

[[ -f "$wf" ]] || { echo "找不到 $wf" >&2; exit 2; }
[[ -f "$tests_wf" ]] || { echo "找不到 $tests_wf" >&2; exit 2; }

# trigger-tests 是 check 之后、x86_64 构建之前的独立 job：按顶层 job key（两格缩进）切块。
job_block="$(awk '
	/^  trigger-tests:$/ { want = 1 }
	want { print }
	want && /^  [a-z][a-z0-9_-]*:$/ && !/^  trigger-tests:$/ { exit }
' "$wf")"
check "提取到 trigger-tests job" test -n "$job_block"
# 注释里提到上游 SHA / ref 是说明文字；可执行部分才决定行为。
job_code="$(sed '/^[[:space:]]*#/d' <<<"$job_block")"

printf '== 1) 触发时机：真的编东西才按，且不挡构建\n'
has_in "$job_code" "trigger-tests 等 check 成功" "needs.check.result == 'success'"
has_in "$job_code" "只在 changed=true（本轮要编）时触发" \
	"needs.check.outputs.changed == 'true'"
check "没有任何 job 等 trigger-tests（与构建并发）" \
	bash -c '! grep -qE "needs:.*trigger-tests" "$1"' _ "$wf"
# compare=only / 标记全命中时 changed=false，天然不触发；这个 job 不该再自己看 compare。
absent_in "$job_code" "不依赖 compare 输入（changed 已经覆盖）" 'inputs.compare'

printf '\n== 2) 派发方式：同仓库 workflow_dispatch + GITHUB_TOKEN\n'
has_in "$job_code" "用 GITHUB_TOKEN（不占 PAT）" \
	'GH_TOKEN: ${{ secrets.GITHUB_TOKEN }}'
has_in "$job_code" "gh workflow run xn-tests.yml" \
	'gh workflow run xn-tests.yml --repo "$GITHUB_REPOSITORY" --field suite=all'
has_in "$job_code" "summary 里给进度链接" \
	'actions/workflows/xn-tests.yml'
# dispatch 的 inputs 会显示在本 public 仓库的 run 页面上：上游 SHA / ref 不能传过去。
absent_in "$job_code" "不传 xn_ref（上游分支名不进 public run）" 'xn_ref'
absent_in "$job_code" "不传上游 SHA" 'needs.check.outputs.sha'
absent_in "$job_code" "不传上游 ref" 'needs.check.outputs.ref'

printf '\n== 3) 失败不吞、但也不拖红发布\n'
has_in "$job_code" "重试 3 次" 'for i in 1 2 3; do'
has_in "$job_code" "重试间隔" 'sleep $((i * 5))'
has_in "$job_code" "最终失败打 ::warning::（发布本身没受影响）" \
	'::warning::触发 xn-tests.yml 失败'
check "最终失败不 exit 1" bash -c '! grep -qF "exit 1" <<<"$1"' _ "$job_code"
has_in "$job_code" "失败时给出手动入口" \
	'https://github.com/${GITHUB_REPOSITORY}/actions/workflows/xn-tests.yml'

printf '\n== 4) 测试 workflow 这一侧仍接受 dispatch\n'
has "$tests_wf" "xn-tests.yml 仍有 workflow_dispatch" 'workflow_dispatch:'
has "$tests_wf" "suite 默认 all（派发不用另传）" 'default: all'
check "xn-tests.yml 仍不挂 push / pull_request / schedule" \
	bash -c '! grep -qE "^  (push|pull_request|schedule):" "$1"' _ "$tests_wf"

if ((fail)); then
	printf '\n失败：发布 workflow 不再在编译时自动触发 xn-tests.yml\n' >&2
	exit 1
fi
printf '\n通过：编译的那一轮会并发触发 xn-tests.yml\n'
