//go:build darwin || dragonfly || freebsd || linux || netbsd || openbsd

package codexexec

import (
	"os"
	"os/exec"
	"syscall"
)

func ownProcess(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	cmd.Cancel = func() error {
		// Codex runs shell tools in separate groups. Give the native
		// interrupt handler time to stop them before exec's kill deadline.
		err := syscall.Kill(-cmd.Process.Pid, syscall.SIGINT)
		if err == syscall.ESRCH {
			return os.ErrProcessDone
		}
		return err
	}
}
