package sessionlock

import (
	"errors"
	"golang.org/x/sys/windows"
	"os"
	"unsafe"
)

func Acquire(path string) (*os.File, error) {
	p, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return nil, err
	}
	// Deny sharing until the owner closes its handle.
	h, err := windows.CreateFile(p, windows.GENERIC_READ|windows.GENERIC_WRITE, 0, nil, windows.OPEN_ALWAYS, windows.FILE_ATTRIBUTE_NORMAL, 0)
	if errors.Is(err, windows.ERROR_SHARING_VIOLATION) {
		return nil, errors.New("session has an active operation; wait for it to finish")
	}
	if err != nil {
		return nil, &os.PathError{Op: "open session lock", Path: path, Err: err}
	}
	return os.NewFile(uintptr(h), path), nil
}
func Release(f *os.File) { _ = f.Close() }

// Windows SDK launchers specify their own inherited handle lists. Contain
// native children in the single-session worker's job so terminating the
// worker terminates the children too. Never put the shared Codex daemon here.
func ProtectChildren(_ *os.File) (func(bool), error) {
	job, err := windows.CreateJobObject(nil, nil)
	if err != nil {
		return nil, err
	}
	var info windows.JOBOBJECT_EXTENDED_LIMIT_INFORMATION
	setFlags := func(flags uint32) error {
		info.BasicLimitInformation.LimitFlags = flags
		_, err := windows.SetInformationJobObject(job, windows.JobObjectExtendedLimitInformation, uintptr(unsafe.Pointer(&info)), uint32(unsafe.Sizeof(info)))
		return err
	}
	if err = setFlags(windows.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE); err == nil {
		err = windows.AssignProcessToJobObject(job, windows.CurrentProcess())
	}
	if err != nil {
		_ = windows.CloseHandle(job)
		return nil, err
	}
	return func(completed bool) {
		// Native cleanup finished normally. Disarm before closing the job
		// containing this process. On failure OS exit owns the final handle.
		if completed && setFlags(0) == nil {
			_ = windows.CloseHandle(job)
		}
	}, nil
}
