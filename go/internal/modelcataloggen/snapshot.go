package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"slices"
	"strings"

	"github.com/tylergannon/agent-harness/go/modelcatalog"
)

type provenance struct {
	Repository string `json:"repository"`
	Commit     string `json:"commit"`
	Package    string `json:"package"`
}

type snapshot struct {
	Version  int                            `json:"version"`
	Digest   string                         `json:"sha256,omitempty"`
	Source   provenance                     `json:"source"`
	Sources  []string                       `json:"sources"`
	Families []familySnapshot               `json:"families"`
	Models   map[string]map[string]metadata `json:"models"`
}

type familySnapshot struct {
	Name    string   `json:"name"`
	Latest  string   `json:"latest"`
	Members []member `json:"members"`
}

type member struct {
	Version    string `json:"version"`
	Provider   string `json:"provider"`
	ID         string `json:"id"`
	Historical bool   `json:"historical,omitempty"`
}

type metadata struct {
	ContextWindow int      `json:"context_window,omitempty"`
	MaxInput      int      `json:"max_input_tokens,omitempty"`
	MaxOutput     int      `json:"max_output_tokens,omitempty"`
	Capabilities  []string `json:"capabilities,omitempty"`
	Price         *price   `json:"price_per_million_tokens,omitempty"`
}

type price struct {
	Input  *float64 `json:"input,omitempty"`
	Output *float64 `json:"output,omitempty"`
}

func (s *snapshot) normalize() error {
	if s.Version != 1 || len(s.Families) == 0 || s.Source.Repository == "" {
		return fmt.Errorf("invalid catalog version, families or provenance")
	}
	slices.SortFunc(s.Families, func(a, b familySnapshot) int { return strings.Compare(a.Name, b.Name) })
	for i := range s.Families {
		f := &s.Families[i]
		if f.Name == "" || len(f.Members) == 0 || (i > 0 && s.Families[i-1].Name == f.Name) {
			return fmt.Errorf("invalid or duplicate family %q", f.Name)
		}
		slices.SortFunc(f.Members, func(a, b member) int { return strings.Compare(a.Version, b.Version) })
		f.Latest = f.Members[0].Version
		for j, m := range f.Members {
			if m.Version == "" || m.ID == "" || (j > 0 && f.Members[j-1].Version == m.Version) {
				return fmt.Errorf("invalid or duplicate member %q in %s", m.Version, f.Name)
			}
			if _, ok := s.Models[m.Provider][m.ID]; !ok {
				return fmt.Errorf("missing %s metadata for %s", m.Provider, m.ID)
			}
			if modelcatalog.NewerVersion(m.Version, f.Latest) {
				f.Latest = m.Version
			}
		}
	}
	for provider, models := range s.Models {
		if !slices.Contains([]string{"agy", "claude", "codex", "pi"}, provider) {
			return fmt.Errorf("unknown provider %q", provider)
		}
		for id, m := range models {
			if id == "" || m.ContextWindow < 0 || m.MaxInput < 0 || m.MaxOutput < 0 ||
				(provider == "pi" && (!strings.HasPrefix(id, "diffusion/") || m.ContextWindow == 0 || m.MaxOutput == 0)) ||
				(m.Price != nil && ((m.Price.Input != nil && *m.Price.Input < 0) || (m.Price.Output != nil && *m.Price.Output < 0))) {
				return fmt.Errorf("invalid %s model metadata for %q", provider, id)
			}
			slices.Sort(m.Capabilities)
			m.Capabilities = slices.Compact(m.Capabilities)
			models[id] = m
		}
	}
	s.Digest = ""
	normalized, err := json.Marshal(s)
	if err != nil {
		return err
	}
	s.Digest = fmt.Sprintf("%x", sha256.Sum256(normalized))
	return nil
}

type nativeModel struct {
	ID    string `json:"id"`
	Limit struct {
		Context int `json:"context"`
		Input   int `json:"input"`
		Output  int `json:"output"`
	} `json:"limit"`
	Modalities struct {
		Input []string `json:"input"`
	} `json:"modalities"`
	Reasoning        bool   `json:"reasoning"`
	ToolCall         bool   `json:"tool_call"`
	StructuredOutput bool   `json:"structured_output"`
	Attachment       bool   `json:"attachment"`
	Cost             *price `json:"cost"`
}

func (m nativeModel) metadata() metadata {
	out := metadata{ContextWindow: m.Limit.Context, MaxInput: m.Limit.Input, MaxOutput: m.Limit.Output, Price: m.Cost}
	if out.Price != nil && out.Price.Input == nil && out.Price.Output == nil {
		out.Price = nil
	}
	for capability, supported := range map[string]bool{
		"vision": slices.Contains(m.Modalities.Input, "image"), "reasoning": m.Reasoning,
		"tool_call": m.ToolCall, "structured_output": m.StructuredOutput, "attachment": m.Attachment,
	} {
		if supported {
			out.Capabilities = append(out.Capabilities, capability)
		}
	}
	return out
}

func refresh(ctx context.Context, key string, s *snapshot, download func(context.Context, string, string) ([]byte, error)) error {
	if err := s.normalize(); err != nil {
		return err
	}
	raw, err := download(ctx, diffusionURL, key)
	if err != nil {
		return err
	}
	pi, err := decodeDiffusion(raw)
	if err != nil {
		return err
	}
	raw, err = download(ctx, catalogURL, "")
	if err != nil {
		return err
	}
	var native map[string]struct {
		Models map[string]nativeModel `json:"models"`
	}
	if err := json.Unmarshal(raw, &native); err != nil {
		return fmt.Errorf("decode models.dev catalog: %w", err)
	}
	ids := map[string][]string{}
	for _, upstream := range []string{"openai", "anthropic"} {
		for _, m := range native[upstream].Models {
			if m.ID != "" {
				ids[upstream] = append(ids[upstream], m.ID)
			}
		}
	}
	for _, m := range pi {
		ids["diffusion"] = append(ids["diffusion"], m.ID)
	}
	aliases, err := resolveAliases(ids)
	if err != nil {
		return err
	}

	// Keep previously published IDs available for explicit pins. The live
	// metadata replaces the corresponding offline row even when its price is
	// unknown. Curated Antigravity entries are maintained in the snapshot.
	for _, a := range aliases {
		index := slices.IndexFunc(s.Families, func(f familySnapshot) bool { return f.Name == a.Family })
		if index == -1 {
			s.Families = append(s.Families, familySnapshot{Name: a.Family})
			index = len(s.Families) - 1
		}
		f := &s.Families[index]
		row := member{Version: a.Version, Provider: a.Provider, ID: a.Native}
		if i := slices.IndexFunc(f.Members, func(m member) bool { return m.Version == a.Version }); i >= 0 {
			f.Members[i] = row
		} else {
			f.Members = append(f.Members, row)
		}
	}
	for upstream, provider := range map[string]string{"openai": "codex", "anthropic": "claude"} {
		if s.Models[provider] == nil {
			s.Models[provider] = map[string]metadata{}
		}
		for _, f := range s.Families {
			for _, m := range f.Members {
				if m.Provider != provider {
					continue
				}
				if row, ok := native[upstream].Models[m.ID]; ok && row.ID == m.ID {
					s.Models[provider][m.ID] = row.metadata()
				} else if _, ok := s.Models[provider][m.ID]; !ok {
					s.Models[provider][m.ID] = metadata{}
				}
			}
		}
	}
	if s.Models["pi"] == nil {
		s.Models["pi"] = map[string]metadata{}
	}
	for _, m := range pi {
		s.Models["pi"]["diffusion/"+m.ID] = metadata{
			ContextWindow: m.ContextWindow, MaxInput: m.MaxInputTokens,
			MaxOutput: m.MaxOutputTokens, Capabilities: m.Capabilities,
		}
	}
	return s.normalize()
}
