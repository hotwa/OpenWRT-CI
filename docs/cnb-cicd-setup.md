# CNB 私有控制面 + GitHub 双备份编译 + Tailscale 四站自动 CD 指南

本架构采用 **「CNB 私有仓（NPC + 知识库 + 国内武汉 Headscale Tailscale CD 主控推送） ⇄ GitHub 公开仓（重度固件编译 + 加密产物双备份镜像）」**。
**切勿在本文件或任何代码仓库中填入真实私钥、Token、PAT 或密码。**

## 1. 需要创建的 CNB 仓库清单

请在同一个 CNB 组织（当前已绑定主力组织 `b2233`，若实际根组织 slug 不同，请同步替换 `.cnb.yml` 中 `imports:` URL 的组织名）下创建以下两个**私有**仓库：

| 仓库路径 | 仓库类型 | 用途 |
| --- | --- | --- |
| `b2233/openwrt-ci` | 私有普通代码仓 | 镜像 `hotwa/OpenWRT-CI`，运行 NPC `owrt-maintainer`、知识库 `knowledge:update`、PR 冒烟测试、自动同步 GitHub、以及国内低延迟 Tailscale CD 主控推送流水线 |
| `b2233/openwrt-ci-secrets` | 私有**密钥仓库**（禁止 `git clone`） | 仅通过 CNB Web 界面维护并带审计日志，存放 `github-sync.yml` 与 `firmware-cd.yml` |

> **CNB 与 GitHub 分工**：日常编码、NPC 协作与四站自动升级 CD **统一优先走 CNB**（国内直连武汉 Headscale DERP 900，延迟更低）；GitHub `hotwa/OpenWRT-CI` 负责重度 OpenWrt 固件编译并保留 `WRT_ENCRYPT_ARTIFACT: true` 加密产物作为双备份镜像。若提交仅涉及 CD/文档/运维脚本且不想打断在途固件构建，可在提交信息中加入 `[skip-fw-build]`。

## 2. 密钥仓库文件模板（仅占位符）

### 2.1 `github-sync.yml`（供 `main.push` 同步 GitHub 与触发编译使用）

```yaml
# 仅在 CNB 密钥仓库 Web 界面填写，切勿提交到普通代码仓
GITHUB_SYNC_USER: x-access-token
GITHUB_SYNC_PAT: "<Fine-grained PAT: repo=hotwa/OpenWRT-CI, Contents=Read&Write, Actions=Read&Write>"
```

### 2.2 `firmware-cd.yml`（供 `web_trigger_*` 与 `tag_deploy.*` CD 流水线使用）

```yaml
# 仅在 CNB 密钥仓库 Web 界面填写，切勿提交到普通代码仓
HEADSCALE_LOGIN: "https://headscale.jmsu.top"
HEADSCALE_AUTHKEY: "<Headscale reusable+ephemeral preauth key with tag:ci-debug + tag:ci-deploy>"
GITHUB_READ_PAT: "<Fine-grained PAT: repo=hotwa/OpenWRT-CI, Actions=Read-only>"
FIRMWARE_CD_AGE_PRIVATE_KEY: |
  <openwrt_config_backup_maintainer_ed25519 私钥全文，用于 age 解密 *-private-encrypted 产物>
FIRMWARE_CD_SSH_PRIVATE_KEY: |
  <openwrt_firmware_cd_ed25519 私钥全文>
FIRMWARE_CD_KNOWN_HOSTS: |
  <同时收录四台路由器 FQDN 的 Tailscale SSH Host Key 与 Dropbear Host Key 公钥行>
# 可选告警（推荐指向自建 ntfy https://notify.jmsu.top/<topic>；deny-all 模式必须配 write-only CD_ALERT_TOKEN）
# 现网 ECS (112.124.106.23) 已建最小权限账号 openwrt-cd-publisher（仅 write-only nikki-sub-7ies2y0b）；
# 备份路径 /root/backup/ntfy-openwrt-cd-20261226-140943/（严禁把 token 写入代码仓或对话）。
# CD_ALERT_WEBHOOK_URL: "https://notify.jmsu.top/nikki-sub-7ies2y0b"
# CD_ALERT_TOKEN: "<ntfy write-only token>"
# CD_ALERT_FORMAT: "auto"           # auto | ntfy | wecom | json
# CD_ALERT_ON_SUCCESS: "false"      # true 时升级成功也推送通知（默认仅失败/熔断告警）
```

> **安全边界**：`.cnb.yml` 中 `pull_request`、`issue.comment@npc`、`pull_request.comment@npc` **均不引入任何 `imports:` 密钥仓库**，确保 NPC 自动化编码与 PR 冒烟测试永远无法接触生产私钥与刷机凭证。

## 3. 四站清单与 `FIRMWARE_CD_KNOWN_HOSTS` 双通道 Host Key

四台现网路由器均已开启 `RunSSH=true`。跨 Tailnet 隧道访问 `:22` 时，服务端出示的是 **Tailscale SSH Host Key**；而 LAN/Dropbear 直连时出示的是 **Dropbear Host Key**。在 `FIRMWARE_CD_KNOWN_HOSTS` 中同时收录两组已核验的 `ssh-ed25519` 公钥行，以确保 `StrictHostKeyChecking yes` 在双通道下均零故障：

| 串行顺序 | 注册 ID | 型号 / LAN | 构建工作流 / 产物配置 | FQDN | Tailscale SSH 指纹（现网实测） | Dropbear 指纹（现网实测） |
| --- | --- | --- | --- | --- | --- | --- |
| 1（金丝雀） | `cs07-10` | RE-CS-07 / `192.168.10.1` | `RE-CS-07-BUILD.yml` / `IPQ60XX-RE-CS-07-NOWIFI` | `cs07-10.hs.jmsu.top` | `SHA256:HeonKk9w0kKzvwFwJtmgk7crg14OPkPGPLoNR9vW0Zc` | `SHA256:9ptqKSKgxUvuajQJQl96fi0MzrOGkByD0ytqxKDNjKc` |
| 2 | `ss01-12` | RE-SS-01 / `192.168.12.1` | `RE-Mesh-BUILD.yml` / `IPQ60XX-RE-SS-01` | `ss01-12.hs.jmsu.top` | `SHA256:wm5TAl//pIiQ2y2P23DVuZ7uRRGfntfscPJVVnig6UM` | `SHA256:ZWa1Ukx9RtxwTaYmEW/S7Hs+DS0KD/cLPjTyryCW5ek` |
| 3（主力网关） | `cs02-11` | RE-CS-02 / `192.168.11.1` | `RE-Mesh-BUILD.yml` / `IPQ60XX-RE-CS-02` | `cs02-11.hs.jmsu.top` | `SHA256:0RoeE4TS2l5S0aloQxQxUPM7V5F33FwnpvfDrH1HGuE` | `SHA256:/xbuljfkUkRvxaSKbPgV9u4u/5bR5ogvTT81a706Zl4` |
| 4（CPE-5G） | `cpe-5g-s13` | RE-SS-01 / `192.168.13.1` | `CPE-5G.yml` / `IPQ60XX-706-WIFI` | `cpe-5g-s13.hs.jmsu.top` | `SHA256:7aKEWCTBC096fPyhr6ILASgCmYPRBS2HUdrX0WskqgI` | `SHA256:uKBIzwm2ykc8mEwpovasrnLy3rcv7N9F+yxXX+EZG/U` |

## 4. 关键投产增强说明

- **大产物高速下载**：`Scripts/FirmwareFleetDeploy.sh` 自动通过 `aria2c` 16 线程下载 GitHub Azure Blob 302 SAS 签名地址（日志自动脱敏 query），CNB CD 阶段超时已放宽至 `45m`。
- **低内存 `RE-SS-01` 门禁（`ss01-12` 与 `cpe-5g-s13`）**：`/tmp` tmpfs 上限提升至 `576m`；`/etc` 配置体积使用 `du -xsk /etc` 避免重复计入 `/etc/nikki` bind-mount；刷前自动暂停脱离管理的 `nerdctl` 容器与 `multica`/`openwrt-mcp`/`samba4`/`containerd-test`/`nikki` 并 `drop_caches=3`，保留 `tailscale`/`dropbear`/`netifd`（及 CPE 链路）。
- **无损防断连升级与业务验收**：统一执行 `sysupgrade -b`（备份至 `/data/backup/`，校验 `gzip -t` 且不含 `/data/` 条目）+ `sysupgrade -T` + `nohup` 脱离 SSH 会话触发 `sysupgrade -f /tmp/sysupgrade.img`；重启后自动校验 `boot_id`、`firmware-commit`、`/data` 挂载、`tailscale0` 路由、核心服务（含 `cs02-11` 的 `picoclaw`/`acp-mcpd` 与 `cpe-5g-s13` 的 `lucky`/`mwan3`/`cpe6-route-audit-bootstrap`/`cpe5g-ipv6` 状态）与 `/rom` 脚本遮蔽情况。
- **CPE-5G USB-ADB 带外自愈**：仓库已内置 `Scripts/cpe5g-ipv6/usb-adb-shell.py` 与 `usb-tether-heal.mjs`，在 UDX710 跨天自动重启导致 `connmand`/gadget tethering 异常时自动经原生 USB ADB 恢复 `usb0` 与 `sipa_eth0`。

## 5. 三阶段验收操作手册

### 阶段 A：零风险只读 `PREFLIGHT`
1. 在 CNB `main` 分支点击自定义按钮 **「车队只读预检 PREFLIGHT」**；
2. `TARGET` 选 `all`（按 `cs07-10 -> ss01-12 -> cs02-11 -> cpe-5g-s13` 顺序），Run ID 可留空或填入绿灯构建 ID（`CS07_BUILD_RUN_ID`、`MESH_BUILD_RUN_ID`、`CPE5G_BUILD_RUN_ID`）以顺带验证 `age` 解密；
3. 确认日志输出 Wuhan DERP 900 延迟信息与四台设备 `preflight passed`。

### 阶段 B：NPC「替我上班」自动编码闭环
1. 在 CNB 私有仓新建演练 Issue，正文 `@owrt-maintainer` 并勾选 **「替我上班」**；
2. 确认 NPC 检索知识库后自动创建分支、补齐最小复现测试与修复并提 PR；
3. 确认 PR 自动触发 `repository-smoke-tests` 并全部转绿。

### 阶段 C：受控真机升级（必须人工明确批准）
1. 仅在确认对应 GitHub 构建工作流绿灯产出 `*-private-encrypted` 且用户明确批准后执行；
2. 点击 **「受控串行灰度升级 DEPLOY」**，选择目标（默认 `cs07-10`，也可单选 `ss01-12` / `cs02-11` / `cpe-5g-s13` 或全车队 `all`），填入对应 Run ID，在 `CONFIRM_FLASH` 中输入 `FLASH-APPROVED`（或通过 `tag_deploy.canary-cs07` / `tag_deploy.fleet-serial-prod` 审批流触发）；
3. 核对日志输出的 Markdown 验收表：`boot_id` 变化、`firmware-commit` 精确匹配、`/data` 仍为 `persistent` 块挂载、`tailscale0` 与核心服务运行正常、`/rom` 遮蔽检查项。

## 6. 端到端全自动 CI/CD 架构流程图

```mermaid
flowchart TD
    subgraph DEV["1. 研发与代码合入（CNB 私有仓 b2233/openwrt-ci）"]
        A["Issue / PR 评论 @owrt-maintainer<br/>或本地开发提交"] --> B["PR 冒烟测试<br/>(tests/test_*.sh + Python unittest)"]
        B -->|"通过并合入 main"| C["CNB main: push 流水线"]
        C --> C1["knowledge:update<br/>索引现行文档 (排除 docs/archive/**)"]
        C --> C2["cnb_sync_and_dispatch_github.sh<br/>安全扫描并快进推送 GitHub main"]
    end

    subgraph ROUTE["2. 变更路径智能分流（若无 [skip-fw-build]）"]
        C2 --> R0{"判定变更文件路径"}
        R0 -->|"仅 docs / CNB / CD 脚本"| R_SKIP["不触发固件编译"]
        R0 -->|"RE-CS-07 专属配置"| R_CS07["派发 RE-CS-07-BUILD.yml"]
        R0 -->|"package/picoclaw, acp-mcpd,<br/>omp-runtime, RE-CS-02 配置"| R_CS02["派发 RE-Mesh-BUILD.yml<br/>(BUILD_TARGET=re-cs-02)"]
        R0 -->|"RE-SS-01 配置"| R_SS01["派发 RE-Mesh-BUILD.yml<br/>(BUILD_TARGET=re-ss-01)"]
        R0 -->|"GENERAL.txt / 公共 Scripts /<br/>files / openwrt-mcp"| R_ALL["派发 CS-07 + RE-Mesh(all)"]
        R0 -->|"Scripts/cpe5g* / ConfigureCpe* /<br/>706-WIFI 配置"| R_CPE["派发 CPE-5G.yml<br/>(WAN_PROTOCOL=dhcp, 仅构建 B)"]
    end

    subgraph GH["3. 海外重度编译面（GitHub 公开仓 hotwa/OpenWRT-CI）"]
        R_CS07 --> G1["WRT-CORE.yml<br/>Repository Smoke Tests (含 jq 1.7)"]
        R_CS02 --> G1
        R_SS01 --> G1
        R_ALL --> G1
        R_CPE --> G1
        G1 --> G2["编译并生成加密产物<br/>(WRT_ENCRYPT_ARTIFACT=true)<br/>firmware.tar.age + SHA256SUMS + metadata.json"]
        G2 --> G3{"notify_cnb_cd 门禁<br/>ref == refs/heads/main?"}
        G3 -->|"否"| G_SKIP["跳过自动回调，仅保留产物"]
        G3 -->|"是（CNB_API_TOKEN:<br/>repo-cnb-trigger:rw）"| G4["github_notify_cnb_cd.sh<br/>按 CNB_AUTO_CD_POLICY<br/>POST api.cnb.cool/-/build/start"]
    end

    subgraph CNB_CD["4. 国内高速受控 CD 面（CNB fleet-cd:v1 容器）"]
        G4 --> D1["api_trigger_cd_deploy / preflight<br/>(全局锁 openwrt-fleet-cd)"]
        D1 --> D2["拉取 *-private-encrypted 产物<br/>age 解密 + 校验 SHA256 / metadata.json"]
        D2 --> D3["临时启动用户态 tailscaled (SOCKS5:1055)<br/>接入武汉 Headscale / DERP 900"]
        D3 --> D4["严格串行直连 4 台设备（任一失败立即熔断）<br/>cs07-10 -> ss01-12 -> cs02-11 -> cpe-5g-s13"]
        D4 --> CLEAN["endStages 断开并清理临时 Tailnet 节点"]
    end
```

### 连接拓扑与迁移说明

- **不经过 `cs07-10` 当跳板机**：CD 由 CNB `fleet-cd:v1` 容器启动用户态 `tailscaled`（`--socks5-server=127.0.0.1:1055`），通过 `ProxyCommand nc -x 127.0.0.1:1055 -X 5 %h %p` 直连 4 台路由器的 MagicDNS。`cs07-10` 只是串行灰度的第 1 站金丝雀。
- **Headscale / DERP 依赖边界**：强依赖 `https://headscale.jmsu.top` 控制面及至少一条数据面（当前以单区武汉 DERP 900 为主）；一旦 `nohup sysupgrade -f` 已在路由器启动，DERP 抖动不会中断刷写。
- **跨开发机迁移零流水线中断**：所有自动同步与 CD 凭据均托管在 `b2233/openwrt-ci-secrets` 与 GitHub Secrets/Variables（含 `CNB_API_TOKEN`、`CNB_AUTO_CD_POLICY`）。换新机器只需重新登录 CNB / GitHub CLI，以及按需迁移 Tailnet 接入与本地私钥。
