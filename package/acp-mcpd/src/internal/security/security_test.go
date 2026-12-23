package security

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	acp "github.com/coder/acp-go-sdk"
	"github.com/hotwa/acp-mcpd/internal/config"
)

func envToMap(env []string) map[string]string {
	m := make(map[string]string, len(env))
	for _, kv := range env {
		if k, v, ok := strings.Cut(kv, "="); ok {
			m[k] = v
		}
	}
	return m
}

func TestBuildAgentEnvCredentialModesAndHindsight(t *testing.T) {
	home := filepath.Join(t.TempDir(), "ag")
	hsFile := filepath.Join(t.TempDir(), "hindsight.env")
	if err := os.WriteFile(hsFile, []byte("# comment\nHINDSIGHT_BASE_URL=http://127.0.0.1:9999\nHINDSIGHT_API_TOKEN=\"tok-123\"\nEVIL_VAR=nope\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	ag := config.AgentConfig{
		Home: home,
		Env: map[string]string{
			"COMMANDCODE_API_KEY": "cc-secret",
			"PARENT_SECRET":       "should-never-pass",
			"OPENCODE_CONFIG":     filepath.Join(home, "config/opencode/opencode.json"),
		},
	}

	isoEnv, err := BuildAgentEnv(ag, config.SecurityConfig{CredentialMode: "isolated", HindsightEnvFile: hsFile})
	if err != nil {
		t.Fatal(err)
	}
	iso := envToMap(isoEnv)
	if iso["ACP_MCPD_CREDENTIAL_MODE"] != "isolated" {
		t.Fatalf("unexpected mode: %v", iso["ACP_MCPD_CREDENTIAL_MODE"])
	}
	if iso["XDG_STATE_HOME"] != filepath.Join(home, "state") {
		t.Fatalf("missing XDG_STATE_HOME: %v", iso["XDG_STATE_HOME"])
	}
	if _, ok := iso["COMMANDCODE_API_KEY"]; ok {
		t.Fatal("isolated mode leaked COMMANDCODE_API_KEY")
	}
	if _, ok := iso["HINDSIGHT_API_TOKEN"]; ok {
		t.Fatal("isolated mode leaked HINDSIGHT_API_TOKEN")
	}
	if _, ok := iso["PARENT_SECRET"]; ok {
		t.Fatal("isolated mode leaked PARENT_SECRET")
	}

	shEnv, err := BuildAgentEnv(ag, config.SecurityConfig{CredentialMode: "shared", HindsightEnvFile: hsFile})
	if err != nil {
		t.Fatal(err)
	}
	sh := envToMap(shEnv)
	if sh["COMMANDCODE_API_KEY"] != "cc-secret" || sh["HINDSIGHT_BASE_URL"] != "http://127.0.0.1:9999" || sh["HINDSIGHT_API_TOKEN"] != "tok-123" {
		t.Fatalf("shared mode missing expected allowlisted keys: %v", sh)
	}
	if _, ok := sh["EVIL_VAR"]; ok {
		t.Fatal("shared mode leaked EVIL_VAR")
	}
	if _, ok := sh["PARENT_SECRET"]; ok {
		t.Fatal("shared mode leaked PARENT_SECRET")
	}

	sym := filepath.Join(t.TempDir(), "hs.symlink")
	if err := os.Symlink(hsFile, sym); err != nil {
		t.Fatal(err)
	}
	if _, err := BuildAgentEnv(ag, config.SecurityConfig{CredentialMode: "shared", HindsightEnvFile: sym}); err == nil {
		t.Fatal("expected symlink hindsight env rejection")
	}
}

func TestAllowOncePermissionAndPolicy(t *testing.T) {
	if got := EffectivePermissionPolicy(config.SecurityConfig{}, config.AgentConfig{}); got != "deny" {
		t.Fatalf("default policy=%q, want deny", got)
	}
	if got := EffectivePermissionPolicy(config.SecurityConfig{PermissionPolicy: "deny"}, config.AgentConfig{PermissionPolicy: "allow_once"}); got != "allow_once" {
		t.Fatalf("override policy=%q, want allow_once", got)
	}

	opts := []acp.PermissionOption{
		{OptionId: "opt_always", Kind: acp.PermissionOptionKindAllowAlways},
		{OptionId: "opt_once", Kind: acp.PermissionOptionKindAllowOnce},
		{OptionId: "opt_reject", Kind: acp.PermissionOptionKindRejectOnce},
	}
	resp, decision := AllowOncePermission(opts)
	if decision != "allow_once" || resp.Outcome.Selected == nil || resp.Outcome.Selected.OptionId != "opt_once" {
		t.Fatalf("expected allow_once/opt_once, got %s %+v", decision, resp.Outcome)
	}

	// Never pick allow_always
	onlyAlways := []acp.PermissionOption{
		{OptionId: "opt_always", Kind: acp.PermissionOptionKindAllowAlways},
	}
	resp, decision = AllowOncePermission(onlyAlways)
	if decision != "cancelled" || resp.Outcome.Cancelled == nil {
		t.Fatalf("expected cancelled for allow_always-only, got %s %+v", decision, resp.Outcome)
	}
}

func TestResolveMCPServers(t *testing.T) {
	dir := t.TempDir()
	tokFile := filepath.Join(dir, "owrt.token")
	if err := os.WriteFile(tokFile, []byte("secret-owrt-token-999\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	all := map[string]config.MCPServerConfig{
		"openwrt-mcp": {Type: "http", URL: "http://127.0.0.1:8730/mcp", BearerTokenFile: tokFile},
		"local-tool":  {Type: "stdio", Command: "/bin/true", Args: []string{"-v"}},
	}
	secOn := config.SecurityConfig{InjectMCPServers: true}
	secOff := config.SecurityConfig{InjectMCPServers: false}

	// Disabled globally -> empty
	srvs, inj, _, _, err := ResolveMCPServers(secOff, all, config.AgentConfig{MCPServers: []string{"*"}}, acp.McpCapabilities{Http: true})
	if err != nil || len(srvs) != 0 || len(inj) != 0 {
		t.Fatalf("expected empty when disabled: srvs=%d inj=%v err=%v", len(srvs), inj, err)
	}

	// Wildcard with HTTP cap -> both injected + token returned for scrubbing
	srvs, inj, skipped, secrets, err := ResolveMCPServers(secOn, all, config.AgentConfig{MCPServers: []string{"*"}}, acp.McpCapabilities{Http: true})
	if err != nil {
		t.Fatalf("unexpected err: %v", err)
	}
	if len(srvs) != 2 || len(skipped) != 0 || len(secrets) != 1 || secrets[0] != "secret-owrt-token-999" {
		t.Fatalf("unexpected resolve result: srvs=%d inj=%v skipped=%v secrets=%d", len(srvs), inj, skipped, len(secrets))
	}
	if srvs[1].Http == nil || len(srvs[1].Http.Headers) != 1 || srvs[1].Http.Headers[0].Name != "Authorization" {
		t.Fatalf("expected Authorization header on openwrt-mcp, got %+v", srvs[1].Http)
	}

	// Wildcard without HTTP cap -> skips http, injects stdio
	srvs, inj, skipped, _, err = ResolveMCPServers(secOn, all, config.AgentConfig{MCPServers: []string{"*"}}, acp.McpCapabilities{Http: false})
	if err != nil || len(srvs) != 1 || len(inj) != 1 || inj[0] != "local-tool" || len(skipped) != 1 {
		t.Fatalf("unexpected skip result: srvs=%d inj=%v skipped=%v err=%v", len(srvs), inj, skipped, err)
	}

	// Explicit without HTTP cap -> error
	if _, _, _, _, err := ResolveMCPServers(secOn, all, config.AgentConfig{MCPServers: []string{"openwrt-mcp"}}, acp.McpCapabilities{Http: false}); err == nil {
		t.Fatal("expected error when explicit http server lacks capability")
	}

	// Symlink token file rejected
	sym := filepath.Join(dir, "sym.token")
	if err := os.Symlink(tokFile, sym); err != nil {
		t.Fatal(err)
	}
	badAll := map[string]config.MCPServerConfig{
		"openwrt-mcp": {Type: "http", URL: "http://127.0.0.1:8730/mcp", BearerTokenFile: sym},
	}
	if _, _, _, _, err := ResolveMCPServers(secOn, badAll, config.AgentConfig{MCPServers: []string{"openwrt-mcp"}}, acp.McpCapabilities{Http: true}); err == nil {
		t.Fatal("expected symlink bearer_token_file rejection")
	}
}
