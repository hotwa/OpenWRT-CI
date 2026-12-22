#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKG="$ROOT_DIR/package/luci-app-picoclaw"
PATCH="$PKG/patches/001-firmware-hardening.patch"

grep -qx 'PKG_VERSION:=1.2.1' "$PKG/Makefile"
grep -qx 'PKG_SOURCE_VERSION:=aefe9b58fe4210b28a0e6f87e584dbcc0e912992' "$PKG/Makefile"
grep -qx 'PKG_HASH:=51aa3518a16c41942c750345b942b4810093535cc65f950ecebb9f5f122968e1' "$PKG/Makefile"
grep -qx 'PKGARCH:=all' "$PKG/Makefile"
grep -qx '  DEPENDS:=+luci-compat +luci-lua-runtime +luci-lib-nixio +luci-lib-jsonc +picoclaw' "$PKG/Makefile"
! grep -q 'curl' "$PKG/Makefile"
! grep -q 'picoclaw-skills' "$PKG/Makefile"
! grep -q 'istore' "$PKG/Makefile"
test -f "$PATCH"

# If upstream tarball is available, replay patch and run full Lua 5.1 unit tests
TARBALL="${LUCI_PICOCLAW_TARBALL:-/tmp/pico-upstream/tarballs/luci-app-picoclaw.tar.gz}"
if [ -f "$TARBALL" ]; then
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  tar -xzf "$TARBALL" -C "$TMP"
  SRC="$TMP/luci-app-picoclaw-1.2.1"
  patch -p1 -i "$PATCH" -d "$SRC" >/dev/null
  LUA_FILE="$SRC/luci/controller/picoclaw.lua"
  HTM_FILE="$SRC/luci/view/picoclaw/main.htm"

  luac -p "$LUA_FILE"

  # Static security assertions
  ! grep -q '/root/\.picoclaw' "$LUA_FILE" "$HTM_FILE"
  ! grep -q '/tmp/picoclaw' "$LUA_FILE" "$HTM_FILE"
  ! grep -q 'killall' "$LUA_FILE"
  ! grep -q 'HOME=/root' "$LUA_FILE"
  ! grep -q 'setfilehandler' "$LUA_FILE"
  ! grep -q 'value="install_picoclaw"' "$HTM_FILE"
  ! grep -q 'value="update"' "$HTM_FILE"
  ! grep -q 'value="upload_install"' "$HTM_FILE"
  ! grep -q 'value="skill_install"' "$HTM_FILE"
  ! grep -q 'value="install_preset_skills"' "$HTM_FILE"
  ! grep -q 'value="import_skill"' "$HTM_FILE"
  ! grep -q 'value="install_preset_one"' "$HTM_FILE"
  grep -q "formData.append('token', csrfToken)" "$HTM_FILE"
  grep -q "params.append('token', csrfToken)" "$HTM_FILE"

  # Real Lua 5.1 behavioral regression test using mocked LuCI modules
  LUA_FILE_ENV="$LUA_FILE" TMP_ENV="$TMP" lua - <<'LUA'
local lua_file = os.getenv("LUA_FILE_ENV")
local tmp = os.getenv("TMP_ENV")

-- Minimal pure-Lua JSON codec for unit test (delegates to python3 for rock-solid accuracy)
local py_helper = tmp .. "/json2lua.py"
do
  local pf = assert(io.open(py_helper, "w"))
  pf:write("import json, sys\n")
  pf:write("raw = open(sys.argv[1], 'r', encoding='utf-8').read()\n")
  pf:write("obj = json.loads(raw)\n")
  pf:write("def enc(v):\n")
  pf:write("    if v is None: return 'nil'\n")
  pf:write("    if isinstance(v, bool): return 'true' if v else 'false'\n")
  pf:write("    if isinstance(v, (int, float)): return repr(v)\n")
  pf:write("    if isinstance(v, str):\n")
  pf:write("        return '\"' + v.replace('\\\\', '\\\\\\\\').replace('\"', '\\\\\"').replace('\\n', '\\\\n').replace('\\r', '\\\\r') + '\"'\n")
  pf:write("    if isinstance(v, list): return '{' + ','.join(enc(x) for x in v) + '}'\n")
  pf:write("    if isinstance(v, dict): return '{' + ','.join('[' + enc(str(k)) + ']=' + enc(val) for k, val in v.items()) + '}'\n")
  pf:write("    raise TypeError(type(v))\n")
  pf:write("open(sys.argv[2], 'w', encoding='utf-8').write('return ' + enc(obj))\n")
  pf:close()
end

local function py_json_cmd(_mode, input)
  local inf = tmp .. "/j_in.txt"
  local outf = tmp .. "/j_out.txt"
  local f = assert(io.open(inf, "wb")); f:write(input); f:close()
  local rc = os.execute("python3 " .. string.format("%q", py_helper) .. " " .. string.format("%q", inf) .. " " .. string.format("%q", outf))
  assert(rc == 0, "python json helper failed")
  local rf = assert(io.open(outf, "rb")); local res = rf:read("*a"); rf:close()
  return res
end

local function lua_to_json(v)
  local t = type(v)
  if t == "nil" then return "null" end
  if t == "boolean" then return v and "true" or "false" end
  if t == "number" then return tostring(v) end
  if t == "string" then
    return '"' .. v:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub('\n', '\\n'):gsub('\r', '\\r') .. '"'
  end
  if t == "table" then
    local is_arr, n = true, 0
    for k in pairs(v) do
      if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then is_arr = false; break end
      if k > n then n = k end
    end
    if is_arr and n == #v and (#v > 0 or next(v) == nil) then
      local parts = {}
      for i = 1, #v do parts[i] = lua_to_json(v[i]) end
      return "[" .. table.concat(parts, ",") .. "]"
    else
      local parts = {}
      for k, val in pairs(v) do parts[#parts + 1] = lua_to_json(tostring(k)) .. ":" .. lua_to_json(val) end
      return "{" .. table.concat(parts, ",") .. "}"
    end
  end
  error("unsupported type " .. t)
end

local jsonc_mod = {
  parse = function(s)
    local chunk = assert(loadstring(py_json_cmd("to_lua", s)))
    return chunk()
  end,
  stringify = function(t, _pretty) return lua_to_json(t) end,
}

local exec_log = {}
local mock_status_running = true
local mock_model_probe_out = "No default model"
local mock_installed = true
local mock_http_form = {}
local mock_http_status = 200
local mock_http_body = ""
local mock_redirect = ""
local mock_rendered = nil
local mock_data_mounted = true

local sys_mod = {
  exec = function(cmd)
    exec_log[#exec_log + 1] = cmd
    if cmd:find("ps | grep", 1, true) then
      return mock_status_running and "  123 picoclaw 1000 S /usr/bin/picoclaw gateway --host 127.0.0.1\n" or ""
    end
    if cmd:find("/usr/bin/picoclaw model", 1, true) then
      return mock_model_probe_out
    end
    if cmd:find("/usr/bin/picoclaw version", 1, true) then
      return "picoclaw 0.3.1 (git: 2cf030d2)\nBuild: 2026-07-03T07:10:50Z\n"
    end
    if cmd:find("uname -m", 1, true) then return "aarch64\n" end
    return ""
  end,
}
local http_mod = {
  formvalue = function(k) return mock_http_form[k] end,
  status = function(code, _msg) mock_http_status = code end,
  write = function(s) mock_http_body = mock_http_body .. tostring(s) end,
  write_json = function(t) mock_http_body = lua_to_json(t) end,
  prepare_content = function(_) end,
  redirect = function(u) mock_redirect = u end,
  urlencode = function(s) return tostring(s) end,
}
local disp_mod = {
  context = { authtoken = "CSRF-OK" },
  build_url = function(...) return "/" .. table.concat({...}, "/") end,
  entry = function() end,
}
local nixio_mod = {
  getpid = function() return 4242 end,
  open_flags = function() return 193 end,
  open = function(p, flags, mode)
    assert(type(mode) == "string" and mode:match("^[0-7]?[0-7][0-7][0-7]$"), "bad argument #3 to open: " .. tostring(mode))
    local f = assert(io.open(p, "wb"))
    return {
      write = function(_, data) f:write(data); return #data end,
      close = function() f:close(); return true end,
    }
  end,
  fs = {
    access = function(p)
      if p == "/usr/bin/picoclaw" then return mock_installed end
      local f = io.open(p, "r")
      if f then f:close(); return true end
      return false
    end,
    stat = function(p)
      local f = io.open(p, "r")
      if not f then return nil end
      f:close()
      return { mtime = os.time(), type = "reg" }
    end,
    lstat = function(p)
      local f = io.open(p, "r")
      if not f then return nil end
      f:close()
      return { type = "reg" }
    end,
    mkdirr = function(p) os.execute("mkdir -p " .. string.format("%q", p)); return true end,
    chmod = function() return true end,
    chown = function() return true end,
  },
}
local tmpl_mod = { render = function(name, ctx) mock_rendered = { name = name, ctx = ctx } end }

package.loaded["luci.jsonc"] = jsonc_mod
package.loaded["luci.sys"] = sys_mod
package.loaded["luci.http"] = http_mod
package.loaded["luci.dispatcher"] = disp_mod
package.loaded["nixio"] = nixio_mod
package.loaded["nixio.fs"] = nixio_mod.fs
package.loaded["luci.template"] = tmpl_mod
_G.luci = { template = tmpl_mod }
_G.entry = function() end
_G.call = function(x) return x end
_G._ = function(x) return x end

local real_io_open = io.open
local real_io_popen = io.popen
io.popen = function(cmd, mode)
  if cmd:find("ps | grep 'picoclaw gateway'", 1, true) then
    return {
      read = function(_, _fmt) return mock_status_running and "  123 picoclaw 1000 S /usr/bin/picoclaw gateway --host 127.0.0.1" or "" end,
      lines = function() return function() return nil end end,
      close = function() return true end,
    }
  end
  return real_io_popen(cmd, mode)
end
local mounts_file = tmp .. "/mock_mounts"
local function set_mounted(v)
  mock_data_mounted = v
  local f = assert(real_io_open(mounts_file, "w"))
  if v then f:write("/dev/mmcblk0p5 /tmp ext4 rw 0 0\n") end
  f:close()
end
io.open = function(path, mode)
  if path == "/proc/mounts" then return real_io_open(mounts_file, mode) end
  return real_io_open(path, mode)
end

-- Redirect controller home paths to tmp/data/agents/picoclaw
assert(loadfile(lua_file))()
local ctl = luci.controller.picoclaw
ctl.PC_HOME_DIR = tmp .. "/data/agents/picoclaw"
ctl.PC_CONFIG_DIR = ctl.PC_HOME_DIR .. "/config"
ctl.PC_CONFIG_FILE = ctl.PC_CONFIG_DIR .. "/config.json"
ctl.PC_SEC_FILE = ctl.PC_CONFIG_DIR .. "/.security.yml"
ctl.PC_WORKSPACE_DIR = ctl.PC_HOME_DIR .. "/workspace"
ctl.PC_CRON_FILE = ctl.PC_WORKSPACE_DIR .. "/cron/jobs.json"
ctl.PC_SKILLS_DIR = ctl.PC_WORKSPACE_DIR .. "/skills"
ctl.PC_STATE_DIR = ctl.PC_HOME_DIR .. "/state"
ctl.PC_AUTH_CACHE = ctl.PC_STATE_DIR .. "/auth_cache.txt"
-- Re-load with substituted /data/agents/picoclaw so module locals (CHAT_DIR) also point to tmp
local f = assert(real_io_open(lua_file, "r")); local src = f:read("*a"); f:close()
src = src:gsub("/data/agents/picoclaw", tmp .. "/data/agents/picoclaw")
luci.controller.picoclaw = nil
package.loaded["luci.controller.picoclaw"] = nil
assert(loadstring(src, lua_file))()
ctl = luci.controller.picoclaw

-- Test 1: CSRF rejected on action_do, action_chat_send, action_chat_poll
for _, fn in ipairs({ctl.action_do, ctl.action_chat_send, ctl.action_chat_poll}) do
  mock_http_form = { token = "BAD", action = "start", message = "hi", task_id = "1_2" }
  mock_http_status = 200; mock_http_body = ""
  fn()
  assert(mock_http_status == 403, "expected 403 on bad CSRF")
end

-- Test 2: Disabled install/update/upload/skill actions
for _, act in ipairs({"install_picoclaw", "update", "upload_install", "skill_install", "install_preset_skills", "install_preset_one", "import_skill"}) do
  mock_http_form = { token = "CSRF-OK", action = act }
  mock_redirect = ""
  ctl.action_do()
  assert(mock_redirect:find("ok=0", 1, true), "expected ok=0 for disabled action " .. act)
end

-- Test 3: Secret masking + restore + unknown field preservation + rollback
set_mounted(true)
os.execute("mkdir -p " .. ctl.PC_CONFIG_DIR .. " " .. ctl.PC_STATE_DIR .. "/chat")
local orig_cfg = '{"version":3,"unknown_top":"keep-me","model_list":[{"model_name":"m1","api_keys":["REAL-SECRET-123"],"extra_flag":"stay"}],"gateway":{"host":"127.0.0.1","port":18790},"channel_list":{"tg":{"token":"BOT-TOKEN-XYZ"}}}'
local cf = assert(real_io_open(ctl.PC_CONFIG_FILE, "w")); cf:write(orig_cfg); cf:close()

local masked_str, merr = ctl.get_config()
assert(masked_str and not merr, tostring(merr))
assert(not masked_str:find("REAL-SECRET-123", 1, true), "API key leaked in get_config()")
assert(not masked_str:find("BOT-TOKEN-XYZ", 1, true), "Bot token leaked in get_config()")
assert(masked_str:find("********", 1, true), "Expected mask placeholder")

-- Save masked config missing unknown_top and extra_flag: both secret & unknown fields must survive!
mock_http_form = {
  token = "CSRF-OK",
  action = "save_config",
  config = '{"version":3,"model_list":[{"model_name":"m1","api_keys":["********"]}],"gateway":{"host":"127.0.0.1","port":18790},"channel_list":{"tg":{"token":"********"}}}',
}
mock_model_probe_out = "No default model"
mock_redirect = ""
ctl.action_do()
assert(mock_redirect:find("ok=1", 1, true), "save_config failed: " .. mock_redirect)
local rf = assert(real_io_open(ctl.PC_CONFIG_FILE, "r")); local saved = rf:read("*a"); rf:close()
assert(saved:find("REAL-SECRET-123", 1, true), "real api_key was overwritten by mask!")
assert(saved:find("BOT-TOKEN-XYZ", 1, true), "real bot token was overwritten by mask!")
assert(saved:find("keep-me", 1, true), "unknown_top field was lost!")
assert(saved:find("stay", 1, true), "model_list unknown extra_flag was lost!")

-- Save rejected config must rollback!
mock_model_probe_out = "Failed to load config: unknown field(s): bogus"
mock_http_form = {
  token = "CSRF-OK",
  action = "save_config",
  config = '{"version":3,"bogus":true}',
}
mock_redirect = ""
ctl.action_do()
assert(mock_redirect:find("ok=0", 1, true), "expected rollback ok=0")
local rfb = assert(real_io_open(ctl.PC_CONFIG_FILE, "r")); local after_rb = rfb:read("*a"); rfb:close()
assert(after_rb:find("REAL-SECRET-123", 1, true) and not after_rb:find("bogus", 1, true), "rollback failed")

-- Test 4: Unmounted /data blocks save_config
set_mounted(false)
mock_http_form = { token = "CSRF-OK", action = "save_config", config = '{"version":3}' }
mock_redirect = ""
ctl.action_do()
assert(mock_redirect:find("ok=0", 1, true), "expected refusal when /data unmounted")

-- Test 5: Chat spool send & poll (no picoclaw agent execution in LuCI)
set_mounted(true)
exec_log = {}
mock_http_form = { token = "CSRF-OK", message = "ping router" }
mock_http_body = ""
ctl.action_chat_send()
local send_resp = jsonc_mod.parse(mock_http_body)
assert(send_resp.ok == true and send_resp.task_id, "chat_send failed: " .. mock_http_body)
for _, cmd in ipairs(exec_log) do
  assert(not cmd:find("picoclaw agent", 1, true), "LuCI invoked picoclaw agent directly!")
end
local tid = send_resp.task_id
assert(nixio_mod.fs.access(ctl.PC_STATE_DIR .. "/chat/req_" .. tid .. ".msg"), "spool req file missing")

-- Poll while queued -> running
mock_http_form = { token = "CSRF-OK", task_id = tid }
mock_http_body = ""
ctl.action_chat_poll()
assert(jsonc_mod.parse(mock_http_body).status == "running")

-- Worker finishes -> poll twice -> done & single history record
local sf = assert(real_io_open(ctl.PC_STATE_DIR .. "/chat/status_" .. tid, "w")); sf:write("done"); sf:close()
local resf = assert(real_io_open(ctl.PC_STATE_DIR .. "/chat/result_" .. tid, "w")); resf:write("\27[32mpong ok\27[0m\n"); resf:close()
mock_http_body = ""
ctl.action_chat_poll()
local pr1 = jsonc_mod.parse(mock_http_body)
assert(pr1.status == "done" and pr1.reply == "pong ok", "unexpected poll reply: " .. mock_http_body)
ctl.action_chat_poll()
local hf = assert(real_io_open(ctl.PC_STATE_DIR .. "/chat/history.json", "r")); local htxt = hf:read("*a"); hf:close()
local _, count = htxt:gsub("pong ok", "")
assert(count == 1, "assistant reply duplicated in history.json: " .. tostring(count))

-- Test 6: action_main renders safely when picoclaw uninstalled & /data unmounted
mock_installed = false
set_mounted(false)
mock_rendered = nil
mock_http_form = {}
ctl.action_main()
assert(mock_rendered and mock_rendered.name == "picoclaw/main", "action_main failed when uninstalled")
assert(not mock_rendered.ctx.config_content:find("REAL-SECRET-123", 1, true))

print("OK: Lua 5.1 unit tests passed (CSRF, disabled actions, masking/restore, unknown fields, rollback, spool chat, uninstalled render)")
LUA
  grep -q 'require("nixio.fs")' "$LUA_FILE"
  grep -q '"authorization"' "$LUA_FILE"
  ! grep -q ':writeall(' "$LUA_FILE"
  ! grep -q 'nixio\.open(tmp, flags, mode_octal' "$LUA_FILE"
fi

# Always enforce key hardening invariants directly on the committed patch (CI has no /tmp tarball)
grep -q '^+require("nixio\.fs")$' "$PATCH"
grep -q '"authorization"' "$PATCH"
! grep -q '^+.*:writeall(' "$PATCH"
! grep -q '^+.*nixio\.open(tmp, flags, mode_octal' "$PATCH"
echo "PASS: test_luci_app_picoclaw_package.sh"
