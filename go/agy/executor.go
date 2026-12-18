package agy

import (
	"context"
	"errors"
	"slices"

	"github.com/tylergannon/agent-harness-go/internal/checkpoint"
)

type savedSession struct {
	Permissions                                *Permissions `json:",omitempty"`
	Common                                     bool         `json:",omitempty"`
	ExtraArgs                                  []string     `json:",omitempty"`
	ID, Model, Effort, Workdir, ConversationID string
}

// SaveSession retains Antigravity's native conversation identity.
func (a *adapter) SaveSession(_ context.Context, id, path string) error {
	s, err := a.session(id)
	if err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	saved := savedSession{
		ID: id, Model: s.model, Effort: s.effort, Workdir: s.workdir, ConversationID: s.conversationID,
		Common: a.config.mode != "", ExtraArgs: a.config.extraArgs,
	}
	if !saved.Common {
		saved.Permissions = &a.config.permissions
	}
	return checkpoint.Write(path, saved)
}

// LoadSession rebuilds local routing without replaying a native prompt.
func (a *adapter) LoadSession(_ context.Context, path string, closing bool) (string, error) {
	var saved savedSession
	if err := checkpoint.Read(path, &saved); err != nil {
		return "", err
	}
	if !closing {
		if saved.Common != (a.config.mode != "") || !slices.Equal(saved.ExtraArgs, a.config.extraArgs) {
			return "", errors.New("agy: session policy or native arguments differ from saved checkpoint")
		}
		if saved.Permissions != nil && *saved.Permissions != a.config.permissions {
			return "", errors.New("agy: session permissions differ from saved checkpoint")
		}
	}
	a.mu.Lock()
	a.sessions[saved.ID] = &session{model: saved.Model, effort: saved.Effort, workdir: saved.Workdir, conversationID: saved.ConversationID}
	a.mu.Unlock()
	return saved.ID, nil
}
func (a *adapter) DetachSession(ctx context.Context, id string) error { return a.Close(ctx, id) }
