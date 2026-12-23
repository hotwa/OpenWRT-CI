package jobs

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"sync"
	"time"

	"github.com/hotwa/acp-mcpd/internal/acpclient"
	"github.com/hotwa/acp-mcpd/internal/audit"
	"github.com/hotwa/acp-mcpd/internal/config"
	"github.com/hotwa/acp-mcpd/internal/security"
)

var (
	ErrBusy     = errors.New("busy: another coding job is currently active")
	ErrNotFound = errors.New("job not found")
)

type State string

const (
	StateStarting  State = "starting"
	StateRunning   State = "running"
	StateCanceling State = "cancelling"
	StateCompleted State = "completed"
	StateFailed    State = "failed"
	StateTimedOut  State = "timed_out"
	StateCancelled State = "cancelled"
	StateReaping   State = "reaping"
	StateReleased  State = "released"
)

type Job struct {
	ID               string    `json:"job_id"`
	Agent            string    `json:"agent"`
	Workspace        string    `json:"workspace"`
	State            State     `json:"status"`
	Phase            string    `json:"phase,omitempty"`
	Error            string    `json:"error,omitempty"`
	StopReason       string    `json:"stop_reason,omitempty"`
	Output           string    `json:"-"`
	OutputBytes      int       `json:"output_bytes"`
	Truncated        bool      `json:"truncated"`
	PermissionHits   int       `json:"permission_denials"`
	PermissionAllows int       `json:"permission_allows,omitempty"`
	MCPInjected      []string  `json:"mcp_servers_injected,omitempty"`
	CgroupUsed       bool      `json:"cgroup_used"`
	CgroupKillUsed   bool      `json:"cgroup_kill_used"`
	MemoryPeak       int64     `json:"memory_peak_bytes"`
	ProtocolVer      int       `json:"acp_protocol_version,omitempty"`
	AgentVersion     string    `json:"agent_info,omitempty"`
	StderrTail       string    `json:"-"`
	CreatedAt        time.Time `json:"created_at"`
	FinishedAt       time.Time `json:"finished_at,omitempty"`
	ElapsedSeconds   float64   `json:"elapsed_seconds"`
	cancel           context.CancelFunc
	done             chan struct{}
}

func (j *Job) snapshot() Job {
	cp := *j
	if cp.FinishedAt.IsZero() {
		cp.ElapsedSeconds = time.Since(cp.CreatedAt).Seconds()
	} else {
		cp.ElapsedSeconds = cp.FinishedAt.Sub(cp.CreatedAt).Seconds()
	}
	cp.cancel = nil
	cp.done = nil
	return cp
}

type Manager struct {
	cfg   *config.Config
	audit *audit.Logger

	mu      sync.Mutex
	active  *Job
	jobs    map[string]*Job
	order   []string
	closing bool
}

func NewManager(cfg *config.Config, aud *audit.Logger) *Manager {
	return &Manager{
		cfg:   cfg,
		audit: aud,
		jobs:  make(map[string]*Job),
	}
}

func newJobID() string {
	var b [4]byte
	_, _ = rand.Read(b[:])
	return "job_" + hex.EncodeToString(b[:])
}

type SubmitParams struct {
	Agent          string
	Workspace      string
	Prompt         string
	TimeoutSeconds int
	HandshakeOnly  bool
}

func (m *Manager) Submit(p SubmitParams) (Job, error) {
	cwd, err := security.ResolveWorkspace(m.cfg, p.Workspace)
	if err != nil {
		return Job{}, err
	}
	ag, err := security.ResolveAgent(m.cfg, p.Agent)
	if err != nil {
		return Job{}, err
	}
	timeoutSec := p.TimeoutSeconds
	if timeoutSec <= 0 {
		timeoutSec = m.cfg.Jobs.DefaultTimeoutSeconds
	}
	if timeoutSec > m.cfg.Jobs.MaxTimeoutSeconds {
		return Job{}, fmt.Errorf("timeout_seconds %d exceeds max %d", timeoutSec, m.cfg.Jobs.MaxTimeoutSeconds)
	}
	prompt := p.Prompt
	if p.HandshakeOnly {
		prompt = ""
	}

	m.mu.Lock()
	m.evictLocked()
	if m.closing {
		m.mu.Unlock()
		return Job{}, errors.New("server shutting down")
	}
	if m.active != nil {
		m.mu.Unlock()
		return Job{}, ErrBusy
	}
	id := newJobID()
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutSec)*time.Second)
	j := &Job{
		ID:        id,
		Agent:     p.Agent,
		Workspace: p.Workspace,
		State:     StateStarting,
		Phase:     "starting",
		CreatedAt: time.Now().UTC(),
		cancel:    cancel,
		done:      make(chan struct{}),
	}
	m.active = j
	m.jobs[id] = j
	m.order = append(m.order, id)
	initial := j.snapshot()
	m.mu.Unlock()

	if m.audit != nil {
		m.audit.Log(audit.Event{Event: "job_submit", JobID: id, Agent: p.Agent, Outcome: "accepted", Meta: map[string]any{"workspace": p.Workspace, "timeout_s": timeoutSec, "handshake_only": p.HandshakeOnly}})
	}

	go m.runJob(ctx, cancel, j, ag, cwd, prompt, time.Duration(timeoutSec)*time.Second)
	return initial, nil
}

func (m *Manager) runJob(ctx context.Context, cancel context.CancelFunc, j *Job, ag config.AgentConfig, cwd, prompt string, timeout time.Duration) {
	defer cancel()

	m.mu.Lock()
	j.State = StateRunning
	j.Phase = "initialize"
	m.mu.Unlock()

	res, err := acpclient.Run(ctx, acpclient.RunRequest{
		JobID:      j.ID,
		AgentName:  j.Agent,
		Agent:      ag,
		Security:   m.cfg.Security,
		MCPServers: m.cfg.MCPServers,
		Cwd:        cwd,
		Prompt:     prompt,
		MaxOutput:  m.cfg.Jobs.MaxOutputBytes,
		Timeout:    timeout,
		Cgroup:     m.cfg.Cgroup,
		CancelWait: time.Duration(m.cfg.Jobs.CancelGraceSeconds) * time.Second,
		KillWait:   time.Duration(m.cfg.Jobs.KillGraceSeconds) * time.Second,
		Audit:      m.audit,
		OnProgress: func(phase string, outputBytes int, memPeak int64) {
			m.mu.Lock()
			j.Phase = phase
			j.OutputBytes = outputBytes
			if memPeak > j.MemoryPeak {
				j.MemoryPeak = memPeak
			}
			m.mu.Unlock()
		},
	})

	m.mu.Lock()
	j.State = StateReaping
	j.Output = res.Output
	j.OutputBytes = res.OutputBytes
	j.Truncated = res.Truncated
	j.StopReason = res.StopReason
	j.PermissionHits = res.PermissionHits
	j.PermissionAllows = res.PermissionAllows
	j.MCPInjected = res.MCPInjected
	j.CgroupUsed = res.CgroupUsed
	j.CgroupKillUsed = res.CgroupKillUsed
	j.MemoryPeak = res.MemoryPeak
	j.ProtocolVer = res.ProtocolVer
	j.AgentVersion = res.AgentVersion
	j.StderrTail = res.StderrTail
	j.FinishedAt = time.Now().UTC()
	switch {
	case err == nil:
		j.State = StateCompleted
		j.Phase = "done"
	case errors.Is(err, context.DeadlineExceeded):
		j.State = StateTimedOut
		j.Error = "job exceeded timeout"
		j.Phase = "timed_out"
	case errors.Is(err, context.Canceled):
		j.State = StateCancelled
		j.Error = "job cancelled"
		j.Phase = "cancelled"
	default:
		j.State = StateFailed
		j.Error = audit.Redact(err.Error())
		j.Phase = "failed"
	}
	m.active = nil
	close(j.done)
	finalState := string(j.State)
	m.mu.Unlock()

	if m.audit != nil {
		m.audit.Log(audit.Event{
			Event:   "job_released",
			JobID:   j.ID,
			Agent:   j.Agent,
			Outcome: finalState,
			Meta: map[string]any{
				"output_bytes":       res.OutputBytes,
				"permission_denials": res.PermissionHits,
				"cgroup_used":        res.CgroupUsed,
				"memory_peak_bytes":  res.MemoryPeak,
				"duration_ms":        res.Duration.Milliseconds(),
			},
		})
	}
}

func (m *Manager) Get(id string) (Job, error) {
	return m.Wait(context.Background(), id, 0)
}

// Wait does not hold the job lock or cancel the job if the reader disconnects.
func (m *Manager) Wait(ctx context.Context, id string, limit time.Duration) (Job, error) {
	m.mu.Lock()
	m.evictLocked()
	j, ok := m.jobs[id]
	if !ok {
		m.mu.Unlock()
		return Job{}, ErrNotFound
	}
	if limit > 0 && j.FinishedAt.IsZero() {
		m.mu.Unlock()
		timer := time.NewTimer(limit)
		defer timer.Stop()
		select {
		case <-j.done:
		case <-timer.C:
		case <-ctx.Done():
			return Job{}, ctx.Err()
		}
		m.mu.Lock()
	}
	defer m.mu.Unlock()
	return j.snapshot(), nil
}

func (m *Manager) Cancel(id string) (Job, error) {
	m.mu.Lock()
	j, ok := m.jobs[id]
	if !ok {
		m.mu.Unlock()
		return Job{}, ErrNotFound
	}
	if j.FinishedAt.IsZero() && j.cancel != nil {
		j.State = StateCanceling
		j.Phase = "cancelling"
		cancel := j.cancel
		m.mu.Unlock()
		cancel()
		return m.Get(id)
	}
	snap := j.snapshot()
	m.mu.Unlock()
	return snap, nil
}

func (m *Manager) List() []Job {
	m.mu.Lock()
	defer m.mu.Unlock()
	m.evictLocked()
	out := make([]Job, 0, len(m.order))
	for i := len(m.order) - 1; i >= 0; i-- {
		if j, ok := m.jobs[m.order[i]]; ok {
			out = append(out, j.snapshot())
		}
	}
	return out
}

func (m *Manager) Shutdown(wait time.Duration) {
	m.mu.Lock()
	m.closing = true
	act := m.active
	var cancel context.CancelFunc
	var done chan struct{}
	if act != nil {
		cancel = act.cancel
		done = act.done
	}
	m.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if done != nil {
		select {
		case <-done:
		case <-time.After(wait):
		}
	}
}

func (m *Manager) evictLocked() {
	ttl := time.Duration(m.cfg.Jobs.ResultTTLSeconds) * time.Second
	now := time.Now()
	kept := m.order[:0]
	for _, id := range m.order {
		j := m.jobs[id]
		if j == nil {
			continue
		}
		if !j.FinishedAt.IsZero() && now.Sub(j.FinishedAt) > ttl {
			delete(m.jobs, id)
			continue
		}
		kept = append(kept, id)
	}
	m.order = kept
	for len(m.order) > m.cfg.Jobs.HistoryLimit {
		id := m.order[0]
		j := m.jobs[id]
		if j != nil && j.FinishedAt.IsZero() {
			break
		}
		delete(m.jobs, id)
		m.order = m.order[1:]
	}
}
