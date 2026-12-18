package pi

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/tylergannon/agent-harness-go/internal/checkpoint"
)

func TestExecutorForkHistorySurvivesParentClose(t *testing.T) {
	var turns int
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if serveRouterModels(w, r) {
			return
		}
		raw, _ := io.ReadAll(r.Body)
		turns++
		if turns == 2 && !strings.Contains(string(raw), "REMEMBER611") {
			t.Error("restored fork lost prior conversation")
		}
		writeFakeCompletion(w, "answer", 1)
	}))
	defer server.Close()
	cfg := Config{Endpoint: server.URL + "/v1", APIKey: func() string { return "fake-router-key" }}
	a := newAdapter(cfg)
	parent, err := a.CreateSession(t.Context(), "diffusion/deepseek-4.1-flash", "", t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	if _, err = a.RunTurn(t.Context(), parent, "REMEMBER611", nil, nil); err != nil {
		t.Fatal(err)
	}
	child, err := a.Fork(t.Context(), parent)
	if err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(t.TempDir(), "native.json")
	if err = a.SaveSession(t.Context(), child, path); err != nil {
		t.Fatal(err)
	}
	if err = a.DetachSession(t.Context(), child); err != nil {
		t.Fatal(err)
	}
	if err = a.Close(t.Context(), parent); err != nil {
		t.Fatal(err)
	}
	restored := newAdapter(cfg)
	id, err := restored.LoadSession(t.Context(), path, false)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = restored.RunTurn(t.Context(), id, "continue", nil, nil); err != nil {
		t.Fatal(err)
	}
	state, err := restored.session(id)
	if err != nil {
		t.Fatal(err)
	}
	root := state.root
	if err = restored.Close(context.Background(), id); err != nil {
		t.Fatal(err)
	}
	if _, err = os.Stat(root); !os.IsNotExist(err) {
		t.Fatalf("closed session root remains: %v", err)
	}
}
func TestExecutorCanCloseSessionBeforeFirstNativeTurn(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !serveRouterModels(w, r) {
			t.Error("unexpected model call")
		}
	}))
	defer server.Close()
	cfg := Config{Endpoint: server.URL + "/v1", APIKey: func() string { return "fake-router-key" }}
	a := newAdapter(cfg)
	id, err := a.CreateSession(t.Context(), "diffusion/deepseek-4.1-flash", "", t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	state, _ := a.session(id)
	root := state.root
	path := filepath.Join(t.TempDir(), "native.json")
	if err = a.SaveSession(t.Context(), id, path); err != nil {
		t.Fatal(err)
	}
	if err = a.DetachSession(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	restored := newAdapter(cfg)
	id, err = restored.LoadSession(t.Context(), path, false)
	if err != nil {
		t.Fatal(err)
	}
	if err = restored.Close(t.Context(), id); err != nil {
		t.Fatal(err)
	}
	if _, err = os.Stat(root); !os.IsNotExist(err) {
		t.Fatalf("closed session root remains: %v", err)
	}
}

func TestReadOnlyToolSelectionSurvivesForkAndReload(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if !serveRouterModels(w, r) {
			writeFakeCompletion(w, "hello", 1)
		}
	}))
	defer server.Close()
	cfg := Config{Endpoint: server.URL + "/v1", APIKey: func() string { return "fake-router-key" }, Tools: []string{"read"}}
	a := newAdapter(cfg)
	ctx := t.Context()
	parent, err := a.CreateSession(ctx, "diffusion/deepseek-4.1-flash", "", t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer a.Close(ctx, parent)
	if _, err = a.RunTurn(ctx, parent, "hello", nil, nil); err != nil {
		t.Fatal(err)
	}
	child, err := a.Fork(ctx, parent)
	if err != nil {
		t.Fatal(err)
	}
	assertTools := func(a *Adapter, id string) {
		t.Helper()
		s, err := a.session(id)
		if err != nil {
			t.Fatal(err)
		}
		s.session.SetActiveToolsByName([]string{"read", "bash", "edit"})
		if got := s.session.GetActiveToolNames(); !slices.Equal(got, []string{"read"}) {
			t.Fatalf("tools = %v", got)
		}
	}
	assertTools(a, child)
	path := filepath.Join(t.TempDir(), "native.json")
	if err = a.SaveSession(ctx, child, path); err != nil {
		t.Fatal(err)
	}
	if err = a.DetachSession(ctx, child); err != nil {
		t.Fatal(err)
	}
	if _, err = newAdapter(Config{Endpoint: cfg.Endpoint, APIKey: cfg.APIKey}).LoadSession(ctx, path, false); err == nil {
		t.Fatal("unrestricted reload admitted")
	}
	b := newAdapter(cfg)
	id, err := b.LoadSession(ctx, path, false)
	if err != nil {
		t.Fatal(err)
	}
	defer b.Close(ctx, id)
	assertTools(b, id)
}

func TestRetainedModeControlsPiDispatch(t *testing.T) {
	const model = "diffusion/deepseek-4.1-flash"
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if serveRouterModels(w, r) {
			return
		}
		var body struct {
			Messages []struct {
				Role    string
				Content json.RawMessage
			}
			Tools []struct {
				Function struct{ Name string }
			}
		}
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
			http.Error(w, "unexpected model request", http.StatusBadRequest)
			return
		}
		var prompt string
		for _, message := range body.Messages {
			if message.Role == "user" {
				if json.Unmarshal(message.Content, &prompt) != nil {
					var parts []struct{ Text string }
					if json.Unmarshal(message.Content, &parts) == nil && len(parts) != 0 {
						prompt = parts[0].Text
					}
				}
			}
		}
		plan := prompt == "restricted"
		tools := []string{}
		for _, tool := range body.Tools {
			tools = append(tools, tool.Function.Name)
		}
		want := []string{"bash", "edit", "read", "write"}
		if plan {
			want = []string{"find", "grep", "ls", "read"}
		}
		slices.Sort(tools)
		if !slices.Equal(tools, want) {
			t.Errorf("%s inventory = %v, want %v", prompt, tools, want)
		}
		if last := body.Messages[len(body.Messages)-1]; last.Role == "tool" {
			if got := strings.Contains(string(last.Content), "Tool write not found"); got != plan {
				t.Errorf("%s dispatch result = %q", prompt, last.Content)
			}
			writeFakeCompletion(w, "done", 1)
			return
		}
		args, _ := json.Marshal(map[string]string{"path": prompt + ".txt", "content": "written"})
		call := map[string]any{"index": 0, "id": "write-" + prompt, "type": "function",
			"function": map[string]string{"name": "write", "arguments": string(args)}}
		chunk := map[string]any{"id": "completion-" + prompt, "object": "chat.completion.chunk",
			"model": "deepseek-4.1-flash", "created": 1, "choices": []any{map[string]any{
				"index": 0, "delta": map[string]any{"role": "assistant", "tool_calls": []any{call}}, "finish_reason": "tool_calls",
			}}}
		raw, _ := json.Marshal(chunk)
		w.Header().Set("Content-Type", "text/event-stream")
		_, _ = fmt.Fprintf(w, "data: %s\n\ndata: [DONE]\n\n", raw)
	}))
	defer server.Close()

	workspace := t.TempDir()
	nativePath := filepath.Join(t.TempDir(), "native.json")
	cfg := Config{Endpoint: server.URL + "/v1", APIKey: func() string { return "fake-router-key" }, SessionDir: t.TempDir()}
	ctx := t.Context()
	var nativeID string
	turn := func(mode, prompt string) {
		t.Helper()
		a, err := NewForMode(mode, cfg)
		if err != nil {
			t.Fatal(err)
		}
		adapter := a.(*Adapter)
		var id string
		if nativeID == "" {
			id, err = adapter.CreateSession(ctx, model, "", workspace)
		} else {
			id, err = adapter.LoadSession(ctx, nativePath, false)
		}
		if err != nil {
			t.Fatal(err)
		}
		state, err := adapter.session(id)
		if err != nil {
			t.Fatal(err)
		}
		if nativeID != "" && state.nativeID != nativeID {
			t.Fatal("native conversation changed")
		}
		nativeID = state.nativeID
		if result, err := adapter.RunTurn(ctx, id, prompt, nil, nil); err != nil || string(result.Output) != `"done"` {
			t.Fatalf("%s output = %s, %v", prompt, result.Output, err)
		}
		if err := adapter.SaveSession(ctx, id, nativePath); err != nil {
			t.Fatal(err)
		}
		if err := adapter.DetachSession(ctx, id); err != nil {
			t.Fatal(err)
		}
	}
	turn("run", "initial")
	turn("plan", "restricted")
	turn("run", "restored")
	for _, name := range []string{"initial.txt", "restored.txt"} {
		if value, err := os.ReadFile(filepath.Join(workspace, name)); err != nil || string(value) != "written" {
			t.Errorf("%s = %q, %v", name, value, err)
		}
	}
	if _, err := os.Stat(filepath.Join(workspace, "restricted.txt")); !os.IsNotExist(err) {
		t.Fatalf("plan write reached the filesystem: %v", err)
	}
}

func TestLegacyCheckpointDoesNotInheritFreshRouter(t *testing.T) {
	t.Setenv("DIFFUSION_API_KEY", "")
	t.Setenv("TEAM_LLM_KEY", "fixture")
	path := filepath.Join(t.TempDir(), "native.json")
	if err := checkpoint.Write(path, savedSession{ID: "legacy", Model: "diffusion/fixture"}); err != nil {
		t.Fatal(err)
	}
	a := newAdapter(Config{Router: &Router{BaseURL: "https://fixture.invalid/v1", APIKeyEnv: "TEAM_LLM_KEY"}})
	if _, err := a.LoadSession(t.Context(), path, false); err == nil || !strings.Contains(err.Error(), "DIFFUSION_API_KEY") {
		t.Fatalf("legacy checkpoint did not stay on its credential route: %v", err)
	}
}
