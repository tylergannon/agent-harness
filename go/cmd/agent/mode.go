package main

import (
	"errors"
	"fmt"
	"strings"
)

const (
	modeRun  = "run"
	modePlan = "plan"
)

func validMode(mode string) bool { return mode == modeRun || mode == modePlan }

func (s *session) configureFresh(o options) error {
	if o.set["mode"] && !validMode(o.mode) {
		return fmt.Errorf("invalid --mode %q (choose run or plan)", o.mode)
	}
	legacy := false
	for name := range o.set {
		prefix, _, hasPrefix := strings.Cut(name, "-")
		if !hasPrefix || (prefix != "codex" && prefix != "claude" && prefix != "pi" && prefix != "agy") {
			continue
		}
		if prefix != s.Provider {
			return fmt.Errorf("--%s requires --provider %s", name, prefix)
		}
		if o.set["mode"] || o.set["harness-args"] {
			return fmt.Errorf("--%s cannot be combined with --mode or --harness-args", name)
		}
		legacy = true
	}

	switch s.Provider {
	case "codex":
		s.Transport = "codex-exec"
		if legacy {
			s.Transport = "codex-app-server"
		}
	case "codex-app-server", "claude", "pi", "agy":
		s.Transport = s.Provider
	default:
		return fmt.Errorf("choose --provider codex, codex-app-server, claude, pi or agy (got %q)", s.Provider)
	}
	if o.set["harness-args"] {
		switch s.Transport {
		case "codex-exec", "agy":
		case "codex-app-server":
			return errors.New("--harness-args requires Codex exec; use --provider codex")
		default:
			return fmt.Errorf("--harness-args is not supported for %s", s.Provider)
		}
		if o.mode == modePlan {
			return errors.New("--harness-args is available only in run mode")
		}
		args, err := splitHarnessArgs(o.harnessArgs)
		if err != nil {
			return fmt.Errorf("--harness-args: %w", err)
		}
		s.HarnessArgs = args
	}

	if legacy {
		return nil
	}
	s.Mode = o.mode
	if s.Mode == "" {
		s.Mode = modeRun
	}
	return nil
}

func (s session) modeForTurn(o options) (string, error) {
	if !o.set["mode"] {
		return s.Mode, nil
	}
	if !validMode(o.mode) {
		return "", fmt.Errorf("invalid --mode %q (choose run or plan)", o.mode)
	}
	if s.Mode == "" {
		return "", errors.New("this session uses retained legacy permissions; start a new session to select a mode")
	}
	if o.mode == modePlan && len(s.HarnessArgs) != 0 {
		return "", errors.New("this session has --harness-args; start a new session to use plan mode")
	}
	return o.mode, nil
}

// splitHarnessArgs applies shell quoting without expanding variables, glob
// patterns, or substitutions and without interpreting shell operators.
func splitHarnessArgs(input string) ([]string, error) {
	var args []string
	var word strings.Builder
	var quote rune
	started := false
	runes := []rune(input)
	for i := 0; i < len(runes); i++ {
		r := runes[i]
		switch {
		case r == 0:
			return nil, errors.New("NUL is not valid in an argument")
		case quote != 0 && r == quote:
			quote = 0
		case quote != '\'' && r == '\\':
			if i+1 == len(runes) {
				return nil, errors.New("trailing escape")
			}
			next := runes[i+1]
			if next == '\n' {
				i++
				continue
			}
			started = true
			if quote == 0 || strings.ContainsRune("\"\\$`", next) {
				i++
				r = next
				if r == 0 {
					return nil, errors.New("NUL is not valid in an argument")
				}
			}
			word.WriteRune(r)
		case quote != 0:
			word.WriteRune(r)
		case r == '\'' || r == '"':
			quote, started = r, true
		case r == ' ' || r == '\t' || r == '\n':
			if started {
				args = append(args, word.String())
				word.Reset()
				started = false
			}
		default:
			started = true
			word.WriteRune(r)
		}
	}
	if quote != 0 {
		return nil, errors.New("unclosed quote")
	}
	if started {
		args = append(args, word.String())
	}
	if len(args) == 0 {
		return nil, errors.New("expected at least one argument")
	}
	return args, nil
}
