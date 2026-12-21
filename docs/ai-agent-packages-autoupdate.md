# AI Agent 软件包（PicoClaw / luci-app-picoclaw / OpenWrt-MCP / omp-runtime）自动更新与通道边界

## 1. 设计原则：构建时锁定，更新时自动化

- **正式固件（stable）**：三个软件包的 `Makefile` 必须锁定精确 `PKG_VERSION`、`PKG_SOURCE_VERSION`（完整 40 位 commit）和官方压缩包 `PKG_HASH`（SHA256）。严禁在 `Makefile` 中引用 `latest`/`main`/`master` 或跳过哈希校验。
- **自动更新 PR 流程（`.github/workflows/AI-Agent-Packages-Bump.yml`）**：
  - 定时（每周一 04:17 UTC）或手动触发（`channel=stable`）；
  - 通过 GitHub API 检查上游新 release/tag 及其对应 commit SHA；
  - 下载候选源码/二进制并计算 SHA256；
  - 将仓库内 `package/*/patches/*.patch` 重放到候选源码上（若补丁冲突立即失败关闭）；
  - 运行本地安全与语法回归测试（`sh -n`、`luac -p`、`go test ./...` 及仓库 `tests/test_*picoclaw*.sh`、`tests/test_openwrt_mcp*.sh`、`tests/test_fleet_ai_packages_config.sh`）；
  - 在配置好 SDK 时编译验证三个 APK v3 产物（校验 `aarch64_cortex-a53` / `all` 架构、依赖声明、权限与体积）；
  - 仅创建 PR，**严禁自动合并至 `main` 或发布 Release**；必须经过人工审阅与受控固件构建实机验证后才能合入正式固件。
- **独立 `edge` / nightly 通道**：
  - 手动触发 `workflow_dispatch` 并选择 `channel=edge`；
  - 产物仅作为短期 Actions Artifact（保留 14 天）导出，附带完整 commit/SHA256 manifest；
  - 不修改仓库 `Makefile`、不创建合并到 `main` 的 PR、不自动进入 stable 固件构建。
- **与 `Agent-Runtime-Bump.yml` 的隔离**：本流程独立于原有 `.github/workflows/Agent-Runtime-Bump.yml`，不修改其行为与调度。

- **纳管 `omp-runtime`（`can1357/oh-my-pi`）**：定时检查 `omp-linux-musl-arm64` 最新 release 与 SHA256，更新 `package/omp-runtime/Makefile` 与 `package/omp-runtime/files/etc/config/omp-runtime` 并执行 `tests/test_omp_runtime.sh`（不把 306 MiB 二进制打入 SquashFS）；SDK 编译步骤亦补齐 `base` feed 依赖（`libiwinfo`/`iwinfo`/`rpcd` 等）。
