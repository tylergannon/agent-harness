package codexexec

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strconv"
	"strings"
	"time"

	harness "github.com/tylergannon/agent-harness-go"
)

const maxEventBytes = 32 << 20

func (a *Adapter) commandArgs(schemaPath string) []string {
	sandbox := "danger-full-access"
	if a.plan {
		sandbox = "read-only"
	}
	args := []string{"exec", "--skip-git-repo-check", "-C", a.session.Workdir, "--sandbox", sandbox}
	args = append(args, "--json", "--model", a.session.Model, "-c", "approval_policy=never")
	if a.session.Effort != "" {
		args = append(args, "-c", "model_reasoning_effort="+strconv.Quote(a.session.Effort))
	}
	if a.plan {
		args = append(args, "--ignore-user-config", "--ignore-rules",
			"--disable", "hooks", "--disable", "apps", "--disable", "plugins",
			"--disable", "multi_agent", "--disable", "multi_agent_v2",
			"--disable", "browser_use", "--disable", "browser_use_external", "--disable", "in_app_browser",
			"--disable", "image_generation", "--disable", "skill_mcp_dependency_install",
			"-c", "agents.enabled=false", "-c", "mcp_servers={}", "-c", "web_search=\"disabled\"")
	}
	if schemaPath != "" {
		args = append(args, "--output-schema", schemaPath)
	}
	args = append(args, a.args...)
	if a.session.NativeID != "" {
		return append(args, "resume", "--", a.session.NativeID, "-")
	}
	return append(args, "--", "-")
}

func (a *Adapter) run(ctx context.Context, prompt string, schema json.RawMessage, emit func(harness.Event) error) (harness.TurnResult, error) {
	var result harness.TurnResult
	var before os.FileInfo
	if a.session.NativeID != "" {
		before = a.session.rollout(false)
		if before == nil {
			return result, errors.New("retained Codex exec rollout is missing; no prompt was submitted")
		}
	}
	schemaPath := ""
	if len(schema) != 0 {
		f, err := os.CreateTemp("", "agent-codex-schema-*.json")
		if err != nil {
			return result, err
		}
		schemaPath = f.Name()
		defer os.Remove(schemaPath)
		_, err = f.Write(schema)
		if err = errors.Join(err, f.Close()); err != nil {
			return result, err
		}
	}
	cmd := a.command(ctx, a.commandArgs(schemaPath)...)
	cmd.Stdin = strings.NewReader(prompt)
	stream := turnStream{adapter: a, emit: emit}
	diagnostic := cappedDiagnostic{}
	cmd.Stdout, cmd.Stderr = &stream, &diagnostic
	cmd.WaitDelay = 5 * time.Second
	ownProcess(cmd)
	if err := cmd.Start(); err != nil {
		return result, fmt.Errorf("start Codex exec: %w", err)
	}
	waitErr := cmd.Wait()
	if diagnostic.Len() != 0 && emit != nil {
		data, _ := json.Marshal(diagnostic.String())
		stream.err = errors.Join(stream.err, emit(harness.Event{Type: "codex.exec.diagnostic", Data: data}))
	}
	if waitErr != nil && !stream.completed && stream.failure != "" {
		waitErr = fmt.Errorf("%w: %s", waitErr, stream.failure)
	}
	if waitErr != nil && diagnostic.Len() != 0 {
		waitErr = fmt.Errorf("%w: %s", waitErr, bytes.TrimSpace(diagnostic.Bytes()))
	}
	if stream.err != nil || len(stream.line) != 0 || !stream.threadStarted || !stream.turnStarted || !stream.completed || !stream.hasAnswer || waitErr != nil {
		err := errors.Join(ctx.Err(), waitErr, stream.err)
		if err == nil {
			err = errors.New("Codex exec did not return a complete JSONL answer and retained session")
		}
		requestID := a.session.NativeID
		if requestID == "" {
			requestID = localID
		}
		return result, &harness.DeliveryUncertain{RequestID: requestID, Accepted: stream.turnStarted, Err: fmt.Errorf("Codex exec protocol: %w", err)}
	}
	after := a.session.rollout(false)
	if after == nil || after.Size() == 0 || (before != nil && after.Size() == before.Size() && after.ModTime().Equal(before.ModTime())) {
		return result, &harness.DeliveryUncertain{RequestID: a.session.NativeID, Accepted: true,
			Err: errors.New("Codex exec reported a completed turn without a local retained rollout; check native arguments and configuration")}
	}
	if len(schema) == 0 {
		result.Output, _ = json.Marshal(stream.answer)
	} else {
		result.Output = json.RawMessage(stream.answer)
	}
	result.Usage = map[string]harness.Usage{a.session.Model: stream.usage}
	return result, harness.ValidateTurnResult(schema, result)
}

type cappedDiagnostic struct {
	bytes.Buffer
}

func (b *cappedDiagnostic) Write(p []byte) (int, error) {
	const limit = 16 << 10
	_, _ = b.Buffer.Write(p[:min(len(p), limit-b.Len())])
	return len(p), nil
}

type turnStream struct {
	adapter                                          *Adapter
	emit                                             func(harness.Event) error
	line                                             []byte
	threadStarted, turnStarted, completed, hasAnswer bool
	answer, failure                                  string
	usage                                            harness.Usage
	err                                              error
}

func (s *turnStream) Write(p []byte) (int, error) {
	n := len(p)
	for len(p) != 0 && s.err == nil {
		line, rest, found := bytes.Cut(p, []byte{'\n'})
		if len(s.line)+len(line) > maxEventBytes {
			s.err = errors.New("oversized Codex exec JSONL event")
			break
		}
		s.line = append(s.line, line...)
		if !found {
			break
		}
		s.err = s.event(s.line)
		s.line = s.line[:0]
		p = rest
	}
	return n, nil
}

func (s *turnStream) event(line json.RawMessage) error {
	var event struct {
		Type     string
		ThreadID string `json:"thread_id"`
		Message  string
		Error    struct{ Message string }
		Item     struct {
			Type string
			Text *string
		}
		Usage struct {
			Input      float64 `json:"input_tokens"`
			Cached     float64 `json:"cached_input_tokens"`
			Output     float64 `json:"output_tokens"`
			Reasoning  float64 `json:"reasoning_output_tokens"`
			CacheWrite float64 `json:"cache_write_input_tokens"`
		}
	}
	if err := json.Unmarshal(line, &event); err != nil || event.Type == "" {
		return errors.New("Codex exec stdout contained a non-protocol line")
	}
	session := s.adapter.session
	switch event.Type {
	case "thread.started":
		if s.threadStarted || !nativeID.MatchString(event.ThreadID) || (session.NativeID != "" && session.NativeID != event.ThreadID) {
			return errors.New("Codex exec returned an unexpected thread identity")
		}
		session.NativeID = event.ThreadID
		if s.adapter.path != "" {
			if err := s.adapter.SaveSession(context.Background(), localID, s.adapter.path); err != nil {
				return err
			}
		}
		s.threadStarted = true
	case "turn.started":
		if !s.threadStarted || s.turnStarted {
			return errors.New("Codex exec returned an unexpected turn start")
		}
		s.turnStarted = true
	case "item.completed":
		if event.Item.Type == "agent_message" && event.Item.Text != nil {
			s.answer, s.hasAnswer = *event.Item.Text, true
		}
	case "turn.completed":
		if !s.turnStarted || s.completed {
			return errors.New("Codex exec returned an unexpected turn completion")
		}
		s.completed = true
		s.usage.Tokens.Input = max(0, event.Usage.Input-event.Usage.Cached)
		s.usage.Tokens.Cache.Read = event.Usage.Cached
		s.usage.Tokens.Cache.Write = event.Usage.CacheWrite
		s.usage.Tokens.Reasoning = event.Usage.Reasoning
		s.usage.Tokens.Output = max(0, event.Usage.Output-event.Usage.Reasoning)
	case "turn.failed":
		s.failure = event.Error.Message
	case "error":
		s.failure = event.Message
	}
	if s.emit != nil {
		return s.emit(harness.Event{Type: event.Type, Data: bytes.Clone(line)})
	}
	return nil
}
