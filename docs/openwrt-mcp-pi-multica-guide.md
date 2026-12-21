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
