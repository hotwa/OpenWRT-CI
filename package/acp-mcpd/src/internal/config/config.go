package config

import (
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"os"
	"path/filepath"
	"strings"
)

type Config struct {
	Server     ServerConfig               `json:"server"`
	Jobs       JobsConfig                 `json:"jobs"`
	Security   SecurityConfig             `json:"security"`
	Cgroup     CgroupConfig               `json:"cgroup"`
	Audit      AuditConfig                `json:"audit"`
	Workspaces map[string]WorkspaceConfig `json:"workspaces"`
	Agents     map[string]AgentConfig     `json:"agents"`
}

type ServerConfig struct {
	Listen          string `json:"listen"`
	Path            string `json:"path"`
	TokenFile       string `json:"token_file"`
	MaxRequestBytes int64  `json:"max_request_bytes"`
}

type JobsConfig struct {
	MaxConcurrency        int `json:"max_concurrency"`
	MaxQueue              int `json:"max_queue"`
	DefaultTimeoutSeconds int `json:"default_timeout_seconds"`
	MaxTimeoutSeconds     int `json:"max_timeout_seconds"`
	CancelGraceSeconds    int `json:"cancel_grace_seconds"`
	KillGraceSeconds      int `json:"kill_grace_seconds"`
	MaxOutputBytes        int `json:"max_output_bytes"`
	HistoryLimit          int `json:"history_limit"`
	ResultTTLSeconds      int `json:"result_ttl_seconds"`
}

type SecurityConfig struct {
	PermissionPolicy   string `json:"permission_policy"`
	AllowAlways        bool   `json:"allow_always"`
	ClientFilesystem   bool   `json:"client_filesystem"`
	ClientTerminal     bool   `json:"client_terminal"`
	InjectMCPServers   bool   `json:"inject_mcp_servers"`
	InheritEnvironment bool   `json:"inherit_environment"`
	CredentialMode     string `json:"credential_mode,omitempty"`
	HindsightEnvFile   string `json:"hindsight_env_file,omitempty"`
}

type CgroupConfig struct {
	Enabled       bool   `json:"enabled"`
	Root          string `json:"root"`
	MemoryHighMiB int    `json:"memory_high_mib"`
	MemoryMaxMiB  int    `json:"memory_max_mib"`
	PidsMax       int    `json:"pids_max"`
	CPUMax        string `json:"cpu_max"`
}

type AuditConfig struct {
	Path     string `json:"path"`
	MaxBytes int64  `json:"max_bytes"`
}

type WorkspaceConfig struct {
	Root string `json:"root"`
}

type AgentConfig struct {
	Enabled bool              `json:"enabled"`
	Command string            `json:"command"`
	Args    []string          `json:"args"`
	Home    string            `json:"home"`
	Env     map[string]string `json:"env,omitempty"`
}

func Load(path string) (*Config, string, error) {
	raw, err := os.ReadFile(path)
	if err != nil {
		return nil, "", fmt.Errorf("read config: %w", err)
	}
	var cfg Config
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&cfg); err != nil {
		return nil, "", fmt.Errorf("parse config: %w", err)
	}
	if err := cfg.ApplyDefaultsAndValidate(); err != nil {
		return nil, "", err
	}
	tokBytes, err := os.ReadFile(cfg.Server.TokenFile)
	if err != nil {
		return nil, "", fmt.Errorf("read token_file: %w", err)
	}
	tok := strings.TrimSpace(string(tokBytes))
	if len(tok) < 16 {
		return nil, "", errors.New("token_file must contain at least 16 non-whitespace characters")
	}
	return &cfg, tok, nil
}

func (c *Config) ApplyDefaultsAndValidate() error {
	if c.Server.Path == "" {
		c.Server.Path = "/mcp"
	}
	if !strings.HasPrefix(c.Server.Path, "/") {
		return errors.New("server.path must start with '/'")
	}
	if c.Server.MaxRequestBytes <= 0 {
		c.Server.MaxRequestBytes = 65536
	}
	host, _, err := net.SplitHostPort(c.Server.Listen)
	if err != nil {
		return fmt.Errorf("invalid server.listen: %w", err)
	}
	if host != "127.0.0.1" && host != "::1" && host != "localhost" {
		return fmt.Errorf("refusing non-loopback server.listen host %q", host)
	}
	if c.Server.TokenFile == "" {
		return errors.New("server.token_file is required")
	}
	if c.Jobs.MaxConcurrency == 0 {
		c.Jobs.MaxConcurrency = 1
	}
	if c.Jobs.MaxConcurrency != 1 {
		return fmt.Errorf("jobs.max_concurrency must be 1 in phase 1 (got %d)", c.Jobs.MaxConcurrency)
	}
	if c.Jobs.MaxQueue != 0 {
		return fmt.Errorf("jobs.max_queue must be 0 in phase 1 (got %d)", c.Jobs.MaxQueue)
	}
	if c.Jobs.DefaultTimeoutSeconds <= 0 {
		c.Jobs.DefaultTimeoutSeconds = 180
	}
	if c.Jobs.MaxTimeoutSeconds <= 0 {
		c.Jobs.MaxTimeoutSeconds = 300
	}
	if c.Jobs.DefaultTimeoutSeconds > c.Jobs.MaxTimeoutSeconds {
		return errors.New("default_timeout_seconds cannot exceed max_timeout_seconds")
	}
	if c.Jobs.CancelGraceSeconds <= 0 {
		c.Jobs.CancelGraceSeconds = 3
	}
	if c.Jobs.KillGraceSeconds <= 0 {
		c.Jobs.KillGraceSeconds = 2
	}
	if c.Jobs.MaxOutputBytes <= 0 {
		c.Jobs.MaxOutputBytes = 262144
	}
	if c.Jobs.HistoryLimit <= 0 {
		c.Jobs.HistoryLimit = 32
	}
	if c.Jobs.ResultTTLSeconds <= 0 {
		c.Jobs.ResultTTLSeconds = 1800
	}
	if c.Security.PermissionPolicy == "" {
		c.Security.PermissionPolicy = "deny"
	}
	if c.Security.PermissionPolicy != "deny" {
		return fmt.Errorf("unsupported permission_policy %q: only 'deny' is allowed", c.Security.PermissionPolicy)
	}
	if c.Security.AllowAlways {
		return errors.New("security.allow_always must be false")
	}
	if c.Security.ClientFilesystem || c.Security.ClientTerminal {
		return errors.New("client_filesystem and client_terminal must be false")
	}
	if c.Security.InjectMCPServers || c.Security.InheritEnvironment {
		return errors.New("inject_mcp_servers and inherit_environment must be false")
	}
	if c.Security.CredentialMode == "" {
		c.Security.CredentialMode = "isolated"
	}
	if c.Security.CredentialMode != "isolated" && c.Security.CredentialMode != "shared" {
		return fmt.Errorf("unsupported security.credential_mode %q: must be 'isolated' or 'shared'", c.Security.CredentialMode)
	}
	if c.Cgroup.Root == "" {
		c.Cgroup.Root = "/sys/fs/cgroup/acp-mcpd"
	}
	if c.Cgroup.MemoryHighMiB == 0 {
		c.Cgroup.MemoryHighMiB = 512
	}
	if c.Cgroup.MemoryMaxMiB == 0 {
		c.Cgroup.MemoryMaxMiB = 768
	}
	if c.Cgroup.PidsMax == 0 {
		c.Cgroup.PidsMax = 64
	}
	if c.Audit.MaxBytes <= 0 {
		c.Audit.MaxBytes = 8 * 1024 * 1024
	}
	for name, ws := range c.Workspaces {
		if name == "" || !filepath.IsAbs(ws.Root) {
			return fmt.Errorf("workspace %q requires an absolute root", name)
		}
	}
	for name, ag := range c.Agents {
		if ag.Enabled {
			if name == "" || !filepath.IsAbs(ag.Command) {
				return fmt.Errorf("enabled agent %q requires an absolute command path", name)
			}
			if ag.Home == "" || !filepath.IsAbs(ag.Home) {
				return fmt.Errorf("enabled agent %q requires an absolute isolated home", name)
			}
		}
	}
	return nil
}
