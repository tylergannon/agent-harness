//go:build !darwin && !dragonfly && !freebsd && !linux && !netbsd && !openbsd

package codexexec

import "os/exec"

func ownProcess(*exec.Cmd) {}
