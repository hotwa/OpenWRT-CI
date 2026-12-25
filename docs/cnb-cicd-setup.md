# CNB (cnb.cool) NPC + GitHub Actions + Tailscale 智能研发与受控自动升级配置指南

本文档记录 `hotwa/OpenWRT-CI` 采用的 **「CNB 私有仓（NPC + 知识库 + 国内高速 Tailscale CD 控制面）⇄ GitHub 公开仓（海外重度固件编译执行面）」** 双仓架构与密钥仓库模板。**严禁在本文档或任何代码仓库中填入真实私钥、Token、PAT 或密码。**

## 1. 需要创建的 CNB 仓库清单

请在同一个 CNB 组织（当前已绑定主力组织 `b2233`，若实际根组织 slug 不同，请同步替换 `.cnb.yml` 中 `imports:` URL 的组织名）下创建以下两个**私有**仓库：

| 仓库路径 | 仓库类型 | 用途 |
| --- | --- | --- |
| `b2233/openwrt-ci` | 私有普通代码仓 | 镜像 `hotwa/OpenWRT-CI`，运行 NPC `owrt-maintainer`、知识库 `knowledge:update`、PR 冒烟测试、自动同步 GitHub、以及 Tailscale CD 流水线 |
| `b2233/openwrt-ci-secrets` | 私有**密钥仓库**（禁止 `git clone`） | 仅通过 CNB Web 界面维护并带审计日志，存放 `github-sync.yml` 与 `firmware-cd.yml` |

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
  <同时收录三台路由器 FQDN 的 Tailscale SSH Host Key 与 Dropbear Host Key 公钥行>
```

> **安全边界**：`.cnb.yml` 中 `pull_request`、`issue.comment@npc`、`pull_request.comment@npc` **均不引入任何 `imports:` 密钥仓库**，确保 NPC 自动化编码与 PR 冒烟测试永远无法接触生产私钥与刷机凭证。

## 3. `FIRMWARE_CD_KNOWN_HOSTS` 双通道 Host Key 说明

三台现网路由器均已开启 `RunSSH=true`。跨 Tailnet 隧道访问 `:22` 时，服务端出示的是 **Tailscale SSH Host Key**；而 LAN/Dropbear 直连时出示的是 **Dropbear Host Key**。建议在 `FIRMWARE_CD_KNOWN_HOSTS` 中同时收录两组已核验的 `ssh-ed25519` 公钥行，以确保 `StrictHostKeyChecking yes` 在双通道下均零故障：

| 注册 ID | FQDN | Tailscale SSH 指纹（2026-12-24 现网实测） | Dropbear 指纹（2026-12-24 现网实测） |
| --- | --- | --- | --- |
| `cs07-10` | `cs07-10.hs.jmsu.top` | `SHA256:HeonKk9w0kKzvwFwJtmgk7crg14OPkPGPLoNR9vW0Zc` | `SHA256:9ptqKSKgxUvuajQJQl96fi0MzrOGkByD0ytqxKDNjKc` |
| `ss01-12` | `ss01-12.hs.jmsu.top` | `SHA256:wm5TAl//pIiQ2y2P23DVuZ7uRRGfntfscPJVVnig6UM` | `SHA256:ZWa1Ukx9RtxwTaYmEW/S7Hs+DS0KD/cLPjTyryCW5ek` |
| `cs02-11` | `cs02-11.hs.jmsu.top` | `SHA256:0RoeE4TS2l5S0aloQxQxUPM7V5F33FwnpvfDrH1HGuE` | `SHA256:/xbuljfkUkRvxaSKbPgV9u4u/5bR5ogvTT81a706Zl4` |

## 4. 三阶段验收操作手册

### 阶段 A：零风险只读 `PREFLIGHT`
1. 在 CNB `main` 分支点击自定义按钮 **「车队只读预检 PREFLIGHT」**；
2. `TARGET` 选 `all`（按 `cs07-10 -> ss01-12 -> cs02-11` 顺序），Run ID 可留空或填入绿灯构建 ID 以顺带验证 `age` 解密；
3. 确认日志输出 Wuhan DERP 900 延迟信息与三台设备 `preflight passed`。

### 阶段 B：NPC「替我上班」自动编码闭环
1. 在 CNB 私有仓新建演练 Issue，正文 `@owrt-maintainer` 并勾选 **「替我上班」**；
2. 确认 NPC 检索知识库后自动创建分支、补齐最小复现测试与修复并提 PR；
3. 确认 PR 自动触发 `repository-smoke-tests` 并全部转绿。

### 阶段 C：单机金丝雀 `cs07-10` 真机升级（需人工明确批准）
1. 仅在确认 GitHub `RE-CS-07-BUILD.yml` 绿灯产出 `*-private-encrypted` 且用户明确批准后执行；
2. 点击 **「受控串行灰度升级 DEPLOY」**，保持 `TARGET=cs07-10`，填入 `CS07_BUILD_RUN_ID`，在 `CONFIRM_FLASH` 中输入 `FLASH-APPROVED`（或通过 `tag_deploy.canary-cs07` 审批流触发）；
3. 核对日志输出的 Markdown 验收表：`boot_id` 变化、`firmware-commit` 精确匹配、`/data` 仍为 `persistent` 块挂载、`tailscale0` 与核心服务运行正常、`/rom` 遮蔽检查项。
