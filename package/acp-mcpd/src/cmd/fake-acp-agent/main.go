package main

import (
	"context"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"strconv"
	"strings"
	"syscall"
	"time"

	acp "github.com/coder/acp-go-sdk"
)

type fakeAgent struct {
	conn     *acp.AgentSideConnection
	mcpNames []string
}

func (a *fakeAgent) Authenticate(context.Context, acp.AuthenticateRequest) (acp.AuthenticateResponse, error) {
	return acp.AuthenticateResponse{}, nil
}
func (a *fakeAgent) Logout(context.Context, acp.LogoutRequest) (acp.LogoutResponse, error) {
	return acp.LogoutResponse{}, nil
}
func (a *fakeAgent) CloseSession(context.Context, acp.CloseSessionRequest) (acp.CloseSessionResponse, error) {
	return acp.CloseSessionResponse{}, nil
}
func (a *fakeAgent) DeleteSession(context.Context, acp.DeleteSessionRequest) (acp.DeleteSessionResponse, error) {
	return acp.DeleteSessionResponse{}, nil
}
func (a *fakeAgent) ListSessions(context.Context, acp.ListSessionsRequest) (acp.ListSessionsResponse, error) {
	return acp.ListSessionsResponse{}, nil
}
func (a *fakeAgent) ResumeSession(context.Context, acp.ResumeSessionRequest) (acp.ResumeSessionResponse, error) {
	return acp.ResumeSessionResponse{}, nil
}
func (a *fakeAgent) SetSessionConfigOption(context.Context, acp.SetSessionConfigOptionRequest) (acp.SetSessionConfigOptionResponse, error) {
	return acp.SetSessionConfigOptionResponse{}, nil
}
func (a *fakeAgent) SetSessionMode(context.Context, acp.SetSessionModeRequest) (acp.SetSessionModeResponse, error) {
	return acp.SetSessionModeResponse{}, nil
}
func (a *fakeAgent) Initialize(context.Context, acp.InitializeRequest) (acp.InitializeResponse, error) {
	return acp.InitializeResponse{
		ProtocolVersion: acp.ProtocolVersionNumber,
		AgentInfo:       &acp.Implementation{Name: "fake-acp-agent", Version: "0.1.0"},
		AuthMethods:     []acp.AuthMethod{},
		AgentCapabilities: acp.AgentCapabilities{
			McpCapabilities: acp.McpCapabilities{Http: true, Sse: true},
		},
	}, nil
}
func (a *fakeAgent) NewSession(_ context.Context, req acp.NewSessionRequest) (acp.NewSessionResponse, error) {
	a.mcpNames = nil
	for _, s := range req.McpServers {
		switch {
		case s.Http != nil:
			a.mcpNames = append(a.mcpNames, "http:"+s.Http.Name)
		case s.Sse != nil:
			a.mcpNames = append(a.mcpNames, "sse:"+s.Sse.Name)
		case s.Stdio != nil:
			a.mcpNames = append(a.mcpNames, "stdio:"+s.Stdio.Name)
		}
	}
	return acp.NewSessionResponse{SessionId: "sess_fake_1"}, nil
}
func (a *fakeAgent) Cancel(context.Context, acp.CancelNotification) error {
	return nil
}

func (a *fakeAgent) Prompt(ctx context.Context, req acp.PromptRequest) (acp.PromptResponse, error) {
	text := ""
	if len(req.Prompt) > 0 && req.Prompt[0].Text != nil {
		text = req.Prompt[0].Text.Text
	}
	send := func(s string) {
		_ = a.conn.SessionUpdate(ctx, acp.SessionNotification{
			SessionId: req.SessionId,
			Update:    acp.UpdateAgentMessageText(s),
		})
	}
	switch {
	case strings.HasPrefix(text, "perm_allow_always_only"):
		r, err := a.conn.RequestPermission(ctx, acp.RequestPermissionRequest{
			SessionId: req.SessionId,
			Options: []acp.PermissionOption{
				{OptionId: "opt_always", Kind: acp.PermissionOptionKindAllowAlways, Name: "Allow Always"},
			},
		})
		if err != nil {
			return acp.PromptResponse{StopReason: acp.StopReasonEndTurn}, err
		}
		if r.Outcome.Cancelled != nil {
			send("RESULT=cancelled")
		} else {
			send("RESULT=selected:" + string(r.Outcome.Selected.OptionId))
		}
	case strings.HasPrefix(text, "perm_allow_first"):
		r, err := a.conn.RequestPermission(ctx, acp.RequestPermissionRequest{
			SessionId: req.SessionId,
			Options: []acp.PermissionOption{
				{OptionId: "opt_always", Kind: acp.PermissionOptionKindAllowAlways, Name: "Allow Always"},
				{OptionId: "opt_once", Kind: acp.PermissionOptionKindAllowOnce, Name: "Allow Once"},
				{OptionId: "opt_reject", Kind: acp.PermissionOptionKindRejectOnce, Name: "Reject Once"},
			},
		})
		if err != nil {
			return acp.PromptResponse{StopReason: acp.StopReasonEndTurn}, err
		}
		if r.Outcome.Selected != nil {
			send("RESULT=selected:" + string(r.Outcome.Selected.OptionId))
		} else {
			send("RESULT=cancelled")
		}
	case strings.HasPrefix(text, "slow:"):
		sec, _ := strconv.Atoi(strings.TrimPrefix(text, "slow:"))
		if sec <= 0 {
			sec = 3
		}
		send("started")
		time.Sleep(time.Duration(sec) * time.Second)
		send(":finished")
	case strings.HasPrefix(text, "ignore_sigterm"):
		ch := make(chan os.Signal, 1)
		signal.Notify(ch, syscall.SIGTERM)
		send("ready_ignore")
		time.Sleep(60 * time.Second)
	case strings.HasPrefix(text, "spawn_grandchild:"):
		pidFile := strings.TrimPrefix(text, "spawn_grandchild:")
		child := exec.Command("/bin/sh", "-c", "sleep 60 & echo $! > "+pidFile+"; wait")
		if err := child.Start(); err != nil {
			return acp.PromptResponse{StopReason: acp.StopReasonEndTurn}, err
		}
		send(fmt.Sprintf("spawned:%d", child.Process.Pid))
		time.Sleep(60 * time.Second)
	case strings.HasPrefix(text, "flood:"):
		n, _ := strconv.Atoi(strings.TrimPrefix(text, "flood:"))
		if n <= 0 {
			n = 4096
		}
		send(strings.Repeat("A", n))
	case strings.HasPrefix(text, "mcp_check"):
		send("MCP=" + strings.Join(a.mcpNames, ","))
	case strings.HasPrefix(text, "env_check"):
		_, hasSecret := os.LookupEnv("PARENT_SECRET_SHOULD_NOT_LEAK")
		send(fmt.Sprintf("PARENT_SECRET=%v WORKER=%s", hasSecret, os.Getenv("ACP_MCPD_WORKER")))
	default:
		send("FAKE_OK:" + text)
	}
	return acp.PromptResponse{StopReason: acp.StopReasonEndTurn}, nil
}

func main() {
	ag := &fakeAgent{}
	conn := acp.NewAgentSideConnection(ag, os.Stdout, os.Stdin)
	ag.conn = conn
	<-conn.Done()
}
