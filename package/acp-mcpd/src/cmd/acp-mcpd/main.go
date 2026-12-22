package main

import (
	"context"
	"flag"
	"fmt"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"github.com/hotwa/acp-mcpd/internal/audit"
	"github.com/hotwa/acp-mcpd/internal/config"
	"github.com/hotwa/acp-mcpd/internal/isolation"
	"github.com/hotwa/acp-mcpd/internal/jobs"
	"github.com/hotwa/acp-mcpd/internal/mcpserver"
)

func main() {
	cfgPath := flag.String("config", "/data/agents/acp-mcpd/config/config.json", "path to JSON config")
	requireData := flag.String("require-mount", "/data", "block device ext4/f2fs mount required (empty to disable in tests)")
	flag.Parse()

	if *requireData != "" {
		if err := isolation.CheckDataMounted("/proc/mounts", *requireData); err != nil {
			fmt.Fprintf(os.Stderr, "acp-mcpd: fail-closed: %v\n", err)
			os.Exit(1)
		}
	}

	cfg, tok, err := config.Load(*cfgPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "acp-mcpd: config error: %v\n", err)
		os.Exit(1)
	}
	aud, err := audit.New(cfg.Audit.Path, cfg.Audit.MaxBytes, tok)
	if err != nil {
		fmt.Fprintf(os.Stderr, "acp-mcpd: audit error: %v\n", err)
		os.Exit(1)
	}
	mgr := jobs.NewManager(cfg, aud)
	handler := mcpserver.NewHandler(cfg, mgr, aud, tok)
	httpSrv := &http.Server{
		Addr:              cfg.Server.Listen,
		Handler:           handler,
		ReadHeaderTimeout: 10 * time.Second,
		WriteTimeout:      30 * time.Second,
		IdleTimeout:       60 * time.Second,
	}

	sigCh := make(chan os.Signal, 2)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)
	go func() {
		<-sigCh
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_ = httpSrv.Shutdown(ctx)
		mgr.Shutdown(8 * time.Second)
	}()

	aud.Log(audit.Event{Event: "server_start", Outcome: "ok", Meta: map[string]any{"listen": cfg.Server.Listen, "cgroup_enabled": cfg.Cgroup.Enabled, "credential_mode": cfg.Security.CredentialMode}})
	fmt.Fprintf(os.Stderr, "acp-mcpd 0.1.1 listening on %s%s\n", cfg.Server.Listen, cfg.Server.Path)
	if err := httpSrv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
		fmt.Fprintf(os.Stderr, "acp-mcpd: serve error: %v\n", err)
		os.Exit(1)
	}
}
