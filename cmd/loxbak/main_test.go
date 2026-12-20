package main

import (
	"io"
	"net"
	"net/http"
	"strings"
	"testing"

	"loxbak/internal/api"
)

func TestListenAddr(t *testing.T) {
	valid := []struct{ host, want string }{
		{"", ":8080"},
		{"127.0.0.1", "127.0.0.1:8080"},
		{"::1", "[::1]:8080"},
		{"0.0.0.0", "0.0.0.0:8080"},
	}
	for _, c := range valid {
		got, err := listenAddr(c.host, "8080")
		if err != nil || got != c.want {
			t.Errorf("listenAddr(%q) = %q, %v; want %q", c.host, got, err, c.want)
		}
	}

	for _, host := range []string{"localhost", "0.0.0.0:80", "[::1]", "[::1]:80", " 127.0.0.1", "garbage", "example.com"} {
		_, err := listenAddr(host, "8080")
		if err == nil || !strings.Contains(err.Error(), "LISTEN_HOST") {
			t.Errorf("listenAddr(%q) error = %v; want an error naming LISTEN_HOST", host, err)
		}
	}
}

// TestServeOnLoopback starts the real server on 127.0.0.1 and a free port and
// reaches /api/health. The health route needs neither the DB nor the scheduler.
func TestServeOnLoopback(t *testing.T) {
	addr, err := listenAddr("127.0.0.1", "0")
	if err != nil {
		t.Fatal(err)
	}
	ln, err := net.Listen("tcp", addr)
	if err != nil {
		t.Fatal(err)
	}
	srv := api.New(nil, "test-key", "test-session", nil)
	go srv.Serve(ln)
	t.Cleanup(func() { srv.Shutdown(t.Context()) })

	if got := ln.Addr().(*net.TCPAddr).IP.String(); got != "127.0.0.1" {
		t.Fatalf("listening on %s; want 127.0.0.1", got)
	}
	resp, err := http.Get("http://" + ln.Addr().String() + "/api/health")
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	body, _ := io.ReadAll(resp.Body)
	if resp.StatusCode != http.StatusOK || string(body) != "ok" {
		t.Fatalf("GET /api/health = %d %q; want 200 \"ok\"", resp.StatusCode, body)
	}
}
