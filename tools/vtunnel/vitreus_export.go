package main

// Vitreus: run cloudflared inside the app process as a c-shared library.

import "C"

import (
	"context"
	"net"
	"os"
	"strings"
	"sync"

	"github.com/prometheus/client_golang/prometheus"
	"github.com/urfave/cli/v2"
)

// HarmonyOS rejects SO_BROADCAST, which Go sets on every UDP socket, so DNS
// queries go over TCP to the nameservers from resolv.conf.
func init() {
	// cloudflared turns every failure (e.g. a 429 when requesting a quick tunnel)
	// into os.Exit(1), which would take the whole app down. Let main() return
	// instead; VitreusTunnelRunning then reports 0 and Ignis reports the failure.
	cli.OsExiter = func(int) {}

	dialer := &net.Dialer{}
	net.DefaultResolver = &net.Resolver{
		PreferGo: true,
		Dial: func(ctx context.Context, _, address string) (net.Conn, error) {
			return dialer.DialContext(ctx, "tcp", address)
		},
	}
}

var (
	vitreusShutdownC chan struct{}
	vitreusMu        sync.Mutex
	vitreusDone      chan struct{}
	vitreusRuns      int
)

// VitreusTunnelStart runs cloudflared with arguments separated by '\x1f'.
// Returns 0 when started, 1 when a tunnel is already running.
//
//export VitreusTunnelStart
func VitreusTunnelStart(args *C.char) C.int {
	vitreusMu.Lock()
	defer vitreusMu.Unlock()
	if vitreusDone != nil {
		select {
		case <-vitreusDone:
		default:
			return 1
		}
	}
	// main() registers collectors on the default registry; give each later run a fresh one.
	if vitreusRuns > 0 {
		registry := prometheus.NewRegistry()
		prometheus.DefaultRegisterer = registry
		prometheus.DefaultGatherer = registry
	}
	vitreusRuns++
	os.Args = append([]string{"cloudflared"}, strings.Split(C.GoString(args), "\x1f")...)
	done := make(chan struct{})
	vitreusDone = done
	go func() {
		defer close(done)
		main()
	}()
	return 0
}

// VitreusTunnelStop asks the running tunnel to shut down gracefully.
//
//export VitreusTunnelStop
func VitreusTunnelStop() {
	vitreusMu.Lock()
	defer vitreusMu.Unlock()
	if vitreusShutdownC != nil {
		select {
		case <-vitreusShutdownC:
		default:
			close(vitreusShutdownC)
		}
	}
}

// VitreusTunnelRunning reports whether cloudflared's main is still running.
//
//export VitreusTunnelRunning
func VitreusTunnelRunning() C.int {
	vitreusMu.Lock()
	defer vitreusMu.Unlock()
	if vitreusDone == nil {
		return 0
	}
	select {
	case <-vitreusDone:
		return 0
	default:
		return 1
	}
}
