# OpenWRT-CI
云编译OpenWRT固件，开启内核eBPF，支持DAED 内核级透明代理

三站 DHCP 租约上报与 `*.pi.jmsu.top` 私有 DNS 的固件集成说明：
[docs/pi-dhcp-sync.md](docs/pi-dhcp-sync.md)。

## 四站自动化 CI/CD 升级（CNB 主控推送 + GitHub 双备份编译）

本仓库已实现 **CNB 私有仓主控（NPC + 知识库 + 国内武汉 Headscale Tailscale CD 自动推送）⇄ GitHub 公开仓编译与双备份镜像（`WRT_ENCRYPT_ARTIFACT: true`）** 闭环。无需再人工下载固件并手动 SSH `sysupgrade -c/-f`：

- 已纳入自动 CD 车队的 4 台设备（严格按金丝雀到主力顺序串行，任一失败立即熔断）：
  1. `cs07-10`（RE-CS-07，`192.168.10.1`，`RE-CS-07-BUILD.yml` / `IPQ60XX-RE-CS-07-NOWIFI`）
  2. `ss01-12`（RE-SS-01，`192.168.12.1`，`RE-Mesh-BUILD.yml` / `IPQ60XX-RE-SS-01`）
  3. `cs02-11`（RE-CS-02，`192.168.11.1`，`RE-Mesh-BUILD.yml` / `IPQ60XX-RE-CS-02`）
  4. `cpe-5g-s13`（RE-SS-01 CPE-5G，`192.168.13.1`，`CPE-5G.yml` / `IPQ60XX-706-WIFI`）
- 流程：CNB `main` 推送自动快进同步至 GitHub → 按变更目标触发加密产物编译 → CNB 触发 **「车队只读预检 PREFLIGHT」** → 人工确认后触发 **「受控串行灰度升级 DEPLOY」**（输入 `FLASH-APPROVED`），自动完成 `aria2c` 拉取、`age` 解密、`SHA256SUMS`/`metadata.json` 校验、`openwrt-upgrade-space` 门禁、`sysupgrade -b` 备份、脱离 SSH 的 `sysupgrade -f` 无损升级与重启后业务健康验收。
- 详细配置与密钥仓库模板见 [docs/cnb-cicd-setup.md](docs/cnb-cicd-setup.md) 与 [docs/firmware-fleet-cd.md](docs/firmware-fleet-cd.md)；Agent 协作约束见 [AGENTS.md](AGENTS.md)。

官方版：
https://github.com/immortalwrt/immortalwrt.git

高通版：
https://github.com/VIKINGYFY/immortalwrt.git

## 上游关系与 RE-SS-01 已验证基线

- CI 工作流上游：`davidtall/DaeWRT-CI`。
- 固件源码候选上游：`davidtall/immortalwrt:stable`。该移动分支只用于跟踪候选更新，不是自动生产基线。
- 上游合并策略见 `docs/upstream-merge-policy.md`。默认只做小原子吸收，不能用上游覆盖删除 hotwa 的京东云设备、Nikki、wrtbak/private build、CPE-5G 或 Headscale/Tailscale guard。
- CPE-5G 历史无无线回退基线：B 功能对照，2026-07-06 / `0bad892975fe49fd180f99b414a7f168bb694dd7` / Linux `6.18.37` / `IPQ60XX-706-NOWIFI`。2026-07-12 已在 `jdcloud,re-ss-01` 完成刷写并进入系统，`usb0=192.168.66.2/24`，OpenWrt 本机访问 CPE `192.168.66.1:6677` 返回 HTTP 200。
- A 纯底层对照使用同一 SHA/NOWIFI 配置、关闭 feature overlay，也已完成刷写并正常进入系统；保留为后续启动问题隔离基线。
- 2026-10-03 无线候选：CPE B 改用单机型 `IPQ60XX-706-WIFI`，继续固定上述完整源码 SHA；增加 RE-SS-01 无线驱动、IPQ6018 固件及板级校准文件。2.4 GHz IoT AP 为 `CPE-s13-IoT`，`HT20`、WPA2/CCMP，密码仅由私有 CI Secret 注入。2026-10-05 Action `37282283649` 已保留配置刷写并完成两次软重启，2.4 GHz AP 在线；断电冷启动后 AP/容器/身份恢复，实际 IoT 关联仍待验收，已验证 NOWIFI B 和 A 隔离基线仍保留，详见 [无线预设](docs/cpe-wifi.md)。
- 历史已知可启动回退点：2026-06-25 / `42a1f64b5dbd2a99d05daca94ae5a87eebff59b4` / Linux `6.18.35`。

### 6.18.68 / qca_ppe + qca_edma 基线（RE-CS-07 / RE-SS-01 / RE-CS-02）

RE-Mesh（RE-SS-01 / RE-CS-02）与 RE-CS-07 构建现已固定至 `VIKINGYFY/immortalwrt@5670379077cfb33e56e15f68000625b8cff81773`（`owrt` 分支，Linux `6.18.68`，较 `4b2c5b887a` 前进 361 个提交，含 1 次官方 master 合并 `717aa637c7`）。`CPE-5G.yml` 仍保持 `0fb9b10` 基线单独评估。

| 组件 | 精确版本 / 变更摘要 | 验证状态 |
| --- | --- | --- |
| 固件源码 commit | `VIKINGYFY/immortalwrt@5670379077cfb33e56e15f68000625b8cff81773`（`owrt`） | 待本轮 CI 编译与车队串行实机验收 |
| Linux kernel | `6.18.68`（自 `6.18.67` 升级，`a54330025`） | 随 pin 整包升级 |
| 主数据面（`qca_edma` + `qca_ppe` + `qca-ppe-qos` + flowtable） | 修复未打标签 PPPoE/standalone 端口 L3 接口隔离（`b29392a88`/`5a8ea310e`）、frag_list GSO 硬件切分与 page_pool 回收（`7a17c6a27`/`33841337f`）、MTU 变更流丢弃（`041533438`）、switch ops 竞态崩溃（`9777f6a28`）、AQM 线程 `TASK_IDLE`（`b468916c1`）、flowtable teardown/VLAN PVID（`e8dd3e1e15`/`3e003bad0d`） | 随 pin 整包升级 |
| 无线 `ath11k` / `hostapd` / `iw` | 恢复按 radio 隔离国家码提示（`31ac9318c7` 等）、移除 OpenWrt-13156 伪造帧踢下线回退（`514ed9c98e`）、`iw` EHT 缓冲溢出修复 | `999-ath11k-handle-country-channel-restrictions.patch` 含带宽 clamp 已校验 |
| `dnsmasq` 与基础组件 | 9 项安全修复（`113edb8ac`）、接口就绪后一次性启动与后台探测（`59fcabdd9e`/`141040bbed`/`64bac47f4b`）、`procd`/`odhcpd`/`dropbear`/`cpufreq`/`autocore` 修复 | 随 pin 整包升级 |

### 6.18.52 / NSS 接入与实机验收

CPE-5G、RE-Mesh（RE-SS-01 / RE-CS-02）、RE-CS-07 构建固定到 `VIKINGYFY/immortalwrt@0fb9b10cb9df51fb076470e1dd93d1c30dd89d83`，Linux `6.18.52`。CS07、SS01、CPE 已刷入 `567c319`，CS02 已刷入监管修复版 `863a288`；四台两次软重启通过。CS02 三组实际监管规则均 CN、Call trace 为 0；安装通用补挂脚本后，用户断电上电验收 USB 自动挂载及读写成功，核心服务和原 agent 身份恢复。用户明确允许此结果后合入 main，其他三台物理门禁暂缓，CPE UDX710 拔插不要求；不能把暂缓项标为实测通过。下表旧生产基线保留为历史回退参考。详细来源、产物摘要、数据库事故及验收限制见 [接入审查](docs/nss-6.18.52-candidate.md)。

| 候选组件 | 精确版本 / 对象 | 验证状态 |
| --- | --- | --- |
| Linux | `6.18.52`；tarball SHA256 `2b69564f7d4fea0c859b1959ba33709ee6e9139bd100e30a853b57159a8221b8` | 四台启动及两次软重启通过；CS02 无线修复与冷启动 USB 通过，其他物理门禁暂缓 |
| qca-nss-dp | `d8f802f0-r1`；tree `2bc15a723ed64c342026828774c99202683366c7` | patches 更新 |
| qca-nss-drv | `6aa14c7-r18`；tree `e34e64453e3325896fc05d5009014b398c76b96b` | patches / files 更新 |
| qca-nss-ecm | `8c7355b-r9`；tree `a7ade4e097e7047c9ce1e457dbf139d31b6076ee` | patches / 构建条件更新 |
| qca-ssdk | `d9a19649-r2`；tree `60e4b67d8923489d163f791e9c6f04674dc5ed1f` | patches 更新 |
| Qualcommax 内核补丁 | tree `46ebeb603056b335f74cb84672ac4e1a4cfc0b8d` | USB / WCSS 等需设备验收 |
| RE-SS-01 DTS | blob `a278a87acb783e546cc473878cb8fe5ca3d50a92` | 文件不变，继承的 SoC DTSI 有变 |
| CS02 ath11k 监管补丁 | 恢复原 `a4638cd` 的 `990-ath11k-clamp-reg-rule-bandwidth.patch`（仅 `0fb9b10` pin；`owrt` 4b2c5b887a 起同一 clamp 已由上游 `999-ath11k-handle-country-channel-restrictions.patch` 提供，安装器只校验不再注入）；SHA256 `dd4ad38515ad746630d28dae3669cfef7be3ddb6dc1fd552586a0cf137d1c38a` | backports 7.2 零 fuzz / C 回归通过；CS02 实机 CN / 0 Call trace、两次软重启及冷启动通过 |

| 组件 | 历史已验证回退版本 | 来源提交 |
| --- | --- | --- |
| 固件源码 commit | `VIKINGYFY/immortalwrt@0bad892975fe49fd180f99b414a7f168bb694dd7` | 7.06 产物 `/etc/openwrt_release` 的 `r0-0bad892` 解析结果；构建必须精确 detached checkout |
| Linux kernel | `6.18.37` | `target/linux/generic/kernel-6.18` blob `efbfe514334d0ec7ea223dfd217ee03a9842c8e3`；tarball SHA256 `a83cd200e6646db52866b8309e9137b9e9048b613cbda10ced2b811aae125255` |
| qca-nss 补丁树 | `package/qca-nss` | tree `16f46086b41275bcc004e534f966f9cd509cd146` |
| qca-nss-dp | `d8f802f0`，APK `6.18.37.2026.01.19~d8f802f0-r1` | tree `1d9f3483fbaecd08630d4982d6194c4bb8b30659` |
| qca-nss-drv | `6aa14c7`，APK `6.18.37.13.1.2026.01.12~6aa14c7-r18` | tree `ea51b83dab5384601fe66a1614d0cf0adbb99de4` |
| qca-nss-ecm | `8c7355b`，APK `6.18.37.13.1.2026.04.03~8c7355b-r8` | tree `052044910e24884c1060e87fd003c0cac716cb28` |
| qca-ssdk | `d9a19649`，APK `6.18.37.2025.11.14~d9a19649-r1` | tree `0ce02e13bdce01e62c1caf5e15d0e1f2ded0d1c1` |
| Qualcommax 6.18 内核补丁 | `target/linux/qualcommax/patches-6.18` | tree `d211c3263007c73642721596c4004424b32016a8` |
| RE-SS-01 DTS/DTB | `target/linux/qualcommax/dts/ipq6000-re-ss-01.dts`；FIT 描述 `OpenWrt jdcloud_re-ss-01` | DTS blob `a278a87acb783e546cc473878cb8fe5ca3d50a92` |
| CPE 无线候选配置 | `IPQ60XX-706-WIFI`；`kmod-ath11k-ahb`、`ath11k-firmware-ipq6018-ddwrt`、`ipq-wifi-jdcloud_re-ss-01` | 与已验证源码 SHA 相同；Action `37282283649` 刷写及两次软重启通过，冷启动恢复通过、IoT 关联待验；不提升 NOWIFI 基线 |
| RE-SS-01 factory pipeline | `append-kernel | pad-to 6144k | append-rootfs | append-metadata` | `ipq60xx.mk` blob `44a7716b4009d8be76c4c54fa399cf89bec4a838` |

Release 的 Source code tar.gz 只代表 `davidtall/DaeWRT-CI` 的 CI 脚本、配置和补丁层，不是 ImmortalWrt 内核源码。上表的内核、NSS、DTS 与 factory provenance 来自实际 sysupgrade 元数据以及完整 ImmortalWrt SHA。复现固件必须使用完整源码 SHA，不能拼接单项对象。普通 QCA 构建不受这个 CPE 专属固定影响。

`CPE-5G` 历史 A/B NOWIFI 对照已在 2026-07-12 通过启动门禁。A 保留同一 SHA、`IPQ60XX-706-NOWIFI`、关闭 feature overlay 和 `192.168.10.1`，用于底层隔离。2026-10-03 按用户 IoT 无线需求，B 新候选采用单机型 `IPQ60XX-706-WIFI`，保留原内核/NSS 选项和 `192.168.13.1` CPE 功能，增加无线组件。不能用历史 NOWIFI 启动结果替代无线候选的设备验收。

用户在 2026-10-06 确认今后日常 CPE 固件均使用 Wi-Fi。日常触发 `CPE-5G` 默认 `BUILD_BASELINE_A=false`，只构建 B `IPQ60XX-706-WIFI`；需要隔离启动、NSS 或网口故障时显式启用 A。B 的 artifact 名称包含 `CPE-5G-RE-SS-01-WIFI-B` 和 `IPQ60XX-706-WIFI`，准确标识型号和无线构建；历史 NOWIFI artifact 不能重命名为无线固件。

CPE-5G B 与普通 feature-overlay 构建共享 wrtbak/Headscale 首启门禁。factory 启动时先等待 wrtbak 判断是否恢复已有 `tailscaled.state`；仅在恢复终态确认没有可复用身份时才执行 Headscale 新注册，避免刷机产生临时残留节点。

CPE-5G B 还单独内置 mwan3：以太 WAN 是主线路（network/member metric `10`），UDX710 `usb0` 的 `5G` 是备用线路（metric `20`）。多目标健康检查识别“接口仍在线但互联网已断”，连续失败/恢复阈值抑制抖动；`192.168.66.0/24` CPE 管理链路和 `192.168.13.0/24` LAN 明确旁路默认策略，保持 Lucky 入站响应经 usb0 对称返回。该配置不进入 A 或普通 QCA 固件，详细参数与实机回滚门禁见 `docs/cpe-5g-preset.md`。

### CPE IPv6 入站与 Lucky

CPE-5G B 的受管原生 SIM IPv6、ESA 回源认证和 Lucky 原生 DDNS/ACME 配置见 [CPE Lucky 公网入口](docs/cpe-lucky-public-origin.md)。该私有配置仅进入加密产物；固件刷写及冷启动验收须另行记录。

CPE 的只读 SSH 检查与内网 API 发布规划可使用 [cpe-5g skill](.agents/skills/cpe-5g/SKILL.md)。[服务发布设计](docs/cpe-service-publishing.md) 说明 LiteLLM/vLLM、Bearer/SSE、ESA 及升级恢复要求；当前已授权 UDX Host 与 `ai.lucky.jmsu.top` 的三个精确 CPA API 路由；其他服务仍需逐项批准和扩展。

当前推荐公网服务链路为：`CPE 公网动态 IPv6:外部端口 -> CPE IPv6-to-IPv4 relay -> OpenWrt usb0 192.168.66.2:Lucky入口端口 -> Lucky反向代理 -> 192.168.13.x:服务端口`。Lucky 应监听 `192.168.66.2` 或 `0.0.0.0` 的指定入口端口；LAN 服务本身无需“转发到 192.168.66.2”。只开放明确需要的端口和 Host 规则，避免把整个 `192.168.13.0/24` 暴露给公网。

2026-10-03 已用现有 UDX710 固件实测 OpenWrt 与隔离 LAN 节点的原生 `/128` IPv6 出站，并从三个公网探测点取得 LAN 节点 HTTP 200；无需为此升级 UDX710。B 新增 Ethernet IPv4 主用/USB IPv4 备份、蜂窝 `/64` LAN 延伸、40 GiB 既有限额读取和 eMMC 身份持久化配置，名称采用用户选择的 `cpe-5g-s13`（注册及应用后为 `cpe-5g-s13.hs.jmsu.top`）。真实 Mac `en8` 已在双端 600 秒回滚实验中自动 SLAAC 并完成 IPv6 HTTPS，离线 RA 门禁也抓到 Router Lifetime 0；新 netifd 自动化、更多客户端、额度门禁、换前缀和重启仍待实机，运营商 DHCPv6-PD 未获证明。默认 `ra_dns=0` 继续使用既有 IPv4 DHCP DNS 管线。平时 IPv6 仍使用 SIM。2026-10-05 已验证真实 eMMC `/data` 挂载、原 Tailnet 身份保留、容器自动启动及两次软重启；现场修复经断电冷启动保留，SIM 换前缀后公网恢复，但 Lucky DDNS 查询权限报错尚待修复；替代固件仍需独立刷写验收。配置与验收详见 [CPE IPv6、备份和持久身份](docs/cpe-ipv6-backup.md)。

CPE A、B 产物（含配置测试包）统一使用 `private-encrypted` 加密交付，完整 payload 用固定 age v1.3.2 加密到维护公钥，SSH 维护私钥留在本机。公开仓库的 `private` 后缀不限制 artifact 下载权限；解密后仍需验证原 checksum、metadata、型号和镜像。A 功能隔离和普通 QCA/fleet 的原交付格式保持原样，命令见 [CPE 加密交付](docs/cpe-ipv6-backup.md#加密交付与本机解密)。

2026-07-12 实机门禁记录：GitHub Actions run [`29160402065`](https://github.com/hotwa/OpenWRT-CI/actions/runs/29160402065) 成功；B artifact digest 为 `sha256:bad3ff165840c982ed2ae337532ca456eb940560ae71665196cfa4245ce7631d`，B sysupgrade SHA256 为 `bb69688f6a4385e897d1cf6f9c355d22d279d94e9b9e3e87d9a15c434682485b`；A artifact digest 为 `sha256:e43afee3cb0a277e463ecb85f3ca991ea804d7dda6f56c434e30452c32dc67e7`。A、B 均已确认可启动，因此 B 现作为 CPE 功能生产基线；WiFi-YES 仍需单独测试，不能由本次 NOWIFI 结果推断。

双网卡 Windows 客户端若保留 `192.168.66.0/24 via 192.168.11.247` 的旧永久路由，会从 OpenWrt WAN 进入并被正常防火墙策略拒绝；这不代表 CPE overlay 失败。应让该网段经 LAN 网关 `192.168.13.1` 进入，使用已有 `lan -> wan/5G` forwarding。

更新上游后必须先作为候选构建，并在 RE-SS-01 上验证刷写、LAN/WAN、NSS、两次软重启、一次断电冷启动及 CPE 管理链路。出现无法启动、网口或 NSS 回归时，退回本表记录的上一个实机已验证完整 SHA，不回滚 hotwa 的功能提交。

LiBWrt：
https://github.com/davidtall/LiBwrt-openwrt-6.x

# U-BOOT

高通版：
https://github.com/chenxin527/uboot-ipq60xx-emmc-build
https://github.com/chenxin527/uboot-ipq60xx-nand-build
https://github.com/chenxin527/uboot-ipq60xx-nor-build

联发科版：
https://drive.wrt.moe/uboot/mediatek

京东云亚瑟 AX1800 Pro DAED 需要更换分区表和uboot,具体使用方法详见恩山帖子:
https://www.right.com.cn/forum/thread-8402269-1-1.html

# 固件简要说明：

固件每天早上4点自动编译。

固件信息里的时间为编译开始的时间，方便核对上游源码提交时间。

MEDIATEK系列、QUALCOMMAX系列、ROCKCHIP系列、X86系列。

# 目录简要说明：

workflows——自定义CI配置

Scripts——自定义脚本

Config——自定义配置

# hotwa 保留设备说明

hotwa 仓库需要长期保留京东云 `re-cs-07`、`re-ss-01`、`re-ss02` 三个型号。后续从上游合并时，如果上游删除这些型号，不要接受删除；如果上游新增其他设备，可以在保留这三个型号的基础上继续合并新增设备。

# AX6600-Athena LED 插件固定策略

`re-ss02` / `jdcloud_re-cs-02` / JDC AX6600-Athena 固件固定使用 `unraveloop/JDC-AX6600-Athena-LED-Controller` 的 `v2.4.0` 双包实现：`athena-led` 核心包 + `luci-app-athena-led` LuCI 界面包。`Scripts/Packages.sh` 以 tag `v2.4.0` 和提交 `a0eae21dc1119a56aaf8633c610af03a92f7493c` 固定该来源，避免后续上游同步或 unraveloop `main` 变化悄悄改变 LED 控制行为。

该插件由 `Scripts/function.sh` 在生成正式配置时只写入 `jdcloud_re-cs-02` 的 `DEVICE_PACKAGES`；`Config/TEST.txt` 的 per-device 配置用于快速配置验证。WIFI-YES 和 WIFI-NO 正式构建都会在编译后检查 `jdcloud_re-cs-02` manifest，缺少 `athena-led` 核心或 `luci-app-athena-led` 界面时 CI 直接失败。普通 QCA、`jdcloud_re-ss-01`、CPE-5G、RE-CS-07 等固件不要全局启用这两个包。

`NONGFAH/luci-app-athena-led` 是旧单包实现，包名同样叫 `luci-app-athena-led`，会与 unraveloop 的 LuCI 包冲突。保留它只能作为历史说明或手工回退参考，不要在 AX6600-Athena 固件里默认拉取或启用。后续从上游合并 Athena LED 相关改动时，必须保留本仓库的 unraveloop 固定来源和设备级限定，不能接受上游把 LED 包源改回 NONGFAH/haipengno1 或改成全局安装。

# hotwa AI 智能体与运行时生态（Multica / Pi / CommandCode）

本仓库深度内建了专为边缘路由器定制的 **AI 智能体运行时生态**：

- **固件基线与签名 generation**（见 `Scripts/fetch_node_runtime.sh`、`Scripts/fetch_uv_runtime.sh` 和 `agent-runtime`）：
  - **Node.js 24 LTS**（针对 `linux-arm64-musl` / `linux-x64-musl` 的静态构建）；
  - **uv 0.12.7 + 一个固定的 CPython 3.13 musl 镜像**：首次确认 `/data` 真正挂载后离线展开到 `/data/uv/python`，并提供 `python3` 给 Pi 与 Multica 角色；不会在启动后联网下载解释器，也不会污染根分区或 `/opt`；
  - **`pnpm` / `npm` / `npx` / `corepack`** 全局包管理；
  - **Pi Coding Agent**（`@earendil-works/pi-coding-agent`）及 `pi-package-manager`、`btw-pi`、`pi-agent-modes`、`pi-web-search`、`pi-commandcode-provider`、`pi-mcp-adapter`、`pi-subagents`、`@capdiem/pi-todo`、`@zephyrdeng/pi-review`、`@luxusai/pi-hindsight`、`pi-interactive-shell`、`@narumitw/pi-statusline`、`pi-wechat-assistant` 扩展；`pi-agent-modes` 支持 `--modes yolo` 无人值守模式，Multica agent 通过 `--custom-args` 启用；
  - **CommandCode CLI**（`command-code`，命令为 `cmdc`）；认证状态仅在设备首次登录后保存在 `/data/commandcode`，不写入固件镜像；
- **环境直通与 SSH 智能提醒**：
  - `/etc/profile.d/20-node-agent.sh` 与 `21-uv-python.sh` 优先解析 Runtime Manager 选定的 generation；`/data/node` 仅是指向该 generation 的兼容链接，不是可写 npm/pnpm 前缀；
  - `/etc/profile.d/30-agent-update-check.sh` 在 SSH 登录时非阻塞展示 Agent 状态，并引导使用 `agent-runtime upgrade`、verify 或 rollback；设备不执行 `npm install @latest`、`pnpm update` 或 CLI 自更新。

应用层 pin 由 `Agent-Runtime-Bump.yml` 手动触发（`workflow_dispatch`）检查，不再定时轮询。只有 arm64/x64 musl 完整 generation 均通过 CI probe、仓库守卫、签名及发布后，新的 pin 才会进入 `main`；设备下载并验签完整 generation 后原子切换。这个流程不是任何型号的真机门禁：固件推广仍须完成相应设备的独立刷写、启动、网络与回退验证。详见 `docs/agent-runtime-version-policy.md`、`docs/agent-runtime-release.md` 与 `docs/pi-extension-preload-policy.md`。

所有本仓库构建的 OpenWrt 镜像还注入统一的 `/data` 运行时：验证独立挂载后才使用持久缓存，空间不足时进入受限 fallback/emergency 模式；zram 固定为 256 MiB，不启用 eMMC swap。它同时提供只读 GPT/数据盘诊断、动态角色卡状态和默认关闭的 rclone 三快照备份能力。分区、格式化和未知挂载不会在普通启动时自动执行，完整边界见 `docs/data-runtime.md`。

# Tailscale / Headscale 全局开箱即用策略

- **私有 Mesh 网关默认开启**（`tailscale.lan_to_tailnet.enabled='1'`）：路由器开机自动下发明确的 `lan -> tailscale` 与 `tailscale -> lan` 防火墙转发规则，局域网所有客户端无需额外客户端即可访问获 Headscale ACL 授权的远端 Tailnet 与站点网段；`tailscale` 区仍保持 `forward=REJECT`。
- **子网路由接收开启**（`tailscale.settings.accept_routes='1'`）：默认接收其他节点通告的局域网网段（如 `192.168.8.x`, `192.168.9.x`）。
- **动态路由自愈**：公共 `WRT-CORE` 默认把 `tailscale-route-reconcile` 注入所有启用 Tailscale 的固件。服务从 netmap 动态核对 peer `/32`、批准的 `PrimaryRoutes`、MagicDNS、接口地址和实际 ping，自动适配路由表号；连续确认失败后才分级刷新/重启并受冷却保护，不写死网段或手工添加路由。详见 `docs/tailscale-route-reconcile.md`。
- **Nikki 规则直连联动**：在 `nikki-sub-merge` 规则中置顶 `100.64.0.0/10` 与 MagicDNS 直连，彻底解决 Fake-IP 劫持私有节点的问题。

# 设备支持与推广验证路线

1. **RE-CS-02 (JDC AX6600-Athena / 雅典娜)**：首发已验证生产基线（默认 LAN IP `192.168.11.1`，Wi-Fi 凭据经私有 Secret 注入）；
2. **RE-SS-01 (JDC AX1800 Pro / 亚瑟)**：当前已确认的亚瑟板型；推广测试时保持 mwan3 双网接入与 Agent 监控；
3. **RE-CS-01**：该仓库没有将其与 RE-SS-01 共用 GPT/分区表的契约；部署前必须按实际板型单独核对；
4. **RE-CS-07 (JDC AX1800 / 太乙 / ER1)**：后续推广测试；
5. **RE-CP-02 / RE-SP-01B (JDC AX3000 / 百里)**：可选推广测试。

# 上游合并差异性保护规则

后续与 `davidtall/DaeWRT-CI`、`davidtall/immortalwrt` 或 `VIKINGYFY/immortalwrt` 同步时，**必须绝对保留以下 hotwa 特性，严禁被上游覆盖删除**：
1. `Scripts/fetch_node_runtime.sh` 及 `files/etc/profile.d/` 运行时注入；
2. `files/etc/config/tailscale` 默认 `lan_to_tailnet.enabled=1` 与 `accept_routes=1`；
3. `luci-app-nikki` 与 `luci-app-wrtbak` 插件及护栏测试；
4. 京东云 `re-cs-02`, `re-cs-01`, `re-ss-01`, `re-cs-07` 设备适配与 Athena LED 双包规则；
5. `CPE-5G` 双构建及 mwan3 链路规则。

RE-CS-02 的 2.4 GHz IoT 兼容模式固定为无 HT/HE 的传统 b/g，保留两个 5 GHz HE80；见 [IoT 私有预设与验收](docs/re-cs-02-iot-wifi.md)。
