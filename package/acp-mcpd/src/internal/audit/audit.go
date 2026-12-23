package audit

import (
	"encoding/json"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

var (
	bearerRe = regexp.MustCompile(`(?i)\bBearer\s+[A-Za-z0-9._~+/=-]+`)
	skRe     = regexp.MustCompile(`\bsk-[A-Za-z0-9_-]{8,}\b`)
	kvRe     = regexp.MustCompile(`(?i)(authorization|api[_-]?key|token|secret|password)\s*([:=])\s*["']?([^\s"',}]+)["']?`)
)

func Redact(s string) string {
	s = bearerRe.ReplaceAllString(s, "Bearer [REDACTED]")
	s = skRe.ReplaceAllString(s, "sk-[REDACTED]")
	s = kvRe.ReplaceAllString(s, "$1$2[REDACTED]")
	return s
}

func RedactMap(in map[string]any) map[string]any {
	if in == nil {
		return nil
	}
	out := make(map[string]any, len(in))
	for k, v := range in {
		lk := strings.ToLower(k)
		if strings.Contains(lk, "token") || strings.Contains(lk, "secret") ||
			strings.Contains(lk, "password") || strings.Contains(lk, "key") ||
			strings.Contains(lk, "authorization") || strings.Contains(lk, "cookie") {
			out[k] = "[REDACTED]"
			continue
		}
		if sv, ok := v.(string); ok {
			out[k] = Redact(sv)
		} else {
			out[k] = v
		}
	}
	return out
}

type Logger struct {
	mu       sync.Mutex
	path     string
	maxBytes int64
	secrets  []string
}

func New(path string, maxBytes int64, secrets ...string) (*Logger, error) {
	if path == "" {
		return &Logger{maxBytes: maxBytes, secrets: secrets}, nil
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return nil, err
	}
	_ = f.Chmod(0o600)
	_ = f.Close()
	return &Logger{path: path, maxBytes: maxBytes, secrets: secrets}, nil
}

func (l *Logger) AddSecret(secret string) {
	if l == nil || len(secret) < 8 {
		return
	}
	l.mu.Lock()
	defer l.mu.Unlock()
	for _, existing := range l.secrets {
		if existing == secret {
			return
		}
	}
	l.secrets = append(l.secrets, secret)
}

func (l *Logger) scrub(s string) string {
	s = Redact(s)
	l.mu.Lock()
	secrets := append([]string(nil), l.secrets...)
	l.mu.Unlock()
	for _, sec := range secrets {
		if sec != "" && len(sec) >= 8 {
			s = strings.ReplaceAll(s, sec, "[REDACTED]")
		}
	}
	return s
}

type Event struct {
	Time    string         `json:"time"`
	Event   string         `json:"event"`
	JobID   string         `json:"job_id,omitempty"`
	Agent   string         `json:"agent,omitempty"`
	Outcome string         `json:"outcome,omitempty"`
	Detail  string         `json:"detail,omitempty"`
	Meta    map[string]any `json:"meta,omitempty"`
}

func (l *Logger) Log(ev Event) {
	if l == nil || l.path == "" {
		return
	}
	if ev.Time == "" {
		ev.Time = time.Now().UTC().Format(time.RFC3339Nano)
	}
	ev.Detail = l.scrub(ev.Detail)
	if ev.Meta != nil {
		ev.Meta = RedactMap(ev.Meta)
		for k, v := range ev.Meta {
			if sv, ok := v.(string); ok {
				ev.Meta[k] = l.scrub(sv)
			}
		}
	}
	line, err := json.Marshal(ev)
	if err != nil {
		return
	}
	line = append(line, '\n')
	l.mu.Lock()
	defer l.mu.Unlock()
	if st, err := os.Stat(l.path); err == nil && l.maxBytes > 0 && st.Size()+int64(len(line)) > l.maxBytes {
		_ = os.Rename(l.path, l.path+".1")
	}
	f, err := os.OpenFile(l.path, os.O_CREATE|os.O_APPEND|os.O_WRONLY, 0o600)
	if err != nil {
		return
	}
	_, _ = f.Write(line)
	_ = f.Close()
}
