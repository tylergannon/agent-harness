package codex

import (
	"context"
	"errors"

	"github.com/tylergannon/agent-harness-go/internal/checkpoint"
)

type savedSession struct {
	CommonPolicy               bool     `json:",omitempty"`
	Sandbox                    *Sandbox `json:",omitempty"`
	ID, Model, Effort, Workdir string
}

// SaveSession persists native continuation information for the agent executor.
func (a *adapter) SaveSession(_ context.Context, id, path string) error {
	s, err := a.session(id)
	if err != nil {
		return err
	}
	return checkpoint.Write(path, savedSession{CommonPolicy: a.mode != "", Sandbox: &a.sandbox, ID: id, Model: s.model, Effort: s.effort, Workdir: s.workdir})
}

// LoadSession rebuilds adapter routing without starting or replaying a turn.
func (a *adapter) LoadSession(ctx context.Context, path string, closing bool) (string, error) {
	var saved savedSession
	if err := checkpoint.Read(path, &saved); err != nil {
		return "", err
	}
	if !closing && (saved.CommonPolicy != (a.mode != "") ||
		(!saved.CommonPolicy && saved.Sandbox != nil && *saved.Sandbox != a.sandbox)) {
		return "", errors.New("codex: session permissions differ from saved checkpoint")
	}
	if closing {
		a.mu.Lock()
		a.sessions[saved.ID] = &session{confirmArchive: true, model: saved.Model, effort: saved.Effort, workdir: saved.Workdir}
		a.mu.Unlock()
		return saved.ID, nil
	}
	err := a.ResumeSession(ctx, saved.ID, saved.Model, saved.Effort, saved.Workdir)
	return saved.ID, err
}
