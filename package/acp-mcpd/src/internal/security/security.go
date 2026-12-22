package security

import (
	"fmt"
	"os"
	"path/filepath"
	"sort"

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

func BuildAgentEnv(ag config.AgentConfig) ([]string, error) {
	dirs := []string{
		ag.Home,
		filepath.Join(ag.Home, "tmp"),
		filepath.Join(ag.Home, "config"),
		filepath.Join(ag.Home, "cache"),
		filepath.Join(ag.Home, "data"),
	}
	for _, d := range dirs {
		if err := os.MkdirAll(d, 0o700); err != nil {
			return nil, fmt.Errorf("prepare isolated agent dir %s: %w", d, err)
		}
	}
	envMap := map[string]string{
		"PATH":            "/data/agent-runtime/current/node/bin:/data/agent-runtime/current/bin:/usr/sbin:/usr/bin:/sbin:/bin",
		"HOME":            ag.Home,
		"TMPDIR":          filepath.Join(ag.Home, "tmp"),
		"XDG_CONFIG_HOME": filepath.Join(ag.Home, "config"),
		"XDG_CACHE_HOME":  filepath.Join(ag.Home, "cache"),
		"XDG_DATA_HOME":   filepath.Join(ag.Home, "data"),
		"LANG":            "C.UTF-8",
		"LC_ALL":          "C.UTF-8",
		"TERM":            "dumb",
		"NO_COLOR":        "1",
		"ACP_MCPD_WORKER": "1",
	}
	for k, v := range ag.Env {
		switch k {
		case "PATH", "OMP_HOME", "PI_CODING_AGENT_DIR", "OPENAI_BASE_URL", "OPENAI_API_KEY", "PI_ACP_PI_COMMAND", "OPENCODE_CONFIG", "OPENCODE_TEST_MANAGED_CONFIG_DIR":
			envMap[k] = v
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
