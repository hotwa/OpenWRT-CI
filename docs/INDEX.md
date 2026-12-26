# OpenWRT-CI 文档总索引（LLM Wiki）

本文件是仓库文档的**唯一总入口地图**，帮助新接手的人类或 AI Agent 在 30 秒内区分**现行权威规范**、**核心架构**、**设备专题**与**历史归档**。

> **检索策略**：CNB `knowledge:update` 已自动排除 `docs/archive/**`，避免知识库 / NPC 检索到已过期的单次排障报告。

---

## 1. 现行权威规范（改动相关模块前必读）

| 文档 | 状态 | 何时必读 |
| --- | --- | --- |
| [../AGENTS.md](../AGENTS.md) | 现行权威 | 所有 Agent 接手任务时的硬性红线、测试规范、CI/CD 与升级 SOP |
| [../README.md](../README.md) | 现行权威 | 仓库总览、四站 CI/CD 摘要、内核与固件基线表 |
| [cnb-cicd-setup.md](cnb-cicd-setup.md) | 现行权威 | CNB ⇄ GitHub ⇄ 武汉 Headscale 四站自动 CI/CD 架构、流程图、密钥模板与指纹 |
| [firmware-fleet-cd.md](firmware-fleet-cd.md) | 现行权威 | 四站设备注册表（`cs07-10`/`ss01-12`/`cs02-11`/`cpe-5g-s13`）、身份校验与串行灰度策略 |
| [upstream-merge-policy.md](upstream-merge-policy.md) | 现行权威 | 比较、cherry-pick 或吸收上游 `VIKINGYFY/immortalwrt` 等改动前必读 |
| [agent-runtime-version-policy.md](agent-runtime-version-policy.md) | 现行权威 | 修改 Node 24、uv/CPython 3.13、Pi/CommandCode/Multica 版本 pin 前必读 |
| [headscale-auto-enroll.md](headscale-auto-enroll.md) | 现行权威 | 修改 Tailscale / Headscale 首次启动自动注册与持久化路径前必读 |
| [ci-debug-gate.md](ci-debug-gate.md) | 现行权威 | 使用 `DEBUG_SSH=true` 接入 GitHub Actions 挂起 Runner 现场排障 SOP |

---

## 2. 核心架构、存储与网络专题

### 2.1 网络、Tailnet 与代理

| 文档 | 状态 | 内容摘要 |
| --- | --- | --- |
| [tailnet-mesh-multi-site.md](tailnet-mesh-multi-site.md) | 现行 | 多站点 Tailnet 组网、5 个标准标签与子网广播规则 |
| [tailscale-route-reconcile.md](tailscale-route-reconcile.md) | 现行 | Tailscale 动态路由自愈机制 |
| [nikki-dns-failopen.md](nikki-dns-failopen.md) | 现行 | Nikki DNS fail-open 保护 |
| [nikki-postboot-recovery.md](nikki-postboot-recovery.md) | 现行 | Nikki 启动后恢复（含晚到 LAN `ifup` 刷新劫持表热插拔） |
| [wan-action-inputs.md](wan-action-inputs.md) | 现行 | GitHub Actions `WAN_PROTOCOL` 输入约定 |
| [wan6-pppoe-policy.md](wan6-pppoe-policy.md) | 现行 | PPPoE `wan6` 日志与策略 |
| [wg-site-private-build.md](wg-site-private-build.md) | 可选/私有 | 私有双站 WireGuard 候选构建 |
| [gecoosac-auto-provision.md](gecoosac-auto-provision.md) | 现行 | 集客 AP（GecoOS AC）自动配置与 LevelDB 注意事项 |

### 2.2 存储、备份与容器运行时

| 文档 | 状态 | 内容摘要 |
| --- | --- | --- |
| [emmc-data-provisioning.md](emmc-data-provisioning.md) | 现行 | JDCloud eMMC 独立 `/data` 分区首次启动初始化 |
| [data-runtime.md](data-runtime.md) | 现行 | 全机型 `/data` 运行时与存储诊断 |
| [usb-boot-automount.md](usb-boot-automount.md) | 现行 | 开机 USB 存储自动挂载 |
| [rclone-data-backup.md](rclone-data-backup.md) | 现行 | `/data` rclone 快照备份 |
| [container-runtime-test.md](container-runtime-test.md) | 现行 | RE-SS-01 / RE-CS-02 / RE-CS-07 容器运行时测试 |

### 2.3 Edge AI Agent 生态（Node / Pi / Multica / PicoClaw）

| 文档 | 状态 | 内容摘要 |
| --- | --- | --- |
| [openwrt-mcp-pi-multica-guide.md](openwrt-mcp-pi-multica-guide.md) | 现行 | `openwrt-mcp`、Pi、Multica Runtime 与 PicoClaw 接入指南 |
| [agent-runtime-release.md](agent-runtime-release.md) | 现行 | Agent Runtime 签名不可变代际发布契约 |
| [agent-tools-shared-layout.md](agent-tools-shared-layout.md) | 现行 | Pi / CommandCode / Multica 共享工具目录 |
| [agent-unified-paths-and-hindsight.md](agent-unified-paths-and-hindsight.md) | 现行 | 统一 Agent 持久路径、ACP 凭据模式与 Hindsight 说明 |
| [ai-agent-packages-autoupdate.md](ai-agent-packages-autoupdate.md) | 现行 | PicoClaw / `luci-app-picoclaw` / OpenWrt-MCP / `omp-runtime` 更新通道边界 |
| [agent-role-card-sync.md](agent-role-card-sync.md) | 现行 | Pi 与 CommandCode 角色卡同步 |
| [commandcode-model-dynamic-selection.md](commandcode-model-dynamic-selection.md) | 现行 | CommandCode 模型动态选择机制 |
| [multica-agent-bootstrap-rebind.md](multica-agent-bootstrap-rebind.md) | 现行 | Multica Agent bootstrap 与 runtime 重绑定 |
| [multica-cli-version-probe.md](multica-cli-version-probe.md) | 现行 | Multica 版本探测快速路径 |
| [pi-dhcp-sync.md](pi-dhcp-sync.md) | 现行 | Pi 设备 DNS DHCP 租约上报 |
| [pi-extension-preload-policy.md](pi-extension-preload-policy.md) | 现行 | Pi 扩展预装与兼容性策略 |

---

## 3. 设备专属维护与专题调研

### 3.1 `cpe-5g-s13`（`192.168.13.1`）

| 文档 | 状态 | 内容摘要 |
| --- | --- | --- |
| [cpe-5g-preset.md](cpe-5g-preset.md) | 现行 | CPE-5G 固件预设基线 |
| [cpe-ipv6-backup.md](cpe-ipv6-backup.md) | 现行 | 蜂窝 IPv6、IPv4 备份、额度守护与持久身份 |
| [cpe-remote-management.md](cpe-remote-management.md) | 现行 | 远程管理、主备网络（`mwan3`）与 `cpe5g-tailnet-udx` |
| [cpe-lucky-persistence.md](cpe-lucky-persistence.md) | 现行 | Lucky 持久化与维护 |
| [cpe-lucky-public-origin.md](cpe-lucky-public-origin.md) | 现行 | SIM IPv6 与 Lucky 公网源站 |
| [cpe-service-publishing.md](cpe-service-publishing.md) | 现行 | 内网 API HTTPS 发布设计 |
| [cpe-api-container.md](cpe-api-container.md) | 现行 | CPE B CLIProxyAPI 容器 |
| [cpe-wifi.md](cpe-wifi.md) | 现行 | CPE-5G RE-SS-01 无线候选配置 |
| [cpe-sms-quota-guard.md](cpe-sms-quota-guard.md) | 现行 | 中国电信 `10001` 短信额度校准、`2G/1G/72h` 断流守护与可选 `ntfy` 告警手册 |

### 3.2 `re-cs-02`（`192.168.11.1`）与 `re-cs-07`（`192.168.10.1`）

| 文档 | 状态 | 内容摘要 |
| --- | --- | --- |
| [re-cs-02-iot-wifi.md](re-cs-02-iot-wifi.md) | 现行 | RE-CS-02 2.4 GHz IoT 兼容预设 |
| [re-cs-07-failover-firmware.md](re-cs-07-failover-firmware.md) | 现行 | RE-CS-07 灾备固件设计 |
| [re-cs-07-postboot-reliability.md](re-cs-07-postboot-reliability.md) | 现行 | RE-CS-07 启动自愈与 CI/CD 验收 |

### 3.3 调研与参考资料（非规范，不直接作为执行指令）

| 文档 | 状态 | 内容摘要 |
| --- | --- | --- |
| [FIX-PERSISTENCE-ANALYSIS.md](FIX-PERSISTENCE-ANALYSIS.md) | 参考 | 修复持久性与长期稳定性分析 |
| [NSS-DRIVER-RESEARCH.md](NSS-DRIVER-RESEARCH.md) | 参考（旧基线） | 早期高通 NSS 驱动调研（当前 6.18.68 固件主数据面为 `qca_ppe` + `qca_edma`） |
| [nss-6.18.52-candidate.md](nss-6.18.52-candidate.md) | 参考（CPE 基线） | Linux 6.18.52 候选接入记录 |
| [opencode-integration-research.md](opencode-integration-research.md) | 参考 | OpenCode 集成研究报告 |
| [pi-local-firmware-comparison.md](pi-local-firmware-comparison.md) | 参考 | 2026-10-07 本机 Pi 与 OpenWrt 插件差异快照 |
| `codex-prompts/` / `superpowers/` | 参考 | 历史提示词、设计 spec 与执行计划 |

---

## 4. 历史归档（`docs/archive/`，默认不进 CNB 知识库）

以下文件均为一次性历史审查或排障验证记录，仅作溯源保留（`git mv` 保留完整历史）：

| 归档文档 | 说明 |
| --- | --- |
| [archive/architecture-review-2026-08.md](archive/architecture-review-2026-08.md) | 2026-08 系统级架构审查报告 |
| [archive/headscale-acl-missing-192.168.12-20260901.md](archive/headscale-acl-missing-192.168.12-20260901.md) | 2026-09-01 Headscale ACL 缺失诊断报告 |
| [archive/container-agent-validation-2026-09-09.md](archive/container-agent-validation-2026-09-09.md) | 2026-09-09 容器网桥与 Agent 上下文验证 |
| [archive/boot-recovery-followup-2026-09-10.md](archive/boot-recovery-followup-2026-09-10.md) | 2026-09-10 开机恢复跟进记录 |
| [archive/multica-role-sync-live-2026-09-10.md](archive/multica-role-sync-live-2026-09-10.md) | 2026-09-10 Multica 角色同步实机验证 |
| [archive/multica-unattended-verification-2026-09-10.md](archive/multica-unattended-verification-2026-09-10.md) | 2026-09-10 Multica 无人值守验证 |
| [archive/cpe-telecom-quota-calibration.md](archive/cpe-telecom-quota-calibration.md) | 已退役的原 `ChinaTelecomMonitor` 软校准说明（已由 `cpe-sms-quota-guard.md` 取代） |
