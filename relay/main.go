package main

import (
	"context"
	"crypto/tls"
	"errors"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"
)

// version is the relay build version. Build scripts override it with
// -ldflags "-X main.version=<version>"; a plain `go build` keeps "dev".
var version = "dev"

func main() {
	os.Exit(runServer(os.Args[1:], os.Stdout))
}

// runServer parses args, prints the version when -version is given, and
// otherwise runs the relay server until it fails or receives SIGINT/SIGTERM.
// It returns the process exit code.
func runServer(args []string, stdout io.Writer) int {
	cfg := DefaultConfig()

	flags := flag.NewFlagSet("koala-relay", flag.ContinueOnError)
	flags.StringVar(&cfg.ListenAddr, "listen", cfg.ListenAddr, "TCP listen address")
	flags.StringVar(&cfg.PathPrefix, "path-prefix", cfg.PathPrefix, "HTTP URL path prefix")
	flags.StringVar(&cfg.TokenFile, "token-file", "", "Path to bearer token file (one token per line)")
	flags.StringVar(&cfg.TLSCertFile, "tls-cert", "", "Path to TLS certificate file")
	flags.StringVar(&cfg.TLSKeyFile, "tls-key", "", "Path to TLS private key file")
	flags.DurationVar(&cfg.StatsInterval, "stats-interval", cfg.StatsInterval, "Periodic traffic summary log interval")
	flags.DurationVar(&cfg.PairTimeout, "pair-timeout", cfg.PairTimeout, "Maximum time a phone waits for a standby Mac")
	flags.DurationVar(&cfg.WriteTimeout, "write-timeout", cfg.WriteTimeout, "Maximum time a single outbound frame write may block before closing with 4413")
	flags.Int64Var(&cfg.MaxMessageBytes, "max-message-bytes", cfg.MaxMessageBytes, "Maximum allowed single WebSocket message size in bytes")
	flags.Int64Var(&cfg.MaxBacklogBytes, "max-backlog-bytes", cfg.MaxBacklogBytes, "Hard upper bound on single-direction pending bytes")
	showVersion := flags.Bool("version", false, "Print version and exit")
	if err := flags.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return 2
	}
	if *showVersion {
		fmt.Fprintln(stdout, version)
		return 0
	}

	logger := NewLogger(stdout)

	if err := validateStartupConfig(cfg); err != nil {
		logger.LogSystem("error", "invalid_config", err.Error())
		return 2
	}

	tokenStore, tokenCount, err := NewTokenStore(cfg.TokenFile)
	if err != nil {
		logger.LogSystem("error", "token_load_failed", err.Error())
		return 1
	}
	if !tokenStore.Enabled() {
		logger.LogSystem(
			"warn",
			"auth_disabled",
			"WARNING: --token-file is not configured; relay accepts unauthenticated connections (for internal testing only)",
		)
	} else if tokenCount == 0 {
		logger.LogSystem(
			"warn",
			"empty_token_file",
			"WARNING: --token-file contains zero tokens; all client handshakes will be rejected with HTTP 401",
		)
	}

	relayServer := NewServer(cfg, tokenStore, logger)

	appCtx, cancelApp := context.WithCancel(context.Background())
	defer cancelApp()

	relayServer.StartStatsLoop(appCtx)

	sighupCh := make(chan os.Signal, 1)
	signal.Notify(sighupCh, syscall.SIGHUP)
	go handleReloadSignals(appCtx, sighupCh, tokenStore, logger)

	httpServer := &http.Server{
		Addr:              cfg.ListenAddr,
		Handler:           relayServer,
		ReadHeaderTimeout: 10 * time.Second,
	}
	if cfg.TLSCertFile != "" {
		httpServer.TLSConfig = &tls.Config{
			MinVersion: tls.VersionTLS12,
		}
	}

	logger.LogEntry(SystemLogEntry{
		Type:    "system",
		Level:   "info",
		Time:    time.Now().UTC().Format(time.RFC3339),
		Event:   "server_starting",
		Listen:  cfg.ListenAddr,
		Prefix:  normalizePathPrefix(cfg.PathPrefix),
		Tokens:  tokenCount,
		Version: version,
	})

	serveErrCh := make(chan error, 1)
	go func() {
		var serveErr error
		if cfg.TLSCertFile != "" && cfg.TLSKeyFile != "" {
			serveErr = httpServer.ListenAndServeTLS(cfg.TLSCertFile, cfg.TLSKeyFile)
		} else {
			serveErr = httpServer.ListenAndServe()
		}
		if serveErr != nil && !errors.Is(serveErr, http.ErrServerClosed) {
			serveErrCh <- serveErr
			return
		}
		serveErrCh <- nil
	}()

	stopCh := make(chan os.Signal, 1)
	signal.Notify(stopCh, syscall.SIGINT, syscall.SIGTERM)

	select {
	case serveErr := <-serveErrCh:
		if serveErr != nil {
			logger.LogSystem("error", "listen_failed", serveErr.Error())
			return 1
		}
	case sig := <-stopCh:
		logger.LogSystem("info", "server_stopping", fmt.Sprintf("received signal: %s", sig.String()))
		cancelApp()

		shutdownCtx, cancelShutdown := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancelShutdown()

		_ = httpServer.Shutdown(shutdownCtx)
		_ = relayServer.Shutdown(shutdownCtx)
		<-serveErrCh
	}
	return 0
}

func validateStartupConfig(cfg Config) error {
	if (cfg.TLSCertFile == "") != (cfg.TLSKeyFile == "") {
		return errors.New("both --tls-cert and --tls-key must be provided together")
	}
	if cfg.PairTimeout <= 0 {
		return errors.New("--pair-timeout must be positive")
	}
	if cfg.WriteTimeout <= 0 {
		return errors.New("--write-timeout must be positive")
	}
	if cfg.MaxMessageBytes <= 0 {
		return errors.New("--max-message-bytes must be positive")
	}
	if cfg.MaxBacklogBytes <= 0 {
		return errors.New("--max-backlog-bytes must be positive")
	}
	return nil
}

func reloadTokenStore(tokenStore *TokenStore, logger *Logger) error {
	if !tokenStore.Enabled() {
		logger.LogSystem("warn", "token_reload_skipped", "received SIGHUP, but --token-file is not configured")
		return nil
	}
	count, err := tokenStore.Reload()
	if err != nil {
		logger.LogSystem("error", "token_reload_failed", err.Error())
		return err
	}
	logger.LogEntry(SystemLogEntry{
		Type:   "system",
		Level:  "info",
		Time:   time.Now().UTC().Format(time.RFC3339),
		Event:  "token_reloaded",
		Tokens: count,
	})
	return nil
}

func handleReloadSignals(
	ctx context.Context,
	sighupCh <-chan os.Signal,
	tokenStore *TokenStore,
	logger *Logger,
) {
	for {
		select {
		case <-ctx.Done():
			return
		case <-sighupCh:
			_ = reloadTokenStore(tokenStore, logger)
		}
	}
}
