# OpenWrt-MCP、Pi、Multica Runtime 接入与 PicoClaw 可选启用说明

## 1. 组件矩阵与版本锁定

| 组件 | 上游仓库 | 锁定版本 / Tag | Commit | License |
| --- | --- | --- | --- | --- |
| `picoclaw` | `https://github.com/sipeed/picoclaw` | `v0.3.1` | `2cf030d2fd3b871d7ec17e3be34c24688aac76da` | MIT |
| `luci-app-picoclaw` | `https://github.com/GennKann/luci-app-picoclaw` | `v1.2.1` | `aefe9b58fe4210b28a0e6f87e584dbcc0e912992` | MIT |
| `openwrt-mcp` | `https://github.com/GlassOnTin/openwrt-mcp` | `v0.5.0` | `e6da35333a4fe64d41fbe62879fc159dee7a9f11` | MIT |

设备差异化选择（严禁写入 `Config/GENERAL.txt`）：

| 设备 | Profile | `openwrt-mcp` | `picoclaw` | `luci-app-picoclaw` |
| --- | --- | --- | --- | --- |
| JDCloud RE-SS-01（约 800MB RAM） | `Config/IPQ60XX-RE-SS-01.txt` | `=y` | not set | not set |
| JDCloud RE-CS-07（约 2GB RAM） | `Config/IPQ60XX-RE-CS-07-NOWIFI.txt` | `=y` | not set | not set |
| JDCloud RE-CS-02（约 3GB RAM） | `Config/IPQ60XX-RE-CS-02.txt` | `=y` | `=y` | `=y` |

> 注意：`openwrt-mcp` 默认仅监听 `127.0.0.1:8730`，默认**零 policy、零 token**。`tools/list` 会列出全部 9 个工具（`ubus_list`、`ubus_call`、`uci_apply`、`uci_confirm`、`uci_get`、`exec`、`wg_new_client`、`mfa_unlock`、`logread`），但**除 `ubus_list` 外均被默认策略拒绝**；`mfa_unlock` 在未执行 `openwrt-mcp-ctl mfa enrol` 注册密钥时无效。请勿将默认状态误描述为“全部只读工具默认可用”。

## 2. OpenWrt-MCP 安全模型与残余风险（root 账户说明）

- 运行路径：`/data/agents/openwrt-mcp/{config,state,state/pending,audit,logs,credentials}`（目录 `0700`、配置/token 文件 `0600`）。`/data` 未挂载为块设备 `ext4`/`f2fs` 时拒绝初始化和启动，绝不回写根 overlay。
- **运行账户现状**：当前 `openwrt-mcp` procd 服务**仍以 `root` 运行**，因为 OpenWrt 本地 `ubus` socket / `uci` / `logread` 操作需要 root 权限（与上游 README 一致）。**不能宣称已完成低权限降权**。
- 现有纵深防御措施：
  1. 代码层面硬性拒绝绑定非 loopback 地址（仅 `127.0.0.1:8730`）；
  2. 每个请求强制 Bearer Token 校验（无 token 或错误 token 返回 HTTP `401`），仅存储 SHA-256 摘要；
  3. 拒绝非 loopback `Origin` 头（HTTP `403`）；
  4. 默认零 policy，除 `ubus_list` 外全部拒绝；
  5. 安全补丁 `package/openwrt-mcp/patches/001-audit-redaction-rollback-0600.patch`：
     - 将 `code` 加入审计脱敏键名（覆盖 `mfa_unlock` TOTP 验证码）；
     - 针对 `uci_apply` 根据同层 `option` 名对 `value` 脱敏（覆盖 `password`/`secret`/`token`/`key`/`*_key` 等，保留 `proto=static` 等普通值）；
     - `uci_apply` 生成的 rollback snapshot 先以 `0600` 创建并校验，失败时清理临时文件。
- 后续可选加固方向（root-helper 拆分）：将 HTTP/MCP 解析与鉴权进程降至 `openwrt-mcp`（uid/gid `65531`），通过仅 root 可控的本地 Unix socket 转发受白名单限制的 `ubus`/`uci`/`logread` 操作至小型 root helper，从而消除网络解析面以 root 运行的残余风险。

## 3. 独立 Pi 会话接入 OpenWrt-MCP

仓库固件默认 `files/etc/pi/agent/settings.json` 已包含 `"extensions": ["builtin:mcp"]`，`files/usr/sbin/pi-settings-merge.js` 会自动迁移并保留 `builtin:mcp`（**不要安装已退役的 `pi-mcp-adapter`**）。

用户级 MCP 配置路径为 `/data/pi/agent/mcp.json`（`/root/.pi` 由 `agent-data-prep` 软链到 `/data/pi`）。固件不会覆盖管理员已有的 `/data/pi/agent/mcp.json`，也不会内置真实 Token。

### 方式 A：使用配对脚本（推荐）

```sh
# 1. 启动 openwrt-mcp（确认 /data 已挂载）
/etc/init.d/openwrt-mcp enable
/etc/init.d/openwrt-mcp start

# 2. 为本机生成独立 token 并尝试通过 `pi mcp add` 注册（不覆盖其他无关 MCP server）
/usr/sbin/openwrt-mcp-pi-pair

# 3. 按需授予最小只读权限（示例：仅允许 logread 与 network.*/iwinfo.* 的 ubus_call，30 天有效）
openwrt-mcp-ctl allow pi logread '' 30d
openwrt-mcp-ctl allow pi ubus_call 'network.* iwinfo.*' 30d
/etc/init.d/openwrt-mcp restart
```

> 若提示 `pi mcp add` 失败或参数差异（不同 Pi 版本 CLI 参数可能变化），请先运行 `pi --help` / `pi mcp --help` 核对；脚本已将 token 以 `0600` 权限保存至 `/data/agents/openwrt-mcp/credentials/pi.token`。

### 方式 B：手工注册与 Bearer 握手验证

```sh
# 生成或读取本机 token（不要把 token 粘贴到日志/聊天/提交中）
TOKEN_FILE=/data/agents/openwrt-mcp/credentials/pi.token

# 注册到 /data/pi/agent/mcp.json
pi --agent-dir /data/pi/agent mcp add openwrt-mcp \
  --url http://127.0.0.1:8730/mcp \
  --header "Authorization=Bearer $(cat "$TOKEN_FILE")" \
  --exposure deferred
chmod 0600 /data/pi/agent/mcp.json

# 验证 1：/health 不泄露敏感信息
curl -fsS http://127.0.0.1:8730/health

# 验证 2：无 token 访问 /mcp 必须返回 401
curl -s -o /dev/null -w '%{http_code}\n' -X POST http://127.0.0.1:8730/mcp

# 验证 3：带 Bearer token 发起 initialize 握手（仅本地 loopback）
curl -fsS -X POST http://127.0.0.1:8730/mcp \
  -H "Authorization: Bearer $(cat "$TOKEN_FILE")" \
  -H "Content-Type: application/json" \
  -H "Accept: application/json, text/event-stream" \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"verify","version":"1.0"}}}'
```

## 4. Multica Runtime 与 Pi MCP 协同机制

依据上游 `multica-ai/multica` Issue `#8961` 与已合并 PR `#9063`（commit `92d0b6666d51926b56864969bc7c5a942f71c577`）：

- 当前仓库 `Scripts/fetch_multica_runtime.sh` 固定 `MULTICA_VERSION=0.8.1`，晚于该 PR。
- Multica 启动 Pi 时（`files/etc/init.d/multica` 设置 `HOME=/root`、`MULTICA_PI_PATH=/usr/sbin/multica-pi-cli`、工作目录 `/data/multica`）：
  - 会写入权限为 `0600` 的临时 `mcp-extension.mjs`，通过 `pi.registerMcpServer` 与 `--extension` 注入工作区级 MCP；
  - **不会**写入任务目录 `.pi/mcp.json`，**不会**传入 `--approve`。
- Pi 仍会读取用户级 `~/.pi/agent/mcp.json`（即 `/data/pi/agent/mcp.json`）。
- **去重与优先级**：
  - 同名 server（例如均命名为 `openwrt-mcp`）不会重复启动；
  - 不同名的本地 server 会各自启动，因此**不要**用不同名字重复注册同一个 `http://127.0.0.1:8730/mcp`；
  - 统一使用 `openwrt-mcp` 名称通过 `pi mcp add` 注册到 `/data/pi/agent/mcp.json`，即可让独立 Pi 会话与 Multica 调起的 Pi 会话共享同一入口，同时不污染 `/data/multica` 任务目录。

## 5. 后续可选启用 PicoClaw 的方式

### 在已内置的 RE-CS-02（约 3GB RAM）上启用

1. 服务默认**不**开机自启且**无模型时 fail-closed 拒绝启动**。
2. 编辑 `/data/agents/picoclaw/config/config.json`（或在 LuCI → 服务 → PicoClaw 中配置）添加模型与指向 Magpie（如 `http://127.0.0.1:3425/v1`）或受控网关的 `model_list` 条目及 `agents.defaults.model_name`（密钥优先通过 `picoclaw model add -k ...` 存入 `0600` 的 `/data/agents/picoclaw/config/.security.yml`）。
3. 确认 `gateway.host` 保持 `127.0.0.1`，然后启动：
   ```sh
   /etc/init.d/picoclaw enable
   /etc/init.d/picoclaw start
   ```
4. 如需让 PicoClaw 访问 OpenWrt-MCP，建议为 PicoClaw 创建**独立** client token（`OPENWRT_MCP_CLIENT=picoclaw`）并单独授予最小策略，避免与 Pi 共用 token。

### 在 RE-SS-01（约 800MB RAM）或 RE-CS-07（约 2GB RAM）上可选启用

默认均未内置（`# CONFIG_PACKAGE_picoclaw is not set`、`# CONFIG_PACKAGE_luci-app-picoclaw is not set`）。如需启用：

1. 先运行对应实机资源探针（`Scripts/probe_re_ss_01.sh` / `Scripts/probe_re_cs_07.sh`），确认可用内存余量（RE-SS-01 须重点评估与 Multica/Pi 并发时的 OOM 风险，建议保持单任务串行）。
2. 在对应设备 `Config/IPQ60XX-RE-*.txt` 中将两包改为 `=y`（仍禁止写入 `Config/GENERAL.txt`），提交测试分支并通过 GitHub CI/CD 编译验证后按受控刷机流程验收。

## 6. 实机资源测试与非破坏性验收脚本

- 通用只读资源探针：`Scripts/fleet_resource_probe.sh --device <re-ss-01|re-cs-07|re-cs-02>`
  - 薄包装：`Scripts/probe_re_ss_01.sh`、`Scripts/probe_re_cs_07.sh`、`Scripts/probe_re_cs_02.sh`
  - 采集项：OpenWrt-MCP 空载 RSS、最小只读 `ubus_list` 调用期间峰值 RSS、Pi 空载与任务态 RSS、Multica RSS、系统 `MemAvailable`、CPU 负载、进程总数、内核 OOM 日志计数、网络转发计数（`/proc/net/dev` 前后差值）。
  - 默认纯只读，不修改 `/etc` 或路由器配置；可选通过 `--mcp-token-file`（仅读取本地 0600 文件，不打印或写入日志）执行一次最小 `ubus_list` 探针。
- 非破坏性验收检查脚本：`Scripts/fleet_acceptance_check.sh --host <ip> --device <model>`
  - 仅检查 SSH、LuCI HTTP 响应、`127.0.0.1:8730/health` 与 `/mcp` 无 token `401`、Pi/Multica 状态与 `/data` 挂载、Magpie 端口连通性（`127.0.0.1:3425/v1/models`）。

## 7. 自动化配置、UID 与 `omp-runtime` 说明

### CS02 固件中的 PicoClaw 摘要与 LuCI 等待时间

- 从 0.3.1-r2 起，构建机使用 Go 1.26，按 Makefile 固定的提交和 SHA-256 下载源码。OpenWrt 在准备阶段应用 `package/picoclaw/patches/010-wait-for-cli-summaries.patch`，随后编译静态 ARM64 程序。首次构建需要能够下载 go.sum 校验的模块。
- CLI 退出前等待本轮已触发的自动摘要写入会话。没有触发摘要时直接退出。LuCI 使用同包的 `/usr/libexec/picoclaw-chat-worker`，默认超时 255 秒，可用 `PICOCLAW_CHAT_TIMEOUT` 覆盖。摘要阈值仍由设备的 `/data` 配置决定。
- 升级后检查 `/rom/usr/bin/picoclaw version` 和 `/usr/bin/picoclaw version` 均带 `-wait1`，并比对 ROM 与运行中的 worker。二者有差异时先核对 overlay 中的旧覆盖文件。
- 候选更新会重放补丁，并运行 `python3 tests/test_picoclaw_summary_wait.py /path/to/native/picoclaw`。第二个可选参数是解包后的 worker 路径。测试使用临时会话和本地延迟响应，覆盖普通对话、分段摘要、合并及下轮读取。

### PicoClaw 持久化与 Magpie 自动同步
- 运行账户默认 UID/GID 为 **`65530`**（避免与 Magpie 容器 `nonroot` `65532` 冲突）。
- `sysupgrade -c` 会保留旧 overlay 的 `/etc/passwd`、`/etc/group`；`picoclaw-prepare` 启动时若发现旧的 `65532` 账户，会自动改写为 `65530` 并递归改属主 `/data/agents/picoclaw`（幂等，仅迁移一次）。手工迁移等价于：
  ```sh
  /etc/init.d/picoclaw stop
  sed -i 's/^picoclaw:x:65532:65532:/picoclaw:x:65530:65530:/' /etc/passwd
  sed -i 's/^picoclaw:x:65532:/picoclaw:x:65530:/' /etc/group
  chown -R 65530:65530 /data/agents/picoclaw
  /etc/init.d/picoclaw start
  ```
- `picoclaw-prepare` 在确认 `/data` 挂载后幂等维护兼容软链 `/root/.picoclaw -> /data/agents/picoclaw`（不覆盖已有普通目录）；交互式 shell 通过 `/etc/profile.d/26-picoclaw.sh` 在 `/data` 持久化契约生效时自动导出 `PICOCLAW_HOME` 与 `PICOCLAW_CONFIG`。
- `picoclaw-magpie-sync`（默认 `option auto_magpie_sync '1'`）：仅接受回环 `http://127.0.0.1:3425/v1`，先用 nerdctl 检查本机 Magpie 容器（默认 `magpie`，`option magpie_container`）处于运行状态，再探测 `/v1/models` 并增量补齐缺失模型（占位 key `local-no-key`）。若当前 `agents.defaults.model_name` 仍有效存在于 `model_list` 则保持不变；仅在为空或指向已不存在条目时，优先设为 `group/automodel`（别名 `magpie-automodel`，可通过 `option magpie_default_model` 覆盖；若未广播则回退首个可用模型）。容器不存在、nerdctl 失败、`/v1/models` 不可达/非法或无有效 model id 时脚本返回非零，`/etc/init.d/picoclaw` 会 fail-closed 拒绝启动；服务启动时最多等待 `option magpie_wait_seconds`（默认 30 秒），用于等待 `containerd-test`（`START=95`，早于 PicoClaw `START=99`）经 containerd restart policy 恢复 Magpie 容器（Compose 服务需设置 `restart: always`）。`/etc/uci-defaults/99-picoclaw-magpie-cron` 会幂等维护 `*/5 * * * * /usr/libexec/picoclaw-magpie-sync` 定时刷新任务；同步与 `openwrt-mcp-bootstrap` 共享 `/var/run/picoclaw-config.lock` 锁（含过期 PID 回收），避免并发覆盖 `config.json`。

### OpenWrt-MCP 首次开机自动配对
- `openwrt-mcp-bootstrap`（默认 `auto_pair_pi='1'`、`auto_pair_picoclaw='1'`）会等待回环 `127.0.0.1:8730/health`，通过精确 JSON 键检查与 `flag: "wx"` 原子写入为本地 Pi（`pi-local`）和 PicoClaw（`picoclaw`）各自签发独立 Bearer Token（存 `0600`，日志不回显），始终保持 **0 policy** 最小权限（仅 `ubus_list`）。
- `init.d/picoclaw`（`START=99`）在 `picoclaw-prepare` 后会同步调用一次 `openwrt-mcp-bootstrap`（`OPENWRT_MCP_RESTART_PICOCLAW=0`），修复清空 `/data` 首启时 `START=95` 早于 `config.json` 创建的竞态。
- `luci-app-picoclaw` 已修复真机 `nixio` 文件操作差异并脱敏 `authorization`、`x-api-key`、`x-auth-token`、`cookie`、`bearer` 字段，保存配置时对未改动的掩码值自动恢复原值。

### `oh-my-pi`（`omp-runtime`，仅 RE-CS-02 默认启用）
- 锁定 `can1357/oh-my-pi` **`v19.8.6`**（`omp-linux-musl-arm64`，SHA256 `5cdf7ada1f740daa840b324d1bc2d4b81719ce5d02df8fbacbd612af64620c25`，`MIT`）。
- 固件不打包 306 MiB 单二进制，仅包含 `/data`-backed 管理脚本与 `/usr/bin/omp` wrapper；支持 `curl -C -` 断点续传（`.omp.part`）与过期 PID 锁回收，SHA256 校验失败拒绝激活。
- 配置、模型模板（`/etc/omp/models.yml`，Magpie + `local-no-key`）与会话全部持久化于 `/data/omp/agent/`（`/root/.omp -> /data/omp`），不设置全局 `PI_CODING_AGENT_DIR` 以免覆盖 Pi 的 `/data/pi/agent`。
