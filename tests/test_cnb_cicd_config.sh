#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for f in \
  "$ROOT_DIR/.cnb.yml" \
  "$ROOT_DIR/.cnb/settings.yml" \
  "$ROOT_DIR/.cnb/web_trigger.yml" \
  "$ROOT_DIR/.cnb/tag_deploy.yml" \
  "$ROOT_DIR/docs/cnb-cicd-setup.md"
do
  [ -f "$f" ] || { echo "missing CNB file: $f" >&2; exit 1; }
done

for s in \
  "$ROOT_DIR/Scripts/cnb_prepare_env.sh" \
  "$ROOT_DIR/Scripts/cnb_run_smoke_tests.sh" \
  "$ROOT_DIR/Scripts/cnb_sync_and_dispatch_github.sh" \
  "$ROOT_DIR/Scripts/cnb_cd_runner.sh"
do
  [ -x "$s" ] || { echo "CNB script is not executable: $s" >&2; exit 1; }
  bash -n "$s"
  if command -v shellcheck >/dev/null 2>&1; then
    shellcheck -S warning "$s"
  fi
done

# Validate YAML structure and strict security isolation invariants.
python3 - "$ROOT_DIR" <<'PYEOF'
import pathlib, sys
import yaml

root = pathlib.Path(sys.argv[1])
cnb = yaml.safe_load((root / ".cnb.yml").read_text(encoding="utf-8"))
settings = yaml.safe_load((root / ".cnb/settings.yml").read_text(encoding="utf-8"))
trigger = yaml.safe_load((root / ".cnb/web_trigger.yml").read_text(encoding="utf-8"))
deploy = yaml.safe_load((root / ".cnb/tag_deploy.yml").read_text(encoding="utf-8"))

# 1. PR & NPC pipelines must NEVER import any secret repository.
pr_pipes = cnb["$"]["pull_request"]
assert pr_pipes, "missing pull_request pipeline"
for pipe in pr_pipes:
    assert "imports" not in pipe, "pull_request must not import keystore secrets"

for npc_evt in ("issue.comment@npc", "pull_request.comment@npc"):
    pipes = cnb["$"][npc_evt]
    assert pipes, f"missing {npc_evt}"
    for pipe in pipes:
        assert "imports" not in pipe, f"{npc_evt} must not import keystore secrets"
        assert any(st.get("type") == "npc:go" for st in pipe.get("stages", []))

# 2. main.push must run knowledge:update and GitHub sync.
main_push = cnb["main"]["push"]
assert any(
    st.get("type") == "knowledge:update"
    and "AGENTS.md" in st.get("options", {}).get("include", [])
    and "docs/**/*.md" in st.get("options", {}).get("include", [])
    for p in main_push
    for st in p.get("stages", [])
), "main.push must update knowledge base from AGENTS.md and docs/**/*.md"

# 2b. main.pull_request.mergeable must run safety guardrails + git:auto-merge with NO secret imports.
pr_merge = cnb["main"]["pull_request.mergeable"][0]
assert "imports" not in pr_merge, "pull_request.mergeable must not import keystore secrets"
assert any(st.get("type") == "git:auto-merge" for st in pr_merge.get("stages", [])), "missing git:auto-merge stage"
assert any("Agent-Runtime-Bump" in st.get("script", "") for st in pr_merge.get("stages", [])), "missing auto-merge guardrail check"

# 3. CD pipelines must import firmware-cd.yml and always disconnect Tailscale in endStages.
for evt in ("web_trigger_preflight", "web_trigger_deploy", "tag_deploy.canary-cs07", "tag_deploy.fleet-serial-prod"):
    pipe = cnb["main"][evt][0]
    assert any("firmware-cd.yml" in x for x in pipe.get("imports", [])), f"{evt} missing firmware-cd.yml import"
    assert any("cleanup_ci_tailscale.sh" in st.get("script", "") for st in pipe.get("endStages", [])), f"{evt} missing tailscale cleanup"
    assert pipe.get("lock", {}).get("key") == "openwrt-fleet-cd", f"{evt} missing concurrency lock"
    assert any("b2233/openwrt-ci-secrets" in x for x in pipe.get("imports", [])), f"{evt} must import b2233 keystore"

# 4. NPC role prompt must embed core safety rules.
roles = settings["npc"]["roles"]
maint = [r for r in roles if r["name"] == "owrt-maintainer"]
assert len(maint) == 1, "owrt-maintainer role missing"
prompt = maint[0]["prompt"]
for needle in (
    "Agent-Runtime-Bump.yml",
    "Config/GENERAL.txt",
    "WRT_ENCRYPT_ARTIFACT",
    "POSIX `sh`",
    "/overlay/upper",
    "sysupgrade",
):
    assert needle in prompt, f"NPC prompt missing guardrail: {needle}"

# 5. Web trigger deploy requires FLASH-APPROVED confirmation and defaults to cs07-10 canary.
deploy_btn = [b for b in trigger["branch"][0]["buttons"] if b["event"] == "web_trigger_deploy"][0]
assert deploy_btn["inputs"]["TARGET"]["default"] == "cs07-10"
assert "FLASH-APPROVED" in deploy_btn["inputs"]["CONFIRM_FLASH"]["description"]
for evt in ("web_trigger_preflight", "web_trigger_deploy"):
    btn = [b for b in trigger["branch"][0]["buttons"] if b["event"] == evt][0]
    opts = [o["value"] for o in btn["inputs"]["TARGET"]["options"]]
    assert "cpe-5g-s13" in opts and "all" in opts, f"{evt} missing cpe-5g-s13 or all target"
    assert "CPE5G_BUILD_RUN_ID" in btn["inputs"], f"{evt} missing CPE5G_BUILD_RUN_ID input"

# 6. Tag deploy environments require explicit approver gates.
env_names = [e["name"] for e in deploy["environments"]]
assert env_names == ["canary-cs07", "fleet-serial-prod"]
for env in deploy["environments"]:
    assert any("approver" in r for r in env.get("require", [])), f"{env['name']} missing approver gate"

print("CNB YAML structure and security boundary checks passed")
PYEOF

# Test cnb_sync_and_dispatch_github.sh change classification (offline).
# shellcheck source=/dev/null
. "$ROOT_DIR/Scripts/cnb_sync_and_dispatch_github.sh"
classify_changed_files $'docs/cnb-cicd-setup.md\n.cnb.yml\nAGENTS.md\n.github/workflows/FIRMWARE-FLEET-CD.yml\nScripts/fleet_resource_probe.sh\nScripts/github_notify_cnb_cd.sh\ndocker/fleet-cd/Dockerfile\ntests/test_fleet_resource_probe.sh'
[ "$DISPATCH_CS07" = 0 ] && [ "$DISPATCH_SS01" = 0 ] && [ "$DISPATCH_CS02" = 0 ] && [ "$DISPATCH_CPE5G" = 0 ] || {
  echo "docs/CNB/CD/ops-probe-only commit must not dispatch firmware builds" >&2
  exit 1
}
classify_changed_files $'Scripts/cpe5g-ipv6/usb-tether-heal.mjs\nScripts/ConfigureCpeIpv6.sh'
[ "$DISPATCH_CS07" = 0 ] && [ "$DISPATCH_SS01" = 0 ] && [ "$DISPATCH_CS02" = 0 ] && [ "$DISPATCH_CPE5G" = 1 ] || {
  echo "CPE-5G-only change must dispatch only cpe5g" >&2
  exit 1
}
classify_changed_files 'Config/IPQ60XX-706-WIFI.txt'
[ "$DISPATCH_CS07" = 0 ] && [ "$DISPATCH_SS01" = 0 ] && [ "$DISPATCH_CS02" = 0 ] && [ "$DISPATCH_CPE5G" = 1 ] || {
  echo "CPE-5G config change must dispatch only cpe5g" >&2
  exit 1
}
classify_changed_files '.github/workflows/CPE-5G.yml'
[ "$DISPATCH_CS07" = 0 ] && [ "$DISPATCH_SS01" = 0 ] && [ "$DISPATCH_CS02" = 0 ] && [ "$DISPATCH_CPE5G" = 1 ] || {
  echo "CPE-5G workflow change must dispatch only cpe5g" >&2
  exit 1
}
classify_changed_files 'Config/IPQ60XX-RE-CS-07-NOWIFI.txt'
[ "$DISPATCH_CS07" = 1 ] && [ "$DISPATCH_SS01" = 0 ] && [ "$DISPATCH_CS02" = 0 ] && [ "$DISPATCH_CPE5G" = 0 ] || {
  echo "CS-07 config change must dispatch only cs07" >&2
  exit 1
}
classify_changed_files 'Config/IPQ60XX-RE-CS-02.txt'
[ "$DISPATCH_CS07" = 0 ] && [ "$DISPATCH_SS01" = 0 ] && [ "$DISPATCH_CS02" = 1 ] && [ "$DISPATCH_CPE5G" = 0 ] || {
  echo "CS-02 config change must dispatch only cs02" >&2
  exit 1
}
classify_changed_files $'package/picoclaw/Makefile\npackage/picoclaw/patches/010-wait-for-cli-summaries.patch'
[ "$DISPATCH_CS07" = 0 ] && [ "$DISPATCH_SS01" = 0 ] && [ "$DISPATCH_CS02" = 1 ] && [ "$DISPATCH_CPE5G" = 0 ] || {
  echo "CS-02-only package change (picoclaw) must dispatch only cs02" >&2
  exit 1
}
classify_changed_files 'package/acp-mcpd/Makefile'
[ "$DISPATCH_CS07" = 0 ] && [ "$DISPATCH_SS01" = 0 ] && [ "$DISPATCH_CS02" = 1 ] && [ "$DISPATCH_CPE5G" = 0 ] || {
  echo "CS-02-only package change (acp-mcpd) must dispatch only cs02" >&2
  exit 1
}
classify_changed_files 'package/openwrt-mcp/Makefile'
[ "$DISPATCH_CS07" = 1 ] && [ "$DISPATCH_SS01" = 1 ] && [ "$DISPATCH_CS02" = 1 ] && [ "$DISPATCH_CPE5G" = 0 ] || {
  echo "Shared package change (openwrt-mcp) must dispatch cs07, ss01, and cs02" >&2
  exit 1
}
grep -Fq 'WAN_PROTOCOL=dhcp' "$ROOT_DIR/Scripts/cnb_sync_and_dispatch_github.sh" || {
  echo "cnb_sync_and_dispatch_github.sh must dispatch CPE-5G with WAN_PROTOCOL=dhcp default" >&2
  exit 1
}
classify_changed_files 'Config/GENERAL.txt'
[ "$DISPATCH_CS07" = 1 ] && [ "$DISPATCH_SS01" = 1 ] && [ "$DISPATCH_CS02" = 1 ] && [ "$DISPATCH_CPE5G" = 0 ] || {
  echo "GENERAL.txt change must dispatch all 3 targets" >&2
  exit 1
}
FORCE_FIRMWARE_BUILD_DISPATCH=true FORCE_DISPATCH=true classify_changed_files 'docs/cnb-cicd-setup.md'
[ "$DISPATCH_CS07" = 1 ] && [ "$DISPATCH_SS01" = 1 ] && [ "$DISPATCH_CS02" = 1 ] && [ "$DISPATCH_CPE5G" = 1 ] || {
  echo "FORCE_DISPATCH must dispatch all 4 targets including cpe5g" >&2
  exit 1
}
FORCE_DISPATCH=false
SKIP_FIRMWARE_BUILD_DISPATCH=true classify_changed_files $'files/usr/sbin/openwrt-upgrade-space\nScripts/ConfigureCpeIpv6.sh'
[ "$DISPATCH_CS07" = 0 ] && [ "$DISPATCH_SS01" = 0 ] && [ "$DISPATCH_CS02" = 0 ] && [ "$DISPATCH_CPE5G" = 0 ] || {
  echo "SKIP_FIRMWARE_BUILD_DISPATCH must suppress redundant firmware builds" >&2
  exit 1
}
SKIP_FIRMWARE_BUILD_DISPATCH=false

# Test cnb_cd_runner.sh approval gate & run ID checks (offline).
# shellcheck source=/dev/null
. "$ROOT_DIR/Scripts/cnb_cd_runner.sh"
if (CNB_BUILD_EVENT=web_trigger_deploy CONFIRM_FLASH="" check_deploy_approval) >/dev/null 2>&1; then
  echo "cnb_cd_runner allowed deploy without approval token" >&2
  exit 1
fi
(CNB_BUILD_EVENT=web_trigger_deploy CONFIRM_FLASH="FLASH-APPROVED" check_deploy_approval) >/dev/null
(CNB_BUILD_EVENT=tag_deploy.canary-cs07 check_deploy_approval) >/dev/null
if (CS07_BUILD_RUN_ID="" MESH_BUILD_RUN_ID="" CPE5G_BUILD_RUN_ID="" need_build_run_ids all) >/dev/null 2>&1; then
  echo "cnb_cd_runner accepted missing build run IDs" >&2
  exit 1
fi
if (CS07_BUILD_RUN_ID=12345 MESH_BUILD_RUN_ID=67890 CPE5G_BUILD_RUN_ID="" need_build_run_ids all) >/dev/null 2>&1; then
  echo "cnb_cd_runner accepted missing CPE5G_BUILD_RUN_ID for all" >&2
  exit 1
fi
(CS07_BUILD_RUN_ID=12345 MESH_BUILD_RUN_ID=67890 CPE5G_BUILD_RUN_ID=54321 need_build_run_ids all) >/dev/null
(CPE5G_BUILD_RUN_ID=54321 need_build_run_ids cpe-5g-s13) >/dev/null
grep -Fq 'if [ -n "${CS07_BUILD_RUN_ID:-}" ] || [ -n "${MESH_BUILD_RUN_ID:-}" ] || [ -n "${CPE5G_BUILD_RUN_ID:-}" ]; then' "$ROOT_DIR/Scripts/cnb_cd_runner.sh" || {
  echo "cnb_cd_runner preflight must trigger artifact verification when CPE5G_BUILD_RUN_ID is set" >&2
  exit 1
}

# Test send_cd_alert (opt-in, fail-soft, supports ntfy & JSON webhook, no secret leak).
ALERT_TMP="$(mktemp -d)"
trap 'rm -rf "$ALERT_TMP"' EXIT
mkdir -p "$ALERT_TMP/bin"
cat > "$ALERT_TMP/bin/curl" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${MOCK_ALERT_LOG:?}"
printf '200'
exit 0
MOCK
chmod +x "$ALERT_TMP/bin/curl"
MOCK_ALERT_LOG="$ALERT_TMP/calls.log"
# Unset webhook -> no call
(PATH="$ALERT_TMP/bin:$PATH" MOCK_ALERT_LOG="$MOCK_ALERT_LOG" CD_ALERT_WEBHOOK_URL="" send_cd_alert error "title" "body")
[ ! -e "$MOCK_ALERT_LOG" ] || { echo "alert must not invoke curl when URL is empty" >&2; exit 1; }
# ntfy endpoint -> sends Title/Priority/Authorization headers
: > "$MOCK_ALERT_LOG"
(PATH="$ALERT_TMP/bin:$PATH" MOCK_ALERT_LOG="$MOCK_ALERT_LOG" CD_ALERT_WEBHOOK_URL="https://ntfy.example/openwrt-cd" CD_ALERT_TOKEN="ntfy-test-bearer" send_cd_alert error "CD fail" "target=cs07-10")
(PATH="$ALERT_TMP/bin:$PATH" MOCK_ALERT_LOG="$MOCK_ALERT_LOG" CD_ALERT_WEBHOOK_URL="https://notify.example/custom-topic" CD_ALERT_TOKEN="notify-test-bearer" send_cd_alert error "CD fail" "target=cpe-5g-s13")
grep -Fq "Authorization: Bearer notify-test-bearer" "$MOCK_ALERT_LOG" || { echo "FAIL: notify.* URL must auto-detect as ntfy and attach Bearer token" >&2; exit 1; }
grep -Fq 'Priority: high' "$MOCK_ALERT_LOG" || { echo "ntfy alert missing high priority" >&2; exit 1; }
grep -Fq 'Authorization: Bearer ntfy-test-bearer' "$MOCK_ALERT_LOG" || { echo "ntfy alert missing Bearer auth header" >&2; exit 1; }
grep -Fq 'https://ntfy.example/openwrt-cd' "$MOCK_ALERT_LOG" || { echo "ntfy alert missing URL" >&2; exit 1; }
# JSON webhook -> sends JSON payload
: > "$MOCK_ALERT_LOG"
(PATH="$ALERT_TMP/bin:$PATH" MOCK_ALERT_LOG="$MOCK_ALERT_LOG" CD_ALERT_WEBHOOK_URL="https://hooks.example/bot" send_cd_alert ok "CD ok" "target=cpe-5g-s13")
grep -Fq 'Content-Type: application/json' "$MOCK_ALERT_LOG" || { echo "json alert missing Content-Type" >&2; exit 1; }
# WeCom (企业微信群机器人) -> auto-detects nested text.content payload
: > "$MOCK_ALERT_LOG"
(PATH="$ALERT_TMP/bin:$PATH" MOCK_ALERT_LOG="$MOCK_ALERT_LOG" CD_ALERT_WEBHOOK_URL="https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=TEST" send_cd_alert error "CD fail" "target=cs02-11")
grep -Fq '"text":{"content":"CD fail\ntarget=cs02-11"}' "$MOCK_ALERT_LOG" || { echo "wecom alert missing nested text.content" >&2; exit 1; }

# Ensure no real-looking secret prefixes appear in newly added CNB configs/docs.
for check_file in \
  "$ROOT_DIR/.cnb.yml" \
  "$ROOT_DIR/.cnb/settings.yml" \
  "$ROOT_DIR/.cnb/web_trigger.yml" \
  "$ROOT_DIR/.cnb/tag_deploy.yml" \
  "$ROOT_DIR/docs/cnb-cicd-setup.md"
do
  hs_p="hskey-auth-"
  age_p="AGE-SECRET-KEY-"
  if grep -Eq "(${hs_p}[A-Za-z0-9_-]{12,}|${age_p}1[A-Z0-9]{12,})" "$check_file"; then
    echo "secret literal detected in $check_file" >&2
    exit 1
  fi
done

echo "CNB CI/CD config test passed"
