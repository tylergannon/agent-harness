// Command catalog-export writes the Go harness model catalog as JSON using
// only the exported modelcatalog accessors. Run it through export.sh.
package main

import (
	"encoding/json"
	"fmt"
	"os"

	"github.com/tylergannon/agent-harness-go/modelcatalog"
)

type member struct {
	Version    string `json:"version"`
	Provider   string `json:"provider"`
	ID         string `json:"id"`
	Historical bool   `json:"historical,omitempty"`
}

type family struct {
	Name    string   `json:"name"`
	Latest  string   `json:"latest"`
	Members []member `json:"members"`
}

type catalog struct {
	Source   source   `json:"source"`
	Families []family `json:"families"`
}

type source struct {
	Repository string `json:"repository"`
	Commit     string `json:"commit"`
	Package    string `json:"package"`
}

func main() {
	if len(os.Args) != 2 {
		fmt.Fprintln(os.Stderr, "usage: catalog-export COMMIT")
		os.Exit(2)
	}
	out := catalog{Source: source{
		Repository: "https://github.com/tylergannon/agent-harness-go",
		Commit:     os.Args[1],
		Package:    "modelcatalog",
	}}
	for _, name := range modelcatalog.Families() {
		latest, ok := modelcatalog.Family(name, "")
		if !ok {
			fmt.Fprintf(os.Stderr, "family %q has no latest member\n", name)
			os.Exit(1)
		}
		f := family{Name: name, Latest: latest.Version}
		for _, m := range modelcatalog.Members(name) {
			f.Members = append(f.Members, member{Version: m.Version, Provider: m.Provider, ID: m.ID, Historical: m.Historical})
		}
		out.Families = append(out.Families, f)
	}
	data, err := json.MarshalIndent(out, "", "  ")
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
	os.Stdout.Write(append(data, '\n'))
}
