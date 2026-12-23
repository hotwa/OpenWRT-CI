package config

import (
	"testing"
)

func baseValidConfig() *Config {
	return &Config{
		Server:   ServerConfig{Listen: "127.0.0.1:18791", Path: "/mcp", TokenFile: "/unused"},
		Jobs:     JobsConfig{MaxConcurrency: 1, MaxQueue: 0},
		Security: SecurityConfig{},
		Workspaces: map[string]WorkspaceConfig{
			"sandbox": {Root: "/tmp"},
		},
		Agents: map[string]AgentConfig{
			"omp": {Enabled: true, Command: "/usr/bin/omp", Home: "/tmp/omp"},
		},
	}
}

func TestValidateOptionAAndFailClosed(t *testing.T) {
	cfg := baseValidConfig()
	cfg.Security.InjectMCPServers = true
	cfg.MCPServers = map[string]MCPServerConfig{
		"openwrt-mcp": {Type: "http", URL: "http://127.0.0.1:8730/mcp", BearerTokenFile: "/data/agents/openwrt-mcp/credentials/token"},
		"local-stdio": {Type: "stdio", Command: "/usr/bin/true"},
	}
	cfg.Agents["omp"] = AgentConfig{
		Enabled:          true,
		Command:          "/usr/bin/omp",
		Home:             "/tmp/omp",
		PermissionPolicy: "allow_once",
		MCPServers:       []string{"*"},
	}
	if err := cfg.ApplyDefaultsAndValidate(); err != nil {
		t.Fatalf("valid Option A config rejected: %v", err)
	}

	// Self-injection must be refused even via localhost alias and trailing slash
	for _, badURL := range []string{"http://127.0.0.1:18791/mcp", "http://localhost:18791/mcp/"} {
		bad := baseValidConfig()
		bad.Security.InjectMCPServers = true
		bad.MCPServers = map[string]MCPServerConfig{
			"self": {Type: "http", URL: badURL},
		}
		if err := bad.ApplyDefaultsAndValidate(); err == nil {
			t.Fatalf("expected self-injection rejection for %s", badURL)
		}
	}

	// allow_always stays forbidden
	bad := baseValidConfig()
	bad.Security.AllowAlways = true
	if err := bad.ApplyDefaultsAndValidate(); err == nil {
		t.Fatal("expected allow_always rejection")
	}

	// agent mcp_servers requires security.inject_mcp_servers=true
	bad = baseValidConfig()
	bad.MCPServers = map[string]MCPServerConfig{
		"openwrt-mcp": {Type: "http", URL: "http://127.0.0.1:8730/mcp"},
	}
	bad.Agents["omp"] = AgentConfig{Enabled: true, Command: "/usr/bin/omp", Home: "/tmp/omp", MCPServers: []string{"openwrt-mcp"}}
	if err := bad.ApplyDefaultsAndValidate(); err == nil {
		t.Fatal("expected error when inject_mcp_servers=false")
	}

	// unknown mcp_servers entry
	bad = baseValidConfig()
	bad.Security.InjectMCPServers = true
	bad.Agents["omp"] = AgentConfig{Enabled: true, Command: "/usr/bin/omp", Home: "/tmp/omp", MCPServers: []string{"missing"}}
	if err := bad.ApplyDefaultsAndValidate(); err == nil {
		t.Fatal("expected error for unknown mcp_servers entry")
	}

	// invalid per-agent permission_policy
	bad = baseValidConfig()
	bad.Agents["omp"] = AgentConfig{Enabled: true, Command: "/usr/bin/omp", Home: "/tmp/omp", PermissionPolicy: "allow_always"}
	if err := bad.ApplyDefaultsAndValidate(); err == nil {
		t.Fatal("expected error for invalid agent permission_policy")
	}
}
