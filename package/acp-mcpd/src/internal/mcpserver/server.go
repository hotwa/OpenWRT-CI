package mcpserver

import (
	"context"
	"crypto/subtle"
	"fmt"
	"net/http"
	"os"
	"sort"
	"strings"
	"time"

	"github.com/hotwa/acp-mcpd/internal/audit"
	"github.com/hotwa/acp-mcpd/internal/config"
	"github.com/hotwa/acp-mcpd/internal/jobs"
	"github.com/modelcontextprotocol/go-sdk/mcp"
)

type AgentInfo struct {
	Name      string `json:"name"`
	Enabled   bool   `json:"enabled"`
	Available bool   `json:"available"`
	Command   string `json:"command"`
}

type SubmitInput struct {
	Agent          string `json:"agent" jsonschema:"Allowlisted ACP agent name"`
	Workspace      string `json:"workspace" jsonschema:"Allowlisted workspace alias (not a path)"`
	Prompt         string `json:"prompt,omitempty" jsonschema:"Task prompt text"`
	TimeoutSeconds int    `json:"timeout_seconds,omitempty" jsonschema:"Optional timeout (seconds)"`
	HandshakeOnly  bool   `json:"handshake_only,omitempty" jsonschema:"Run initialize + session/new only without prompt"`
}

type JobIDInput struct {
	JobID string `json:"job_id" jsonschema:"Job identifier returned by coding_submit"`
}

type ResultInput struct {
	JobID       string `json:"job_id" jsonschema:"Job identifier returned by coding_submit"`
	WaitSeconds *int   `json:"wait_seconds,omitempty" jsonschema:"Wait up to 15 seconds; default 12; 0 is immediate"`
}

type ResultOutput struct {
	JobID            string   `json:"job_id"`
	Status           string   `json:"status"`
	StopReason       string   `json:"stop_reason,omitempty"`
	Output           string   `json:"output"`
	OutputBytes      int      `json:"output_bytes"`
	Truncated        bool     `json:"truncated"`
	PermissionHits   int      `json:"permission_denials"`
	PermissionAllows int      `json:"permission_allows,omitempty"`
	MCPInjected      []string `json:"mcp_servers_injected,omitempty"`
	CgroupUsed       bool     `json:"cgroup_used"`
	CgroupKillUsed   bool     `json:"cgroup_kill_used"`
	MemoryPeak       int64    `json:"memory_peak_bytes"`
	ProtocolVer      int      `json:"acp_protocol_version,omitempty"`
	AgentVersion     string   `json:"agent_info,omitempty"`
	StderrTail       string   `json:"stderr_tail,omitempty"`
	ElapsedSeconds   float64  `json:"elapsed_seconds"`
	Error            string   `json:"error,omitempty"`
}

type EmptyInput struct{}

func NewHandler(cfg *config.Config, mgr *jobs.Manager, aud *audit.Logger, bearerToken string) http.Handler {
	srv := mcp.NewServer(
		&mcp.Implementation{Name: "acp-mcpd", Version: "0.1.2"},
		&mcp.ServerOptions{
			SupportedProtocolVersions: []string{"2025-11-25"},
		},
	)

	mcp.AddTool(srv, &mcp.Tool{
		Name:        "coding_agents",
		Description: "List allowlisted ACP coding agents and availability.",
	}, func(_ context.Context, _ *mcp.CallToolRequest, _ EmptyInput) (*mcp.CallToolResult, map[string]any, error) {
		names := make([]string, 0, len(cfg.Agents))
		for n := range cfg.Agents {
			names = append(names, n)
		}
		sort.Strings(names)
		out := make([]AgentInfo, 0, len(names))
		for _, n := range names {
			ag := cfg.Agents[n]
			avail := false
			if st, err := os.Stat(ag.Command); err == nil && !st.IsDir() && st.Mode()&0o111 != 0 {
				avail = true
			}
			out = append(out, AgentInfo{Name: n, Enabled: ag.Enabled, Available: avail, Command: ag.Command})
		}
		wsNames := make([]string, 0, len(cfg.Workspaces))
		for k := range cfg.Workspaces {
			wsNames = append(wsNames, k)
		}
		sort.Strings(wsNames)
		return nil, map[string]any{"agents": out, "workspaces": wsNames}, nil
	})

	mcp.AddTool(srv, &mcp.Tool{
		Name:        "coding_submit",
		Description: "Submit one asynchronous ACP task (single concurrency, deny by default). Use coding_result to wait with its job_id. Do not resubmit.",
	}, func(_ context.Context, _ *mcp.CallToolRequest, in SubmitInput) (*mcp.CallToolResult, jobs.Job, error) {
		j, err := mgr.Submit(jobs.SubmitParams{
			Agent:          in.Agent,
			Workspace:      in.Workspace,
			Prompt:         in.Prompt,
			TimeoutSeconds: in.TimeoutSeconds,
			HandshakeOnly:  in.HandshakeOnly,
		})
		if err != nil {
			aud.Log(audit.Event{Event: "job_submit_rejected", Agent: in.Agent, Outcome: "error", Detail: err.Error()})
			return nil, jobs.Job{}, err
		}
		return nil, j, nil
	})

	mcp.AddTool(srv, &mcp.Tool{
		Name:        "coding_status",
		Description: "Immediate progress snapshot only. Use coding_result to wait for completion instead of polling status.",
	}, func(_ context.Context, _ *mcp.CallToolRequest, in JobIDInput) (*mcp.CallToolResult, jobs.Job, error) {
		j, err := mgr.Get(in.JobID)
		return nil, j, err
	})

	mcp.AddTool(srv, &mcp.Tool{
		Name:        "coding_result",
		Description: "Wait for the job result for up to 12 seconds by default. If still running call coding_result again with the same job_id. Set wait_seconds to 0 for immediate status.",
	}, func(ctx context.Context, _ *mcp.CallToolRequest, in ResultInput) (*mcp.CallToolResult, ResultOutput, error) {
		wait := 12
		if in.WaitSeconds != nil {
			wait = *in.WaitSeconds
		}
		if wait < 0 || wait > 15 {
			return nil, ResultOutput{}, fmt.Errorf("wait_seconds must be between 0 and 15")
		}
		j, err := mgr.Wait(ctx, in.JobID, time.Duration(wait)*time.Second)
		if err != nil {
			return nil, ResultOutput{}, err
		}
		return nil, ResultOutput{
			JobID:            j.ID,
			Status:           string(j.State),
			StopReason:       j.StopReason,
			Output:           j.Output,
			OutputBytes:      j.OutputBytes,
			Truncated:        j.Truncated,
			PermissionHits:   j.PermissionHits,
			PermissionAllows: j.PermissionAllows,
			MCPInjected:      j.MCPInjected,
			CgroupUsed:       j.CgroupUsed,
			CgroupKillUsed:   j.CgroupKillUsed,
			MemoryPeak:       j.MemoryPeak,
			ProtocolVer:      j.ProtocolVer,
			AgentVersion:     j.AgentVersion,
			StderrTail:       j.StderrTail,
			ElapsedSeconds:   j.ElapsedSeconds,
			Error:            j.Error,
		}, nil
	})

	mcp.AddTool(srv, &mcp.Tool{
		Name:        "coding_cancel",
		Description: "Cancel an active job (ACP session/cancel + process group / cgroup.kill reap).",
	}, func(_ context.Context, _ *mcp.CallToolRequest, in JobIDInput) (*mcp.CallToolResult, jobs.Job, error) {
		j, err := mgr.Cancel(in.JobID)
		return nil, j, err
	})

	mcp.AddTool(srv, &mcp.Tool{
		Name:        "coding_jobs",
		Description: "List recent bounded job history.",
	}, func(_ context.Context, _ *mcp.CallToolRequest, _ EmptyInput) (*mcp.CallToolResult, map[string]any, error) {
		return nil, map[string]any{"jobs": mgr.List()}, nil
	})

	mcpHandler := mcp.NewStreamableHTTPHandler(func(_ *http.Request) *mcp.Server {
		return srv
	}, &mcp.StreamableHTTPOptions{
		Stateless:           true,
		JSONResponse:        true,
		MaxRequestBodyBytes: cfg.Server.MaxRequestBytes,
	})

	expectedAuth := []byte("Bearer " + bearerToken)
	mux := http.NewServeMux()
	mux.HandleFunc("/health", func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"status":"ok","service":"acp-mcpd","version":"0.1.2"}` + "\n"))
	})
	mux.Handle(cfg.Server.Path, http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		got := strings.TrimSpace(r.Header.Get("Authorization"))
		if subtle.ConstantTimeCompare([]byte(got), expectedAuth) != 1 {
			aud.Log(audit.Event{Event: "auth_denied", Outcome: "401", Meta: map[string]any{"path": r.URL.Path}})
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusUnauthorized)
			_, _ = w.Write([]byte(`{"error":"unauthorized"}` + "\n"))
			return
		}
		mcpHandler.ServeHTTP(w, r)
	}))
	return mux
}
