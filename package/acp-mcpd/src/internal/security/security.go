package security

import (
	"bufio"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	acp "github.com/coder/acp-go-sdk"
	"github.com/hotwa/acp-mcpd/internal/config"
)

func ResolveWorkspace(cfg *config.Config, name string) (string, error) {
	ws, ok := cfg.Workspaces[name]
	if !ok {
		return "", fmt.Errorf("workspace %q is not allowlisted", name)
	}
	fi, err := os.Lstat(ws.Root)
	if err != nil {
		return "", fmt.Errorf("workspace %q unavailable: %w", name, err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("workspace %q root must not be a symlink", name)
	}
	if !fi.IsDir() {
		return "", fmt.Errorf("workspace %q root is not a directory", name)
	}
	real, err := filepath.EvalSymlinks(ws.Root)
	if err != nil {
		return "", fmt.Errorf("workspace %q realpath failed: %w", name, err)
	}
	cleanCfg := filepath.Clean(ws.Root)
	if real != cleanCfg {
		return "", fmt.Errorf("workspace %q path traverses symlink (%s != %s)", name, real, cleanCfg)
	}
	return real, nil
}

func ResolveAgent(cfg *config.Config, name string) (config.AgentConfig, error) {
	ag, ok := cfg.Agents[name]
	if !ok || !ag.Enabled {
		return config.AgentConfig{}, fmt.Errorf("agent %q is not enabled", name)
	}
	fi, err := os.Stat(ag.Command)
	if err != nil || fi.IsDir() || fi.Mode()&0o111 == 0 {
		return config.AgentConfig{}, fmt.Errorf("agent %q binary unavailable: %s", name, ag.Command)
	}
	return ag, nil
}

func loadHindsightEnvFile(path string, envMap map[string]string) error {
	if path == "" {
		return nil
	}
	fi, err := os.Lstat(path)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return fmt.Errorf("stat hindsight_env_file: %w", err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return fmt.Errorf("refusing symlinked hindsight_env_file: %s", path)
	}
	if !fi.Mode().IsRegular() {
		return fmt.Errorf("hindsight_env_file is not a regular file: %s", path)
	}
	f, err := os.Open(path)
	if err != nil {
		return fmt.Errorf("open hindsight_env_file: %w", err)
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	for sc.Scan() {
		line := strings.TrimSpace(strings.TrimSuffix(sc.Text(), "\r"))
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		k, v, ok := strings.Cut(line, "=")
		if !ok {
			continue
		}
		k = strings.TrimSpace(k)
		v = strings.TrimSpace(v)
		if len(v) >= 2 && ((v[0] == '"' && v[len(v)-1] == '"') || (v[0] == '\'' && v[len(v)-1] == '\'')) {
			v = v[1 : len(v)-1]
		}
		switch k {
		case "HINDSIGHT_BASE_URL", "HINDSIGHT_API_TOKEN", "HINDSIGHT_BANK_ID", "HINDSIGHT_MODE", "HINDSIGHT_TIMEOUT":
			if envMap[k] == "" {
				envMap[k] = v
			}
		}
	}
	return sc.Err()
}

func BuildAgentEnv(ag config.AgentConfig, sec ...config.SecurityConfig) ([]string, error) {
	var secCfg config.SecurityConfig
	if len(sec) > 0 {
		secCfg = sec[0]
	}
	credMode := secCfg.CredentialMode
	if credMode == "" {
		credMode = "isolated"
	}
	dirs := []string{
		ag.Home,
		filepath.Join(ag.Home, "tmp"),
		filepath.Join(ag.Home, "config"),
		filepath.Join(ag.Home, "cache"),
		filepath.Join(ag.Home, "data"),
		filepath.Join(ag.Home, "state"),
	}
	for _, d := range dirs {
		if err := os.MkdirAll(d, 0o700); err != nil {
			return nil, fmt.Errorf("prepare agent dir %s: %w", d, err)
		}
	}
	envMap := map[string]string{
		"PATH":                     "/data/agent-runtime/current/node/bin:/data/agent-runtime/current/bin:/usr/sbin:/usr/bin:/sbin:/bin",
		"HOME":                     ag.Home,
		"TMPDIR":                   filepath.Join(ag.Home, "tmp"),
		"XDG_CONFIG_HOME":          filepath.Join(ag.Home, "config"),
		"XDG_CACHE_HOME":           filepath.Join(ag.Home, "cache"),
		"XDG_DATA_HOME":            filepath.Join(ag.Home, "data"),
		"XDG_STATE_HOME":           filepath.Join(ag.Home, "state"),
		"LANG":                     "C.UTF-8",
		"LC_ALL":                   "C.UTF-8",
		"TERM":                     "dumb",
		"NO_COLOR":                 "1",
		"ACP_MCPD_WORKER":          "1",
		"ACP_MCPD_CREDENTIAL_MODE": credMode,
	}
	for k, v := range ag.Env {
		switch k {
		case "PATH", "OMP_HOME", "PI_CODING_AGENT_DIR", "OPENAI_BASE_URL", "OPENAI_API_KEY", "PI_ACP_PI_COMMAND", "OPENCODE_CONFIG", "OPENCODE_TEST_MANAGED_CONFIG_DIR":
			envMap[k] = v
		case "COMMANDCODE_API_KEY", "HINDSIGHT_BASE_URL", "HINDSIGHT_API_TOKEN", "HINDSIGHT_BANK_ID", "HINDSIGHT_MODE", "HINDSIGHT_TIMEOUT":
			if credMode == "shared" {
				envMap[k] = v
			}
		}
	}
	if credMode == "shared" {
		if err := loadHindsightEnvFile(secCfg.HindsightEnvFile, envMap); err != nil {
			return nil, err
		}
	}
	keys := make([]string, 0, len(envMap))
	for k := range envMap {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make([]string, 0, len(keys))
	for _, k := range keys {
		out = append(out, k+"="+envMap[k])
	}
	return out, nil
}

func DenyPermission(options []acp.PermissionOption) (acp.RequestPermissionResponse, string) {
	for _, opt := range options {
		if opt.Kind == acp.PermissionOptionKindRejectOnce {
			return acp.RequestPermissionResponse{
				Outcome: acp.NewRequestPermissionOutcomeSelected(opt.OptionId),
			}, "reject_once"
		}
	}
	return acp.RequestPermissionResponse{
		Outcome: acp.NewRequestPermissionOutcomeCancelled(),
	}, "cancelled"
}

func EffectivePermissionPolicy(sec config.SecurityConfig, ag config.AgentConfig) string {
	if ag.PermissionPolicy != "" {
		return ag.PermissionPolicy
	}
	if sec.PermissionPolicy != "" {
		return sec.PermissionPolicy
	}
	return "deny"
}

// AllowOncePermission selects only PermissionOptionKindAllowOnce; it never selects allow_always.
// If no allow_once option is offered, it falls back to DenyPermission.
func AllowOncePermission(options []acp.PermissionOption) (acp.RequestPermissionResponse, string) {
	for _, opt := range options {
		if opt.Kind == acp.PermissionOptionKindAllowOnce {
			return acp.RequestPermissionResponse{
				Outcome: acp.NewRequestPermissionOutcomeSelected(opt.OptionId),
			}, "allow_once"
		}
	}
	return DenyPermission(options)
}

func readBearerTokenFile(path string) (string, error) {
	fi, err := os.Lstat(path)
	if err != nil {
		return "", fmt.Errorf("stat bearer_token_file: %w", err)
	}
	if fi.Mode()&os.ModeSymlink != 0 {
		return "", fmt.Errorf("refusing symlinked bearer_token_file: %s", path)
	}
	if !fi.Mode().IsRegular() {
		return "", fmt.Errorf("bearer_token_file is not a regular file: %s", path)
	}
	b, err := os.ReadFile(path)
	if err != nil {
		return "", fmt.Errorf("read bearer_token_file: %w", err)
	}
	tok := strings.TrimSpace(string(b))
	if tok == "" {
		return "", fmt.Errorf("bearer_token_file is empty: %s", path)
	}
	return tok, nil
}

// ResolveMCPServers builds ACP session/new McpServer entries for an agent based on explicit config
// and negotiated agent MCP capabilities. Returned secrets must be registered with audit scrubbing.
func ResolveMCPServers(
	sec config.SecurityConfig,
	all map[string]config.MCPServerConfig,
	ag config.AgentConfig,
	caps acp.McpCapabilities,
) (servers []acp.McpServer, injected []string, skipped []string, secrets []string, err error) {
	servers = []acp.McpServer{}
	if !sec.InjectMCPServers || len(ag.MCPServers) == 0 || len(all) == 0 {
		return servers, nil, nil, nil, nil
	}
	wildcard := false
	var names []string
	seen := make(map[string]bool)
	for _, n := range ag.MCPServers {
		if n == "*" {
			wildcard = true
			break
		}
		if !seen[n] {
			seen[n] = true
			names = append(names, n)
		}
	}
	if wildcard {
		names = make([]string, 0, len(all))
		for n := range all {
			names = append(names, n)
		}
		sort.Strings(names)
	}
	for _, name := range names {
		ms, ok := all[name]
		if !ok {
			return nil, nil, nil, nil, fmt.Errorf("unknown mcp_servers entry %q", name)
		}
		switch ms.Type {
		case "http":
			if !caps.Http {
				if wildcard {
					skipped = append(skipped, name+":http_unsupported")
					continue
				}
				return nil, nil, nil, nil, fmt.Errorf("agent does not advertise mcpCapabilities.http required by %q", name)
			}
			hdrs, tok, herr := buildMCPHeaders(ms)
			if herr != nil {
				return nil, nil, nil, nil, fmt.Errorf("mcp_servers.%s: %w", name, herr)
			}
			if tok != "" {
				secrets = append(secrets, tok)
			}
			servers = append(servers, acp.McpServer{
				Http: &acp.McpServerHttpInline{
					Type:    "http",
					Name:    name,
					Url:     ms.URL,
					Headers: hdrs,
				},
			})
			injected = append(injected, name)
		case "sse":
			if !caps.Sse {
				if wildcard {
					skipped = append(skipped, name+":sse_unsupported")
					continue
				}
				return nil, nil, nil, nil, fmt.Errorf("agent does not advertise mcpCapabilities.sse required by %q", name)
			}
			hdrs, tok, herr := buildMCPHeaders(ms)
			if herr != nil {
				return nil, nil, nil, nil, fmt.Errorf("mcp_servers.%s: %w", name, herr)
			}
			if tok != "" {
				secrets = append(secrets, tok)
			}
			servers = append(servers, acp.McpServer{
				Sse: &acp.McpServerSseInline{
					Type:    "sse",
					Name:    name,
					Url:     ms.URL,
					Headers: hdrs,
				},
			})
			injected = append(injected, name)
		case "stdio":
			args := ms.Args
			if args == nil {
				args = []string{}
			}
			envs := make([]acp.EnvVariable, 0, len(ms.Env))
			ekeys := make([]string, 0, len(ms.Env))
			for k := range ms.Env {
				ekeys = append(ekeys, k)
			}
			sort.Strings(ekeys)
			for _, k := range ekeys {
				envs = append(envs, acp.EnvVariable{Name: k, Value: ms.Env[k]})
			}
			servers = append(servers, acp.McpServer{
				Stdio: &acp.McpServerStdio{
					Name:    name,
					Command: ms.Command,
					Args:    args,
					Env:     envs,
				},
			})
			injected = append(injected, name)
		default:
			return nil, nil, nil, nil, fmt.Errorf("mcp_servers.%s unsupported type %q", name, ms.Type)
		}
	}
	return servers, injected, skipped, secrets, nil
}

func buildMCPHeaders(ms config.MCPServerConfig) ([]acp.HttpHeader, string, error) {
	hmap := make(map[string]string, len(ms.Headers)+1)
	for k, v := range ms.Headers {
		hmap[k] = v
	}
	var tok string
	if ms.BearerTokenFile != "" {
		var err error
		tok, err = readBearerTokenFile(ms.BearerTokenFile)
		if err != nil {
			return nil, "", err
		}
		hmap["Authorization"] = "Bearer " + tok
	}
	keys := make([]string, 0, len(hmap))
	for k := range hmap {
		keys = append(keys, k)
	}
	sort.Strings(keys)
	out := make([]acp.HttpHeader, 0, len(keys))
	for _, k := range keys {
		out = append(out, acp.HttpHeader{Name: k, Value: hmap[k]})
	}
	return out, tok, nil
}
