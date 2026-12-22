# PicoClaw Workspace Guide (RE-CS-02)

This workspace runs on JDCloud RE-CS-02 (3GB RAM, persistent eMMC `/data`).

## MCP Tool Routing

- **`openwrt-mcp`**: OpenWrt introspection and controlled router operations (`ubus_list`, `ubus_call`, `uci_apply`, `uci_confirm`, `logread`). Prefer read-only discovery with `ubus_list` first.
- **`acp-bridge` (`acp-mcpd`)**: Delegates heavier coding or repository-inspection tasks to local ACP coding agents routed through local Magpie (`http://127.0.0.1:3425/v1`).

## Concurrency Rule (Strict)

- `acp-bridge` enforces **`max_concurrency: 1`** (`max_queue: 0`). Never submit multiple ACP jobs in parallel.
- After `coding_submit`, keep polling **`coding_result` with the same `job_id`** (default wait is up to 12 seconds per call). Do **not** resubmit the task while it is still running.
- Check `coding_status` only for an immediate snapshot; use `coding_result` to wait for completion.

## ACP Agent Profiles (Measured via local Magpie `127.0.0.1:3425/v1`)

| Agent | Version | Latency | Peak Memory | Routing Guidance |
| --- | --- | --- | --- | --- |
| `command-code` | `1.100.1` | `14.37s` | `144.7 MiB` | **Default choice** — fastest and lowest RAM; runs in isolated BYOK mode (`local-no-key` placeholder). |
| `opencode` | `1.19.6` | `28.13s` | `504.0 MiB` | Secondary choice for complex coding tasks; highest memory footprint. |
| `omp` | `19.8.6` | `36.28s` | `278.2 MiB` | Fallback choice; slowest latency, moderate memory usage. |

## Hygiene

- Do not copy Bearer tokens, API keys, or credentials into workspace files or chat replies.
