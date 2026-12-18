// Package harness provides the common session and event contract for native coding agents.
package harness

import (
	"context"
	"encoding/json"
	"fmt"
)

// Adapter owns native agent sessions. Call CreateSession with a model and a working
// directory, then RunTurn for each prompt. Cancel the turn context to interrupt
// work. Close releases a session. A lost transport response does not establish
// that a turn stopped or failed. Providers reconcile against the native session
// before reporting success and never blindly replay an uncertain assignment.
type Adapter interface {
	// CreateSession reserves one adapter session and returns its id. A harness
	// may start its native process or conversation lazily in RunTurn. effort
	// is the provider's reasoning effort, or empty for its default.
	CreateSession(ctx context.Context, model, effort, workdir string) (string, error)

	// RunTurn runs one turn and blocks until it ends. It passes every event
	// to onEvent, when supplied, as it arrives and returns the turn's output and the
	// harness's own report of what the turn spent. Cancelling ctx interrupts
	// the native turn and returns ctx.Err(). Recovery never converts cancellation
	// into another assignment. Report unverified remote cessation honestly;
	// ending a scope still releases local resources, without retaining a
	// cleanup-retry lifecycle. Local release does not prove remote cessation.
	// Native adapters must call ValidateTurnResult once before successful return
	// and return the unchanged result with ErrInvalidOutput on invalid answers.
	// Forwarding adapters preserve that classification without validating again.
	RunTurn(ctx context.Context, sessionID, prompt string, schema json.RawMessage, onEvent func(Event) error) (TurnResult, error)

	// Steer sends a message into the session's running turn and reports
	// whether it landed there. landed is false, with a nil error, when no
	// turn was running to receive it, including when the turn ended while
	// the steer was on its way. The error is for a harness that could not
	// be reached. An adapter with an explicitly paused recovery state may accept
	// its documented recovery control here; landed then acknowledges the control,
	// not delivery of a new native user message.
	Steer(ctx context.Context, sessionID, message string) (landed bool, err error)

	// Fork returns a new native session with the conversation so far.
	Fork(ctx context.Context, sessionID string) (string, error)

	// Close releases whatever the adapter holds for the session. Idempotent.
	// Callers can retry an incomplete release with a fresh context.
	Close(ctx context.Context, sessionID string) error
}

// TurnResult is what one turn produced.
type TurnResult struct {
	// Output is the structured result when a schema was sent, and the final
	// message encoded as a JSON string when none was. The native adapter validates it before returning success.
	Output json.RawMessage

	// Usage is the harness's own report for the turn, keyed by model name.
	// It is nil when the harness states no turn report; the session then
	// accounts for the turn from its step events alone.
	Usage map[string]Usage
}

// Event is one streamed session event. Observers may assign an ID and timestamp.
type Event struct {
	Type      string          `json:"type"`
	ID        string          `json:"id,omitempty"`
	Created   int64           `json:"created,omitempty"`
	Data      json.RawMessage `json:"data"`
	Metadata  json.RawMessage `json:"metadata,omitempty"`
	NativeRef json.RawMessage `json:"-"`
}

// Tokens is what one model read and wrote, in the five fields every adapter
// reports. A field the provider does not report is zero: zero is a number,
// and no field is ever omitted.
type Tokens struct {
	// Input is the uncached prompt: the provider's input tokens less the
	// cache read (and less the cache write where the provider folds it in).
	Input float64 `json:"input"`
	// Output is the visible output: the provider's output tokens less the
	// reasoning tokens.
	Output float64 `json:"output"`
	// Reasoning is the reasoning or thinking tokens.
	Reasoning float64 `json:"reasoning"`
	// Cache is the prompt tokens the cache served and the prompt tokens
	// written into it.
	Cache struct {
		// Read is the prompt tokens served from cache.
		Read float64 `json:"read"`
		// Write is the prompt tokens written to cache.
		Write float64 `json:"write"`
	} `json:"cache"`
}

// Usage is what one model spent: its tokens and the cost in US dollars the
// harness stated, which is zero when the harness stated none.
type Usage struct {
	Cost   float64 `json:"cost"`
	Tokens Tokens  `json:"tokens"`
}

// DeliveryUncertain means a caller could not obtain an authoritative outcome.
// It never establishes native failure or cessation; the request remains owned.
type DeliveryUncertain struct {
	RequestID string
	// Accepted is set only by an executor that saw the native operation
	// acknowledge the request: delivery is certain and only its outcome or
	// cessation is not. A RequestID alone never implies it.
	Accepted bool
	Err      error
}

func (e *DeliveryUncertain) Error() string {
	return fmt.Sprintf("request %s outcome unresolved: %v", e.RequestID, e.Err)
}
func (e *DeliveryUncertain) Unwrap() error { return e.Err }
