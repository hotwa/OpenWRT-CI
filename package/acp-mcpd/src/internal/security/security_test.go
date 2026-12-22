package security

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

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
