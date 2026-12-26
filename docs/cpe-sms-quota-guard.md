# CPE-5G `10001` 短信额度校准与断流守护手册

本文档说明 `cpe-5g-s13`（`192.168.13.1` / `jdcloud,re-ss-01`）现网运行的 **中国电信 `10001` 短信共享池流量校准 + 动态断流守护** 方案。

> 原 `ChinaTelecomMonitor` 方案（`docs/archive/cpe-telecom-quota-calibration.md`）因缺乏受信任设备码触发 `resultCode: "3006"`，已从现网退役；本方案零常驻内存、仅走 UDX710 原生 USB ADB + oFono 短信，不受 App 风控影响。

---

## 1. 组件与文件布局

| 路径 | 作用 |
| --- | --- |
| `Scripts/cpe5g-ipv6/sms-quota-calibrate.sh` → `/usr/libexec/cpe5g-ipv6/sms-quota-calibrate.sh` | 通过锁定 USB ADB 调用 `org.ofono.MessageManager.SendMessage` 发送免费 `108` 到 `10001`，轮询 `6677.db` 并解析多行短信 |
| `Scripts/cpe5g-ipv6/quota-monthly-reset.sh` → `/usr/libexec/cpe5g-ipv6/quota-monthly-reset` | 每月 1 日幂等重置本地 `/data/cpe5g-quota/ledger.json` |
| `Scripts/cpe5g-ipv6/quota-ledger.mjs` → `/usr/libexec/cpe5g-ipv6/quota-ledger.mjs` | `QuotaLedger.applyCarrierGuard()` 在本地账本结算时叠加动态共享池上限 |
| `/data/cpe5g-quota/carrier-guard.json` (`0600`) | 动态上限快照（`dynamic_limit`、`carrier_blocked`、`expires_at`） |
| `/data/cpe5g-quota/sms-calibration-last.json` (`0600`) | 重启持久化的最近一次成功短信读数 |
| `/var/run/cpe5g-ipv6/sms-calibration.json` (`0600`) | 运行态遥测输出 |
| `/data/cpe5g-quota/sms-calibrate.json` (`0600`，可选) | 覆盖默认缓冲、回滞、TTL 或 `ntfy` 告警开关 |

---

## 2. 自动调度与自适应频率

Cron（由 `Scripts/ConfigureCpeIpv6.sh` 注入 `93-cpe-5g-ipv6`，保留配置升级后自动保持）：

- `5 0 1 * * /usr/libexec/cpe5g-ipv6/quota-monthly-reset # managed-cpe-quota-monthly`（每月 1 日 `00:05` 清零本地月度账本）
- `10 0 1 * * /usr/libexec/cpe5g-ipv6/sms-quota-calibrate.sh --send >/dev/null 2>&1 # managed-cpe-sms-monthly-probe`（每月 1 日 `00:10` 强制查询次月新套餐并自动解除断流）
- `15 * * * * /usr/libexec/cpe5g-ipv6/sms-quota-calibrate.sh >/dev/null 2>&1 # managed-cpe-sms-calibrate`（每小时第 15 分钟检查一次，按上次用量自适应决定是否发短信）：

| 上次用量状态 | 实际发短信间隔 |
| --- | --- |
| 已用 `< 70%` 且剩余 `> 5 GB` | 每 **24 小时** 1 次 |
| 已用 `70% ~ 85%` | 每 **6 小时** 1 次 |
| 已用 `>= 85%` **或** 剩余 `<= 5 GB` | 每 **1 小时** 1 次 |

---

## 3. 精确断流与自动恢复逻辑

每次 `cpe5g-ipv6` 结算时，生效上限取两把尺子的最小值：

```text
effective_limit = min(local_limit (默认 40 GiB), dynamic_limit)
```

- **安全缓冲 `buffer_gb`（默认 `2.0 GB`）**：`remaining_gb <= 2.0` 时 `carrier_blocked=true`，`dynamic_limit = local_used`，立即触发断流保护共享池不超额扣费。
- **防抖回滞 `hysteresis_gb`（默认 `1.0 GB`）**：进入断流态后，需等到 `remaining_gb >= 3.0`（`buffer_gb + hysteresis_gb`）才自动恢复，防止边界反复开关。
- **未触线动态上限**：`dynamic_limit = local_used + max(0, remaining_gb - buffer_gb) * 1024^3`。
- **`fail-soft` 保护（TTL `72h`）**：如果 `carrier-guard.json` 缺失、非 `0600`、损坏、超过 `72 小时` 未更新、或 `enforce_carrier_cutoff=false`，自动退回本地 `40 GiB` 上限，绝不因短信失败造成永久误断网。

---

## 4. 可选配置与 `ntfy` 断流告警

在 `/data/cpe5g-quota/sms-calibrate.json`（`chmod 600`）中按需配置：

```json
{
  "enabled": true,
  "enforce_carrier_cutoff": true,
  "buffer_gb": 2.0,
  "hysteresis_gb": 1.0,
  "guard_ttl_seconds": 259200,
  "ntfy_url": "https://notify.jmsu.top/nikki-sub-7ies2y0b",
  "ntfy_token_file": "/data/cpe5g-quota/ntfy-token"
}
```

告警规则（fail-soft，绝不阻塞校准，绝不发送手机号或令牌）：仅在状态变化进入 **`warn_80` / `crit_90` / `over_100` / `carrier_blocked`**（或从断流恢复为 `ok`）时推送一次，避免每小时重复骚扰。

---

## 5. 日常运维与排障命令

```sh
# 无副作用测试路径
/usr/libexec/cpe5g-ipv6/sms-quota-calibrate.sh --dry-run

# 仅重新解析 6677.db 中最近一条 10001 流量短信（不发新短信）
/usr/libexec/cpe5g-ipv6/sms-quota-calibrate.sh --parse-latest

# 手动立即发 1 条 108 查询并更新 guard
/usr/libexec/cpe5g-ipv6/sms-quota-calibrate.sh --send

# 查看当前运行态与动态上限
cat /var/run/cpe5g-ipv6/sms-calibration.json
cat /data/cpe5g-quota/carrier-guard.json
cat /var/run/cpe5g-ipv6/status.json
```

对应离线回归测试：`tests/test_cpe_sms_quota_calibrate.sh`、`tests/test_cpe_carrier_guard.mjs`、`tests/test_cpe_quota_monthly_reset.sh`。
