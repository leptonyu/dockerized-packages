#!/usr/bin/env bash
# 离线自测「上游脚本布局」解析：xn/lib.sh + `xn/ci.sh upstream-path`。
#
#   ./xn/tests/upstream-layout.test.sh
#
# 背景：上游 2026-12 把脚本收进 scripts/{base,ci,test}/，根 release.sh 变成只转发的
# 公开入口；老 ref 还是平铺。本仓库要同时能跑两代布局，写死路径就会像这次一样红：
#   Run set -euo pipefail
#   上游 checkout 里没有 scripts/cargo-env.sh
#
# 这里用假 checkout 覆盖「新布局 / 老布局 / 混用」，并检查仓库里没人再写死平铺路径。
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
root="$(cd "$here/../.." && pwd)"
lib="$root/xn/lib.sh"
ci="$root/xn/ci.sh"

fail=0
ok() { printf '  ok   %s\n' "$1"; }
bad() { printf '  FAIL %s\n' "$1" >&2; fail=1; }
check() { # check <描述> <命令...>
	local what="$1"; shift
	if "$@"; then ok "$what"; else bad "$what"; fi
}
eq() { # eq <描述> <实际> <期望>
	if [[ "$2" == "$3" ]]; then
		ok "$1"
	else
		bad "$1（实际 $2，期望 $3）"
	fi
}

[[ -f "$lib" ]] || { echo "找不到 $lib" >&2; exit 2; }
[[ -x "$ci" ]] || { echo "找不到 $ci" >&2; exit 2; }

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# 新布局：实现都在 scripts/{ci,base,test}/，根 release.sh 只是转发壳。
new="$tmp/new"
mkdir -p "$new/scripts/ci" "$new/scripts/base" "$new/scripts/test"
printf '#!/usr/bin/env bash\nexec "$(dirname "$0")/scripts/ci/release.sh" "$@"\n' > "$new/release.sh"
printf '#!/usr/bin/env bash\n# --tuned --pack --require-tuned\n' > "$new/scripts/ci/release.sh"
for f in build-tuned.sh pack-release.sh; do
	printf '#!/usr/bin/env bash\n' > "$new/scripts/ci/$f"
done
printf '#!/usr/bin/env bash\n' > "$new/scripts/base/cargo-env.sh"
printf '#!/usr/bin/env bash\n' > "$new/scripts/test/pgo.sh"
printf '#!/usr/bin/env bash\n' > "$new/scripts/test/tune-tun.sh"
printf '#!/usr/bin/env bash\n# 假统一入口：upstream-path 用它确认 checkout\n' > "$new/scripts/test/run.sh"

# 老布局：平铺在 scripts/，release.sh 直接带能力字面量。
old="$tmp/old"
mkdir -p "$old/scripts/test"
printf '#!/usr/bin/env bash\n# --tuned --pack --require-tuned\n' > "$old/release.sh"
for f in build-tuned.sh pack-release.sh pgo.sh cargo-env.sh tune-tun.sh; do
	printf '#!/usr/bin/env bash\n' > "$old/scripts/$f"
done
printf '#!/usr/bin/env bash\n' > "$old/scripts/test/run.sh"

# shellcheck source=xn/lib.sh
source "$lib"

printf '== 1) 新布局（scripts/{ci,base,test}/ + 转发壳）\n'
eq "公开入口仍用根 release.sh" "$(xn_release "$new")" "release.sh"
eq "能力探测用实现 scripts/ci/release.sh" "$(xn_release_impl "$new")" "scripts/ci/release.sh"
check "实现文件里有 --tuned / --pack" \
	bash -c 'grep -q -- "--tuned" "$1/$2" && grep -q -- "--pack" "$1/$2"' \
	_ "$new" "$(xn_release_impl "$new")"
check "转发壳里没有能力字面量（写死就会误判）" \
	bash -c '! grep -q -- "--tuned" "$1"' _ "$new/release.sh"
eq "build-tuned 在 scripts/ci/" "$(xn_build_tuned "$new")" "scripts/ci/build-tuned.sh"
eq "pack-release 在 scripts/ci/" "$(xn_pack_release "$new")" "scripts/ci/pack-release.sh"
eq "pgo 在 scripts/test/" "$(xn_pgo "$new")" "scripts/test/pgo.sh"
eq "cargo-env 在 scripts/base/" "$(xn_cargo_env "$new")" "scripts/base/cargo-env.sh"
eq "tune-tun 在 scripts/test/" "$(xn_tune_tun "$new")" "scripts/test/tune-tun.sh"

printf '\n== 2) 老布局（平铺）\n'
eq "老布局 release.sh 在根" "$(xn_release "$old")" "release.sh"
eq "老布局实现就是根 release.sh" "$(xn_release_impl "$old")" "release.sh"
eq "老布局 build-tuned 在 scripts/" "$(xn_build_tuned "$old")" "scripts/build-tuned.sh"
eq "老布局 cargo-env 在 scripts/" "$(xn_cargo_env "$old")" "scripts/cargo-env.sh"
eq "老布局 pgo 在 scripts/" "$(xn_pgo "$old")" "scripts/pgo.sh"

printf '\n== 3) 找不到时返回 1、不打印路径\n'
if out="$(xn_release "$tmp/none" 2>/dev/null)"; then
	bad "缺 release.sh 时不应成功（输出 ${out}）"
else
	ok "缺 release.sh 时返回 1"
fi
if out="$(xn_cargo_env "$tmp/none" 2>/dev/null)"; then
	bad "缺 cargo-env.sh 时不应成功（输出 ${out}）"
else
	ok "缺 cargo-env.sh 时返回 1"
fi

printf '\n== 4) xn/ci.sh upstream-path（workflow 用的入口）\n'
# macOS 的 mktemp -d 是 /var/... 符号链接，resolve_src 会 pwd -P，所以期望值也用真实路径。
new_real="$(cd "$new" && pwd -P)"
old_real="$(cd "$old" && pwd -P)"
eq "新布局输出绝对路径" "$("$ci" upstream-path --src "$new" cargo-env.sh)" \
	"$new_real/scripts/base/cargo-env.sh"
eq "老布局输出绝对路径" "$("$ci" upstream-path --src "$old" cargo-env.sh)" \
	"$old_real/scripts/cargo-env.sh"
eq "build-tuned 解析到 scripts/ci/" "$("$ci" upstream-path --src "$new" build-tuned.sh)" \
	"$new_real/scripts/ci/build-tuned.sh"
rc=0; "$ci" upstream-path --src "$new" nope.sh >/dev/null 2>&1 || rc=$?
check "找不到的脚本退 2" test "$rc" -eq 2
rc=0; "$ci" upstream-path --src "$tmp/no-such-src" cargo-env.sh >/dev/null 2>&1 || rc=$?
check "不是上游 checkout 退 2" test "$rc" -eq 2

printf '\n== 5) 仓库里没人再写死平铺的上游脚本路径\n'
# 只看可执行行（整行注释不算），平铺引用必须带 scripts/{ci,base,test}/ 前缀。
flat='(^|[^a-z/])scripts/(cargo-env|release|build-tuned|pack-release|pgo|tune-tun)\.sh'
for f in "$root/xn/build.sh" "$root/xn/ci.sh" \
	"$root/.github/workflows/xn.yml" "$root/.github/workflows/xn-tests.yml"; do
	hits="$(grep -v '^[[:space:]]*#' "$f" | grep -nE "$flat" \
		| grep -vE 'scripts/(ci|base|test)/' || true)"
	if [[ -n "$hits" ]]; then
		printf '  FAIL %s 还写死了平铺路径：\n%s\n' "${f#"$root"/}" "$hits" >&2
		fail=1
	else
		ok "${f#"$root"/} 没有平铺路径"
	fi
done
check "workflow 用 upstream-path 解析（不再拼路径）" \
	grep -qF 'upstream-path' "$root/.github/workflows/xn.yml"
check "ci.sh 的来源是 lib.sh" grep -qF 'source "$self_dir/lib.sh"' "$ci"
check "build.sh 的来源是 lib.sh" grep -qF 'source "$root/lib.sh"' "$root/xn/build.sh"

printf '\n== 6) 变量紧跟中文必须写 ${...}（set -u 下会被并进变量名）\n'
# 这次 CI 红过两次同一个坑：`$name` 后面紧跟全角括号时，bash 会把括号并进变量名。
cjk='\$[A-Za-z_][A-Za-z0-9_]*[^ -~]'
if hits="$(grep -rnE "$cjk" "$root/xn" --include='*.sh' 2>/dev/null)"; then
	printf '  FAIL 有变量紧跟非 ASCII 字符，要写成 ${var}：\n%s\n' "$hits" >&2
	fail=1
else
	ok "xn/ 下的 shell 脚本没有「变量紧跟全角括号」的写法"
fi

if ((fail)); then
	printf '\nupstream-layout.test.sh: 有检查失败\n' >&2
	exit 1
fi
printf '\nupstream-layout.test.sh: 全部通过\n'
