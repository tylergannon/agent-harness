package modelcatalog

import "testing"

func TestFamilyResolution(t *testing.T) {
	_, newest := indexFamilies([]familyVersion{
		{family: "fixture", version: "5.9", native: "older"},
		{family: "fixture", version: "5.10", native: "newer"},
		{family: "fixture", version: "5", native: "earliest"},
	})
	if newest["fixture"].ID != "newer" {
		t.Fatal(newest)
	}
	previousVersions, previousLatest := versions, latest
	t.Cleanup(func() { versions, latest = previousVersions, previousLatest })
	versions, latest = indexFamilies([]familyVersion{
		{family: "sonnet", version: "4.6", native: "claude-sonnet-4-6", provider: "claude"},
		{family: "deepseek-flash", version: "4.1", native: "diffusion/deepseek-4.1-flash", provider: "pi"},
		{family: "neon", version: "4", native: "gemini-4-neon-low", provider: "agy"},
		{family: "flash", version: "3.8", native: "gemini-3.8-flash-medium", provider: "agy", historical: true},
		{family: "pro", version: "3.1", native: "gemini-3.1-pro-high", provider: "agy", historical: true},
	})
	pins := map[string]string{"sonnet": "claude-sonnet-4-5"}
	for _, tc := range []struct{ name, route, id, provider string }{
		{"sonnet", "", "claude-sonnet-4-5", "claude"},
		{"claude-sonnet", "", "claude-sonnet-4-5", "claude"},
		{"sonnet-4.6", "", "claude-sonnet-4-6", "claude"},
		{"claude-sonnet-5-5", "", "claude-sonnet-5-5", "claude"},
		{"deepseek-flash-4.1", "", "diffusion/deepseek-4.1-flash", "pi"},
		{"o3-mini", "", "o3-mini", "codex"},
		{"gpt-6-sol", "codex-app-server", "gpt-6-sol", "codex-app-server"},
		{"claude-custom", "pi", "claude-custom", "pi"},
		{"neon", "", "gemini-4-neon-low", "agy"},
	} {
		got, err := Resolve(tc.name, tc.route, pins)
		if err != nil || got.ID != tc.id || got.Provider != tc.provider {
			t.Errorf("%s/%s = %+v, %v", tc.name, tc.route, got, err)
		}
	}
	for _, name := range []string{"o300", "router/model", "flash", "pro"} {
		if got, err := Resolve(name, "", nil); err == nil {
			t.Errorf("%s unexpectedly resolved to %+v", name, got)
		}
	}
}
