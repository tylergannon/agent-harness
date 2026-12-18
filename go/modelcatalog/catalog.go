// Package modelcatalog resolves model families and native identifiers offline.
package modelcatalog

import (
	"fmt"
	"slices"
	"strconv"
	"strings"
)

type familyVersion struct {
	family, provider, version, native string
	historical                        bool
}

// Model is a provider-native selection. Version is populated for family
// members. Provider names the default Harness adapter.
type Model struct {
	Family, Version, Provider, ID string
	Historical                    bool
}

// Families returns the names of the families in the offline catalog.
func Families() []string {
	var names []string
	for name := range versions {
		names = append(names, name)
	}
	slices.Sort(names)
	return names
}

var versions, latest = indexFamilies(append(slices.Clone(generatedFamilies), antigravityFamilies...))

func indexFamilies(entries []familyVersion) (map[string]map[string]Model, map[string]Model) {
	versions := map[string]map[string]Model{}
	latest := map[string]Model{}
	for _, entry := range entries {
		m := Model{Family: entry.family, Version: entry.version, Provider: entry.provider, ID: entry.native, Historical: entry.historical}
		if versions[m.Family] == nil {
			versions[m.Family] = map[string]Model{}
		}
		versions[m.Family][m.Version] = m
		if current := latest[m.Family]; current.ID == "" || NewerVersion(m.Version, current.Version) {
			latest[m.Family] = m
		}
	}
	return versions, latest
}

// NewerVersion reports whether dotted numeric version a is later than b.
func NewerVersion(a, b string) bool {
	left, right := strings.Split(a, "."), strings.Split(b, ".")
	for i := range max(len(left), len(right)) {
		var l, r int
		if i < len(left) {
			l, _ = strconv.Atoi(left[i])
		}
		if i < len(right) {
			r, _ = strconv.Atoi(right[i])
		}
		if l != r {
			return l > r
		}
	}
	return false
}

// Family returns the newest family member or an explicit numeric version.
func Family(name, version string) (Model, bool) {
	if version == "" {
		m, ok := latest[name]
		return m, ok
	}
	m, ok := versions[name][version]
	return m, ok
}

// Members returns a copy of a family's version entries.
func Members(name string) []Model {
	members := make([]Model, 0, len(versions[name]))
	for _, m := range versions[name] {
		members = append(members, m)
	}
	slices.SortFunc(members, func(a, b Model) int { return strings.Compare(a.Version, b.Version) })
	return members
}

// Alias recognizes an unversioned or versioned shorthand. Claude shorthands
// may also include the claude- prefix.
func Alias(name string) (Model, bool) {
	if short, ok := strings.CutPrefix(name, "claude-"); ok {
		m, ok := latest[short]
		return m, ok && m.Provider == "claude"
	}
	if m, ok := latest[name]; ok {
		return m, true
	}
	family, version, ok := strings.Cut(name, "-")
	for ok {
		if m, ok := Family(family, version); ok {
			return m, true
		}
		next, rest, more := strings.Cut(version, "-")
		family, version, ok = family+"-"+next, rest, more
	}
	return Model{}, false
}

// NativeProvider infers the direct route from a recognized native ID prefix.
func NativeProvider(id string) string {
	switch {
	case strings.HasPrefix(id, "claude-"):
		return "claude"
	case strings.HasPrefix(id, "gemini-"):
		return "agy"
	case strings.HasPrefix(id, "diffusion/"):
		return "pi"
	case strings.HasPrefix(id, "gpt-"):
		return "codex"
	}
	for _, name := range []string{"o1", "o3", "o4"} {
		if id == name || strings.HasPrefix(id, name+"-") {
			return "codex"
		}
	}
	return ""
}

// Resolve applies a per-family pin and an optional provider constraint.
// Explicit providers can pass additional native IDs through for validation by
// their adapter. Only a recognized shorthand is reserved to its own provider.
func Resolve(name, provider string, pins map[string]string) (Model, error) {
	if name == "" || strings.ContainsAny(name, " \t\r\n\x00") {
		return Model{}, fmt.Errorf("expected a model name without whitespace")
	}
	if m, ok := Alias(name); ok {
		// The unversioned spelling, including claude-sonnet, can be pinned.
		if pin := pins[m.Family]; pin != "" && (name == m.Family || name == "claude-"+m.Family) {
			m.ID, m.Version, m.Historical = pin, "", false
			for version, member := range versions[m.Family] {
				if member.ID == pin {
					m.Version, m.Historical = version, member.Historical
					break
				}
			}
		}
		if m.Historical && (name == m.Family) {
			return Model{}, fmt.Errorf("Antigravity alias %q has no verified current target; choose an exact ID from agy models or pin the family in aliases", name)
		}
		if provider != "" && provider != m.Provider && !(provider == "codex-app-server" && m.Provider == "codex") {
			return Model{}, fmt.Errorf("model alias %q selects %s, conflicting with --provider %s", name, m.Provider, provider)
		}
		if provider != "" {
			m.Provider = provider
		}
		return m, nil
	}
	if provider == "" {
		provider = NativeProvider(name)
	}
	if provider == "" {
		return Model{}, fmt.Errorf("ambiguous model %q: choose --provider codex, codex-app-server, claude, agy, or pi, or select a configured --router", name)
	}
	return Model{Provider: provider, ID: name}, nil
}
