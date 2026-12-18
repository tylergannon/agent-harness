//go:build unix

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

func TestForegroundDeathCancelsNativeProcessBeforeClose(t *testing.T) {
	root := t.TempDir()
	bin := filepath.Join(root, "agent")
	if log, err := exec.Command("go", "build", "-o", bin, ".").CombinedOutput(); err != nil {
		t.Fatalf("build: %v\n%s", err, log)
	}
	fixture := `#!/bin/sh
echo '{"event":"init","conversation_id":"orphan-test"}'
echo $$ > "$NATIVE_PID"
exec sleep 60
`
	if err := os.WriteFile(filepath.Join(root, "agy"), []byte(fixture), 0700); err != nil {
		t.Fatal(err)
	}
	pidFile := filepath.Join(root, "pid")
	t.Setenv("NATIVE_PID", pidFile)
	t.Setenv("PATH", root+string(os.PathListSeparator)+os.Getenv("PATH"))
	state := filepath.Join(root, "retained")
	t.Setenv("AGENT_STATE_DIR", state)
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	cmd := exec.CommandContext(ctx, bin, "--provider", "agy", "--model", "fixture", "wait")
	var diag bytes.Buffer
	cmd.Stderr = &diag
	cmd.WaitDelay = 5 * time.Second
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = cmd.Process.Kill() })
	var nativePID int
	for nativePID == 0 {
		raw, _ := os.ReadFile(pidFile)
		nativePID, _ = strconv.Atoi(strings.TrimSpace(string(raw)))
		if ctx.Err() != nil {
			t.Fatal("native process did not start")
		}
		time.Sleep(10 * time.Millisecond)
	}
	if err := cmd.Process.Kill(); err != nil {
		t.Fatal(err)
	}
	_ = cmd.Wait()
	if err := syscall.Kill(nativePID, 0); !errors.Is(err, syscall.ESRCH) {
		t.Fatalf("native process %d survived foreground SIGKILL: %v", nativePID, err)
	}
	id := strings.TrimPrefix(strings.Split(diag.String(), "\n")[0], "Session: ")
	if !sessionID.MatchString(id) {
		t.Fatal(diag.String())
	}
	if !strings.Contains(diag.String(), "start a new session") {
		t.Fatalf("missing interrupted first-turn instruction: %s", &diag)
	}
	if log, err := exec.CommandContext(ctx, bin, "--close", id).CombinedOutput(); err != nil {
		t.Fatalf("close: %v %s", err, log)
	}
}

func TestOrphanedNativeTurnStillExcludesClose(t *testing.T) {
	root := t.TempDir()
	bin := filepath.Join(root, "agent")
	if log, err := exec.Command("go", "build", "-o", bin, ".").CombinedOutput(); err != nil {
		t.Fatalf("build: %v %s", err, log)
	}
	script := `#!/bin/sh
echo '{"event":"init","conversation_id":"orphan"}'
echo "$PPID $$" > "$PIDS"
exec sleep 60
`
	if err := os.WriteFile(filepath.Join(root, "agy"), []byte(script), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", root+string(os.PathListSeparator)+os.Getenv("PATH"))
	claudeScript := `#!/bin/sh
if [ "$1" = "--version" ]; then echo "1.0.0"; exit; fi
exec "$FIXTURE_TEST_BINARY" -test.run=TestClaudeProcessFixture --
`
	if err := os.WriteFile(filepath.Join(root, "claude"), []byte(claudeScript), 0700); err != nil {
		t.Fatal(err)
	}
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	t.Setenv("FIXTURE_TEST_BINARY", exe)
	for _, mode := range []string{"owner", "group", "claude-owner", "claude-error"} {
		t.Run(mode, func(t *testing.T) {
			state := t.TempDir()
			pids := filepath.Join(state, "pids")
			t.Setenv("AGENT_STATE_DIR", state)
			t.Setenv("PIDS", pids)
			t.Setenv("CLAUDE_FIXTURE_BACKGROUND", strconv.FormatBool(mode == "claude-error"))
			provider := "agy"
			if strings.HasPrefix(mode, "claude-") {
				provider = "claude"
			}
			cmd := exec.Command(bin, "--provider", provider, "--model", "fixture", "wait")
			cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
			var diag bytes.Buffer
			cmd.Stderr = &diag
			if err := cmd.Start(); err != nil {
				t.Fatal(err)
			}
			defer func() { _ = cmd.Process.Kill() }()
			var owner, native int
			deadline := time.Now().Add(5 * time.Second)
			for {
				raw, _ := os.ReadFile(pids)
				if _, e := fmt.Sscan(string(raw), &owner, &native); e == nil {
					break
				}
				if time.Now().After(deadline) {
					t.Fatal("no native pid")
				}
				time.Sleep(10 * time.Millisecond)
			}
			// Both PIDs are witnessed in this isolated test, while the child is alive.
			defer func() { _ = syscall.Kill(native, syscall.SIGKILL) }()
			target := owner
			if mode == "group" {
				target = -cmd.Process.Pid
			}
			if mode != "claude-error" {
				if err := syscall.Kill(target, syscall.SIGKILL); err != nil {
					t.Fatal(err)
				}
			}
			_ = cmd.Wait()
			id := strings.TrimPrefix(strings.Split(diag.String(), "\n")[0], "Session: ")
			if !sessionID.MatchString(id) {
				t.Fatal(diag.String())
			}
			for _, args := range [][]string{{"--close", id}, {"--resume", id, "again"}} {
				log, err := exec.Command(bin, args...).CombinedOutput()
				if err == nil || !bytes.Contains(log, []byte("active operation")) {
					t.Fatalf("native still working, command %v: %v %s", args, err, log)
				}
			}
			if err := syscall.Kill(native, syscall.SIGKILL); err != nil {
				t.Fatal(err)
			}
			deadline = time.Now().Add(3 * time.Second)
			for {
				log, err := exec.Command(bin, "--close", id).CombinedOutput()
				if err == nil {
					break
				}
				if time.Now().After(deadline) {
					t.Fatalf("close after native exit: %v %s", err, log)
				}
				time.Sleep(10 * time.Millisecond)
			}
		})
	}
}

// The Claude SDK connects over stdio. Reply to its initialization request
// before simulating an active native turn, in exactly the process it spawned.
func TestClaudeProcessFixture(t *testing.T) {
	if os.Getenv("FIXTURE_TEST_BINARY") == "" {
		return
	}
	d := json.NewDecoder(os.Stdin)
	e := json.NewEncoder(os.Stdout)
	for {
		var msg struct {
			Type    string `json:"type"`
			Request string `json:"request_id"`
		}
		if err := d.Decode(&msg); err != nil {
			os.Exit(0)
		}
		switch msg.Type {
		case "control_request":
			if err := e.Encode(map[string]any{"type": "control_response", "response": map[string]any{"subtype": "success", "request_id": msg.Request, "response": map[string]any{}}}); err != nil {
				os.Exit(1)
			}
		case "user":
			if os.Getenv("CLAUDE_FIXTURE_BACKGROUND") == "true" {
				child := exec.Command("sleep", "60")
				if err := child.Start(); err != nil {
					os.Exit(1)
				}
				if err := os.WriteFile(os.Getenv("PIDS"), []byte(fmt.Sprintf("%d %d", os.Getppid(), child.Process.Pid)), 0600); err != nil {
					os.Exit(1)
				}
				os.Exit(0) // Native stream ended before a result, leaving a grandchild.
			}
			if err := os.WriteFile(os.Getenv("PIDS"), []byte(fmt.Sprintf("%d %d", os.Getppid(), os.Getpid())), 0600); err != nil {
				os.Exit(1)
			}
			time.Sleep(time.Minute)
			os.Exit(0)
		}
	}
}
