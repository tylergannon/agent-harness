package harness

import (
	"bytes"
	"encoding/json"
	"errors"
	"testing"
)

func TestValidateTurnResult(t *testing.T) {
	schema := json.RawMessage(`{"type":"object","properties":{"n":{"type":"integer","minimum":1}},"required":["n"],"additionalProperties":false}`)
	for _, tc := range []struct {
		name, raw string
		schema    json.RawMessage
		valid     bool
	}{
		{"unchanged object", " \n {\"n\": 2} \t", schema, true},
		{"schema mismatch", `{"n":0}`, schema, false},
		{"wrong shape", `{"n":"two"}`, schema, false},
		{"duplicate name", `{"n":"bad","n":2}`, schema, false},
		{"trailing value", `{"n":2} {}`, schema, false},
		{"bad syntax", `{`, schema, false},
		{"invalid UTF-8", "\"\xff\"", nil, false},
		{"text", `"hello"`, nil, true},
		{"text null", `null`, nil, false},
		{"text object", `{}`, nil, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			result := TurnResult{Output: json.RawMessage(tc.raw)}
			before := bytes.Clone(result.Output)
			err := ValidateTurnResult(tc.schema, result)
			if tc.valid && err != nil {
				t.Fatal(err)
			}
			if !tc.valid && !errors.Is(err, ErrInvalidOutput) {
				t.Fatalf("error = %v", err)
			}
			if !bytes.Equal(before, result.Output) {
				t.Fatal("validation changed output")
			}
		})
	}
}

// No ValidateJSON method: the schema is the complete Output constraint.
