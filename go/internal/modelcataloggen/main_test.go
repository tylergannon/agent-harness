package main

import (
	"context"
	"errors"
	"reflect"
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

func TestRefreshValidatesBothFeedsAndPreservesPricePresence(t *testing.T) {
	initial := func() snapshot {
		return snapshot{
			Version: 1,
			Source:  provenance{Repository: "fixture"},
			Families: []familySnapshot{{Name: "neon", Members: []member{
				{Version: "4", Provider: "agy", ID: "gemini-4-neon-low"},
			}}},
			Models: map[string]map[string]metadata{"agy": {"gemini-4-neon-low": {}}},
		}
	}
	s := initial()
	want := initial()
	if err := want.normalize(); err != nil {
		t.Fatal(err)
	}
	diffusion := []byte(`{"data":[{"id":"deepseek-4.1-flash","context_window":20,"max_input_tokens":20,"max_output_tokens":5,"capabilities":["chat"]},{"id":"glm-5.3","context_window":20,"max_input_tokens":20,"max_output_tokens":5,"capabilities":["chat"]},{"id":"glm-5.3-flash","context_window":20,"max_input_tokens":20,"max_output_tokens":5,"capabilities":["chat"]},{"id":"glm-5.3-vision","context_window":20,"max_input_tokens":20,"max_output_tokens":5,"capabilities":["chat","vision"]}]}`)
	native := []byte(`{"openai":{"models":{"gpt-6-sol":{"id":"gpt-6-sol","cost":{"input":0}},"b":{"id":"gpt-6-astra"},"c":{"id":"gpt-6-luna"},"d":{"id":"gpt-6-terra"}}},"anthropic":{"models":{"a":{"id":"claude-sonnet-5-10"},"b":{"id":"claude-haiku-5-5"},"c":{"id":"claude-opus-5-5"},"d":{"id":"claude-fable-5-2"}}}}`)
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
	if err := refresh(t.Context(), "fixture", &s, download); err == nil {
		t.Fatal("refresh accepted failed catalog fetch")
	}
	if !reflect.DeepEqual(s, want) {
		t.Fatal("failed fetch changed the normalized snapshot")
	}
	unavailable = false
	if err := refresh(t.Context(), "fixture", &s, download); err != nil {
		t.Fatal(err)
	}
	zero := s.Models["codex"]["gpt-6-sol"].Price
	if zero == nil || zero.Input == nil || *zero.Input != 0 || zero.Output != nil {
		t.Fatalf("lost zero or missing price: %+v", zero)
	}
	if m := s.Models["pi"]["diffusion/glm-5.3-vision"]; m.ContextWindow != 20 || m.MaxInput != 20 {
		t.Fatalf("lost Diffusion limits: %+v", m)
	}
	digest := s.Digest
	if err := refresh(t.Context(), "fixture", &s, download); err != nil {
		t.Fatal(err)
	}
	if s.Digest != digest {
		t.Fatal("same feeds produced a different snapshot")
	}
}
