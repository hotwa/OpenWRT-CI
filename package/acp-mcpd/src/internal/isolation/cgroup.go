package isolation

import (
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/hotwa/acp-mcpd/internal/config"
)

type Sandbox struct {
	Enabled bool
	Dir     string
	HasKill bool
}

func SetupJobCgroup(cfg config.CgroupConfig, jobID string) (*Sandbox, error) {
	if !cfg.Enabled {
		return &Sandbox{}, nil
	}
	root := filepath.Clean(cfg.Root)
	if err := os.MkdirAll(root, 0o700); err != nil {
		return nil, fmt.Errorf("create cgroup root %s: %w", root, err)
	}
	_ = os.WriteFile(filepath.Join(root, "cgroup.subtree_control"), []byte("+memory +pids +cpu"), 0o644)

	dir := filepath.Join(root, jobID)
	if err := os.Mkdir(dir, 0o700); err != nil {
		return nil, fmt.Errorf("create job cgroup %s: %w", dir, err)
	}
	if cfg.MemoryHighMiB > 0 {
		_ = os.WriteFile(filepath.Join(dir, "memory.high"), []byte(strconv.FormatInt(int64(cfg.MemoryHighMiB)*1024*1024, 10)), 0o644)
	}
	if cfg.MemoryMaxMiB > 0 {
		_ = os.WriteFile(filepath.Join(dir, "memory.max"), []byte(strconv.FormatInt(int64(cfg.MemoryMaxMiB)*1024*1024, 10)), 0o644)
	}
	if cfg.PidsMax > 0 {
		_ = os.WriteFile(filepath.Join(dir, "pids.max"), []byte(strconv.Itoa(cfg.PidsMax)), 0o644)
	}
	if cfg.CPUMax != "" {
		_ = os.WriteFile(filepath.Join(dir, "cpu.max"), []byte(cfg.CPUMax), 0o644)
	}
	_, err := os.Stat(filepath.Join(dir, "cgroup.kill"))
	return &Sandbox{Enabled: true, Dir: dir, HasKill: err == nil}, nil
}

func (s *Sandbox) Attach(pid int) error {
	if s == nil || !s.Enabled {
		return nil
	}
	return os.WriteFile(filepath.Join(s.Dir, "cgroup.procs"), []byte(strconv.Itoa(pid)), 0o644)
}

func (s *Sandbox) ActivePIDs() int {
	if s == nil || !s.Enabled {
		return 0
	}
	data, err := os.ReadFile(filepath.Join(s.Dir, "cgroup.procs"))
	if err != nil {
		return 0
	}
	count := 0
	for _, line := range strings.Split(strings.TrimSpace(string(data)), "\n") {
		if strings.TrimSpace(line) != "" {
			count++
		}
	}
	return count
}

func (s *Sandbox) MemoryCurrentBytes() int64 {
	if s == nil || !s.Enabled {
		return 0
	}
	data, err := os.ReadFile(filepath.Join(s.Dir, "memory.current"))
	if err != nil {
		return 0
	}
	v, _ := strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64)
	return v
}

func (s *Sandbox) MemoryPeakBytes() int64 {
	if s == nil || !s.Enabled {
		return 0
	}
	data, err := os.ReadFile(filepath.Join(s.Dir, "memory.peak"))
	if err != nil {
		return 0
	}
	v, _ := strconv.ParseInt(strings.TrimSpace(string(data)), 10, 64)
	return v
}

func (s *Sandbox) KillAll(pgid int, killGrace time.Duration) {
	if pgid > 0 {
		_ = syscall.Kill(-pgid, syscall.SIGTERM)
	}
	deadline := time.Now().Add(killGrace)
	for time.Now().Before(deadline) {
		if !pgidAlive(pgid) && s.ActivePIDs() == 0 {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	if s != nil && s.Enabled && s.HasKill {
		_ = os.WriteFile(filepath.Join(s.Dir, "cgroup.kill"), []byte("1"), 0o644)
	}
	if pgid > 0 {
		_ = syscall.Kill(-pgid, syscall.SIGKILL)
	}
	reapDeadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(reapDeadline) {
		if !pgidAlive(pgid) && s.ActivePIDs() == 0 {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
}

func (s *Sandbox) Cleanup() {
	if s == nil || !s.Enabled || s.Dir == "" {
		return
	}
	_ = os.Remove(s.Dir)
}

func pgidAlive(pgid int) bool {
	if pgid <= 0 {
		return false
	}
	err := syscall.Kill(-pgid, 0)
	return err == nil || err == syscall.EPERM
}

func CheckDataMounted(procMountsPath, target string) error {
	data, err := os.ReadFile(procMountsPath)
	if err != nil {
		return fmt.Errorf("read %s: %w", procMountsPath, err)
	}
	for _, line := range strings.Split(string(data), "\n") {
		f := strings.Fields(line)
		if len(f) >= 3 && f[1] == target && strings.HasPrefix(f[0], "/dev/") && (f[2] == "ext4" || f[2] == "f2fs") {
			return nil
		}
	}
	return fmt.Errorf("data partition %s is not mounted on block ext4/f2fs", target)
}
