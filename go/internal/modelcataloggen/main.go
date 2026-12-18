// Command modelcataloggen refreshes and projects the shared offline catalog.
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"slices"
	"sort"
	"strings"
	"time"
)

const (
	catalogURL   = "https://models.dev/api.json"
	diffusionURL = "https://router.diffusion.io/v1/models"
)

func main() {
	if err := run(os.Args[1:]); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}

func run(args []string) error {
	if len(args) != 2 {
		return fmt.Errorf("usage: modelcataloggen (generate|check|refresh) ROOT")
	}
	mode, root := args[0], args[1]
	snapshotPath := filepath.Join(root, "catalog/models.json")
	data, err := os.ReadFile(snapshotPath)
	if err != nil {
		return err
	}
	var snapshot snapshot
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&snapshot); err != nil {
		return fmt.Errorf("decode snapshot: %w", err)
	}
	switch mode {
	case "refresh":
		key := os.Getenv("DIFFUSION_API_KEY")
		if key == "" {
			return fmt.Errorf("DIFFUSION_API_KEY is required")
		}
		ctx, cancel := context.WithTimeout(context.Background(), 12*time.Minute)
		defer cancel()
		if err := refresh(ctx, key, &snapshot, fetch); err != nil {
			return err
		}
	case "generate", "check":
	default:
		return fmt.Errorf("unknown catalog operation %q", mode)
	}
	return writeCatalog(root, snapshot, mode == "check")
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

// decodeDiffusion validates chat rows before they can replace offline data.
func decodeDiffusion(raw []byte) ([]diffusionModel, error) {
	var input diffusionCatalog
	if err := json.Unmarshal(raw, &input); err != nil {
		return nil, fmt.Errorf("decode Diffusion catalog: %w", err)
	}
	var chat []diffusionModel
	for _, m := range input.Data {
		if !slices.Contains(m.Capabilities, "chat") && !slices.Contains(m.Capabilities, "openai_chat") {
			continue
		}
		if m.ID == "" || m.ContextWindow <= 0 || m.MaxInputTokens <= 0 || m.MaxOutputTokens <= 0 {
			return nil, fmt.Errorf("diffusion model %q has incomplete metadata", m.ID)
		}
		chat = append(chat, m)
	}
	sort.Slice(chat, func(i, j int) bool { return chat[i].ID < chat[j].ID })
	for i := 1; i < len(chat); i++ {
		if chat[i-1].ID == chat[i].ID {
			return nil, fmt.Errorf("duplicate diffusion model %q", chat[i].ID)
		}
	}
	if len(chat) == 0 {
		return nil, fmt.Errorf("diffusion catalog lists no chat models")
	}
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
