package acpclient

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"sync"
	"syscall"
	"time"

	acp "github.com/coder/acp-go-sdk"
	"github.com/hotwa/acp-mcpd/internal/audit"
	"github.com/hotwa/acp-mcpd/internal/config"
	"github.com/hotwa/acp-mcpd/internal/isolation"
	"github.com/hotwa/acp-mcpd/internal/security"
)

type RunRequest struct {
	JobID      string
	AgentName  string
	Agent      config.AgentConfig
	Security   config.SecurityConfig
	MCPServers map[string]config.MCPServerConfig
	Cwd        string
	Prompt     string
	MaxOutput  int
	Timeout    time.Duration
	Cgroup     config.CgroupConfig
	CancelWait time.Duration
	KillWait   time.Duration
	Audit      *audit.Logger
	OnProgress func(phase string, outputBytes int, memPeak int64)
}

type RunResult struct {
	Output           string
	OutputBytes      int
	Truncated        bool
	StopReason       string
	AgentVersion     string
	ProtocolVer      int
	CgroupUsed       bool
	CgroupKillUsed   bool
	MemoryPeak       int64
	PermissionHits   int
	PermissionAllows int
	MCPInjected      []string
	StderrTail       string
	Duration         time.Duration
}

type cappedBuf struct {
	mu        sync.Mutex
	buf       bytes.Buffer
	capBytes  int
	truncated bool
}

func (b *cappedBuf) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	orig := len(p)
	if b.capBytes <= 0 {
		return orig, nil
	}
	rem := b.capBytes - b.buf.Len()
	if rem <= 0 {
		b.truncated = true
		return orig, nil
	}
	if len(p) > rem {
		b.buf.Write(p[:rem])
		b.truncated = true
		return orig, nil
	}
	b.buf.Write(p)
	return orig, nil
}

func (b *cappedBuf) Snapshot() (string, int, bool) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String(), b.buf.Len(), b.truncated
}

type denyClient struct {
	out        *cappedBuf
	jobID      string
	agentName  string
	permPolicy string
	audit      *audit.Logger
	permMu     sync.Mutex
	permHits   int
	permAllows int
	onProgress func(phase string, outputBytes int, memPeak int64)
}

func (c *denyClient) CompleteElicitation(context.Context, acp.CompleteElicitationNotification) error {
	return nil
}
func (c *denyClient) CreateElicitation(context.Context, acp.CreateElicitationRequest) (acp.CreateElicitationResponse, error) {
	return acp.CreateElicitationResponse{}, errors.New("elicitation disabled")
}
func (c *denyClient) ReadTextFile(context.Context, acp.ReadTextFileRequest) (acp.ReadTextFileResponse, error) {
	return acp.ReadTextFileResponse{}, errors.New("client filesystem capability disabled")
}
func (c *denyClient) WriteTextFile(context.Context, acp.WriteTextFileRequest) (acp.WriteTextFileResponse, error) {
	return acp.WriteTextFileResponse{}, errors.New("client filesystem capability disabled")
}
func (c *denyClient) CreateTerminal(context.Context, acp.CreateTerminalRequest) (acp.CreateTerminalResponse, error) {
	return acp.CreateTerminalResponse{}, errors.New("client terminal capability disabled")
}
func (c *denyClient) KillTerminal(context.Context, acp.KillTerminalRequest) (acp.KillTerminalResponse, error) {
	return acp.KillTerminalResponse{}, errors.New("client terminal capability disabled")
}
func (c *denyClient) TerminalOutput(context.Context, acp.TerminalOutputRequest) (acp.TerminalOutputResponse, error) {
	return acp.TerminalOutputResponse{}, errors.New("client terminal capability disabled")
}
func (c *denyClient) ReleaseTerminal(context.Context, acp.ReleaseTerminalRequest) (acp.ReleaseTerminalResponse, error) {
	return acp.ReleaseTerminalResponse{}, errors.New("client terminal capability disabled")
}
func (c *denyClient) WaitForTerminalExit(context.Context, acp.WaitForTerminalExitRequest) (acp.WaitForTerminalExitResponse, error) {
	return acp.WaitForTerminalExitResponse{}, errors.New("client terminal capability disabled")
}

func (c *denyClient) RequestPermission(_ context.Context, req acp.RequestPermissionRequest) (acp.RequestPermissionResponse, error) {
	var (
		resp     acp.RequestPermissionResponse
		decision string
		event    = "permission_denied"
	)
	if c.permPolicy == "allow_once" {
		resp, decision = security.AllowOncePermission(req.Options)
		if decision == "allow_once" {
			event = "permission_allowed"
			c.permMu.Lock()
			c.permAllows++
			c.permMu.Unlock()
		} else {
			c.permMu.Lock()
			c.permHits++
			c.permMu.Unlock()
		}
	} else {
		resp, decision = security.DenyPermission(req.Options)
		c.permMu.Lock()
		c.permHits++
		c.permMu.Unlock()
	}
	if c.audit != nil {
		c.audit.Log(audit.Event{
			Event:   event,
			JobID:   c.jobID,
			Agent:   c.agentName,
			Outcome: decision,
			Meta:    map[string]any{"options_count": len(req.Options), "policy": c.permPolicy},
		})
	}
	return resp, nil
}

func (c *denyClient) SessionUpdate(_ context.Context, n acp.SessionNotification) error {
	if n.Update.AgentMessageChunk != nil && n.Update.AgentMessageChunk.Content.Text != nil {
		_, _ = io.WriteString(c.out, n.Update.AgentMessageChunk.Content.Text.Text)
		if c.onProgress != nil {
			_, nBytes, _ := c.out.Snapshot()
			c.onProgress("streaming", nBytes, 0)
		}
	}
	return nil
}

func Run(ctx context.Context, req RunRequest) (res RunResult, retErr error) {
	start := time.Now()

	env, err := security.BuildAgentEnv(req.Agent, req.Security)
	if err != nil {
		return res, err
	}

	sb, err := isolation.SetupJobCgroup(req.Cgroup, req.JobID)
	if err != nil {
		return res, err
	}
	res.CgroupUsed = sb.Enabled
	res.CgroupKillUsed = sb.HasKill
	defer sb.Cleanup()

	cmd := exec.Command(req.Agent.Command, req.Agent.Args...)
	cmd.Dir = req.Cwd
	cmd.Env = env
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}

	stdin, err := cmd.StdinPipe()
	if err != nil {
		return res, err
	}
	stdout, err := cmd.StdoutPipe()
	if err != nil {
		return res, err
	}
	stderrBuf := &cappedBuf{capBytes: 16384}
	cmd.Stderr = stderrBuf

	if err := cmd.Start(); err != nil {
		return res, fmt.Errorf("spawn %s: %w", req.AgentName, err)
	}
	pgid := cmd.Process.Pid
	if err := sb.Attach(pgid); err != nil && req.Audit != nil {
		req.Audit.Log(audit.Event{
			Event:   "cgroup_attach_failed",
			JobID:   req.JobID,
			Agent:   req.AgentName,
			Outcome: "warn",
			Detail:  err.Error(),
		})
	}

	waitDone := make(chan error, 1)
	go func() {
		waitDone <- cmd.Wait()
	}()

	var cleanupOnce sync.Once
	reap := func() {
		cleanupOnce.Do(func() {
			if peak := sb.MemoryPeakBytes(); peak > res.MemoryPeak {
				res.MemoryPeak = peak
			}
			if res.MemoryPeak == 0 {
				if cur := sb.MemoryCurrentBytes(); cur > res.MemoryPeak {
					res.MemoryPeak = cur
				}
			}
			_ = stdin.Close()
			sb.KillAll(pgid, req.KillWait)
			select {
			case <-waitDone:
			case <-time.After(3 * time.Second):
			}
			if peak := sb.MemoryPeakBytes(); peak > res.MemoryPeak {
				res.MemoryPeak = peak
			}
			res.Duration = time.Since(start)
		})
	}
	defer reap()

	outBuf := &cappedBuf{capBytes: req.MaxOutput}
	client := &denyClient{
		out:        outBuf,
		jobID:      req.JobID,
		agentName:  req.AgentName,
		permPolicy: security.EffectivePermissionPolicy(req.Security, req.Agent),
		audit:      req.Audit,
		onProgress: req.OnProgress,
	}
	conn := acp.NewClientSideConnection(client, stdin, stdout)

	initCtx, initCancel := context.WithTimeout(ctx, 30*time.Second)
	initResp, err := conn.Initialize(initCtx, acp.InitializeRequest{
		ProtocolVersion: acp.ProtocolVersionNumber,
		ClientCapabilities: acp.ClientCapabilities{
			Fs:       acp.FileSystemCapabilities{ReadTextFile: false, WriteTextFile: false},
			Terminal: false,
		},
		ClientInfo: &acp.Implementation{Name: "acp-mcpd", Version: "0.1.2"},
	})
	initCancel()
	if err != nil {
		stderrStr, _, _ := stderrBuf.Snapshot()
		res.StderrTail = audit.Redact(stderrStr)
		res.Duration = time.Since(start)
		return res, fmt.Errorf("acp initialize: %w", err)
	}
	res.ProtocolVer = int(initResp.ProtocolVersion)
	if initResp.AgentInfo != nil {
		res.AgentVersion = initResp.AgentInfo.Name + " " + initResp.AgentInfo.Version
	}

	mcpServers, injectedNames, skippedNames, mcpSecrets, err := security.ResolveMCPServers(
		req.Security,
		req.MCPServers,
		req.Agent,
		initResp.AgentCapabilities.McpCapabilities,
	)
	if err != nil {
		res.Duration = time.Since(start)
		return res, fmt.Errorf("resolve mcp_servers: %w", err)
	}
	for _, sec := range mcpSecrets {
		req.Audit.AddSecret(sec)
	}
	res.MCPInjected = injectedNames
	if req.Audit != nil && (len(injectedNames) > 0 || len(skippedNames) > 0) {
		req.Audit.Log(audit.Event{
			Event:   "mcp_servers_injected",
			JobID:   req.JobID,
			Agent:   req.AgentName,
			Outcome: "ok",
			Meta:    map[string]any{"injected": injectedNames, "skipped": skippedNames},
		})
	}

	sessCtx, sessCancel := context.WithTimeout(ctx, 30*time.Second)
	sessResp, err := conn.NewSession(sessCtx, acp.NewSessionRequest{
		Cwd:        req.Cwd,
		McpServers: mcpServers,
	})
	sessCancel()
	if err != nil {
		stderrStr, _, _ := stderrBuf.Snapshot()
		res.StderrTail = audit.Redact(stderrStr)
		res.Duration = time.Since(start)
		return res, fmt.Errorf("acp session/new: %w", err)
	}

	if req.Prompt == "" {
		res.StopReason = "handshake_ok"
		res.Duration = time.Since(start)
		reap()
		return res, nil
	}

	if req.OnProgress != nil {
		req.OnProgress("running", 0, sb.MemoryCurrentBytes())
	}

	promptDone := make(chan struct {
		resp acp.PromptResponse
		err  error
	}, 1)
	go func() {
		pResp, pErr := conn.Prompt(ctx, acp.PromptRequest{
			SessionId: sessResp.SessionId,
			Prompt:    []acp.ContentBlock{acp.TextBlock(req.Prompt)},
		})
		promptDone <- struct {
			resp acp.PromptResponse
			err  error
		}{pResp, pErr}
	}()

	var promptErr error
	select {
	case pr := <-promptDone:
		res.StopReason = string(pr.resp.StopReason)
		promptErr = pr.err
	case <-ctx.Done():
		cancelCtx, cancelFn := context.WithTimeout(context.Background(), 2*time.Second)
		_ = conn.Cancel(cancelCtx, acp.CancelNotification{SessionId: sessResp.SessionId})
		cancelFn()
		select {
		case pr := <-promptDone:
			res.StopReason = string(pr.resp.StopReason)
		case <-time.After(req.CancelWait):
		}
		promptErr = ctx.Err()
	}

	reap()
	text, nBytes, truncated := outBuf.Snapshot()
	stderrStr, _, _ := stderrBuf.Snapshot()
	res.Output = text
	res.OutputBytes = nBytes
	res.Truncated = truncated
	res.StderrTail = audit.Redact(stderrStr)
	client.permMu.Lock()
	res.PermissionHits = client.permHits
	res.PermissionAllows = client.permAllows
	client.permMu.Unlock()
	res.Duration = time.Since(start)
	return res, promptErr
}
