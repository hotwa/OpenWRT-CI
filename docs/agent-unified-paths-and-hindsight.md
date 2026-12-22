# 统一 Agent 持久路径、ACP 凭据模式与 Hindsight 说明

## 1. 核实结论（对照 `RE-CS-02` 实机与源码）

- `22-opencode.sh` 曾全局导出 `XDG_{CONFIG,CACHE,DATA,STATE}_HOME=/data/opencode/*`，会污染登录 shell 中其他遵循 XDG 的程序。现已移除全局 `XDG_*` 导出，仅保留 `OPENCODE_DISABLE_LSP_DOWNLOAD=1`；OpenCode 专用路径仅在 `/usr/bin/opencode` 内生效。
- `27-omp.sh` 中不存在 `DATA_RVICE_STATE` 拼写错误：仓库与实机均为正确的 `DATA_RUNTIME_STATE`。
- `/usr/bin/omp` 现已在 `--version`/`-V`/`--help`/`-h`（且二进制存在）时跳过 `omp-runtime prepare`。
- `/usr/bin/opencode` 现已校验 `/proc/mounts` 中的 `ext4/f2fs` 块设备挂载与可写状态，并正确把 `99-data-runtime.sh` 的通用 `/data/{config,cache,data}` 映射回 OpenCode 目录（不覆盖显式传入的隔离路径）。
- **Pi ACP 状态**：`pi 1.11.0` 仅支持 `--mode text|json|rpc`，无原生 `acp` 子命令且未安装 `pi-acp`，因此暂不加入 `acp-mcpd` 的 `agents` 列表；不要仅填命令假装 ACP 可用。
- **权限风险说明**：`acp-mcpd` 当前仍以 `root` 运行（`/data/omp` 属 `root:root` `0700`）。因此无论使用 `isolated` 还是 `shared`，**HOME 隔离都不是内核级安全沙箱**；真正的硬护栏仍来自 `permission_policy: "deny"`、禁止 `allow_always`、禁用客户端 fs/terminal、`max_concurrency: 1`、cgroup v2 资源限制与脱敏审计日志。

## 2. 路径约定（runtime 与 HOME 分离）

| 组件 | 统一 HOME（启用 `.unified-homes` 后） | 运行时位置（不动） | 兼容旧路径 |
| --- | --- | --- | --- |
| OMP | `/data/agents/acp-mcpd/homes/omp`（`OMP_HOME=.../.omp`） | `/data/omp/versions/`、`current` | `/data/omp/agent`（`/root/.omp -> /data/omp`） |
| OpenCode | `/data/agents/acp-mcpd/homes/opencode`（`XDG_*` 位于其下） | `/data/opt/opencode/current` | `/data/opencode/{config,data,cache,state}` |
| Pi | `/data/agents/acp-mcpd/homes/pi`（`PI_CODING_AGENT_DIR=.../agent`） | `/data/node/bin/pi` | `/data/pi/agent`（`/root/.pi -> /data/pi`） |
| Command Code | `/data/agents/acp-mcpd/homes/command-code`（`.commandcode/`） | `/data/node/bin/command-code` | `/data/commandcode` |
| Hindsight 公共 env | `/data/agents/shared/hindsight/hindsight.env`（可选，`0600`） | — | — |

- 系统 `root` 的 `HOME` 保持 `/root` 不变。
- Pi 的签名单文件入口 `/data/node/bin/pi` 不可就地改写；需要统一入口时使用 `/usr/bin/pi-unified`。

## 3. “两全其美”：`credential_mode`

`acp-mcpd` 的 `security.credential_mode` 支持两种显式模式：

- **`isolated`（默认）**：严禁透传 `COMMANDCODE_API_KEY` 与 `HINDSIGHT_*`，`/usr/bin/opencode` 也不从 `/data/commandcode/auth.json` 读取云端 key。
- **`shared`（单用户路由器显式 opt-in）**：仍强制保持 `permission_policy: "deny"`、禁止 `allow_always`、`client_filesystem: false`、`client_terminal: false`、`max_concurrency: 1`、cgroup v2 与审计脱敏；额外放行白名单键 `COMMANDCODE_API_KEY` 与 `HINDSIGHT_{BASE_URL,API_TOKEN,BANK_ID,MODE,TIMEOUT}`（可从 `/data/agents/shared/hindsight/hindsight.env` 读取，拒软链、禁 `eval`、不落日志）。

Command Code BYOK 模板（`providers.json` + `config.json` + 占位 `auth.json` `{"apiKey":"local-no-key"}`）已由 `acp-mcpd-prepare` 首次自动生成（`0600`，不覆盖已有文件），直连本地 Magpie `http://127.0.0.1:3425/v1`。默认 UCI 保持 `enable_command_code '0'`，需要启用时：

```sh
uci set acp-mcpd.main.enable_command_code='1'
uci commit acp-mcpd
```

## 4. Hindsight 差异矩阵

- **OMP**：内置 Hindsight 支持，读取 `HINDSIGHT_*` 环境变量。
- **Pi**：通过已预装扩展 `@luxusai/pi-hindsight`（见 `docs/pi-extension-preload-policy.md`），需显式配置 `HINDSIGHT_BASE_URL` 与 root-only token。
- **OpenCode**：不假设内置相同机制；其插件安装与变量优先级需单独核对。
- 未创建 `/data/agents/shared/hindsight/hindsight.env` 时，三个启动入口均正常启动（静默跳过）。

## 5. 安全迁移与回滚

```sh
# 1) 盘点与冲突检查（只读，不修改任何文件）
/usr/sbin/agent-home-migrate --dry-run

# 2) 无冲突时执行备份并复制（保留 /data/omp/{versions,current,natives} 不动）
/usr/sbin/agent-home-migrate --apply

# 3) 查看状态
/usr/sbin/agent-home-migrate --status
```

- 若目标目录已有同名但 SHA256 不同的文件，脚本会**立刻停止并列出冲突**，绝不静默覆盖。
- 实际修改前会自动备份到 `/data/backups/agent-home-migrate-<timestamp>/`（`0700`）。
- 回滚：删除 `/data/agents/.unified-homes` 标记即可让 SSH 入口立即回到旧路径；需要恢复文件时从对应备份目录拷回。

## 6. 升级与 `/data` 持久化边界

- `/data` 为独立 `ext4` 分区（`/etc/config/fstab` 中 UUID 挂载）。
- 完整 `sysupgrade`（含保留配置与 `-n` 恢复出厂）对 `/data` 与 `.unified-homes` 的实机行为**尚未在本轮验证**；不要仅凭独立分区就假定所有升级模式必然保留。
