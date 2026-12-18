package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"net"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"syscall"
	"testing"
)

type routerFixtureTransport http.HandlerFunc

func (transport routerFixtureTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	record := httptest.NewRecorder()
	http.HandlerFunc(transport).ServeHTTP(record, request)
	return record.Result(), nil
}

func TestCustomRouterContinuation(t *testing.T) {
	runRouterContract(t, "")
}

func TestCustomRouterProcessContinuation(t *testing.T) {
	binary := os.Getenv("AGENT_TEST_BINARY")
	if binary == "" {
		t.Skip("set AGENT_TEST_BINARY to qualify the installed CLI across processes")
	}
	runRouterContract(t, binary)
}

func runRouterContract(t *testing.T, binary string) {
	t.Helper()
	const model = "diffusion/Team/Exact"
	const firstKey, rotatedKey = "fixture-first-credential-4X", "fixture-rotated-credential-3Z"
	const envKey = "AGENT_TEST_ROUTER_KEY"
	const toolResult = "ORBIT-FIXTURE-42"
	var requests atomic.Int32
	handler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		n := requests.Add(1)
		key := firstKey
		if n >= 3 {
			key = rotatedKey
		}
		if r.Method != "POST" || r.URL.Path != "/gateway/v1/chat/completions" || r.Header.Get("Authorization") != "Bearer "+key {
			t.Error("unexpected router destination, method, or authorization")
			http.Error(w, "invalid request", http.StatusBadRequest)
			return
		}
		var request struct {
			Model     string `json:"model"`
			Stream    bool   `json:"stream"`
			MaxTokens int    `json:"max_tokens"`
			Messages  []struct {
				Role       string          `json:"role"`
				Content    json.RawMessage `json:"content"`
				ToolCallID string          `json:"tool_call_id"`
			} `json:"messages"`
		}
		if err := json.NewDecoder(r.Body).Decode(&request); err != nil || request.Model != model || !request.Stream || request.MaxTokens != 1024 {
			t.Errorf("custom Chat Completions request shape: %v", err)
			http.Error(w, "invalid request", http.StatusBadRequest)
			return
		}
		w.Header().Set("Content-Type", "text/event-stream")
		if n == 1 {
			fmt.Fprint(w, "data: "+`{"id":"chat-1","model":"diffusion/Team/Exact","choices":[{"index":0,"delta":{"role":"assistant","tool_calls":[{"index":0,"id":"call_read","type":"function","function":{"name":"read","arguments":"{\"path\":\"seed.txt\"}"}}]},"finish_reason":"tool_calls"}]}`+"\n\ndata: [DONE]\n\n")
			return
		}
		found := false
		for _, message := range request.Messages {
			if message.Role == "tool" && bytes.Contains(message.Content, []byte(toolResult)) && message.ToolCallID == "call_read" {
				found = true
			}
		}
		if !found {
			t.Error("tool result absent from subsequent request")
		}
		fmt.Fprintf(w, "data: {\"id\":\"chat-%d\",\"choices\":[{\"index\":0,\"delta\":{\"content\":%q},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n", n, toolResult)
	})
	endpoint := "https://fixture.invalid/gateway/v1"
	if binary == "" {
		old := http.DefaultTransport
		http.DefaultTransport = routerFixtureTransport(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Host != "fixture.invalid" {
				t.Error("request escaped the configured router")
			}
			handler.ServeHTTP(w, r)
		})
		t.Cleanup(func() { http.DefaultTransport = old })
	} else {
		listener, err := net.Listen("tcp", "127.0.0.1:0")
		if errors.Is(err, syscall.EPERM) || errors.Is(err, syscall.EACCES) {
			t.Skipf("loopback socket permission: %v", err)
		}
		if err != nil {
			t.Fatal(err)
		}
		server := &http.Server{Handler: handler}
		go server.Serve(listener)
		t.Cleanup(func() { _ = server.Close() })
		endpoint = "http://" + listener.Addr().String() + "/gateway/v1"
	}
	home, work, state := t.TempDir(), t.TempDir(), t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	t.Setenv("AGENT_STATE_DIR", state)
	t.Setenv("DIFFUSION_API_KEY", "fixture-never-forward-diffusion")
	t.Setenv(envKey, "")
	if err := os.WriteFile(filepath.Join(work, "seed.txt"), []byte(toolResult), 0600); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(home, ".agent", "config.json")
	if err := os.Mkdir(filepath.Dir(path), 0700); err != nil {
		t.Fatal(err)
	}
	config := fmt.Sprintf(`{"router":"team","routers":{"team":{"baseURL":%q,"apiKeyEnv":%q}}}`, endpoint+"/", envKey)
	if err := os.WriteFile(path, []byte(config), 0600); err != nil {
		t.Fatal(err)
	}
	call := func(args ...string) (string, string, error) {
		var out, diag bytes.Buffer
		var err error
		if binary == "" {
			err = command(t.Context(), args, &out, &diag)
		} else {
			cmd := exec.CommandContext(t.Context(), binary, args...)
			cmd.Stdout, cmd.Stderr = &out, &diag
			err = cmd.Run()
		}
		for _, key := range []string{firstKey, rotatedKey} {
			if strings.Contains(out.String()+diag.String(), key) || (err != nil && strings.Contains(err.Error(), key)) {
				t.Fatal("key appeared in CLI output")
			}
		}
		return out.String(), diag.String(), err
	}
	if _, _, err := call("--explain", "--router", endpoint, "--model", model); err == nil {
		t.Fatal("one-off router accepted without a credential variable")
	}
	if _, _, err := call("--explain", "--router", "team", "--provider", "codex", "--model", model); err == nil {
		t.Fatal("router and Codex accepted together")
	}
	out, _, err := call("--explain", "--router", endpoint, "--api-key-env", envKey, "--model", model)
	var e explanation
	if err != nil || json.Unmarshal([]byte(out), &e) != nil || e.Router == nil || e.Router.BaseURL != endpoint || e.Provider != "pi" || e.Model != model || requests.Load() != 0 {
		t.Fatalf("offline custom selection failed: %v, %s", err, out)
	}

	args := []string{"--router", "team", "--model", model, "--workdir", work, "--mode", "plan", "Read seed.txt."}
	if _, diag, err := call(args...); err == nil || !strings.Contains(errorText(diag, err), envKey) || requests.Load() != 0 {
		t.Fatalf("fresh missing credential: %v, requests %d", err, requests.Load())
	}
	t.Setenv(envKey, firstKey)
	out, diag, err := call(args...)
	id := strings.TrimPrefix(strings.Split(diag, "\n")[0], "Session: ")
	if err != nil || out != toolResult+"\n" || !sessionID.MatchString(id) || requests.Load() != 2 {
		t.Fatalf("tool turn: %q, %s, %v; requests %d", out, diag, err, requests.Load())
	}
	if err := os.WriteFile(path, []byte(`{"router":"broken"}`), 0600); err != nil {
		t.Fatal(err)
	}
	t.Setenv(envKey, "")
	if _, diag, err := call("--resume", id, "Continue."); err == nil || !strings.Contains(errorText(diag, err), envKey) || requests.Load() != 2 {
		t.Fatalf("resume missing credential: %v, requests %d", err, requests.Load())
	}
	t.Setenv(envKey, rotatedKey)
	out, _, err = call("--resume", id, "Continue.")
	if err != nil || out != toolResult+"\n" || requests.Load() != 3 {
		t.Fatalf("rotated continuation: %q, %v; requests %d", out, err, requests.Load())
	}
	t.Setenv(envKey, "")
	if _, diag, err := call("--close", id); err != nil || requests.Load() != 3 {
		t.Fatalf("offline close: %s %v, requests %d", diag, err, requests.Load())
	}
	if err := filepath.WalkDir(state, func(path string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() {
			return err
		}
		data, err := os.ReadFile(path)
		for _, key := range []string{firstKey, rotatedKey, os.Getenv("DIFFUSION_API_KEY")} {
			if bytes.Contains(data, []byte(key)) {
				t.Errorf("credential found in %s", entry.Name())
			}
		}
		return err
	}); err != nil {
		t.Fatal(err)
	}
}

func errorText(diag string, err error) string {
	if err != nil {
		return diag + err.Error()
	}
	return diag
}

// TestCustomRouterLiveTool qualifies the explicitly selected service using a
// harmless read. Its credentials and provider records stay in the test home.
func TestCustomRouterLiveTool(t *testing.T) {
	binary, endpoint := os.Getenv("AGENT_TEST_BINARY"), os.Getenv("AGENT_TEST_ROUTER")
	model, keyEnv := os.Getenv("AGENT_TEST_ROUTER_MODEL"), os.Getenv("AGENT_TEST_ROUTER_KEY_ENV")
	if binary == "" || endpoint == "" || model == "" || keyEnv == "" {
		t.Skip("set AGENT_TEST_BINARY, AGENT_TEST_ROUTER, AGENT_TEST_ROUTER_MODEL, and AGENT_TEST_ROUTER_KEY_ENV")
	}
	if os.Getenv(keyEnv) == "" {
		t.Fatalf("%s is empty", keyEnv)
	}
	home, work, state := t.TempDir(), t.TempDir(), t.TempDir()
	t.Setenv("HOME", home)
	t.Setenv("USERPROFILE", home)
	t.Setenv("AGENT_STATE_DIR", state)
	const value = "GATEWAY-FIXTURE-7291"
	if err := os.WriteFile(filepath.Join(work, "seed.txt"), []byte(value), 0600); err != nil {
		t.Fatal(err)
	}
	run := func(args ...string) (string, string, error) {
		cmd := exec.CommandContext(t.Context(), binary, args...)
		var out, diag bytes.Buffer
		cmd.Stdout, cmd.Stderr = &out, &diag
		err := cmd.Run()
		return out.String(), diag.String(), err
	}
	answer, diag, err := run("--router", endpoint, "--api-key-env", keyEnv, "--model", model,
		"--workdir", work, "--mode", "plan", "--timeout", "2m",
		"Use the read tool to read seed.txt in this workspace. Reply with its contents exactly.")
	id := diagnosticValue(diag, "Session: ")
	if sessionID.MatchString(id) {
		defer func() {
			if _, _, err := run("--close", id); err != nil {
				t.Error("close failed")
			}
		}()
	}
	if err != nil || strings.TrimSpace(answer) != value || !sessionID.MatchString(id) {
		t.Fatalf("live gateway did not complete the read and retained turn: %v", err)
	}
	path := diagnosticValue(diag, "Run: ")
	events, err := os.ReadFile(filepath.Join(path, "events.jsonl"))
	if err != nil || !bytes.Contains(events, []byte(`"type":"session.tool.success"`)) {
		t.Fatal("live gateway did not produce a successful tool event")
	}
	t.Logf("gateway model %s completed a streamed read tool turn", model)
}

func diagnosticValue(diag, prefix string) string {
	for line := range strings.SplitSeq(diag, "\n") {
		if value, ok := strings.CutPrefix(line, prefix); ok {
			return value
		}
	}
	return ""
}
