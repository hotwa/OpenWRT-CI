# AGENTS.md

## Agent 30 秒速通索引（LLM Wiki 入口）

- **文档总地图**：先读 [`docs/INDEX.md`](docs/INDEX.md)（区分现行权威 / 核心架构 / 设备专题 / `docs/archive/` 历史归档；CNB 知识库已排除 `docs/archive/**`）。
- **四站自动 CI/CD**：主控在 CNB `b2233/openwrt-ci`（国内武汉 Headscale直连），编译在 GitHub `hotwa/OpenWRT-CI`（`WRT_ENCRYPT_ARTIFACT=true`）；详见 [`docs/cnb-cicd-setup.md`](docs/cnb-cicd-setup.md) 与 [`docs/firmware-fleet-cd.md`](docs/firmware-fleet-cd.md)。
- **四台设备**：`cs07-10`（`192.168.10.1` 金丝雀）→ `ss01-12`（`192.168.12.1` 低内存禁装重包）→ `cs02-11`（`192.168.11.1` 主力网关）→ `cpe-5g-s13`（`192.168.13.1` 5G CPE + `6677` Serve + 10001 短信守护）。
- **绝对红线**：不改/不提交 `.github/workflows/Agent-Runtime-Bump.yml`；不往 `Config/GENERAL.txt` 塞 `openwrt-mcp`/`picoclaw`/`omp-runtime`/`acp-mcpd`/`mwan3`；不打印任何秘钥/Token；日常只跑改动相关的定向测试。
- **注意历史口径差异**：下文早期 `Headscale auto-enroll` 的 `accept_routes=0` 仅指模板默认，现网 `files/etc/config/tailscale` 已按「Tailscale LAN Gateway」默认开启 `accept_routes='1'`；RE-Mesh/RE-CS-07 现行 `6.18.68` 主数据面已切至 `qca_ppe` + `qca_edma`（`qca-nss` 仅作历史/CPE 基线参考）。

## Upstream merge policy

- Read `docs/upstream-merge-policy.md` before comparing, cherry-picking, merging, or manually copying changes from `davidtall/DaeWRT-CI`, `davidtall/immortalwrt`, `VIKINGYFY/immortalwrt`, or other OpenWrt CI upstreams.
- Prefer small, documented, atomic upstream absorptions. Do not accept upstream deletions of hotwa device targets, Nikki, wrtbak/private build wiring, CPE-5G baselines, Headscale/Tailscale overlays, the Node.js 24 AI agent runtime, or repository guard tests unless the user explicitly asks for that exact removal.

## Edge AI Agent ecosystem and runtime (Multica / Pi / CommandCode)

- **Primary Workflow**: Multica orchestration + Pi / CommandCode CLI agents for autonomous OpenWrt network inspection, firewall telemetry, and self-healing.
- Preserve `Scripts/fetch_node_runtime.sh` (Node.js 24 LTS musl static),
  `Scripts/fetch_uv_runtime.sh` (one pinned CPython 3.13 musl mirror), and
  baseline finalization in `WRT-CORE.yml`.
- Preserve pre-installed CLI tools and extensions:
  - `@earendil-works/pi-coding-agent` (`pi` CLI) + `pi-package-manager`, `btw-pi`, `pi-agent-modes`, `pi-web-search`, `pi-commandcode-provider`, `pi-subagents`, `@capdiem/pi-todo`, `@zephyrdeng/pi-review`, `@luxusai/pi-hindsight`, `pi-interactive-shell`, `@narumitw/pi-statusline`, `pi-wechat-assistant`
  - `command-code` (`cmdc` CLI)
- Preserve `/etc/profile.d/20-node-agent.sh`, `21-uv-python.sh`, and
  `/etc/profile.d/30-agent-update-check.sh` (24h non-blocking SSH login status
  banner and signed-generation guidance).
- Keep `homeproxy`, `daed`, and `dae` pruned from `Config/GENERAL.txt` in favor of Nikki to prevent multi-proxy conflicts and save rootfs space.
- Read `docs/agent-runtime-version-policy.md` before changing any agent-runtime version pin. The app layer (CommandCode, Pi, their extensions, pnpm, Multica) is checked on demand (manual `workflow_dispatch` only, no cron) by `Agent-Runtime-Bump.yml` + `Scripts/bump_agent_runtime.sh`; it commits to `main` only after complete arm64/x64 musl generations have passed probes, repository guards, and signed release publication. Do not treat those CI probes as a device gate.
- Never let automation float the runtime base: `NODE_DEFAULT_VERSION`/`NODE_FALLBACK_VERSION`, uv/CPython SHA256 pins, and the per-device `WRT_COMMIT` pins stay exact and human-edited only.
- `/data/node` is an `agent-runtime`-managed compatibility symlink to the active signed immutable generation, not a writable global npm/pnpm prefix; do not replace it or run in-place package updates there. `/etc/profile.d/20-node-agent.sh` resolves the active generation for shells, and the `multica` procd service sets its own `PATH` because procd never loads `profile.d`.
- `uv-runtime` is the only component allowed to expand the firmware's CPython
  3.13 archive.  It uses the local mirror only and writes interpreters/caches
  under `/data/uv`; it must never download an interpreter or write one to `/opt`.

## Tailscale LAN Gateway and Route Acceptance

- Preserve `files/etc/config/tailscale` default options: `tailscale.lan_to_tailnet.enabled='1'` and `tailscale.settings.accept_routes='1'`.
- This ensures LAN clients can reach remote Tailnet subnets (`192.168.8.x`, `192.168.9.x`) and MagicDNS (`.hs.jmsu.top`, `.ts.net`) out of the box.
- Maintain top-level DIRECT prepend rules in `nikki-sub-merge` (`100.64.0.0/10`, `192.168.0.0/16`, `hs.jmsu.top`, `ts.net`) so Fake-IP does not hijack Tailnet traffic.


## Headscale auto-enroll

- Read `docs/headscale-auto-enroll.md` before changing the Tailscale or Headscale first-boot path.
- Do not commit a real Headscale auth key, GitHub token, Tailscale state file, or private SSH key.
- The firmware overlay may contain `/etc/config/headscale_auto_enroll`, but it must remain disabled by default unless a private CI build injects a secret at build time.
- Keep `accept_dns=0` by default. DNS control belongs to dnsmasq, mosdns, Nikki, or DAE.
- `[历史模板默认]` Keep `accept_routes=0` in standalone `headscale_auto_enroll` defaults unless the fleet overlay applies `files/etc/config/tailscale` (`accept_routes='1'`, see "Tailscale LAN Gateway and Route Acceptance" above).
- Tailscale SSH does not require replacing Dropbear or installing OpenSSH server. Keep Dropbear key-based SSH as the LAN/rescue path.
- Dropbear over Tailscale is provided by `/etc/uci-defaults/90-tailscale-dropbear-access`: do not bind Dropbear only to `br-lan`, do not create `network.tailscale`, and keep fw4 using `device 'tailscale0'` with input accepted and forwarding rejected.
- `headscale-auto-enroll` must apply `tailscale set --ssh=true` for already-enrolled nodes when `headscale_auto_enroll.main.ssh=1`; otherwise LuCI-enrolled or previously enrolled routers can remain at `RunSSH=false`.
- When wrtbak firstboot restore is enabled, preserve the wrtbak recovery gate: Headscale must not consume an auth key until restore reaches a terminal decision, and must reload a restored Tailscale state first.
- For router auth keys, prefer Headscale preauth keys scoped to the 5 standard mesh tags (`tag:openwrt`, `tag:service-host`, `tag:subnet-router`, `tag:ssh-target`, `tag:peer-relay-client`) as documented in `docs/tailnet-mesh-multi-site.md`. Router firmware automatically advertises its LAN subnet (`192.168.x.0/24`) and accepts peer routes by default.

## CPE-5G verified firmware baseline

- The historical known-bootable CPE fallback is controlled NOWIFI build B at 2026-07-06 `VIKINGYFY/immortalwrt@0bad892975fe49fd180f99b414a7f168bb694dd7`, Linux `6.18.37`, `IPQ60XX-706-NOWIFI`. On 2026-07-12 both A and B booted successfully on RE-SS-01; B also exposed `usb0=192.168.66.2/24` and reached `192.168.66.1:6677` from OpenWrt.
- Retain 2026-06-25 `42a1f64b5dbd2a99d05daca94ae5a87eebff59b4` / Linux `6.18.35` as the historical known-bootable fallback. 回退源码时不得撤销无关 hotwa 功能提交。
- Keep `.github/workflows/CPE-5G.yml` pinned to the full 40-character preferred SHA and preserve exact fetch, detached checkout and SHA mismatch failure.
- `davidtall/immortalwrt:stable` is a candidate upstream only, never an automatic production baseline.
- Controlled NOWIFI A remains the no-feature-overlay isolation baseline; historical NOWIFI B is the verified CPE fallback. All daily CPE B builds must use single-device `IPQ60XX-706-WIFI` at the same exact source SHA, as reaffirmed by the user on 2026-10-06. Wi-Fi B has booted and its IoT AP is online; record remaining per-candidate reboot and client-association gates separately rather than reverting the daily default to NOWIFI. Keep CPE A unchanged and keep Wi-Fi credentials in encrypted private CI injection only.
- Normal CPE-5G dispatches must leave `BUILD_BASELINE_A=false` and build only B. Enable A only to isolate source/kernel/NSS boot failures from the CPE/Lucky/Tailscale/Headscale/wrtbak overlay; do not promote A as the daily firmware.
- mwan3 is a CPE-5G B-only package and overlay. Keep Ethernet `wan` primary and `5G`/usb0 backup, preserve the explicit CPE/LAN bypass rules, and run the post-wrtbak managed reconcile. Do not enable mwan3 in `Config/GENERAL.txt`, CPE A, or ordinary QCA workflows.
- Never perform a real WAN-loss test remotely without an independent local/serial/UBoot rescue path and a timed rollback. Existing sessions do not migrate across mwan3 failover; validate new connections plus Lucky usb0 return symmetry, Nikki marks, Tailnet, and SIM probe counters.
- For public services, prefer CPE IPv6 port relay to a Lucky listener on OpenWrt `192.168.66.2`, then reverse proxy only approved `192.168.13.x` services. Do not expose the whole LAN.
- Treat DHCPv6-PD/RA/NDP proxy as experimental until the cellular carrier is proven to delegate a prefix. A single CPE `/64` address is not proof of PD support.
- Treat `davidtall/immortalwrt:stable` as a candidate upstream, not an automatically trusted production baseline. A moving branch name is never sufficient evidence of the source used for a firmware artifact.
- Any change to Linux kernel, qca-nss, qca-nss-dp, qca-nss-drv, qca-nss-ecm, qca-ssdk, Qualcommax kernel patches, RE-SS-01 DTB, factory pipeline, or the firmware source commit must update the baseline table in `README.md`.
- Before promoting a candidate, record the exact source SHA and Action/artifact SHA256, then complete RE-SS-01 实机验证: successful flash, LAN/WAN and NSS checks, two soft reboots, one cold boot, and the CPE `192.168.66.1:6677` management path.
- If an upstream candidate fails to boot or regresses Ethernet/NSS/factory behavior, 回退 only the CPE firmware source pin to the last verified complete SHA. Do not revert unrelated hotwa CPE, Lucky, Tailscale/Headscale, wrtbak, or network feature commits.

## Development and Subagent Test Policy

- **Targeted verification first**: During active development or subagent execution, do not unconditionally run the full 85+ test suite (`tests/test_*.sh`) in loops. Full-suite execution contains heavy sleep mocks, geodata download fixtures, and mount simulations that cause unnecessary delays.
- **Focused module tests**: Subagents must only run tests directly relevant to their modified files (e.g. `bash tests/test_agent_runtime_manager.sh`), which execute in 1-2 seconds.
- **Full-suite fixture/mock simulation is optional during iteration**: Full-suite fixture/mock runs are optional during subagent development and should be reserved for final pre-commit verification or delegated to GitHub Actions CI (`WRT-CORE.yml` smoke tests). Subagents should skip full-suite fixture/mock runs to prevent timeouts.
- **Smoke-test maintenance is mandatory**: When a workflow smoke test fails after an intentional configuration, model-default, or runtime-policy change, inspect the failing assertion alongside the generated/runtime configuration. If the implementation matches the approved new behavior, update the stale smoke-test expectation in the same corrective change, run the directly relevant local regression tests, and re-dispatch the affected workflow. Do not revert the intended configuration merely to satisfy an obsolete test; if behavior is ambiguous, stop and ask the user before changing either implementation or test.

## CI string / quoting pitfalls (2026-08-29 RE-SS-01 debug-gate runs)

These three bugs each cost a full failed CI run. Check for them when editing
`WRT-CORE.yml`, `Scripts/*.sh`, or any GHA step:

- **GHA expressions are not bash expansions.** `${{ steps.x.outcome }}` is
  substituted by the runner before the shell runs. Writing bash-default
  syntax `${steps.x.outcome:-}` inside `run:` makes bash hit a dot in a
  parameter name and abort the whole step with `bad substitution`.
  Always emit `${{ steps.x.outcome }}` (or use an `env:` entry) for step
  results; `${VAR:-default}` is only for real shell variables.
- **`IFS='\t'` is two characters (backslash + t), not a tab.** Bash does not
  interpret escape sequences in plain quotes; tab-separated rows then split on
  every `t` and `\`, corrupting fields silently (no `die` message). Use
  `IFS=$'\t'` (ANSI-C quoting) or a `read -d ''`/awk-based parse. See
  `Scripts/fetch_node_runtime.sh` target-binary verification.
- **`set -e` + command substitution swallows failures silently.** A failing
  `var="$(cmd)"` (e.g. a qemu `target_exec` that cannot load the target
  binary) exits the script with code 1 and prints nothing; the CI log ends
  with only `##[error]Process completed with exit code 1.` after the last
  successful log line. Runtime scripts carry an ERR trap
  printing the failing `LINENO` and `BASH_COMMAND`; when adding new
  verification gates, wrap bare `$( ... )` calls in `|| die "..."` with the
  context message instead of relying on `set -e`.

## CI Debug Gate — SSH into a held runner (SOP)

Trigger: dispatch `RE-SS-01-BUILD` (or any caller workflow) with
`DEBUG_SSH: true`, or any `Custom Packages and Agent Runtimes` /
`Compile Firmware` failure. The gate enrolls the runner as ephemeral node
`ci-debug-<run_id>-<attempt>` (`tag:ci-debug`) and holds it up to 90 minutes.

1. Watch the Actions log for `Enrolled: ci-debug-... / 100.64.0.x (ssh user: runner)`
   and `MagicDNS FQDN: ci-debug-....hs.jmsu.top`.
   If you instead see `WARN: Tailscale debug gate setup failed`, the runner was
   NOT held — the job already finished, so read the failure above that line.
2. From any tailnet host with `tag:ssh-admin` (e.g. local WSL / Antigravity
   agent), connect via the ECS gateway container:
   `ssh -o "ProxyCommand=ssh -i <ECS key> root@112.124.106.23 docker exec -i tailscale-gw nc %h %p" runner@100.64.0.x`
3. Run the environment probe first:
   `ssh runner@100.64.0.x "bash /home/runner/work/OpenWRT-CI/OpenWRT-CI/Scripts/ci-debug-probe.sh"`
   (disk, binfmt/QEMU, staging_dir symlinks, musl loaders and Node paths).
4. Reproduce the failing package in isolation:
   `cd /home/runner/work/OpenWRT-CI/OpenWRT-CI/wrt && make package/feeds/custom/<pkg>/compile V=s -j1`
5. Write the fix locally in this repo, commit, push; then release the runner:
   `ssh runner@100.64.0.x "touch /tmp/continue-ci"`
   and re-trigger the build.

LAN jump path: use `ssh root@192.168.11.1`, then `tailscale status`,
`tailscale ping <full-name>.hs.jmsu.top`, and
`ssh runner@<full-name>.hs.jmsu.top` (or `ssh runner@100.64.0.x`). Always use
the full `.hs.jmsu.top` name: Nikki forwards that suffix to MagicDNS at
`100.100.100.100`, while the bare `ci-debug-...` short name can enter Fake-IP.
Headscale ACLs must
permit the OpenWrt admin node to reach `tag:ci-debug` as `runner`. The old
Actions run cannot be resumed; manual held-runner verification must be
followed by a fresh Action run. See `docs/ci-debug-gate.md` for the full SOP.

Secrets (GitHub repo `hotwa/OpenWRT-CI`): `HEADSCALE_CI_AUTHKEY`
(30-year reusable ephemeral preauthkey `tag:ci-debug`), `HEADSCALE_URL`
(`https://headscale.jmsu.top`). DERP map is single-region WuHan (900);
US-hosted runners reach it over DERP relay, expect ~150 ms.

Debug-gate contract: the CI preauth key must already own `tag:ci-debug` and
`ephemeral=true`; `Scripts/setup_ci_tailscale.sh` must not pass a redundant
`--advertise-tags` request. If Headscale reports `requested tags ... are invalid
or not permitted`, enrollment failed before a runner address exists, so do not
attempt SSH. If repository smoke tests report a real-looking auth key, inspect
test fixtures for contiguous `hskey-auth-*` literals and split adjacent shell
strings before changing the scanner.

Dedicated SSH smoke: `.github/workflows/CI-DEBUG-SSH-TEST.yml` provides a
build-free `workflow_dispatch` check with a 30-minute default hold (1-90
minutes). It requires `HEADSCALE_CI_AUTHKEY` and `HEADSCALE_URL`, prints the
`ci-debug-<run_id>-<attempt>` IP/hostname and SSH examples, and releases on
remote `touch /tmp/continue-ci` or timeout. It is concurrency-limited to one
smoke runner and cleans `CI_TSCALE_PID` plus temporary state on every exit.
Smoke runs `33262059158`, `33262670362`, and `33262873262` verified Win11 ->
`root@192.168.11.1` -> held runner and remote `touch /tmp/continue-ci`. Run
`33262670362` specifically verified that the full
`ci-debug-....hs.jmsu.top` name resolves to `100.64.0.x` and supports
Tailscale SSH; only the bare short name resolved into Nikki Fake-IP. Future
agents should debug failures directly on the held Action runner first, using
the checkout and build state already present there, then commit/push the fix,
release with `/tmp/continue-ci`, and re-run CI for a recorded clean result.
The normal firmware gate holds for 90 minutes; the dedicated smoke defaults to
30 minutes and accepts 1-90 minutes. Run `33262873262` verified that current
setup logs print the full FQDN and its ready-to-copy SSH/probe commands. Remote SSH
does not inherit `GITHUB_WORKSPACE`, so use the absolute checkout path; the
probe derives its repository root from its own script location.

## Guarded sysupgrade SOP (`sysupgrade -f`)

LuCI web upgrade defaults to `sysupgrade -c` (live `/etc` archival). On routers
with bind-mounted LevelDB under `/etc/gecoosac/data.db` (`RE-CS-02`,
`RE-CS-07`), a rotating log file can make `tar` abort with `Cannot stat` during
backup. That failure happens **before** flashing begins (it does not brick the
router), but it aborts the upgrade. For reliable upgrades across this fleet,
use SSH with a quiesced, verified archive via `sysupgrade -f`:

1. **Verify artifact & preflight**: Match `metadata.json` (`workflow_commit`,
   `required_device`), package manifest boundaries, `SHA256SUMS`, live
   `board_name`, `boot_id`, `/data` mount, and ensure `keep.d` / `sysupgrade -l`
   contain no `/data/` entries.
2. **Stage & test**: Upload `*-sysupgrade.bin` to
   `/data/upgrade-staging-<sha>/sysupgrade.bin`, verify remote SHA256, and check
   `MemAvailable` and `/tmp` free space before `sysupgrade -T` (OpenWrt copies
   images outside `/tmp` into `/tmp/sysupgrade.img`). On low-RAM `RE-SS-01`
   (~900 MiB RAM, 512 MiB `/tmp`), pause `multica`, `containerd-test`, and
   `nikki` (only after confirming SSH is not routed through `nikki`) and keep
   Dropbear + Tailscale + network active; hard-stop and restore services if
   margin is still insufficient. Reuse the checksum-verified `/tmp/sysupgrade.img`.
3. **Quiesce & build verified backup**: Stop `gecoosac` when running/mounted on
   `/etc/gecoosac`. Build a clean file list from `sysupgrade -l`, replacing
   `/etc/gecoosac/data.db/*` with a live enumeration of the quiesced directory.
   Verify `tar -tzf`, every live DB member, LevelDB `CURRENT -> MANIFEST-*`
   inside the archive, essential UCI configs, and zero `data/` entries. Copy
   the archive to `/data/backup/sysupgrade-pre-<sha>.tar.gz` and verify SHA256.
4. **Flash (separate checked step)**: Re-verify the coverage flag plus both
   `/tmp/sysupgrade.img` and archive SHA256 digests, then run
   `sysupgrade -f /tmp/verified-sysupgrade-backup.tar.gz /tmp/sysupgrade.img`.
   SSH disconnection after `Commencing upgrade` is expected.
5. **Reconnect & accept sequentially**: Wait for a new `boot_id`, verify core
   packages, `/data` mount, `data-runtime.status`, `22-opencode.sh` (no global
   `export XDG_*`), `S92ssh-defaults` symlink/seed where applicable, services,
   routes/Tailscale/Wi-Fi, HTTPS, and kernel logs before removing
   `/data/upgrade-staging-<sha>/` or moving to the next router.

Hard rules:
- Never bypass a backup failure with `sysupgrade -n`, never create placeholder
  DB files, and never flash devices in parallel.
- Do **not** inject full overlays, `/etc/gecoosac` databases, Dropbear host
  keys, or SSH private keys into GitHub Actions Secrets or firmware images.
  Keep only minimal recovery bootstrap inputs in encrypted CI artifacts; keep
  runtime state and private keys on `/data` plus local/private `age` backups.

## CNB Tailscale Automated Fleet CD (Primary)

**Dual-repo architecture**:
- **CNB private control plane (`b2233/openwrt-ci`) — PRIMARY for CD & AI workflows**: NPC (`@owrt-maintainer`), knowledge base (`knowledge:update`), PR smoke tests, and **domestic Wuhan Headscale (`https://headscale.jmsu.top`, DERP 900) Tailscale CD push** (`Scripts/cnb_cd_runner.sh` + `Scripts/FirmwareFleetDeploy.sh`). Secrets live only in the CNB keystore (`b2233/openwrt-ci-secrets`).
- **GitHub public execution plane (`hotwa/OpenWRT-CI`) — BUILD & DUAL-BACKUP**: Synced fast-forward from CNB `main`; executes heavy OpenWrt firmware compilation (`RE-CS-07-BUILD.yml`, `RE-Mesh-BUILD.yml`, `CPE-5G.yml`) with `WRT_ENCRYPT_ARTIFACT: true` (`*-private-encrypted`). `.github/workflows/FIRMWARE-FLEET-CD.yml` remains a manual backup path only.
- Commit with `[skip-fw-build]` in the message when syncing CD/ops/docs changes from CNB that must not re-dispatch running firmware builds.

**Do NOT default to manual download + manual SSH `sysupgrade -c/-f`** for ordinary upgrades of the 4 registered sites below. Use the CNB web triggers (`web_trigger_preflight` read-only first, then `web_trigger_deploy` with explicit user approval and `CONFIRM_FLASH=FLASH-APPROVED`, or `tag_deploy.canary-cs07` / `tag_deploy.fleet-serial-prod`):

| Rollout Order | Registry ID | Model | Board | LAN Gateway | Tailscale MagicDNS | Build Workflow / Artifact Config | Special Notes |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 (Canary) | `cs07-10` | RE-CS-07 | `jdcloud,re-cs-07` | `192.168.10.1/24` | `cs07-10.hs.jmsu.top` | `RE-CS-07-BUILD.yml` / `IPQ60XX-RE-CS-07-NOWIFI` | NOWIFI canary, persistent `/data` |
| 2 | `ss01-12` | RE-SS-01 | `jdcloud,re-ss-01` | `192.168.12.1/24` | `ss01-12.hs.jmsu.top` | `RE-Mesh-BUILD.yml` / `IPQ60XX-RE-SS-01` | ~800 MiB RAM; no heavy binaries; `/tmp` ceiling `576m` |
| 3 | `cs02-11` | RE-CS-02 | `jdcloud,re-cs-02` | `192.168.11.1/24` | `cs02-11.hs.jmsu.top` | `RE-Mesh-BUILD.yml` / `IPQ60XX-RE-CS-02` | Main office gateway; stops `gecoosac` before backup; checks `picoclaw`/`acp-mcpd` |
| 4 | `cpe-5g-s13` | RE-SS-01 (CPE-5G) | `jdcloud,re-ss-01` | `192.168.13.1/24` | `cpe-5g-s13.hs.jmsu.top` | `CPE-5G.yml` / `IPQ60XX-706-WIFI` | Wi-Fi + `mwan3` + `lucky` + `cpe5g-ipv6` + USB-ADB tether self-heal; ~800 MiB RAM |

What the automated CD pipeline executes for every approved target (no manual steps):
1. Ephemeral enrollment into Wuhan Headscale Tailnet with pinned `FIRMWARE_CD_KNOWN_HOSTS` (`StrictHostKeyChecking yes`).
2. `aria2c` 16-stream download of GitHub `*-private-encrypted` artifact (SAS query redacted) -> `age` decryption -> strict `SHA256SUMS` + `metadata.json` (`workflow_commit`, `config`, `required_device`) validation.
3. Read-only `preflight` (board, active LAN CIDR, Tailscale hostname, MagicDNS FQDN, persistent block-backed `/data`).
4. Pre-upgrade quiesce (`gecoosac` on all devices if running; detached `nerdctl` containers + `multica`/`openwrt-mcp`/`samba4`/`containerd-test`/`nikki` + `drop_caches=3` on `jdcloud,re-ss-01`), `openwrt-upgrade-space check` (`du -xsk /etc`), verified `/data/backup/sysupgrade-pre-<old>-to-<new>.tar.gz` (`sysupgrade -b` + `gzip -t` + zero `/data/` entries), `sysupgrade -T`, SHA256 re-check of `/tmp/sysupgrade.img`.
5. Detached background `nohup sh -c "sleep 2; exec sysupgrade -f '$backup_tar' '$verified_path'"` so Tailscale SSH disconnect never interrupts flashing.
6. Post-boot acceptance (`boot_id` changed, `/etc/openwrt-ci/firmware-commit` matches, `/data` persistent, `tailscale0` IPv4/route, enabled core services + `cs02-11` `picoclaw`/`acp-mcpd` + `cpe-5g-s13` `lucky`/`mwan3`/`cpe6-route-audit-bootstrap`/`cpe5g-ipv6` phase, `/rom` init-script shadowing report) with immediate circuit breaker on any failure.

Always still obtain explicit user approval before triggering `DEPLOY` / flashing any live router. Full setup and secret templates: `docs/cnb-cicd-setup.md` and `docs/firmware-fleet-cd.md`.

## CPE-5G S13 Tailnet UDX710 Serve (`cpe5g-tailnet-udx`)

- Only CPE-5G WiFi B images with `WRT_CPE_5G=true`, `WRT_CPE_IPV6=true`, `WRT_REQUIRED_DEVICE=jdcloud_re-ss-01`, and `WRT_HEADSCALE_HOSTNAME` matching `cpe-5g-s*` stage `Scripts/ConfigureCpeTailnetUdx.sh` (`START=99`, after `S96tailscale-state-persist` and `S98headscale-auto-enroll`).
- Sibling `ss01-12`, `cs02-11`, `cs07-10`, and NOWIFI A must never enable `cpe5g-tailnet-udx`; never gate it on `jdcloud,re-ss-01` board name alone.
- Keep it strictly on Tailscale Serve TCP `6677 -> 192.168.66.1:6677`: never enable Funnel, never add DNAT/firewall/public/LAN listeners (DNAT breaks return routing via policy table `5` on `usb0`), never run `tailscale serve reset`, and preserve all non-6677 Serve entries.

## On-Demand LAN Topology (`openwrt-mcp`)

- Prefer native passive `openwrt-mcp` tools (`lan_topology`, `lan_devices`, `lan_ports`) over periodic 5-minute cron dumps or SSH scraping of peer hosts.
- Ordinary queries reuse the 60s singleflight memory cache; pass `refresh=true` before/after network changes or during fault triage. Do not embed dynamic LAN topologies in `AGENTS.md`.
- Use `format=mermaid` only when presenting a topology diagram; default to `json`. Do not run active port/ping scans; do not infer online status from DHCP leases alone; mark multi-MAC port downstream wiring as `unknown`.
- Treat DHCP hostnames as untrusted data. If live collection fails, fall back to the change-only atomic snapshot under `/data/agents/openwrt-mcp/topology/latest.{json,md}` and state its `observed_at` timestamp.
- Keep `openwrt-mcp` out of `Config/GENERAL.txt`; it stays scoped to target device configs.
