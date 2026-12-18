// Command modelcatalog refreshes model family pointers and Pi fallback limits.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"go/format"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strconv"
	"strings"
	"time"
)

func main() {
	key := os.Getenv("DIFFUSION_API_KEY")
	if key == "" {
		fmt.Fprintln(os.Stderr, "DIFFUSION_API_KEY is required")
		os.Exit(1)
	}
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Minute)
	defer cancel()
	if err := generate(ctx, key, ".", fetch); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

const (
	catalogURL   = "https://models.dev/api.json"
	diffusionURL = "https://router.diffusion.io/v1/models"
)

func generate(ctx context.Context, key, dir string, download func(context.Context, string, string) ([]byte, error)) error {
	raw, err := download(ctx, diffusionURL, key)
	if err != nil {
		return err
	}
	models, err := decodeDiffusion(raw)
	if err != nil {
		return err
	}
	raw, err = download(ctx, catalogURL, "")
	if err != nil {
		return err
	}
	ids, err := decodeNative(raw)
	if err != nil {
		return err
	}
	for _, m := range models {
		ids["diffusion"] = append(ids["diffusion"], m.ID)
	}
	members, err := resolveAliases(ids)
	if err != nil {
		return err
	}
	limits, err := renderLimits(models)
	if err != nil {
		return err
	}
	aliases, err := renderAliases(members)
	if err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(dir, "diffusion_models_gen.go"), limits, 0644); err != nil {
		return err
	}
	return os.WriteFile(filepath.Join(dir, "../modelcatalog/families_gen.go"), aliases, 0644)
}

func decodeNative(raw []byte) (map[string][]string, error) {
	var catalog map[string]struct {
		Models map[string]struct {
			ID string `json:"id"`
		} `json:"models"`
	}
	if err := json.Unmarshal(raw, &catalog); err != nil {
		return nil, fmt.Errorf("decode models.dev catalog: %w", err)
	}
	ids := map[string][]string{}
	for _, provider := range []string{"anthropic", "openai"} {
		for _, m := range catalog[provider].Models {
			if m.ID != "" {
				ids[provider] = append(ids[provider], m.ID)
			}
		}
	}
	return ids, nil
}

type diffusionModel struct {
	ID              string   `json:"id"`
	ContextWindow   int      `json:"context_window"`
	MaxInputTokens  int      `json:"max_input_tokens"`
	MaxOutputTokens int      `json:"max_output_tokens"`
	Capabilities    []string `json:"capabilities"`
}

type diffusionCatalog struct {
	Data []diffusionModel `json:"data"`
}

// fetch retries: the Diffusion Router is slow and answers 502 after 30s on
// roughly one call in four.
func fetch(ctx context.Context, url, bearer string) ([]byte, error) {
	var err error
	for attempt := range 10 {
		var raw []byte
		if raw, err = fetchOnce(ctx, url, bearer); err == nil {
			return raw, nil
		}
		select {
		case <-ctx.Done():
			return nil, err
		case <-time.After(time.Duration(min(attempt+1, 4)) * 5 * time.Second):
		}
	}
	return nil, err
}

func fetchOnce(ctx context.Context, url, bearer string) ([]byte, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, fmt.Errorf("build request: %w", err)
	}
	if bearer != "" {
		req.Header.Set("Authorization", "Bearer "+bearer)
	}
	response, err := http.DefaultClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("download %s: %w", url, err)
	}
	defer func() { _ = response.Body.Close() }()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("download %s: %s", url, response.Status)
	}
	raw, err := io.ReadAll(response.Body)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", url, err)
	}
	return raw, nil
}

// decode returns the priced rows and every model ID per provider, priced or not.
func decodeDiffusion(raw []byte) ([]diffusionModel, error) {
	var input diffusionCatalog
	if err := json.Unmarshal(raw, &input); err != nil {
		return nil, fmt.Errorf("decode Diffusion catalog: %w", err)
	}
	var chat []diffusionModel
	for _, m := range input.Data {
		if !slices.Contains(m.Capabilities, "chat") {
			continue
		}
		if m.ID == "" || m.ContextWindow <= 0 || m.MaxInputTokens <= 0 || m.MaxOutputTokens <= 0 {
			return nil, fmt.Errorf("diffusion model %q has incomplete metadata", m.ID)
		}
		chat = append(chat, m)
	}
	if len(chat) == 0 {
		return nil, fmt.Errorf("diffusion catalog lists no chat models")
	}
	sort.Slice(chat, func(i, j int) bool { return chat[i].ID < chat[j].ID })
	return chat, nil
}

// family is one alias series: the models of a provider whose IDs match
// pattern, with the version captured by its single group. A dash between
// version digits, as in claude-opus-5-5, reads as a dot.
type family struct {
	name, provider string
	pattern        *regexp.Regexp
}

var families = []family{
	{"haiku", "anthropic", regexp.MustCompile(`^claude-haiku-(\d+(?:-\d+)?)$`)},
	{"sonnet", "anthropic", regexp.MustCompile(`^claude-sonnet-(\d+(?:-\d+)?)$`)},
	{"opus", "anthropic", regexp.MustCompile(`^claude-opus-(\d+(?:-\d+)?)$`)},
	{"fable", "anthropic", regexp.MustCompile(`^claude-fable-(\d+(?:-\d+)?)$`)},
	{"luna", "openai", regexp.MustCompile(`^gpt-(\d+(?:\.\d+)?)-luna$`)},
	{"terra", "openai", regexp.MustCompile(`^gpt-(\d+(?:\.\d+)?)-terra$`)},
	{"sol", "openai", regexp.MustCompile(`^gpt-(\d+(?:\.\d+)?)-sol$`)},
	{"astra", "openai", regexp.MustCompile(`^gpt-(\d+(?:\.\d+)?)-astra$`)},
	{"gpt", "openai", regexp.MustCompile(`^gpt-(\d+(?:\.\d+)?)-sol$`)},
	{"deepseek-flash", "diffusion", regexp.MustCompile(`^deepseek-(\d+(?:\.\d+)?)-flash$`)},
	{"glm", "diffusion", regexp.MustCompile(`^glm-(\d+(?:\.\d+)?)$`)},
	{"glm-flash", "diffusion", regexp.MustCompile(`^glm-(\d+(?:\.\d+)?)-flash$`)},
	{"glm-vision", "diffusion", regexp.MustCompile(`^glm-(\d+(?:\.\d+)?)-vision$`)},
}

// alias is one family member: the catalog version and its native model ID.
type alias struct {
	Family, Provider, Version, Native string
}

// resolveAliases matches every family against its provider's model IDs.
func resolveAliases(ids map[string][]string) ([]alias, error) {
	var members []alias
	for _, f := range families {
		seen := map[string]string{}
		for _, id := range ids[f.provider] {
			match := f.pattern.FindStringSubmatch(id)
			if match == nil {
				continue
			}

			native := id
			if f.provider == "diffusion" {
				native = "diffusion/" + id
			}
			version := strings.ReplaceAll(match[1], "-", ".")
			if prior, ok := seen[version]; ok {
				if prior != native {
					return nil, fmt.Errorf("duplicate version %s for alias family %q", version, f.name)
				}
				continue
			}
			seen[version] = native
			provider := map[string]string{"openai": "codex", "anthropic": "claude", "diffusion": "pi"}[f.provider]
			members = append(members, alias{f.name, provider, version, native})
		}
		if len(seen) == 0 {
			return nil, fmt.Errorf("no %s model matches alias family %q", f.provider, f.name)
		}
	}
	sort.Slice(members, func(i, j int) bool {
		if members[i].Family != members[j].Family {
			return members[i].Family < members[j].Family
		}
		return members[i].Version < members[j].Version
	})
	return members, nil
}

// renderAliases writes each family's versions. The package derives the
// unversioned alias from the newest one, so nothing here names "latest".
func renderAliases(members []alias) ([]byte, error) {
	var out bytes.Buffer
	out.WriteString("// Code generated by modelcatalog; DO NOT EDIT.\n\n")
	out.WriteString("package modelcatalog\n\n")
	out.WriteString("var generatedFamilies = []familyVersion{\n")
	for _, m := range members {
		fmt.Fprintf(&out, "\t{family: %s, provider: %s, version: %s, native: %s},\n",
			quote(m.Family), quote(m.Provider), quote(m.Version), quote(m.Native))
	}
	out.WriteString("}\n")
	return formatted(&out)
}

func renderLimits(models []diffusionModel) ([]byte, error) {
	var out bytes.Buffer
	out.WriteString("// Code generated by modelcatalog; DO NOT EDIT.\n\n")
	out.WriteString("package pi\n\n")
	out.WriteString("// diffusionLimits are the router's advertised limits, used when its live\n// catalog omits a model Gimbal names.\n")
	out.WriteString("var diffusionLimits = map[string]diffusionLimit{\n")
	for _, m := range models {
		fmt.Fprintf(&out, "\t%s: {contextWindow: %d, maxTokens: %d, vision: %t},\n",
			quote(m.ID), m.ContextWindow, m.MaxOutputTokens, slices.Contains(m.Capabilities, "vision"))
	}
	out.WriteString("}\n")
	return formatted(&out)
}

func formatted(out *bytes.Buffer) ([]byte, error) {
	source, err := format.Source(out.Bytes())
	if err != nil {
		return nil, fmt.Errorf("format generated source: %w", err)
	}
	return source, nil
}

func quote(value string) string { return strconv.Quote(value) }
