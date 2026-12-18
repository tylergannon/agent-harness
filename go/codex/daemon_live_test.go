package codex

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	harness "github.com/tylergannon/agent-harness-go"
)

// TestRunTurnAfterRedialResumesThread proves finding 1's fix live: killing
// the adapter's current WebSocket out from under it must not orphan a turn
// on a session that already exists. It talks to the machine's real shared
// `codex app-server` daemon (never restarting it) using the cheap model
// luna, so it only runs when explicitly requested:
//
//	GIMBAL_LIVE=1 go test ./codex -run TestRunTurnAfterRedialResumesThread -v
//
// Before the fix in adapter.conn/resumeThreads, the second turn below hangs
// until the bounded context expires: turn/start succeeds on the redialed
// connection, but that connection was never subscribed to the thread, so
// its notifications go nowhere and readTurn never sees turn/completed.
// After the fix, the redial resumes every known thread before handing the
// connection back, and the second turn returns text well within the bound.

// assertReconnectTranscript checks the retained run record used by the browser
// proof. The turn after the socket-only reconnect must still carry the daemon's
// exact raw response IDs, with the tool and final answer in distinct
// token-bearing response rows.

// current returns the adapter's shared connection without dialing.
func (a *adapter) current() *connection {
	a.connMu.Lock()
	defer a.connMu.Unlock()
	return a.sharedConn
}

func TestDetachedConversationResumesTheSameNativeThread(t *testing.T) {
	if os.Getenv("GIMBAL_LIVE") != "1" {
		t.Skip("set GIMBAL_LIVE=1 to run against the live codex app-server daemon")
	}
	workdir := t.TempDir()
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Minute)
	defer cancel()

	first := New(FullAccess).(*adapter)
	thread, err := first.CreateSession(ctx, liveLuna(t), "low", workdir)
	if err != nil {
		t.Fatal(err)
	}
	token := "cobalt-7319"
	if _, err := first.RunTurn(ctx, thread, "Remember the token "+token+". Reply only READY.", nil, func(harness.Event) error { return nil }); err != nil {
		t.Fatal(err)
	}
	beforeSocket, running, err := daemonStatus(ctx)
	if err != nil || !running {
		t.Fatalf("daemon after first turn: running=%t err=%v", running, err)
	}
	if err := first.DetachSession(ctx, thread); err != nil {
		t.Fatal(err)
	}

	second := New(FullAccess).(*adapter)
	if err := second.ResumeSession(ctx, thread, liveLuna(t), "low", workdir); err != nil {
		t.Fatal(err)
	}
	defer func() {
		if err := second.Close(context.Background(), thread); err != nil {
			t.Errorf("archive resumed test thread: %v", err)
		}
	}()
	result, err := second.RunTurn(ctx, thread, "What token did I ask you to remember? Reply with only the token.", nil, func(harness.Event) error { return nil })
	if err != nil {
		t.Fatal(err)
	}
	var answer string
	if err := json.Unmarshal(result.Output, &answer); err != nil {
		t.Fatal(err)
	}
	if strings.TrimSpace(answer) != token {
		t.Fatalf("resumed thread answered %q, want %q", answer, token)
	}
	afterSocket, running, err := daemonStatus(ctx)
	if err != nil || !running {
		t.Fatalf("daemon after resume: running=%t err=%v", running, err)
	}
	if beforeSocket != afterSocket {
		t.Fatalf("daemon socket changed from %s to %s", beforeSocket, afterSocket)
	}
	t.Logf("thread %s detached and resumed with native context; daemon socket stayed %s", thread, beforeSocket)
}

func loadedSet(t *testing.T, conn *connection) map[string]bool {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), requestTimeout)
	defer cancel()
	raw, err := conn.call(ctx, "thread/loaded/list", map[string]any{})
	if err != nil {
		t.Fatal(err)
	}
	set := map[string]bool{}
	for _, id := range loadedThreadIDs(raw) {
		set[id] = true
	}
	return set
}

// loadedThreadIDs decodes thread/loaded/list's result, whose entries have
// appeared as a bare id, {"id":...}, or {"thread":{"id":...}}.
func loadedThreadIDs(raw json.RawMessage) []string {
	var response struct {
		Data []json.RawMessage `json:"data"`
	}
	if json.Unmarshal(raw, &response) != nil {
		return nil
	}
	var ids []string
	for _, entry := range response.Data {
		if id, ok := decodeThreadEntry(entry); ok {
			ids = append(ids, id)
		}
	}
	return ids
}

func decodeThreadEntry(entry json.RawMessage) (string, bool) {
	var bare string
	if json.Unmarshal(entry, &bare) == nil && bare != "" {
		return bare, true
	}
	var withID struct {
		ID     string `json:"id"`
		Thread struct {
			ID string `json:"id"`
		} `json:"thread"`
	}
	if json.Unmarshal(entry, &withID) != nil {
		return "", false
	}
	if withID.ID != "" {
		return withID.ID, true
	}
	if withID.Thread.ID != "" {
		return withID.Thread.ID, true
	}
	return "", false
}

// managedDaemonPID identifies the process listening on the selected daemon socket.
func managedDaemonPID() (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), requestTimeout)
	defer cancel()
	socket, running, err := daemonStatus(ctx)
	if err != nil || !running {
		return "", fmt.Errorf("selected daemon status: running=%t: %w", running, err)
	}
	resolved, err := filepath.EvalSymlinks(socket)
	if err != nil {
		return "", fmt.Errorf("resolve daemon socket %s: %w", socket, err)
	}
	out, err := exec.CommandContext(ctx, "lsof", "-t", "--", resolved).Output()
	if err != nil {
		return "", fmt.Errorf("identify listener for %s: %w", socket, err)
	}
	pids := strings.Fields(string(out))
	if len(pids) != 1 {
		return "", fmt.Errorf("socket %s has %d owners: %v", socket, len(pids), pids)
	}
	return pids[0], nil
}

func liveLuna(t *testing.T) string {
	t.Helper()
	model := os.Getenv("CODEX_TEST_MODEL")
	if model == "" {
		t.Skip("set CODEX_TEST_MODEL for live tests")
	}
	return model
}

// Socket loss during an active tool uses the shared daemon without stopping or
// restarting it. The file effect precedes loss and must occur exactly once.

// TestSharedSessionsReleaseLive checks one connection survives one session's release.
func TestSharedSessionsReleaseLive(t *testing.T) {
	if os.Getenv("GIMBAL_LIVE") != "1" {
		t.Skip("set GIMBAL_LIVE=1")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Minute)
	defer cancel()
	ad := New(FullAccess).(*adapter)
	workdir, model := t.TempDir(), liveLuna(t)
	ids := make([]string, 2)
	for i := range ids {
		var err error
		ids[i], err = ad.CreateSession(ctx, model, "low", workdir)
		if err != nil {
			t.Fatal(err)
		}
	}
	defer func() {
		for _, id := range ids {
			if id != "" {
				_ = ad.Close(context.Background(), id)
			}
		}
	}()
	conn := ad.current()
	errs := make(chan error, 2)
	for _, id := range ids {
		go func(id string) {
			_, err := ad.RunTurn(ctx, id, "Reply briefly without tools.", nil, func(harness.Event) error { return nil })
			errs <- err
		}(id)
	}
	for range ids {
		if err := <-errs; err != nil {
			t.Fatal(err)
		}
	}
	if ad.current() != conn {
		t.Fatal("sessions did not share the connection")
	}
	if err := ad.Close(ctx, ids[0]); err != nil {
		t.Fatal(err)
	}
	ids[0] = ""
	if ad.current() != conn {
		t.Fatal("release interrupted remaining session")
	}
	if _, err := ad.RunTurn(ctx, ids[1], "Reply briefly without tools.", nil, func(harness.Event) error { return nil }); err != nil {
		t.Fatal(err)
	}
	if err := ad.Close(ctx, ids[1]); err != nil {
		t.Fatal(err)
	}
	ids[1] = ""
	if ad.current() != nil {
		t.Fatal("last release retained connection")
	}
	select {
	case <-conn.readerDone:
	case <-ctx.Done():
		t.Fatalf("connection reader did not stop: %v", ctx.Err())
	}
	conn.threadsMu.Lock()
	routes := len(conn.threads)
	conn.threadsMu.Unlock()
	if routes != 0 {
		t.Fatalf("retained %d routes", routes)
	}
}

// TestTerminalConnectionFailureLive disconnects only this adapter during a real tool turn.
func TestTerminalConnectionFailureLive(t *testing.T) {
	if os.Getenv("GIMBAL_LIVE") != "1" {
		t.Skip("set GIMBAL_LIVE=1")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Minute)
	defer cancel()
	ad := New(FullAccess).(*adapter)
	ad.recoveryDelay = 10 * time.Millisecond
	dir := t.TempDir()
	id, err := ad.CreateSession(ctx, liveLuna(t), "low", dir)
	if err != nil {
		t.Fatal(err)
	}
	// The induced release failure cannot archive; clean up only this test thread
	// using a separately owned connection after the assertions.
	defer func() {
		cleanupCtx, cancel := context.WithTimeout(context.Background(), requestTimeout)
		defer cancel()
		probe, err := connect(cleanupCtx, false)
		if err != nil {
			t.Errorf("connect for test thread cleanup: %v", err)
			return
		}
		defer probe.finishRead(errors.New("test cleanup ended"))
		if _, err := probe.call(cleanupCtx, "thread/archive", map[string]any{"threadId": id}); err != nil {
			t.Errorf("archive test thread: %v", err)
		}
	}()
	effect := filepath.Join(dir, "effect")
	conn := ad.current()
	redial := make(chan struct{}, 1)
	ad.dial = func(context.Context, bool) (*connection, error) {
		select {
		case redial <- struct{}{}:
		default:
		}
		return nil, errors.New("test-owned redial rejected")
	}
	turnCtx, cancelTurn := context.WithCancel(ctx)
	defer cancelTurn()
	done := make(chan error, 1)
	go func() {
		_, err := ad.RunTurn(turnCtx, id, "Run one shell command that appends one line EFFECT to the file named effect in the working directory and then sleeps 8 seconds. Do not repeat it.", nil, func(harness.Event) error { return nil })
		done <- err
	}()
	for {
		if raw, err := os.ReadFile(effect); err == nil && len(raw) > 0 {
			break
		}
		select {
		case err := <-done:
			t.Fatalf("turn ended before tool effect: %v", err)
		case <-ctx.Done():
			t.Fatal(ctx.Err())
		case <-time.After(20 * time.Millisecond):
		}
	}
	if err := conn.ws.CloseNow(); err != nil {
		t.Fatal(err)
	}
	select {
	case <-redial:
	case <-ctx.Done():
		t.Fatalf("recovery did not attempt redial: %v", ctx.Err())
	}
	// End this owner deliberately after observing recovery attempt the rejected
	// redial. Keep ctx alive for the separate release and cleanup assertions.
	cancelTurn()
	select {
	case err := <-done:
		var uncertain *harness.DeliveryUncertain
		if !errors.As(err, &uncertain) || !uncertain.Accepted {
			t.Fatalf("cancelled disconnected turn = %v, want accepted delivery uncertainty", err)
		}
		t.Logf("cancelled disconnected turn: %v", err)
	case <-time.After(30 * time.Second):
		t.Fatal("cancelled disconnected turn did not return")
	case <-ctx.Done():
		t.Fatalf("cancelled disconnected turn: %v", ctx.Err())
	}
	if err := ad.Close(ctx, id); err == nil {
		t.Fatal("release unexpectedly succeeded after rejecting redial")
	} else {
		t.Logf("release failure: %v", err)
	}
	if ad.current() != nil {
		t.Fatal("failed release retained connection")
	}
	select {
	case <-conn.readerDone:
	case <-ctx.Done():
		t.Fatalf("connection reader did not stop: %v", ctx.Err())
	}
	ad.mu.Lock()
	sessions := len(ad.sessions)
	ad.mu.Unlock()
	conn.threadsMu.Lock()
	routes := len(conn.threads)
	conn.threadsMu.Unlock()
	if sessions != 0 || routes != 0 {
		t.Fatalf("retained sessions=%d routes=%d", sessions, routes)
	}
	raw, err := os.ReadFile(effect)
	if err != nil || string(raw) != "EFFECT\n" {
		t.Fatalf("effect=%q: %v", raw, err)
	}
}

// TestSeparateClientsSurviveReleaseLive keeps one disposable client usable while another releases.
func TestSeparateClientsSurviveReleaseLive(t *testing.T) {
	if os.Getenv("GIMBAL_LIVE") != "1" {
		t.Skip("set GIMBAL_LIVE=1")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Minute)
	defer cancel()
	model, dir := liveLuna(t), t.TempDir()
	clients := []*adapter{New(FullAccess).(*adapter), New(FullAccess).(*adapter)}
	ids := make([]string, len(clients))
	defer func() {
		for i, id := range ids {
			if id != "" {
				cleanup, stop := context.WithTimeout(context.Background(), requestTimeout)
				if err := clients[i].Close(cleanup, id); err != nil {
					t.Errorf("cleanup client %d: %v", i, err)
				}
				stop()
			}
		}
	}()
	for i, ad := range clients {
		var err error
		ids[i], err = ad.CreateSession(ctx, model, "low", dir)
		if err != nil {
			t.Fatal(err)
		}
		if _, err := ad.RunTurn(ctx, ids[i], "Reply briefly without tools.", nil, func(harness.Event) error { return nil }); err != nil {
			t.Fatal(err)
		}
	}
	other := clients[1].current()
	if clients[0].current() == other {
		t.Fatal("adapters unexpectedly share a connection")
	}
	if err := clients[0].Close(ctx, ids[0]); err != nil {
		t.Fatal(err)
	}
	ids[0] = ""
	if clients[1].current() != other {
		t.Fatal("other client's connection changed during release")
	}
	if _, err := clients[1].RunTurn(ctx, ids[1], "Reply briefly without tools.", nil, func(harness.Event) error { return nil }); err != nil {
		t.Fatal(err)
	}
	if err := clients[1].Close(ctx, ids[1]); err != nil {
		t.Fatal(err)
	}
	ids[1] = ""
	if clients[0].current() != nil || clients[1].current() != nil {
		t.Fatal("clients retained their connections")
	}
}
