# network — xn 的八份 CIDR 名单

从 `machine/modules/network/` 迁过来的 CIDR 生成目录（DNS / AdGuard 制品在
[`dns/`](dns/)）。数据源、ASN、scanner
（`source: file`）和全部 ops 都在 [`cidr.yaml`](cidr.yaml)；[`gen.sh`](gen.sh)
只负责准备 `.cache/scanners/all.txt`、跑 pipeline、自检并写 checksum。仓库不再
提交 cidr 二进制：CI 由 [`ci.sh`](ci.sh) 从 xn 的 `latest` release 下载 Linux
x86_64 包，不再需要本地提交名单快照。

| 产物 | 用途（xn 配置里的落点） | 内容 |
| --- | --- | --- |
| `xn_block.txt` | `ebpf.firewall.cidr_file`：VPS 公网入口源地址 blocklist | `shrink(xn_block_all)` 再精确 subtract `non_public`，仅公网（当前 3,795 条） |
| `xn_block_orig.txt` | 原来的 `xn_block`（不含 scanner） | `block_raw` 精确 subtract `non_public`（当前 1,665 条） |
| `xn_block_all.txt` | 全量扫描器封禁（原始版本） | `block_raw` + OpenFilters/internet-scanners 的 active `cidr/`（当前 93 个文件，17,567 条） |
| `xn_cn.txt` | CN 侧路由/旧 policy 的 `xn_cn` | `cn ∩ us` |
| `xn_fake.txt` | fake DNS / split 用 | `198.18.0.0/15`、`2001:2::/48` |
| `xn_us.txt` | `ebpf.split[].cidr_file`：eBPF split 表 | `us_public`（`us` 精确 subtract `non_public`）+ fake |
| `xn_vpn.txt` | 旧 policy / 路由表 | `xn_us` + `192.160.0.0/11` + `10.78.0.0/15` |
| `xn_allow.txt` | `inbound_jail.allow_cidrs_file`：入站 jail 来源白名单 | Cloudflare + CloudFront `CLOUDFRONT_ORIGIN_FACING`，已合并去重（新增） |

`xn_block_orig` / `xn_cn` / `xn_fake` / `xn_us` / `xn_vpn` 与 machine 当前同名文件
逐字节一致（当前源里没有额外的非公网条目，所以过滤后条数不变）；`xn_allow` 与
`cf.txt + cft.txt` 的并集一致。`xn_block` 和 `xn_block_all` 是新增的两种口径。

## DNS / AdGuard（`dns/`）

原仓库根目录的 `gen.sh`、`domain.txt`、`dlc_dat.py` 已移到 [`dns/`](dns/)，
`adguard.yml` 的 `dns` job 直接跑 `./network/dns/gen.sh all`：

- 输入：仓库根目录的 `dnsmasq-china-list/`、`domain-list-community/`（CI checkout 后
  clone），以及 `dns/domain.txt`（手工 fake 域名）和 `dns/dlc_dat.py`；
- 产物：`dns/` 下的 `dlc.dat(.xz)`（DNS 分流 / 广告拦截 DLC）、`apple.conf` /
  `apple.tar.xz`、`filter_49` / `filter_49.tar.xz` 及 checksum；
- `fake` 只代表 `domain.txt` 里手工维护的少量域名，不再展开 !cn 全集；需要强制走
  国内 DNS 的域名写在 `gen.sh` 的 `CN_FORCED`；
- CN 只取 dnsmasq 三份中国列表 + `CN_FORCED`。v2fly 列表的 `@cn` 官方 dlc 已经
  自带，消费端（machine）也按 DLC 列表名自己映射 fake_tags，生成侧不再展开列表；
- ads 由 `filter_49` + v2fly `@ads` 生成：上游没覆盖、需要强制拦截的写在
  `gen.sh` 的 `ADS_FORCED`，需要放行的写在 `ADS_EXCLUDE`；
- 生成时把 Regex 条目的 `\w` / `\d` / `\S` 归一成 ASCII 类、捕获组改成非捕获组；
  `\w{5}` 这类 Unicode 类会显著缩小 Rust `RegexSet` 的 NFA/DFA，对合法 ASCII
  域名的匹配结果不变（另修正 `91cg` / `javdb` 两处上游边界误匹配）。

## block 的三种口径

- `xn_block_orig.txt`：原来的 plain `xn_block`，`block_raw` 精确去掉 `non_public`，
  **不含** scanner。对应 machine 现有的 `xn_block.txt`。
- `xn_block_all.txt`：pipeline `block_all` = `block_raw` + `scanners`（`source: file`）
  的**原始合并**，不 shrink、不做公网过滤。
- `xn_block.txt`：pipeline `block` = `block_all` 先 `shrink_small_nets`，再精确
  `subtract non_public`，是给 eBPF 的版本；当前 3,795 条，覆盖 `xn_block_all` 的
  全部条目。

> eBPF `ebpf.firewall` 的 inline + `cidr_file` 合计上限是 **16,384 条**
> （`docs/ebpf.md`，超限启动校验会报错）。`xn_block`（3,795）在限制内；
> `xn_block_all`（17,567）超限，不能直接给 eBPF，用于 ipset/nftables 等更大的
> 消费者。

`shrink` 用 `cidr --shrink-small-nets` 默认阈值；它会把密集的 `/32` 聚合到
`/24`/`/16`（v6 到 `/48`/`/32`），所以 `xn_block` 是**覆盖** scanner 网段，
不是逐 IP 精确列表。

## 公共 IP 过滤

- `non_public` = 内置 `private_ranges`（RFC1918、loopback、link-local、CGNAT、文档段、
  benchmark、multicast、reserved、ULA、v6 link-local/multicast）+ IANA IPv6
  special-purpose（NAT64、Teredo、6to4、ORCHID、discard、documentation 等）。
- `xn_block_orig`：`block_raw` 用 **`subtract`**（精确减法）去掉 `non_public`。
- `xn_block`：pipeline 里先对 `block_all` 做 `shrink_small_nets`，再
  `subtract non_public`；过滤放在 shrink 之后，保证聚合结果也不含非公网段。
- `xn_us`：过滤放在中间层 `us_public`（`us` 用 `subtract` 去掉 `non_public`），
  然后 `xn_us` 直接并 `fake`。`198.18.0.0/15` / `2001:2::/48` 是 fake DNS 段，虽然
  不是公网，但必须保留，所以不能在 `xn_us` 之后再过滤。
- `xn_block_all`：用 `block_raw` + scanner，**不做** shrink / `non_public` 过滤，
  保持原始版本。
- `xn_cn`：仍用过滤前的 `us`，与 machine 当前 `xn_cn` 逐字节一致。
- `scanners` 是 `cidr.yaml` 里的 `source: file`，指向 `gen.sh` 准备好的
  `.cache/scanners/all.txt`；`block_raw` / `non_public` / `us_public` 是内部
  source/pipeline，不落文件、不发布。

> pipeline 语义（见 `rust/xn/xn-cidr`）：`execute_output_pipeline` 会缓存 post-ops
> 结果；`subtract_merge` 会把稀疏减法区间合并成更大的 complement 块，适合路由表，
> 但用于「只保留公网」会过度放行。因此过滤用 `subtract`，只有 `us` 对 `cn` 的原语义
> 保留 `subtract_merge` + `shrink_small_nets`。

## 生成

依赖 `cidr`（`xn-cidr-bin` 的 CLI）。仓库不再提交二进制，xn 的 release 也**不再单独发
cidr 包**：`ci.sh` 从 xn 的**最新 release**（不钉版本）下载**普通包**
`xn.x86_64-unknown-linux-gnu.tar.xz`（非 PGO 那一档，cidr 跟它一起发），解压到
`network/.cache/cidr-bin/`（已在 `.gitignore` 里），再从包里找出 `cidr`。
下载方式按环境自动选：

| 条件 | 下载方式 |
| --- | --- |
| 配了 `XN_REPO_TOKEN`（CI） | 先 `gh api` 列正式 release，挑**最新一个真的带这个包的** tag，再 `gh release download <tag>` |
| 没配 token（公开仓库） | `curl` GitHub 的 latest 地址：`https://github.com/leptonyu/xn/releases/latest/download/xn.x86_64-unknown-linux-gnu.tar.xz` |
| 配了 `CIDR_URL` | 直接 `curl` 这个地址（镜像 / 固定 tag / 私有镜像） |

> 不直接用 `gh release download` 的「不传 tag = latest」：release 是**先建后传资产**的，
> 某一轮建了 release 但资产没传全（构建失败 / 上传 502）时，GitHub 算出来的 latest 就是
> 那个空壳，只会得到 `no assets to download`。`ci.sh` 因此按时间倒序找第一个带
> `CIDR_ASSET` 的正式 release（`xn/build.sh` 发布成功后也会 `gh release edit --latest`
> 把 latest 钉到资产齐全的那一版）。找不到时会连 tag + 资产列表一起打出来。
>
> 私有仓库的 release 资产不能走网页下载地址（`releases/download/<tag>/<asset>`），
> 带 `Authorization` 也是 404；必须走 API，所以 CI 里用 `gh`。
> 另外 “latest” 的正确路径顺序是 `releases/latest/download/<asset>`，
> 不是 `releases/download/latest/<asset>`（后者把 `latest` 当成一个真实 tag）。

本地也可以把 cidr 放到 `PATH`，或用 `CIDR=/path/to/cidr` 指定。`ci.sh` 支持的
环境变量：

| 变量 | 默认 | 说明 |
| --- | --- | --- |
| `CIDR` | 空（走下载） | 已有 cidr 的路径或命令名，设置后不再下载 |
| `XN_REPO` | `leptonyu/xn` | release 所在仓库 |
| `CIDR_ASSET` | `xn.x86_64-unknown-linux-gnu.tar.xz` | release 里含 cidr 的那个包里（默认普通包） |
| `CIDR_TAG` | 空（自动挑） | 钉到某个 tag，例如 `v6.0.0`；空 = 按时间倒序找第一个带 `CIDR_ASSET` 的正式 release |
| `CIDR_URL` | 空 | 显式下载地址；设置后用它 curl，不再走 gh |
| `XN_REPO_TOKEN` | 空 | xn 是私有仓库，下载 release 资产用；和 xn 构建共用同一个 secret，只读即可 |
| `CIDR_SHA256` | 空 | 固定包的 sha256，设置后下载完先校验 |

`gen.sh` 本身不下载 cidr（只认 `CIDR` / `PATH`），生成方式不变：

```bash
cd network
./gen.sh                 # 生成八份 + 各自 .sha256sum
./gen.sh block           # xn_block.txt + xn_block_orig.txt + xn_block_all.txt
./gen.sh block_all       # 同上
./gen.sh cn              # xn_cn.txt
./gen.sh fake            # xn_fake.txt
./gen.sh us              # xn_us.txt
./gen.sh vpn             # xn_vpn.txt
./gen.sh allow           # xn_allow.txt
./gen.sh check           # 重新生成到临时目录，与工作区逐字节 + checksum diff（不落盘）
```

`country_asn` 源来自 ipinfo，首次运行或缓存超过 12h 时需要 token。
`cidr` 直接读环境变量 `IPINFO_TOKEN`，不需要写进 `cidr.yaml`：

```bash
IPINFO_TOKEN=... ./gen.sh all
```

`xn_block_all` 需要访问 GitHub；离线或固定上游快照时用本地 tarball：

```bash
SCANNERS_TARBALL=/path/to/internet-scanners.tar.gz ./gen.sh block
```

`github` 源（`https://api.github.com/meta`）匿名只有 **60 次/小时/IP**，CI 的共享
出口很容易 403。`gen.sh` 会先用 `GITHUB_TOKEN`（或 `GH_TOKEN`）预取到
`~/.cache/cidr/github-meta.json`，TTL 12h（`GITHUB_META_TTL_MIN` 可调）；403 /
超时 / 内容异常时沿用旧缓存并告警，只有「没缓存又拉不到」才失败。`cidr.yaml` 里
`github` 因此是本地 JSON 源（`.cache/github/meta.json`），不再由 cidr 直接联网：

```bash
GITHUB_TOKEN=... ./gen.sh us
```

不设 token 也能跑，但仍受匿名限流；只要之前成功拉过一次，403 就不会再中断生成。
旧的 `~/.cache/cidr/github`（v7 及以前 cidr 写的内置缓存）会在新缓存不存在时自动
当种子用，所以升级后第一次跑不会因为一次 403 就冷启动失败。
`GITHUB_META_URL` 可以指到镜像（离线测试也可以指 `file://`）。

`scanners` 是 `source: file`：每次运行全量重读 `.cache/scanners/all.txt`，不参与
`cache_max_age` 的 12h 缓存；scanner tarball 本身每次由 `gen.sh` 下载（或从
`SCANNERS_TARBALL` 复制）。

`cidr` 把其余源缓存在 `~/.cache/cidr/`，TTL 由 [`cidr.yaml`](cidr.yaml) 的
`cache_max_age: 12h` 决定（只看文件 mtime，没有 ETag/If-Modified-Since）。本机
`~/.cache` 不可写（例如沙箱）时，`gen.sh` 会退回 `network/.cache/`；也可以用
`XDG_CACHE_HOME` 显式指定。这个回退目录已在 `.gitignore` 里。

## CI

`.github/workflows/adguard.yml` 的每日 release 现在有两个 job：

1. `dns`：跑 `./network/dns/gen.sh all` 生成 DNS/AdGuard 制品（`dlc.dat` /
   `apple.conf` / `filter_49`），建当天 tag/release 并上传 DNS 资产；
2. `network`（`needs: dns`）：普通 `checkout`（不再需要 LFS），`actions/cache`
   缓存 `~/.cache/cidr`；用 `secrets.IPINFO_TOKEN`、`secrets.XN_REPO_TOKEN` 和
   `secrets.GITHUB_TOKEN` 跑 [`ci.sh`](ci.sh)——`ci.sh` 先用 `gh release download`
   拉最新的 cidr，把每份 `.txt` 单独压成 `.xz`，release 上传八份 `.txt.xz` 和
   各自的 `.txt.xz.sha256sum`（不打包 tar）。

缓存和 `cidr.yaml` 的 `cache_max_age: 12h` 对齐：key 是 **UTC 日期 + 12h 桶**，
`restore-keys: cidr-src-` 取最近一份。同桶重跑命中缓存、不重复下载；隔天/换桶
的那次缓存已超过 12h，会重下并刷新 mtime，所以列表每天都是新的。

network job 失败不会撤回已经发布的 DNS 制品，但整个 run 会标红。生成、校验和忽略
规则都在 `network/` 里；workflow 只是 release 编排。

发布资产：

```text
xn_block.txt.xz          xn_block.txt.xz.sha256sum
xn_block_orig.txt.xz     xn_block_orig.txt.xz.sha256sum
xn_block_all.txt.xz      xn_block_all.txt.xz.sha256sum
xn_cn.txt.xz             xn_cn.txt.xz.sha256sum
xn_fake.txt.xz           xn_fake.txt.xz.sha256sum
xn_us.txt.xz             xn_us.txt.xz.sha256sum
xn_vpn.txt.xz            xn_vpn.txt.xz.sha256sum
xn_allow.txt.xz          xn_allow.txt.xz.sha256sum
```

解压（release 只放 `.xz`，不再放 plain `.txt`）：

```bash
xz -d xn_block.txt.xz              # 输出 xn_block.txt
xz -dc xn_block.txt.xz > out.txt   # 不想覆盖/改名时
xz -df xn_block.txt.xz             # 同目录已有旧 xn_block.txt 时强制覆盖
```

旧 release 里可能还留着早期 workflow 的 plain `.txt` 和 `.txt.sha256sum`；
network job 会先用 `gh release delete-asset` 清掉它们，再上传新的 `.xz`。在清理
生效前，把 release 全下到同一目录再 `xz -d` 会因为「输出文件已存在」失败，这不是
压缩包损坏；用 `xz -df` 或 `xz -dc` 即可。

生成物不入 git（`network/.gitignore` 挡 `xn_*` 和 `.cache/`，`dns/` 的产物由仓库根
`.gitignore` 统一挡）；`network/` 里放 `cidr.yaml`、`gen.sh`、`ci.sh`、`dns/` 和文档。

> CI 首次运行需要仓库 secret `IPINFO_TOKEN`；没有缓存又没有 token 时，
> `country_asn` 源会失败。之后的运行即使 token 暂时缺失，也可以靠缓存完成。
> `GITHUB_TOKEN`（Actions 自带）用来预取 github meta，避免匿名限流 403；
> 不配也只是回退到旧缓存/匿名限额，生成不会因此中断。
>
> `cidr` 从 xn 的私有 release 下载，用的是和 xn 构建同一个仓库 secret
> `XN_REPO_TOKEN`（[`xn.yml`](../.github/workflows/xn.yml) 里那个）。下载只需要
> Contents: Read，现有的 write 权限当然也够；xn 公开后可以删掉这个 secret，
> `ci.sh` 会自动退回 `curl` 公开仓库的 latest 地址。

## 与 machine 的对应关系

| machine `modules/network/` | 这里 |
| --- | --- |
| `block.txt`（2026-06 旧快照，1716 行） | 不再对应 |
| `xn_block.txt`（block pipeline，1665 行） | `xn_block_orig.txt`（逐字节一致） |
| —（外部 scanner 列表，原来没有） | `xn_block_all.txt`（原始合并） |
| —（eBPF 用的 shrink 版，原来没有） | `xn_block.txt` |
| `xn_cn.txt` | `xn_cn.txt` |
| `xn_fake.txt` | `xn_fake.txt` |
| `xn_us.txt` | `xn_us.txt` |
| `xn_vpn.txt` | `xn_vpn.txt` |
| `cf.txt` + `cft.txt`（Ansible 合并） | `xn_allow.txt` |

迁移时的取舍：`cn` 是 `us` 的减法源，`fake` 是 `xn_us` 的附加段；`us` 本身不落文件。
原来的 plain block 保留为 `xn_block_orig.txt`，新的 `xn_block.txt` 是
`shrink(xn_block_all)` 的公网版本。
