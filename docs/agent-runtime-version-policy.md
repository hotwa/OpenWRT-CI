# Agent Runtime 版本策略

本文档定义 `OpenWRT-CI` 的边缘智能体运行时（Pi / CommandCode /
Multica）版本边界：哪些输入可由自动化跟随上游，哪些底座必须人工精确
pin，以及设备如何只接受完整、已签名的运行时 generation。

修改 `Scripts/node-agent-runtime/`、`Scripts/fetch_node_runtime.sh`、
`.github/workflows/Agent-Runtime-Bump.yml` 前，先读本文和
`docs/agent-runtime-release.md`。

## 核心原则：应用层浮动，底座硬 pin

| | 应用层（float） | 运行时底座（pin） |
| :--- | :--- | :--- |
| 内容 | agent CLI、CLI 插件、包管理器、Multica | Node.js、uv、CPython 3.13、OpenWrt 源码、内核 |
| 版本策略 | 每次候选构建解析 latest；在 generation 内写入精确 lock 与组件清单 | 精确版本 + 校验和，只有人工改 |
| 交付方式 | 人工触发 `workflow_dispatch` 手动构建、探测并发布一对已签名的不可变 generation（不再定时轮询） | 随固件人工提交；改动须说明体积与启动影响 |
| 设备行为 | 仅经 `agent-runtime` 下载、验签、健康检查并原子切换完整 generation | `/opt` 中的固件基线是只读回退源 |

应用层自动化并不让设备解析 `@latest`。`Agent-Runtime-Bump.yml` 只在
arm64 与 x64 musl 的完整 generation 都已构建和探测后，才签名 index 与
manifest、发布 release；成功发布后才把验证过的应用层 pin 提交到 `main`。
任何失败均不发布、不提交。底座不能浮动：Node、源码
commit 或内核变化会改变 ELF、musl 或固件体积契约。

## 层 1：自动跟随最新（`Agent-Runtime-Bump.yml`）

| 组件 | pin 位置 |
| :--- | :--- |
| `command-code`、`@earendil-works/pi-coding-agent`、`pnpm` 及 Pi 扩展 | `Scripts/node-agent-runtime/package.json` 的 latest catalog；候选 generation 内的 `node/agent-runtime-package-lock.json` 与 `node/agent-runtime-resolved.json` |
| Multica CLI/daemon | `Scripts/fetch_multica_runtime.sh` 的 `MULTICA_VERSION` |

`Scripts/bump_agent_runtime.sh` 只处理 Multica 的 source-controlled 更新；Pi 与 npm 扩展采用 **latest-at-build**，由每次候选构建的
`ensure_pi_extension_peers.js`/`verify_pi_extensions.js` 解析、对齐并导入。
它绝不写入底座 pin。设备上的 Runtime Manager 不运行 `npm install`、
`pnpm update` 或任意 CLI 的自更新。

## 层 2：硬 pin（只允许人工修改）

| 组件 | pin 位置 | 当前值 |
| :--- | :--- | :--- |
| Node.js LTS | `Scripts/fetch_node_runtime.sh` 的 `NODE_DEFAULT_VERSION` / `NODE_FALLBACK_VERSION` | 24.20.0 / 22.23.2 |
| uv + CPython | `Scripts/fetch_uv_runtime.sh` 的 uv SHA256、Python 3.13.15 archive SHA256 | uv 0.12.7 / CPython 3.13.15 |
| OpenWrt 源码 commit | 各设备工作流的 `WRT_COMMIT` | RE: `a4638cd4…`，CPE: `0bad8929…` |
| 内核 | 随 OpenWrt 源码 commit，不单独 pin | — |

## 联动闸门

1. **升级与发布期**：每个 arm64/x64 候选 generation 都先从 latest catalog 安装
   Pi 与扩展、写出本次精确 lock，再将所有 `@earendil-works/*` peer 对齐到实际 Pi
   版本，并通过 Pi 的 Jiti loader 逐个导入扩展。CI 还探测 CommandCode、Pi、
   Multica 与原生模块；任一失败均不签名、不发布。
2. **固件构建期**：`fetch_uv_runtime.sh` 先交付经 SHA256 校验的 uv 与一个
   CPython 3.13 musl `install_only` 镜像，`fetch_node_runtime.sh` 使用
   `npm install --ignore-scripts` 解析 Pi/CommandCode/扩展的 latest catalog，完成
   peer 对齐与 Jiti import 后才交付 Node runtime；随后交付 Multica。
   `WRT-CORE.yml` 保持 uv → node → multica 的顺序。
3. **设备升级期**：`agent-runtime` 仅从固定 release URL 取得签名 index、
   manifest 与 bundle；验证签名、架构/musl/Node ABI、哈希、空间和健康后，
   才原子切换 `current`。失败 generation 不会成为活动版本。
4. **设备自动检查期**：启用 `multica.main.auto_runtime_upgrade=1` 时，固件在每天
   02:53（设备本地 cron 时区）运行 `/usr/sbin/agent-runtime-health-check`，只执行
   `agent-runtime verify --json`；仅当结果明确为 `health_failed` 时，它才通过
   Runtime Manager 的 `rollback --json` 尝试切换到已知 previous 或固件 baseline。
   `/data` 不可用、runtime 正忙或状态无法识别时只记录 `deferred`/`unknown`，不改变
   generation。相同检查也在 Multica 启动后执行一次。最近结果写入
   `/var/run/agent-runtime-health.status`，health endpoint 只公开状态码与时间戳。
   每天 03:07 再运行 `/usr/sbin/agent-runtime-auto-upgrade`，错开健康检查、每 5 分钟
   的守卫与日志任务。它先执行
   `agent-runtime check --json`；仅收到“存在更新”的结果且没有活跃 Agent 任务时才调用
   `upgrade --json`。升级、验签、原子切换、Multica 重启和失败回滚仍全部由 Runtime
   Manager 负责。升级和健康回滚与其他变更操作共享短期 `flock` 维护锁；只读探测
   使用独立锁，不会再长期占用升级锁。将该 UCI 选项设为 `0` 可保留当前 generation；日志位于
   `/data/multica/logs/agent-runtime.log`。

CommandCode 的 CLI 自更新通过交互 shell 的 `COMMANDCODE_SKIP_UPDATES=1` 禁止；
由固件 profile、SSH 版本提示、runtime 健康探测统一注入。`/opt/node`、`/opt/uv`
及 `/opt/agent-runtime` 在启动时使用只读 bind mount 固定为镜像基线；任何意外的
npm/pnpm 全局写入应明确失败，不能修改 manifest 对应的签名文件。用户软件更新只能
经签名 release、完整 generation 和 Runtime Manager 原子切换交付。

独立的 `/etc/profile.d/25-pi-signed-update.sh` 也适用于升级时保留了旧
`20-node-agent.sh` 的设备。交互 shell 中的 `pi update`、`pi update --extensions`（兼容单数
`--extension`）转到 `/usr/sbin/agent-runtime-auto-upgrade`。这会先检查签名
release 与活跃 Agent 任务，再决定是否切换完整 generation；它不会对
`/data/node` 或只读 `/opt/node` 执行 npm 原地写入。该命令遵守
`multica.main.auto_runtime_upgrade` 开关；检查结果与错误见
`/data/multica/logs/agent-runtime.log`，实际状态以 `agent-runtime verify`
为准。

这些是 CI/构建/设备软件门槛，不等于已完成某型号的真机验收。把某个 runtime
generation 推广到固件或生产设备前，仍需按目标设备的独立刷写、启动、网络和
回退门禁执行；不得把 QEMU 或 CI probe 表述为实机验证。

## 固件基线、generation 与设备端路径

每个固件先在只读 `/opt` 提供一个 immutable baseline；它是 `agent-runtime`
在 `/data` 不可用、下载失败或 generation 不兼容时的回退源。升级后的完整
generation 放在 `/data/agent-runtime/generations/`，由 `current`/`previous`
链接原子选择。`/data/node` 只是 Runtime Manager 发布的**兼容链接**，指向
活动 generation 的 Node 前缀；它不是可写的 npm/pnpm 全局安装位置，也不能
被手工替换为目录。

`/etc/profile.d/20-node-agent.sh` 和 `21-uv-python.sh` 让交互 shell 优先解析活动 generation；
procd 不加载 `profile.d`，所以 `multica` 必须显式设置
自己的 `PATH`。`/etc/profile.d/30-agent-update-check.sh` 仅在 SSH 登录时
显示状态和 `agent-runtime upgrade`/verify/rollback 指引，不修改版本。

Pi 的模型设置从固件 `/etc/pi/agent/` 首次复制到 `/data/pi/agent/`；
`agent-runtime reconcile` 每次启动会以 provider 追加方式把固件默认的
`vllm-qwen38`（远程 vLLM @x9700x / `x9700x.hs.jmsu.top:8000`）幂等合并进
`/data/pi/agent/models.json`，用户对其它 provider 的编辑保留、不整文件覆盖。
CommandCode 的用户认证持久化在 `/data/commandcode/`。固件不预置任何用户
OAuth token。`uv-runtime` 在 `/data` 已挂载后仅从 `/opt/uv/python-mirror`
离线部署 CPython 到 `/data/uv/python` 并发布 `python3`；无 `/data` 时不会
向根分区写入解释器或缓存，Multica 也不会启动。

Pi 与 CommandCode 共用角色卡：`/data/pi/agent/APPEND_SYSTEM.md` 和
`/data/commandcode/AGENTS.md` 由固件内的 `pi-append-system-link` 与
`commandcode-role-link` 指向 `/data/multica/openwrt-agent.md`。后者只在
`AGENTS.md` 缺失时创建链接，保留管理员已有的普通文件；CommandCode 每轮请求
重新读取用户级 `AGENTS.md`，因此角色卡更新无需重启。实际镜像提交记录在
`/etc/openwrt-ci/firmware-commit`，由 CI 构建自动写入。

## “每次编译都是最新版吗？”

不是。底座仍按已提交的 Node/uv/OpenWrt pin 复现；但 Pi、CommandCode 与允许的
Pi 扩展在每次候选固件/运行时构建时从 registry 解析 latest。构建会把实际版本、
peer 对齐结果和 lock 一起写入 generation 并做双架构 Jiti import 验收；失败不会进入
固件或已签名通道。手动 dispatch 可用 `dry_run` 仅查看 source-controlled 更新，或用
`force_release` 重建并验证当前 latest catalog 的签名通道。

### CommandCode 原生后端探测

2026-10-08 的 generation 中 CommandCode 1.79.1 已不再声明历史
`@napi-rs/keyring` / `zigpty` 依赖。CI 不再无条件要求这些旧模块存在，
改由 `verify_commandcode_native.js` 从本次 CommandCode package.json 和实际
安装树决定是否探测，并从包自身解析嵌套依赖。声明了依赖却缺失、或已安装
模块加载失败仍阻止发布。CLI、Pi 扩展、musl/架构、签名和双架构闸门保留。
