package main_test

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"

	"github.com/hotwa/acp-mcpd/internal/audit"
	"github.com/hotwa/acp-mcpd/internal/config"
	"github.com/hotwa/acp-mcpd/internal/jobs"
	"github.com/hotwa/acp-mcpd/internal/mcpserver"
)

func buildFake(t *testing.T) string {
	t.Helper()
	bin := filepath.Join(t.TempDir(), "fake-acp-agent")
	cmd := exec.Command("go", "build", "-o", bin, "./cmd/fake-acp-agent")
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("build fake-acp-agent: %v\n%s", err, out)
	}
	return bin
}

func rpc(t *testing.T, url, token string, id int, method string, params any) (int, map[string]any) {
	t.Helper()
	body, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      id,
		"method":  method,
		"params":  params,
	})
	req, _ := http.NewRequest("POST", url, bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json, text/event-stream")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("rpc %s: %v", method, err)
	}
	defer resp.Body.Close()
	raw, _ := io.ReadAll(resp.Body)
	var m map[string]any
	_ = json.Unmarshal(raw, &m)
	return resp.StatusCode, m
}

func callTool(t *testing.T, url, token string, id int, name string, args map[string]any) (bool, map[string]any) {
	t.Helper()
	code, resp := rpc(t, url, token, id, "tools/call", map[string]any{
		"name":      name,
		"arguments": args,
	})
	if code != 200 {
		t.Fatalf("tools/call %s http=%d resp=%v", name, code, resp)
	}
	r, _ := resp["result"].(map[string]any)
	isErr, _ := r["isError"].(bool)
	sc, _ := r["structuredContent"].(map[string]any)
	if sc == nil {
		sc = r
	}
	return isErr, sc
}

func waitJob(t *testing.T, url, token, jobID string) map[string]any {
	t.Helper()
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		_, st := callTool(t, url, token, 99, "coding_status", map[string]any{"job_id": jobID})
		s, _ := st["status"].(string)
		if s == "completed" || s == "failed" || s == "timed_out" || s == "cancelled" {
			return st
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("job %s did not finish in time", jobID)
	return nil
}

func TestSecurityAndLifecycle(t *testing.T) {
	t.Setenv("PARENT_SECRET_SHOULD_NOT_LEAK", "top-secret-value-123456")
	fakeBin := buildFake(t)
	dir := t.TempDir()
	ws := filepath.Join(dir, "ws")
	symWS := filepath.Join(dir, "sym-ws")
	home := filepath.Join(dir, "home")
	auditPath := filepath.Join(dir, "audit.jsonl")
	if err := os.MkdirAll(ws, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(ws, symWS); err != nil {
		t.Fatal(err)
	}
	tok := "test-bearer-token-abcdef123456"
	cfg := &config.Config{
		Server:   config.ServerConfig{Listen: "127.0.0.1:18791", Path: "/mcp", TokenFile: "/unused", MaxRequestBytes: 65536},
		Jobs:     config.JobsConfig{MaxConcurrency: 1, MaxQueue: 0, DefaultTimeoutSeconds: 10, MaxTimeoutSeconds: 30, CancelGraceSeconds: 1, KillGraceSeconds: 1, MaxOutputBytes: 1024, HistoryLimit: 8, ResultTTLSeconds: 60},
		Security: config.SecurityConfig{PermissionPolicy: "deny"},
		Cgroup:   config.CgroupConfig{Enabled: false},
		Audit:    config.AuditConfig{Path: auditPath, MaxBytes: 1024 * 1024},
		Workspaces: map[string]config.WorkspaceConfig{
			"ok":  {Root: ws},
			"sym": {Root: symWS},
		},
		Agents: map[string]config.AgentConfig{
			"fake": {Enabled: true, Command: fakeBin, Home: home},
		},
	}
	if err := cfg.ApplyDefaultsAndValidate(); err != nil {
		t.Fatal(err)
	}
	aud, err := audit.New(auditPath, 1024*1024, tok)
	if err != nil {
		t.Fatal(err)
	}
	mgr := jobs.NewManager(cfg, aud)
	defer mgr.Shutdown(3 * time.Second)
	ts := httptest.NewServer(mcpserver.NewHandler(cfg, mgr, aud, tok))
	defer ts.Close()
	mcpURL := ts.URL + "/mcp"

	if code, _ := rpc(t, mcpURL, "", 1, "tools/list", map[string]any{}); code != 401 {
		t.Fatalf("missing token got %d, want 401", code)
	}
	if code, _ := rpc(t, mcpURL, "wrong-token", 1, "tools/list", map[string]any{}); code != 401 {
		t.Fatalf("bad token got %d, want 401", code)
	}

	code, initResp := rpc(t, mcpURL, tok, 1, "initialize", map[string]any{
		"protocolVersion": "2025-11-25",
		"capabilities":    map[string]any{},
		"clientInfo":      map[string]any{"name": "test", "version": "1"},
	})
	if code != 200 || initResp["result"] == nil {
		t.Fatalf("init failed: %d %v", code, initResp)
	}
	if res := initResp["result"].(map[string]any); res["protocolVersion"] != "2025-11-25" {
		t.Fatalf("negotiated protocol=%v, want 2025-11-25", res["protocolVersion"])
	}

	if isErr, _ := callTool(t, mcpURL, tok, 2, "coding_submit", map[string]any{"agent": "fake", "workspace": "missing", "prompt": "hi"}); !isErr {
		t.Fatal("expected unallowlisted workspace rejection")
	}
	if isErr, _ := callTool(t, mcpURL, tok, 3, "coding_submit", map[string]any{"agent": "fake", "workspace": "sym", "prompt": "hi"}); !isErr {
		t.Fatal("expected symlink workspace rejection")
	}

	_, sub := callTool(t, mcpURL, tok, 4, "coding_submit", map[string]any{"agent": "fake", "workspace": "ok", "prompt": "perm_allow_always_only"})
	id := sub["job_id"].(string)
	waitJob(t, mcpURL, tok, id)
	_, res := callTool(t, mcpURL, tok, 5, "coding_result", map[string]any{"job_id": id})
	if res["output"] != "RESULT=cancelled" {
		t.Fatalf("allow_always-only got %v, want RESULT=cancelled", res["output"])
	}

	_, sub = callTool(t, mcpURL, tok, 6, "coding_submit", map[string]any{"agent": "fake", "workspace": "ok", "prompt": "perm_allow_first"})
	id = sub["job_id"].(string)
	waitJob(t, mcpURL, tok, id)
	_, res = callTool(t, mcpURL, tok, 7, "coding_result", map[string]any{"job_id": id})
	if res["output"] != "RESULT=selected:opt_reject" {
		t.Fatalf("allow_always-first got %v, want RESULT=selected:opt_reject", res["output"])
	}

	_, sub = callTool(t, mcpURL, tok, 8, "coding_submit", map[string]any{"agent": "fake", "workspace": "ok", "prompt": "env_check"})
	id = sub["job_id"].(string)
	waitJob(t, mcpURL, tok, id)
	_, res = callTool(t, mcpURL, tok, 9, "coding_result", map[string]any{"job_id": id})
	if res["output"] != "PARENT_SECRET=false WORKER=1" {
		t.Fatalf("env_check got %v", res["output"])
	}

	_, sub = callTool(t, mcpURL, tok, 10, "coding_submit", map[string]any{"agent": "fake", "workspace": "ok", "prompt": "flood:4096"})
	id = sub["job_id"].(string)
	_, res = callTool(t, mcpURL, tok, 11, "coding_result", map[string]any{"job_id": id})
	if res["truncated"] != true || int(res["output_bytes"].(float64)) != 1024 {
		t.Fatalf("flood cap failed: %v", res)
	}

	pidFile := filepath.Join(dir, "grand.pid")
	_, sub = callTool(t, mcpURL, tok, 12, "coding_submit", map[string]any{"agent": "fake", "workspace": "ok", "prompt": "spawn_grandchild:" + pidFile})
	id = sub["job_id"].(string)
	for _, invalid := range []int{-1, 16} {
		if bad, _ := callTool(t, mcpURL, tok, 70, "coding_result", map[string]any{"job_id": id, "wait_seconds": invalid}); !bad {
			t.Fatal("out of range wait accepted")
		}
	}
	before := time.Now()
	isErr, pending := callTool(t, mcpURL, tok, 71, "coding_result", map[string]any{"job_id": id, "wait_seconds": 0})
	if isErr || pending["job_id"] != id || time.Since(before) >= time.Second {
		t.Fatalf("immediate result failed: %v", pending)
	}
	before = time.Now()
	isErr, pending = callTool(t, mcpURL, tok, 72, "coding_result", map[string]any{"job_id": id, "wait_seconds": 1})
	if isErr || pending["status"] != "running" || time.Since(before) < 900*time.Millisecond {
		t.Fatalf("bounded wait failed: %v", pending)
	}
	if isErr, _ := callTool(t, mcpURL, tok, 13, "coding_submit", map[string]any{"agent": "fake", "workspace": "ok", "prompt": "hi"}); !isErr {
		t.Fatal("expected busy error while job active")
	}
	_, _ = callTool(t, mcpURL, tok, 14, "coding_cancel", map[string]any{"job_id": id})
	waitJob(t, mcpURL, tok, id)
	if raw, err := os.ReadFile(pidFile); err == nil {
		if gpid, err := strconv.Atoi(strings.TrimSpace(string(raw))); err == nil && gpid > 0 {
			time.Sleep(150 * time.Millisecond)
			if err := syscall.Kill(gpid, 0); err == nil {
				t.Fatalf("grandchild pid %d still alive after cancel", gpid)
			}
		}
	}

	auditRaw, _ := os.ReadFile(auditPath)
	if bytes.Contains(auditRaw, []byte(tok)) {
		t.Fatal("bearer token leaked into audit log")
	}

	bad := *cfg
	bad.Server.Listen = "0.0.0.0:18791"
	if err := bad.ApplyDefaultsAndValidate(); err == nil {
		t.Fatal("expected non-loopback listen rejection")
	}
	bad = *cfg
	bad.Security.AllowAlways = true
	if err := bad.ApplyDefaultsAndValidate(); err == nil {
		t.Fatal("expected allow_always rejection")
	}
}

func TestAllowOnceAndMCPInjection(t *testing.T) {
	fakeBin := buildFake(t)
	dir := t.TempDir()
	ws := filepath.Join(dir, "ws")
	if err := os.MkdirAll(ws, 0o700); err != nil {
		t.Fatal(err)
	}
	mcpTok := "owrt-mcp-secret-token-xyz-7890"
	mcpTokFile := filepath.Join(dir, "owrt.token")
	if err := os.WriteFile(mcpTokFile, []byte(mcpTok), 0o600); err != nil {
		t.Fatal(err)
	}
	auditPath := filepath.Join(dir, "audit.jsonl")
	tok := "test-bearer-token-option-a-123456"
	cfg := &config.Config{
		Server: config.ServerConfig{Listen: "127.0.0.1:18791", Path: "/mcp", TokenFile: "/unused", MaxRequestBytes: 65536},
		Jobs:   config.JobsConfig{MaxConcurrency: 1, MaxQueue: 0, DefaultTimeoutSeconds: 10, MaxTimeoutSeconds: 30, CancelGraceSeconds: 1, KillGraceSeconds: 1, MaxOutputBytes: 4096, HistoryLimit: 16, ResultTTLSeconds: 60},
		Security: config.SecurityConfig{
			PermissionPolicy: "deny",
			InjectMCPServers: true,
		},
		Cgroup:     config.CgroupConfig{Enabled: false},
		Audit:      config.AuditConfig{Path: auditPath, MaxBytes: 1024 * 1024},
		Workspaces: map[string]config.WorkspaceConfig{"ok": {Root: ws}},
		MCPServers: map[string]config.MCPServerConfig{
			"openwrt-mcp": {Type: "http", URL: "http://127.0.0.1:8730/mcp", BearerTokenFile: mcpTokFile},
			"local-tool":  {Type: "stdio", Command: "/bin/true"},
		},
		Agents: map[string]config.AgentConfig{
			"omp": {
				Enabled:          true,
				Command:          fakeBin,
				Home:             filepath.Join(dir, "omp-home"),
				PermissionPolicy: "allow_once",
				MCPServers:       []string{"*"},
			},
			"deny_agent": {
				Enabled: true,
				Command: fakeBin,
				Home:    filepath.Join(dir, "deny-home"),
			},
		},
	}
	if err := cfg.ApplyDefaultsAndValidate(); err != nil {
		t.Fatal(err)
	}
	aud, err := audit.New(auditPath, 1024*1024, tok)
	if err != nil {
		t.Fatal(err)
	}
	mgr := jobs.NewManager(cfg, aud)
	defer mgr.Shutdown(3 * time.Second)
	ts := httptest.NewServer(mcpserver.NewHandler(cfg, mgr, aud, tok))
	defer ts.Close()
	mcpURL := ts.URL + "/mcp"

	runPrompt := func(agent, prompt string) map[string]any {
		t.Helper()
		isErr, sub := callTool(t, mcpURL, tok, 10, "coding_submit", map[string]any{
			"agent":     agent,
			"workspace": "ok",
			"prompt":    prompt,
		})
		if isErr {
			t.Fatalf("submit %s/%s failed: %v", agent, prompt, sub)
		}
		jid := sub["job_id"].(string)
		waitJob(t, mcpURL, tok, jid)
		isErr, res := callTool(t, mcpURL, tok, 11, "coding_result", map[string]any{"job_id": jid, "wait_seconds": 0})
		if isErr {
			t.Fatalf("result %s/%s failed: %v", agent, prompt, res)
		}
		return res
	}

	// omp gets allow_once (never allow_always) and all configured MCP servers
	r1 := runPrompt("omp", "perm_allow_first")
	if r1["output"] != "RESULT=selected:opt_once" {
		t.Fatalf("omp perm_allow_first got %v", r1["output"])
	}
	if int(r1["permission_allows"].(float64)) != 1 || int(r1["permission_denials"].(float64)) != 0 {
		t.Fatalf("unexpected omp perm counts: allows=%v denials=%v", r1["permission_allows"], r1["permission_denials"])
	}

	r2 := runPrompt("omp", "perm_allow_always_only")
	if r2["output"] != "RESULT=cancelled" {
		t.Fatalf("omp perm_allow_always_only got %v, want cancelled", r2["output"])
	}

	r3 := runPrompt("omp", "mcp_check")
	if got, _ := r3["output"].(string); got != "MCP=stdio:local-tool,http:openwrt-mcp" {
		t.Fatalf("omp mcp_check got %q", got)
	}

	// deny_agent stays deny-by-default with zero injected MCP servers
	r4 := runPrompt("deny_agent", "perm_allow_first")
	if r4["output"] != "RESULT=selected:opt_reject" {
		t.Fatalf("deny_agent perm_allow_first got %v", r4["output"])
	}
	r5 := runPrompt("deny_agent", "mcp_check")
	if r5["output"] != "MCP=" {
		t.Fatalf("deny_agent mcp_check got %v, want empty", r5["output"])
	}

	// Audit must log events without leaking either bearer token
	audRaw, err := os.ReadFile(auditPath)
	if err != nil {
		t.Fatal(err)
	}
	audStr := string(audRaw)
	if !strings.Contains(audStr, "mcp_servers_injected") || !strings.Contains(audStr, "permission_allowed") {
		t.Fatalf("audit missing expected Option A events:\n%s", audStr)
	}
	if strings.Contains(audStr, mcpTok) || strings.Contains(audStr, tok) {
		t.Fatal("audit leaked bearer token!")
	}
}
