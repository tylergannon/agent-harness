package pi

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strings"

	"github.com/tylergannon/agent-harness-go/internal/pi/config"
	"github.com/tylergannon/agent-harness-go/internal/pi/model"
)

const (
	DiffusionURL = config.DefaultDiffusionBaseURL
	diffusionKey = "DIFFUSION_API_KEY"
)

// Router binds one session to an endpoint and a credential variable. It
// carries no secret values and can be saved with the native checkpoint.
type Router struct {
	BaseURL       string `json:"baseURL"`
	APIKeyEnv     string `json:"apiKeyEnv"`
	ContextWindow int    `json:"contextWindow,omitempty"`
	MaxTokens     int    `json:"maxTokens,omitempty"`
}

var envName = regexp.MustCompile("^[A-Za-z_][A-Za-z0-9_]*$")

// Validate checks the URL, credential variable and optional token limits.
func (r Router) Validate() error {
	u, err := url.Parse(r.BaseURL)
	if err != nil || u.Hostname() == "" || u.User != nil || u.RawQuery != "" || u.ForceQuery || strings.Contains(r.BaseURL, "#") {
		return errors.New("baseURL must be an absolute URL without credentials, query, or fragment")
	}
	if u.Scheme != "https" && !(u.Scheme == "http" && slices.Contains([]string{"localhost", "127.0.0.1", "::1"}, u.Hostname())) {
		return errors.New("baseURL requires HTTPS or loopback HTTP")
	}
	if !envName.MatchString(r.APIKeyEnv) {
		return errors.New("apiKeyEnv must name an environment variable")
	}
	if r.ContextWindow < 0 || r.MaxTokens < 0 || (r.ContextWindow != 0 && r.MaxTokens > r.ContextWindow) {
		return errors.New("contextWindow and maxTokens must describe positive limits when supplied, with maxTokens at most contextWindow")
	}
	return nil
}

// IsDiffusion reports whether this router is the built-in Diffusion endpoint.
func (r Router) IsDiffusion() bool {
	return strings.TrimRight(r.BaseURL, "/") == DiffusionURL
}

func (a *Adapter) resolveModel(ctx context.Context, router *Router, name string) (*model.Model, string, error) {
	endpoint, key := a.config.Endpoint, ""
	switch {
	case router != nil:
		if err := router.Validate(); err != nil {
			return nil, "", fmt.Errorf("pi: router %w", err)
		}
		endpoint, key = router.BaseURL, os.Getenv(router.APIKeyEnv)
		if strings.TrimSpace(key) == "" {
			return nil, "", fmt.Errorf("pi: %s is required for the selected router", router.APIKeyEnv)
		}
		if !router.IsDiffusion() {
			return router.customModel(name), key, nil
		}
	case a.config.APIKey != nil:
		key = a.config.APIKey()
		if strings.TrimSpace(key) == "" {
			return nil, "", errors.New("pi: the configured API key is empty")
		}
	case strings.TrimRight(endpoint, "/") == DiffusionURL:
		key = os.Getenv(diffusionKey)
		if strings.TrimSpace(key) == "" {
			return nil, "", fmt.Errorf("pi: %s is required", diffusionKey)
		}
	default:
		return nil, "", errors.New("pi: an alternate endpoint requires an explicit router credential")
	}
	selected, err := a.routerCatalogModel(ctx, endpoint, modelID(name), key)
	return selected, key, err
}

func (r Router) customModel(id string) *model.Model {
	window, output := r.ContextWindow, r.MaxTokens
	if window == 0 {
		window = max(8192, output)
	}
	if output == 0 {
		output = min(1024, window)
	}
	return &model.Model{
		Type: model.ModelTypeChat, ID: id, Name: id, Provider: "custom-router",
		Api: model.APIOpenAICompletions, BaseURL: r.BaseURL,
		Input: []string{"text"}, ContextWindow: window, MaxTokens: output,
		Compat: json.RawMessage(`{"supportsStore":false,"supportsDeveloperRole":false,"supportsReasoningEffort":false,"supportsUsageInStreaming":false,"maxTokensField":"max_tokens","thinkingFormat":"openai","supportsLongCacheRetention":false,"sendSessionAffinityHeaders":false,"requiresReasoningContentOnAssistantMessages":false}`),
	}
}

// Router requests carry a bearer credential or conversation content. Keep
// both on the configured endpoint even when it sends a redirect.
var routerHTTPClient = &http.Client{
	CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
}
