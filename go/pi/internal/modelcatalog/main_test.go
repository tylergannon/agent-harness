package main

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestAliasesTrackEveryVersionOfEachFamily(t *testing.T) {
	ids := map[string][]string{
		"anthropic": {"claude-sonnet-5", "claude-sonnet-5-5", "claude-sonnet-4-5-20250929", "claude-haiku-4-5", "claude-opus-5-5", "claude-fable-5-1"},
		"openai":    {"gpt-6-sol", "gpt-5.6-terra", "gpt-6-luna", "gpt-6-astra", "gpt-5.5"},
		"diffusion": {"deepseek-4.1-flash", "glm-5.3", "glm-5.3-flash", "glm-5.3-vision", "glm-5.3-vision-background"},
	}
	members, err := resolveAliases(ids)
	if err != nil {
		t.Fatal(err)
	}
	got := map[string]bool{}
	for _, m := range members {
		got[m.Family+" "+m.Version+" "+m.Native] = true
	}
	for _, want := range []string{
		"sonnet 5.5 claude-sonnet-5-5", "sonnet 5 claude-sonnet-5", "terra 5.6 gpt-5.6-terra", "gpt 6 gpt-6-sol",
		"glm 5.3 diffusion/glm-5.3", "glm-vision 5.3 diffusion/glm-5.3-vision",
	} {
		if !got[want] {
			t.Errorf("missing alias member %q in %v", want, members)
		}
	}
	if got["sonnet 4.5 claude-sonnet-4-5-20250929"] || got["glm-vision 5.3 diffusion/glm-5.3-vision-background"] {
		t.Error("dated or variant model ID became an alias member")
	}
}

func TestResolveAliasesRejectsFamilyWithoutModels(t *testing.T) {
	if _, err := resolveAliases(map[string][]string{"anthropic": {"claude-haiku-4-5"}}); err == nil {
		t.Fatal("resolveAliases accepted a catalog missing tracked families")
	}
}

func TestGenerateValidatesBothInputsBeforeWriting(t *testing.T) {
	dir := t.TempDir()
	for _, sub := range []string{"pi", "modelcatalog"} {
		if err := os.Mkdir(filepath.Join(dir, sub), 0700); err != nil {
			t.Fatal(err)
		}
	}
	outputs := []string{filepath.Join(dir, "pi", "diffusion_models_gen.go"), filepath.Join(dir, "modelcatalog", "families_gen.go")}
	for _, path := range outputs {
		if err := os.WriteFile(path, []byte("original"), 0600); err != nil {
			t.Fatal(err)
		}
	}
	diffusion := []byte(`{"data":[{"id":"deepseek-4.1-flash","context_window":20,"max_input_tokens":20,"max_output_tokens":5,"capabilities":["chat"]},{"id":"glm-5.3","context_window":20,"max_input_tokens":20,"max_output_tokens":5,"capabilities":["chat"]},{"id":"glm-5.3-flash","context_window":20,"max_input_tokens":20,"max_output_tokens":5,"capabilities":["chat"]},{"id":"glm-5.3-vision","context_window":20,"max_input_tokens":20,"max_output_tokens":5,"capabilities":["chat","vision"]}]}`)
	native := []byte(`{"openai":{"models":{"a":{"id":"gpt-6-sol"},"b":{"id":"gpt-6-astra"},"c":{"id":"gpt-6-luna"},"d":{"id":"gpt-6-terra"}}},"anthropic":{"models":{"a":{"id":"claude-sonnet-5-10"},"b":{"id":"claude-haiku-5-5"},"c":{"id":"claude-opus-5-5"},"d":{"id":"claude-fable-5-2"}}}}`)
	unavailable := true
	download := func(_ context.Context, url, key string) ([]byte, error) {
		switch {
		case url == diffusionURL && key == "fixture":
			return diffusion, nil
		case url == catalogURL && key == "":
			if unavailable {
				return nil, errors.New("offline")
			}
			return native, nil
		default:
			t.Fatalf("unexpected request %s or credential routing", url)
			return nil, nil
		}
	}
	if err := generate(t.Context(), "fixture", filepath.Join(dir, "pi"), download); err == nil {
		t.Fatal("generator accepted failed catalog fetch")
	}
	for _, path := range outputs {
		if data, err := os.ReadFile(path); err != nil || string(data) != "original" {
			t.Fatalf("change on failure to %s: %s, %v", path, data, err)
		}
	}
	unavailable = false
	if err := generate(t.Context(), "fixture", filepath.Join(dir, "pi"), download); err != nil {
		t.Fatal(err)
	}
	for i, expected := range []string{"deepseek-4.1-flash", "claude-sonnet-5-10"} {
		if data, err := os.ReadFile(outputs[i]); err != nil || !strings.Contains(string(data), expected) {
			t.Fatalf("missing %s in %s: %v", expected, outputs[i], err)
		}
	}
}
