package codex

// Sandbox selects Codex's filesystem and process sandbox. The zero value is read-only.
// These sessions run unattended with the native approval policy set to never.
type Sandbox uint8

const (
	ReadOnly Sandbox = iota
	WorkspaceWrite
	FullAccess
)

func (s Sandbox) native() string {
	switch s {
	case WorkspaceWrite:
		return "workspace-write"
	case FullAccess:
		return "danger-full-access"
	default:
		return "read-only"
	}
}

func (s Sandbox) policy(workdir string) map[string]any {
	switch s {
	case WorkspaceWrite:
		return map[string]any{"type": "workspaceWrite", "writableRoots": []string{workdir}, "networkAccess": false}
	case FullAccess:
		return map[string]any{"type": "dangerFullAccess"}
	default:
		return map[string]any{"type": "readOnly"}
	}
}
