#!/usr/bin/env bash
# 上游 xn 的脚本布局解析：被 xn/build.sh / xn/ci.sh source，不单独执行。
#
# 上游 2026-12 把脚本收进了 scripts/{base,ci,test}/，仓库根只留转发壳：
#   scripts/base/cargo-env.sh    ← scripts/cargo-env.sh
#   scripts/ci/release.sh        ← 根 release.sh（现在只是 `exec scripts/ci/release.sh`）
#   scripts/ci/build-tuned.sh    ← scripts/build-tuned.sh
#   scripts/ci/pack-release.sh   ← scripts/pack-release.sh
#   scripts/test/pgo.sh          ← scripts/pgo.sh
#   scripts/test/tune-tun.sh     ← scripts/tune-tun.sh
#
# 本仓库要同时能跑老 ref 与新 main，所以路径**只在这里决定**：build.sh / ci.sh /
# workflow 都别再写死 `scripts/xxx.sh` —— 上游一搬家整条流水线就红（2026-12 的
# 「上游 checkout 里没有 scripts/cargo-env.sh」就是这么来的）。
#
# 约定：函数只查文件、不改环境；找不到返回 1，由调用方决定 die 还是跳过。
# 打印的是**相对上游 checkout 根**的路径（调用方在 `cd "$src"` 之后直接 `./$rel`）。

xn_upstream_find() { # <src> <name> [dir...]  → 相对路径；"" 表示仓库根
	local src="$1" name="$2"
	shift 2
	local dir
	for dir in "$@"; do
		if [[ -z "$dir" ]]; then
			if [[ -f "$src/$name" ]]; then
				printf '%s\n' "$name"
				return 0
			fi
		elif [[ -f "$src/$dir/$name" ]]; then
			printf '%s/%s\n' "$dir" "$name"
			return 0
		fi
	done
	return 1
}

# 公开入口：根 release.sh 优先（文档 / 老 ref 都是这个路径，新布局里它转发到
# scripts/ci/release.sh）。
xn_release() { xn_upstream_find "$1" release.sh "" scripts/ci; }

# 实现文件：能力探测（--tuned / --pack / --require-tuned）必须 grep 这个。新布局的
# 根 release.sh 只是 `exec` 转发，字面量都在 scripts/ci/release.sh 里。
xn_release_impl() { xn_upstream_find "$1" release.sh scripts/ci ""; }

xn_build_tuned() { xn_upstream_find "$1" build-tuned.sh scripts/ci scripts; }
xn_pack_release() { xn_upstream_find "$1" pack-release.sh scripts/ci scripts; }
xn_pgo() { xn_upstream_find "$1" pgo.sh scripts/test scripts; }
xn_cargo_env() { xn_upstream_find "$1" cargo-env.sh scripts/base scripts; }
xn_tune_tun() { xn_upstream_find "$1" tune-tun.sh scripts/test scripts; }
