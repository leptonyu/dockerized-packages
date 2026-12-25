# xn — 普通包 + PGO+BOLT 的 xn 构建

上游：[`leptonyu/xn`](https://github.com/leptonyu/xn)。本模块不复制构建/调优实现，直接调用上游的：

```bash
./release.sh --target <triple> --pack            # 普通包（所有目标都出）
./release.sh --tuned --target <triple> --pack    # tuned 包（PGO/BOLT，gnu / macOS）
```

`--pack` 会把 runtime 包、trace 包、`SHA256SUMS` 一起生成到 `target/<triple>/release/`；
本模块**不再自己打包**，只调用、校验、上传。两个档位各自成包、发到同一个 release：
`xn.<triple>.tar.xz`（普通）和 `xn.<triple>.tuned.tar.xz`（PGO/BOLT），互不覆盖。

> **现状**：`--bolt` 暂不启用（`x86_64-unknown-linux-gnu` 目前只跑 PGO）；`perf` /
> `bolt-23` 这些 BOLT 依赖照常安装，后续要启用时直接加 `--bolt`，不用再改环境。

默认**不加** cargo features（`tun` + `ebpf` 的默认档）；需要 `quic` 等时显式传
`--features quic`。上游内部走 `scripts/ci/build-tuned.sh all --profile pgo`
（2026-12 从 `scripts/build-tuned.sh` 搬过去；`xn/lib.sh` 两代都认）：
loopback 功能套件 + 常规 nextest 采样 → PGO profile 重建（加 `--bolt` 时才接 BOLT），
最后固定写：

```text
target/x86_64-unknown-linux-gnu/release/xn
target/x86_64-unknown-linux-gnu/release/xn.tuned.env
```

[`build.sh`](build.sh) 只负责取源码、跑这条命令、校验产物、复制到 `xn/dist/`，外加把
`cidr` / `xn-tui` 单独打成不调优的小包，
并发布回 **`XN_REPO`（默认 `leptonyu/xn`）的 `v<Cargo.toml version>` release**。tag
直接从上游 `Cargo.toml` 的 workspace 版本读取（当前会得到 `v6.0.0`）；release 不存在
就新建，存在就追加资产。

## 快速开始

```bash
# 只构建 + 打包（不发布）
./xn/build.sh

# 构建并发布到 v<Cargo.toml version>（release 不存在会自动新建）
./xn/build.sh --publish

# 明确指定 release tag
./xn/build.sh --tag v6.1.0 --publish

# 只检查工具链 / 只打印命令
./xn/build.sh --check
./xn/build.sh --dry-run

# 构建成功后上传失败：不重编，直接用 target/<triple>/release/ 里现成的产物重传
./xn/build.sh --package-only --tag v6.0.0 --publish

# 需要 quic 时
./xn/build.sh --features quic --publish
```

不给 `--src` 时，脚本用 `git clone --depth 1 --single-branch --branch <ref>` 把上游
放到 `xn/.cache/xn-src`，只取 `--ref`（默认 `main`）这一个提交，不拉全历史/tags；已有
checkout 时用 `git fetch --depth 1 origin <ref>`。`--tuned` 还没进 `main` 时用：

```bash
./xn/build.sh --ref <分支或提交>
```

CI 用 `actions/checkout` 把上游放到指定目录，再 `--src` 传进来，避免在脚本里塞 token。

## 依赖

必须是**原生 Linux x86_64**：BOLT 需要链接期 `--emit-relocs` 的重定位节，zig 交叉档
（macOS、musl 容器）拿不到；`release.sh --tuned` 也会提前拒绝非原生 Linux。

Ubuntu 24.04 / Debian 13 一套，大体照上游
[`docs/dev-environment.md`](https://github.com/leptonyu/xn/blob/main/docs/dev-environment.md)，
只有 perf 的装法不同（见下）：

```bash
sudo apt-get update
sudo apt-get install -y build-essential pkg-config cmake perl nasm \
  clang lld \
  libclang-dev libssl-dev zlib1g-dev liblzma-dev \
  curl git xz-utils file binutils python3 openssl lsb-release

# perf：**不要**装 linux-tools-generic —— 它是 metapackage，按 uname -r 依赖
# linux-tools-<ver>-<flavor>；Ubuntu archive 的 metapackage 偶尔领先于具体包
# （pocket 同步滞后），apt 会整体失败：
#   linux-tools-generic : Depends: linux-tools-6.8.0-149-generic but it is not installable
#   E: Unable to correct problems, you have held broken packages.
# 见 Launchpad #2140491。脚本按「内核同版 → 同版不带 flavor → archive 最新版」
# 挑一个确实存在的具体包（Debian 用 linux-perf），链到 /usr/local/bin/perf。
./xn/install-perf.sh

curl -fsSL https://apt.llvm.org/llvm.sh -o /tmp/llvm.sh && chmod +x /tmp/llvm.sh
sudo /tmp/llvm.sh 23
sudo apt-get install -y llvm-23 llvm-23-tools bolt-23 lld-23 clang-23

echo 'kernel.perf_event_paranoid=1' | sudo tee /etc/sysctl.d/99-xn-perf.conf >/dev/null
sudo sysctl --system

# Rust stable + release.sh --tuned 的两件 cargo 工具
rustup toolchain install stable --profile minimal
cargo install --locked cargo-nextest
cargo install --locked cargo-deny   # 只有生成 THIRD-PARTY-NOTICES.txt 时需要
cargo install --locked sccache      # 可选：上游脚本探测到就 RUSTC_WRAPPER=sccache（缓存 target/sccache）
```

[`install-perf.sh`](install-perf.sh) 可以单独重跑；装完会打印最终选中的 perf 与版本。
`build.sh` 在编译前也会检查 `perf`，装不上就直接退出，不会等一小时才在 BOLT
stage2 里失败。内核比 `linux-tools` 包新的时候（archive 还没同步）perf 会略旧于内核，
software event 采样不受影响。

`release.sh --tuned` 默认跑 `pgo.sh tests`（release 档 nextest）；没有 `cargo-nextest`
时加 `--no-tests` 只跑 loopback 套件。`--no-notices` 可跳过第三方声明生成，但发布产物
默认应带 `THIRD-PARTY-NOTICES.txt`。

BOLT 启用时，GitHub 托管 runner 没有 PMU/LBR，用 software event（未启用 BOLT 时
`--event` 会被上游忽略，构建日志里会提示「本次未加 --bolt」）：

```bash
--event cpu-clock:u --freq 999
```

## 产物

打包由上游 `release.sh --pack`（tuned 档加 `--tuned`）完成，本模块只调用、校验、上传。
`build.sh --flavors` 决定编哪几档：`release,tuned`（gnu / macOS 默认）、`release`、`tuned`。
产物落在 `target/<triple>/release/`（**host 的普通档落在 `target/release/`** —— 上游 host 构建
不传 `--target`），`build.sh` 两处都扫，再改名复制到 `--out-dir`（默认 `xn/dist/`）：

```text
xn.x86_64-unknown-linux-gnu.tar.xz                # 普通 runtime 包（xn/cidr/xn-tui/xns，所有目标）
xn.x86_64-unknown-linux-gnu.tar.xz.sha256sum
xn.x86_64-unknown-linux-gnu.tuned.tar.xz          # tuned runtime 包（PGO/BOLT）
xn.x86_64-unknown-linux-gnu.tuned.tar.xz.sha256sum
xn.x86_64-unknown-linux-gnu.tuned.trace.tar.xz    # tuned 的 trace 包
xn.x86_64-unknown-linux-gnu.tuned.trace.tar.xz.sha256sum
SHA256SUMS                                        # 上游生成的汇总，只做本地校验，不发布
```

- **普通 runtime 包**：`xn` / `cidr` / `xn-tui` / `xns` / `LICENSE` / `docs/configuration.md` /
  `THIRD-PARTY-NOTICES.txt`（一次 workspace 构建，四个 bin 全在里面；不再单独发
  `cidr.*` / `xn-tui.*` 包）。
- **tuned runtime 包**：只有 `xn`（上游 `--tuned` 只编 xn）+ 同样的 LICENSE / docs / notices。
- **PGO 覆盖全部 crate（full PGO）**：tuned 档不传任何 PGO 范围开关，依赖也吃
  `-Cprofile-use`。只给 `xn` crate 加 profile-use（上游的 `--xn-only`）会让体积几乎不缩
  （实测 +0.099%），也没有可复现的吞吐收益（GOAL-094）；full PGO 才能拿回体积/数据面收益
  （2026-11-04 NUC：18.46MB → 15.88MB）。代价是客户端 CPU/GB 有已知回退（GOAL-094），
  发版前用 `pgo.compare` 留同机 A/B 证据。
- **采样只采数据面（GOAL-117 / GOAL-121）**：tuned 默认 `--no-tests`，nextest 只做正确性
  门禁、不 merge；上游默认 workload 是 `tune-workload.sh --profile --dns`（loopback 套件）。
  x86_64 tuned job 额外设 `XN_TUN_SAMPLE=1`：`release.sh` 把默认 workload 换成
  `... --profile --dns --tun`，收尾用 `scripts/test/tune-tun.sh`（旧版 `scripts/tune-tun.sh`）跑一次真 TUN 的 t1
  （netns + veth + 两个真 TUN + iperf3，1 轮 × 1 次 × 10 s）。job 在 40 min 编译**之前**
  先跑 `tune-tun.sh --check`，没有 `/dev/net/tun` / netns / 免密 sudo 直接红；merge 后的
  门禁要求 `TunDeviceImpl` / `tx_agg` 计数非零（`pgo-profile-gate.py --require-tun`）。
  server/client profraw 必须落盘；profile 不合格（空 / 缺真 TUN）会在 optimize 前失败。
- **PGO 链接 ICF**：x86_64 tuned job 设 `XN_ICF=1`，上游 `pgo.sh use` 只在 PGO 最终
  链接追加 `-Wl,--icf=safe`（instrument / 采样不加）；仍 PGO-only，不开 BOLT。strip
  保持 `[profile.release]` 的 `strip=true`（不设 `CARGO_PROFILE_RELEASE_STRIP`）。
- **trace 包**：`trace-files.txt` 列出的诊断文件（各步骤日志、`manifest.tsv`、`bolt.env`、
  `hot-functions.tsv`、`xn.fdata` 等）+ `xn.tuned.env` + 两份清单 +（可选）`build.log` /
  `build-info.txt`。`trace-replay-files.txt` 里列的 `perf.data` / `xn.stage2` **只留清单、
  不打进包**；需要逐字节重放 BOLT 时另收。
- **校验和**：每个包一个同名的 `<asset>.sha256sum`（发布的就是这个），
  `(cd xn/dist && shasum -a 256 -c xn.x86_64-unknown-linux-gnu.tuned.tar.xz.sha256sum)`；
  上游生成的 `SHA256SUMS` 只用于本地校验，不再上传。
- flavor：上游产出的文件名带 flavor（Linux 是 `pgo-bolt`，macOS PGO-only 是 `pgo`，
  普通包不带 flavor）。`build.sh` 用 `xn.*.tar.xz` glob 认产物、按名字分辨档位，
  **发布时统一改名**：tuned 档 → `xn.<triple>.tuned[.trace].tar.xz`，普通档 →
  `xn.<triple>.tar.xz`；旧名字的资产会在发布时清掉。
- 发布时每个包 + 自己的 `.sha256sum` 一起上传（不再发汇总的 `SHA256SUMS`）；
  `build.sh` 还会把 `trace-files.txt` / `trace-replay-files.txt`
  的生成交给上游（`release.sh --pack`），不在本地做任何裁剪。
- **上传是逐资产做的**：每个文件单独调 `gh release upload`，`.sha256sum` 排最后；
  单个资产遇到 5xx（GitHub 的 asset API 偶发 502/503/504）或网络抖动会退避重试
  （`XN_RETRIES` 默认 4 次，`XN_RETRY_DELAY` 默认 3 秒起、翻倍至 30 秒），4xx
  （token 没权限 / release 不存在）直接失败不重试。一个资产失败不会连累其余，
  也不会把半小时的构建白等在一个 502 上。
- 上传后自检：重新下载 `*.sha256sum` 比对内容，并按 `digest` 核对每个资产；
  不一致才整体重传一次，仍不一致就让 job 失败。

**普通包里的二进制**：`release.sh --target <triple> --pack` 一次 workspace 构建就把四个交付
bin 全编出来（`xn` / `cidr` / `xn-tui` / `xns`），打进**同一个** `xn.<triple>.tar.xz`，
不再单独发 `cidr.*` / `xn-tui.*` 包（`network/ci.sh` 就是从普通包里解 `cidr` 的）。
tuned 档只带 `xn`（上游 `--tuned` 只编 xn）。

## 独立 workflow

[`xn.yml`](../.github/workflows/xn.yml) 是独立 workflow，不与 `adguard.yml` 的每日
schedule 绑定：

- **不按天编译**：每小时（`:17`）只解析一次上游 `leptonyu/xn` 的 `main` SHA，只有 SHA
  变化才跑构建；没有变化时 check job 几秒结束。（x86_64 / macOS 是 PGO，armv7 普通编译。）
- **一个档位一个 job，全部并发**：`linux-x86_64`（普通）/ `linux-x86_64-tuned`（PGO）/
  `linux-armv7` / `macos-aarch64`（普通）/ `macos-aarch64-tuned`（PGO）都只依赖 `check`，
  `check` 一过同时开跑。普通包走轻量依赖（装完就编、编完就发），PGO job 才装
  LLVM/perf/BOLT，所以普通包比之前早一大截；tuned 挂了也不影响普通包。tuned job 还多
  一步真 TUN 预检 + 采样（`XN_TUN_SAMPLE=1`，约 +1–2 min）。
- **普通包和 tuned 包进同一个 release，资产名不重叠**：`xn.<triple>.tar.xz`（普通档，
  含 xn / cidr / xn-tui / xns）和 `xn.<triple>.tuned[.trace].tar.xz`（PGO/BOLT，只含 xn）。两个 job 并发往同一个 release 追加，
  `gh release create` 的竞态由 `build.sh` 兜住（已存在就继续追加）。
- **armv7 是普通编译，没有 PGO**：armv7 二进制在 x86 runner 上跑不起来，采不了 PGO
  样本，所以交叉档直接走 `release.sh --target armv7-unknown-linux-musleabihf --pack`
  （cargo-zigbuild 交叉），只出 runtime 包，发布名是
  `xn.armv7-unknown-linux-musleabihf.tar.xz`（没调优就不叫 `.tuned.`）。
  `build.sh --profile FILE` 仍保留 `pgo.sh use` 的 PGO 交叉路径，仅本地手动用。
  注意别用 `pgo.sh use` 直接当 zig 调交叉链接：它会和 rustc 的 self-contained
  `crt*.o` 撞 `_start`（duplicate symbol），普通 `release.sh --target` 不会。
- **禁止缓存上游任何东西**（本仓库 public，`leptonyu/xn` private）：上游 checkout 每轮
  `actions/checkout` 现拉，不进 cache；sccache 不跨 run 缓存（编译产物里带私有代码的
  metadata），只在单轮 job 内复用（见下一条）。
  已构建标记按 build job 各存一份：**`actions/cache` 的
  `xn-built-<sha256(上游SHA)>-<job>`**（GITHUB_TOKEN 能写）。`check` 逐个 lookup，识别
  **哪个子任务已经完成**：完成的 job 跳过、只编缺的那些（同一 SHA 下 x86_64 编过、
  macOS 没编，就只跑 macOS）。key 里只有摘要 + job 名，标记文件内容固定写 `built`，
  公开 cache 里看不到上游 SHA/源码。`force=true` / 非 `main` 的 `ref` 会忽略标记、
  一律重编。
  仓库变量 **`XN_LAST_MAIN_SHA`** 只是「最近一次三个普通档齐全」的记录，不参与跳过判定：
  Actions Variables 的 API **不接受 GITHUB_TOKEN**（`actions: write` 也 403）。更新顺序：
  secret **`XN_VARS_TOKEN`**（fine-grained PAT，Repository permissions → Variables:
  Read and write）→ 否则复用 **`XN_REPO_TOKEN`**（只有 classic PAT / `repo` scope 才能写
  本仓库变量；只授了 `leptonyu/xn` 的 fine-grained token 会 403）。都写不了只打
  `::warning::`，不影响记账。
  **记账只看普通档**：`all` 时 x86_64 / armv7 / macOS 三个普通 job 都是 `success` 或
  `skipped`（之前已编过）才记，tuned 不参与 —— PGO 挂了整轮仍算成功；没完成的 job
  下一轮 check 会接着补，不必等上游新提交。
- 支持上游主动触发：`repository_dispatch`，`event_type: xn-main-updated`，
  `client_payload.sha` 可选；没有 dispatch 时最多晚一小时发现更新。
- 默认跟踪 `main`；需要临时从别的分支构建时，用手动 `workflow_dispatch` 的 `ref` 输入。
- 手动 `workflow_dispatch` 可覆盖 `ref`（默认 `main`）、`tag`（默认 `v<Cargo.toml version>`）、
  `features`（默认空 = 不加 quic）、`compare`（`true` 跟本轮构建跑对比、`only` 不构建，
  直接从已发布 runtime 包解出 bin 跑），`force=true` 可强制重编。手动指定非 `main` 的
  `ref` 不会改写 `XN_LAST_MAIN_SHA`。
- 留空 `tag` 时直接读上游 `Cargo.toml` 的版本（`v<version>`）；release 不存在时由
  `build.sh` 新建，`--target` 是本次构建的上游 commit；存在时只追加资产。
- `ubuntu-latest`；依赖分两段装，**普通包先发**：基础编译依赖（clang / bindgen /
  pkg-config …）→ 普通编译并上传 → 再装 tuned 才要的 LLVM 23 / `bolt-23` / perf /
  nextest（perf 走 `install-perf.sh`，原因见上），然后 PGO/BOLT。这样普通包早几分钟
  可用，普通编译挂了也不用白装 LLVM。BOLT 默认不开，装好只确认 perf / llvm-bolt 能跑、
  不跑 `perf record`；后续要开 `--bolt` 不用再改环境。
- `build.sh` 的 `require_platform` 只在 `flavors` 含 `tuned` 时才检查 perf——
  只发普通包时不需要 perf。
- **sccache 只在本轮 job 内用，不跨 run 缓存**：上游 `scripts/base/cargo-env.sh`
  （2026-12 从 `scripts/cargo-env.sh` 搬过去；`xn/lib.sh` 两代都认，workflow 用
  `./xn/ci.sh upstream-path` 解析）按 `PATH` → `$CARGO_HOME/bin` → `~/.cargo/bin`
  探测 sccache，找不到只打一行提示（不是错误）。
  workflow 仍用 `taiki-e/install-action@sccache` 装（PGO 三阶段共享依赖编译，省得多编两遍），
  但**不再**用 `actions/cache` restore/save 那个 `target/sccache`：曾经按
  `<os>-<档位>` + `Cargo.lock` 哈希跨 run 复用（~1.8 GiB），而缓存里是私有上游的编译产物
  （rlib/rmeta 带代码 metadata），本仓库 public，等于把私有代码 metadata 放进公开 cache。
  runner 结束目录即销毁；要完全不用 sccache 就 `XN_SCCACHE=off`（armv7 交叉档就是这么设的）。
- 私有上游需要仓库 secret **`XN_REPO_TOKEN`**（对 `leptonyu/xn` **`contents: write`**：
  既要 checkout，也要创建/更新 release）。如果它是 **classic PAT（`repo` scope）**，顺带就能
  写本仓库的变量 `XN_LAST_MAIN_SHA`；只有 fine-grained（仅授 `leptonyu/xn`）时不行，这时
  可选配 **`XN_VARS_TOKEN`**（fine-grained，本仓库 **Variables: read/write**）。都不配也能跑，
  已构建标记走 `actions/cache`。
- 默认**不加** cargo features；需要时在手动触发的 `features` 输入或本地 `build.sh --features quic` 里加。
- **没有 public artifact**：构建产物（`xn/dist/*.tar.xz` / `*.sha256sum` / `*.bin`）不再
  `upload-artifact` —— 本仓库 public，artifact 对所有人可下载，而这些是私有上游的产物。
  包只发私有上游 release（发布时已逐资产上传 + 重试）；compare 要的 `.bin` 见下节。
- 发布上传逐资产 + 自动重试（见上），GitHub 偶发的 502 不再让 job 停在
  「8 个资产传到一半」；每个 build job 成功后都会落自己的标记，最终失败的那档
  下一轮会重编重传。
- **release 说明每次发布后自动刷新，并把 latest 钉到这一版**：按 release 上**实际存在**的
  资产生成（普通包 / tuned 包 / trace / 校验和各自的用途），`gh release edit --notes --latest`
  覆盖。所以两个档位并发发到同一个 release、谁先建都行；老 tag 重传也会把说明补上。
  `--latest` 只在**资产自检通过之后**才设置：release 是先建后传资产的，某一轮建了 release
  但资产没传全（构建失败 / 上传 502）时，GitHub 默认算出来的 latest 会是那个空壳，
  靠 latest 下载普通包的消费方（`network/ci.sh`、镜像）就会 `no assets to download`。
- **镜像自动跟上（不再手动点上游）**：`linux-x86_64`（普通包）成功后，`trigger-docker`
  用 `repository_dispatch`（`event_type: xn-release`，`client_payload.tag` = 本轮发布 tag）
  触发上游 `leptonyu/xn` 的 `docker.yml`，由它下载该 tag 的
  `xn.x86_64-unknown-linux-gnu.tar.xz` 重建并推 `ghcr.io/leptonyu/xn` /
  `ghcr.io/leptonyu/xn-web`（ghcr 的新包会关联到「推它的仓库」，所以必须上游推）。
  为什么用 `repository_dispatch`：只要求调用方 PAT 对 `leptonyu/xn` 有 `contents: write`
  —— 就是 `XN_REPO_TOKEN` 本来就有的权限；`workflow_dispatch` 要 `Actions: write`，
  同一个 token 多半没有。触发条件只看 x86_64 普通包：`tuned` / armv7 / macOS、`compare=only`
  都不出镜像；`skipped`（这个 SHA 之前编过、资产和镜像都在）不重按。dispatch 重试 3 次，
  仍失败则本轮**变红**（发布本身已成功，但交付链没走完），也可手动跑上游
  `docker` workflow 补同一个 tag。
- **编东西的那一轮自动跑测试**：`check` 判定本轮真的要编（`changed=true`，含只补某一档 /
  tuned）后，`trigger-tests` 用同仓库 `workflow_dispatch` 把「测试 XN」（`xn-tests.yml`，
  `suite=all`）**并发**按起来 —— 测试自己 checkout 上游、从头跑套件，不等构建、不依赖
  产物、也不挡发布。标记全命中（没编东西）/ `compare=only` 不触发；派发用
  `GITHUB_TOKEN` 的 `actions: write`（不用 PAT），失败只告警。不传上游 SHA / ref
  （dispatch 的 inputs 在 public 仓库可见），测试按默认 `main` 跑。

`xn` workflow 与 DNS/network 的每日 release 相互独立；它失败不会撤回其它 workflow 的资产。

## 对比测试（pgo.compare）

`build.sh` 会把两档的 xn 二进制留在 `xn/dist/xn.<triple>.{release,tuned}.bin`。`compare=true`
时，每个 build job 成功后把这两份 bin 传到**私有上游仓库的固定 prerelease `xn-ci`**
（`gh release upload --clobber`，单 tag 不累积），compare job 再从那里取回。

`compare=only` 不依赖 `xn-ci`，也不需要本轮构建：它直接下载已发布 tag（默认
`v<Cargo.toml version>`，可用 `tag` 输入覆盖）里的两档 runtime 包
`xn.<triple>.tar.xz` / `xn.<triple>.tuned.tar.xz`，用 [`fetch-bin.sh`](fetch-bin.sh)
解出 `xn`，写成 compare 认的 `xn.<triple>.{release,tuned}.bin`。所以只要发布包在，
即使 `xn-ci` 里没有 bin（例如那一轮没开 compare，或 bin 上传失败）也能补对比。

`pgo.compare` 是一个独立 job，把两份 bin 交给 [`compare.sh`](compare.sh)，后者再摆成上游
`build-tuned` 的 run 目录，交给上游 `scripts/test/pgo/compare-ci.sh --no-build`：

```text
target/tune/prebuilt-<UTC>/02-optimize/xn.control  ← 普通包里的 xn（控制组）
target/tune/prebuilt-<UTC>/02-optimize/xn.tuned    ← tuned 包里的 xn（优化组）
```

于是 `pgo.compare` 就是拿这两个 bin 做同机 A/B（`scripts/perf/run.sh run t1
--binary control --binary-b tuned`，A,B,B,A 轮转），macOS 的产物是 Mach-O，自动退
`pgo.compare.size` 只比大小。报告落在上游 checkout 的 `target/pgo/`、`target/test-runs/`，
workflow 打包成 `compare-<triple>.tar.gz` 传到 `xn-ci` release（报告里有私有符号名，
不进 public artifact）。

Linux x86_64 的 compare job 在 t1 之后还会跑 **gate 三拓扑 A/B**（上游
`scripts/test/pgo/compare-gate.sh`，`r0-mwss-raw` / `r0-mwss-ws` / `r0-two-proc`
各 6 轮）：workflow 给 compare 步骤设 `XN_PGO_GATE=1`，由上游
`scripts/test/pgo/compare.sh` 在 compare-ci 的 root 重入里自己跑；[`compare.sh`](compare.sh)
只把这个环境变量透传过去，**不重复调** `compare-gate.sh`（重复调时 `target/pgo/` 已经是
root 拥有、非 root 写报告会 `Permission denied`，还白跑十几分钟）。workflow 额外预装
`socat iperf3 openssl jq iproute2`。gate 报告同样是 `target/pgo/compare-gate-<UTC>.md`；
macOS / `--size-only` 自动跳过。

手动 dispatch 的 `compare` 下拉（默认 `true`；`schedule` / `repository_dispatch` 没有
inputs，按 `false` 处理，定时构建只出包、不跑对比）：

| 取值 | 行为 |
| --- | --- |
| `true`（默认） | 本轮两档构建都成功（或命中已构建标记、skipped）后跑；skipped 的档用 `xn-ci` 里上次的 bin，bin 不全就报错（`force=true` 重编那一档） |
| `false` | 只编不跑 compare（只要出包时用；也是定时触发的行为） |
| `only` | **完全跳过构建**，从已发布 `v<version>` 的两档 runtime 包解出 bin 单独跑；`target=all` 时只跑包齐的那档，点名单个平台却缺包会在 `check` 里直接报错 |

`compare=only` 适合构建已经完成、当时却没开 compare 的场景，或单纯想重跑一次 A/B。
它用的是**发布 tag** 对应的 runtime 包；tag 默认由当前上游 SHA 的 `Cargo.toml` 版本推出来，
如果该版本发布包是更早提交发的，bin 不一定对应当前 `main` 的 SHA。要保证 bin 和源码对得上，
先跑一轮 `compare=true`（或 `force=true`）重新发布；也可以用 `tag` 输入指定一个已知 release。
`compare=true` 时某一档如果因为已构建标记跳过，就直接用它上次传的 `xn-ci` bin（同一 SHA）；
bin 上传失败时会把同名旧 bin 删掉，避免 compare 误用上一个 SHA 的 bin。上传失败只在
`compare=true` 时让 build job 红（对比要靠它），其余时候只告警、不影响发布。

```bash
./xn/build.sh                                   # 先编两档（产物 + bin 都在 xn/dist）
./xn/compare.sh --target x86_64-unknown-linux-gnu --rounds 4
./xn/compare.sh --target aarch64-apple-darwin --size-only

# compare=only 的取 bin 方式（本地也能用；默认 tag = v<Cargo.toml version>）
./xn/fetch-bin.sh --target x86_64-unknown-linux-gnu --tag v6.0.0
./xn/compare.sh --target x86_64-unknown-linux-gnu --rounds 4
```

## 测试（测试 XN）

[`xn-tests.yml`](../.github/workflows/xn-tests.yml) 是统一测试入口：**手动 dispatch**，
外加「XN 发布」（`xn.yml`）**真的编东西的那一轮**自动按一次 `suite=all`（`xn.yml` 的
`trigger-tests` job，与构建并发、不等产物）。push / PR 仍不跑。菜单、suite 语义、调用方式
与上游仓库的 `.github/workflows/test.yml` 一致，**驱动逻辑在本仓库的 [`ci.sh`](ci.sh)**：
`suite` / `shard` 怎么映射到上游 `scripts/test/run.sh`、每片多少预算、PGO 怎么预处理，
只有这一处；workflow 只负责选 runner、检出、装工具链、按 shard 起 job。
Actions → **测试 XN** → **Run workflow**：

| 输入 | 取值 | 含义 |
| --- | --- | --- |
| `suite` | `all`（默认） | **职能套件**：`core`（unit+smoke）+ `e2e` 两片，不含 bench / perf / pgo |
| `suite` | `full` | **全量**：`core` / `e2e` / `bench` / `perf` / `pgo` 五片，覆盖 registry 全部 active 条目 |
| `suite` | `nightly` / `pr` / `release` / `manual` | 按 tier 跑（`run --tier`） |
| `suite` | `unit` / `smoke` / `e2e` / `bench` / `perf` / `pgo` | 按类目跑（`run --category`；`pgo` 以及 `full` 的 pgo 片先编 control + 优化产物） |
| `keep_going` | 默认 `true` | 失败后继续跑完，结果仍按最差状态退出 |

`full` 的 bench / perf / pgo 片各是**独立 job**，每片都带 `--deadline-minutes`（职能
35 / bench·perf 330 / pgo 240）：hosted 单 job 硬上限 6h，跑多少算多少，到点后未执行的
条目记 skip、报告与注解照常产出（不会「job 被硬杀、`last-report.md` 全丢」）。要一条
不落地上 self-hosted；本仓库是 public，只用 hosted。

本地跑同一套（脚本会自动找 `xn/.cache/xn-src` 或 `.cache/xn-src`，也可以 `--src`）：

```bash
./xn/ci.sh suites                          # 菜单 + 每片的 category / tier / 预算
./xn/ci.sh plan --suite full               # full 会起哪五片
./xn/ci.sh test --suite all                # 职能套件（与 workflow 的默认一致）
./xn/ci.sh test --suite full --shard perf  # 只跑一片
./xn/ci.sh test --suite pgo --sudo         # 先编 PGO 产物，再跑 pgo（Linux / root）
./xn/ci.sh check-menu --suite full         # registry ↔ 菜单对拍（CI 的第一道硬检查）
```

触发规则：

- 手动入口之外，`xn.yml` 的 `trigger-tests` 会在**本轮真的要编**（`check` 判定
  `changed=true`，含只有某一档 / tuned 要补编）时派发一次 `suite=all`：同仓库
  `workflow_dispatch`，用 `GITHUB_TOKEN` 的 `actions: write`（不用 PAT），与构建**并发**。
  标记全命中（没编东西）/ `compare=only` 不触发；派发失败只告警。不传 `xn_ref`（上游
  SHA / 分支是私有信息，dispatch 的 inputs 在 public 仓库可见），按默认 `main` 跑。
- 布局与 `xn.yml` 一致：本仓库检出在 workspace 根，上游 `leptonyu/xn` 检出到
  `.cache/xn-src`，两个 workflow 调的是同一个 `./xn/ci.sh`（`xn.yml` 的构建走
  `./xn/ci.sh build`）。需要仓库 secret `XN_REPO_TOKEN`（对 `leptonyu/xn` 至少
  `contents:read`）；`repo tests` job 只跑本仓库 `xn/tests/run-all.sh`，不碰上游、
  也不需要 token。
- runner：上游是 `[self-hosted, linux, xn-nightly]` + `XN_TEST_ENV=raw-linux`（Alpine、
  root）；本仓库是 public，跑 GitHub hosted（ubuntu-24.04 x86_64 + macos-15 aarch64）。
  Linux 腿以 `sudo -E`（`./xn/ci.sh test --sudo`）跑 unified，netns / TUN / eBPF / perf
  rig 才能真跑；eBPF 条目由 `run.sh` 自己解析到 `env:vm-linux` 的特权 Alpine 容器后端，
  不再单起 `ci-ebpf.sh`（避免同一批 5 条被跑两遍）。macOS 腿不带 root，Linux-only
  条目记 skip。
- `smoke` / `pgo` 与 `full` 的 bench / perf / pgo 片只在 Linux 上起 job（eBPF / PGO
  工具链 / perf rig 只支持 Linux）；职能套件和 tier 类 suite 带 macOS 腿（能真跑的主要
  是 aarch64 的 unit / e2e，其余记 skip）。
- dlc 跟 `releases/latest`（`--fetch`；上游 xn 已删掉 `--fetch-latest` 别名）：上游
  `fixtures.lock.toml` 钉的是 dockerized-packages 的日期 tag（`vYYYYMMDD`），该 release
  会重建 / 消失，按锁会 404；latest 用同一次 release 的 `.sha256sum` 校验，实际 sha 仍
  记进 `result.json` 的 `inputs.fixtures`。
- hosted runner 缺 Alpine / qemu / 专用内核的条目记 skip（= 上游 `all.sh` 在 CI 外的
  口径），所以默认传 `--skip-env-error`；整类全部 skip 时 `run.sh` 退 2，`ci.sh` 降级
  成告警，但退 2 且输出里不是「全部跳过」（参数 / 用法错误）仍按失败处理，避免一条
  没跑却显示绿色。
- 全套口径有**两道硬检查**（`xn/ci_checks.py`，不是口头约定）：
  1. `check-menu`（CI 的 `Detect full test suite`）：`run.sh list --json` 清点上游
     registry 的 category / tier，与 `xn/ci.sh` 的 suite 菜单对拍；上游新增一类而这里
     没跟进 → 红，提示同步菜单；`full` 的五个 shard 必须覆盖 registry 的全部 category；
  2. `verify`（CI 的 `Verify full-suite coverage`）：跑完拿 registry 的应跑集合与
     `target/test-runs/*/result.json` 对拍；被选中却没产出结果的条目 → 红（防「少跑了
     一条还显示绿」；unified 本身失败时只告警，不掩盖首错）。
- 报告：`run.sh` 的汇总落在 `.cache/xn-src/target/test-runs/last-report.md`，
  `./xn/ci.sh report` 打进 job 日志，同时打包成 artifact（public 仓库，日志先打 tar.gz）。
- 改 workflow / 菜单时先跑 `./xn/tests/run-all.sh`：`xn/tests/ci.test.sh` 用假 registry
  对拍 suite 表、full 的分片、`run.sh` 参数和两道硬检查；`xn/tests/workflow-tests.test.sh`
  对拍 workflow 的 options / matrix / 步骤。

## 与上游的关系

- 只读上游：不在本仓库改 `release.sh` / `scripts/` / `Cargo.toml`；需要的上游改动以补丁形式
  放在 `patches/`，由人工在上游仓库 `git apply`（目前没有待应用的补丁；`--xn-only`
  不再用于发布链路）。
- 镜像发布把「按一下」交给上游：发布成功后本仓库用 `repository_dispatch`（`event_type:
  xn-release`）触发上游 `docker.yml`，不改上游任何文件、也不在本仓库 build/push —— ghcr
  的包必须落在 `leptonyu/xn` 名下（新包会关联到推它的仓库）。
- `--tuned` 是上游唯一的 PGO+BOLT 入口；本模块的版本门槛是
  `release.sh` 里出现 `--tuned`。上游改成新入口时，先改这里，不复制逻辑。
- 产物是**候选**：`--tuned` 的采样是合成 loopback 负载 + 测试套件，不等于线上流量；
  D-96 的同机同轮 A/B 仍要另做，脚本不声称吞吐/CPU 收益。

## Roadmap（后续扩展）

- **Docker / musl**：容器里跑 `x86_64-unknown-linux-musl`；BOLT 仍需要原生 Linux +
  `--emit-relocs`，musl 档能否保留重定位要单独验证。当前 `release.sh --tuned` 只做
  target == host 的 gnu 档，容器化时复用同一 `build.sh` 的打包/发布段。
- **macOS**：只能做 PGO 的 collect/optimize（zig 交叉），BOLT 不可用；届时增加
  `--no-bolt` 分支，产物命名区分 `.pgo.`，不覆盖本模块的 `.tuned.` 资产。
- **发布目标**：默认回到 `XN_REPO` / `--repo` 的 `v<version>` release；其他仓库用
  `--release-repo` 指定（不会自动在其上创建 release）。

## 注意

- `--publish` 默认在 `XN_REPO` 上发 `v<Cargo.toml version>`：不存在就新建 release，
  存在就追加/覆盖同名资产（`--clobber`）。上游仓库的 tag 若已存在但 release 不存在，
  会在该 tag 上补建 release。
- **同一版本重建 hash 会变**：PGO+BOLT 不可复现，`v<version>` 的 tar 每次重建都不同。
  发布按包上传 `<asset>.sha256sum`（校验和最后传），上传后从 API 自检校验和内容与
  asset digest，不一致就重传一次、还不对就让 job 失败；期间遇到 5xx 会先自动退避重试，
  不会因为一个 502 就把「传到一半」的 release 留在那里。但消费端不要跨构建 pin hash，
  要稳定就按具体构建钉（tag 带构建号目前还没做）。旧的汇总 `SHA256SUMS` 资产会被删掉。
- 发布路径有离线自测：`./xn/tests/publish-retry.test.sh`（临时假 `gh`，不联网、不构建），
  覆盖 502 重试、4xx 快速失败、自检发现不一致后重传。仓库级入口是
  `./xn/tests/run-all.sh`（顺带 `bash -n` 全仓脚本），新增 `*/tests/*.test.sh` 会被
  自动发现。测试入口与菜单配置见上面的「测试（测试 XN）」。
- `--release-repo` 指向非上游仓库时，只追加到已有 release，不会在别的仓库自动建 tag。
- `--package-only` 不重跑构建，直接用 `target/<triple>/release/` 里现成的三个文件重传；
  缺文件就报错（先跑一次完整构建）。
- 打包内容（收哪些文件、perf.data 收不收）完全由上游 `trace-files.txt` /
  `trace-replay-files.txt` 决定，本模块不再有 `--perf-data` / `--trace-exclude` 这类裁剪开关。
