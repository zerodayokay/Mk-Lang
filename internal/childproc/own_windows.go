// Why: Windows does not end a process with its parent, however the parent ends.
// What: Own and LetGo, and the signals of RunInFront, for Windows.
// How: this process joins a job object that ends its members when its last
// handle closes. It holds the only handle, which no child inherits, and Windows
// closes that however the process ends. A process belongs to the jobs of the
// one that started it from its first instruction, so nothing slips through
// between a start and a later assignment. Jobs nest, so mk may run in a job of
// its caller, and a program under it may make jobs of its own. The limits are
// written into memory that Windows gives out, because their address would
// otherwise need unsafe or reflection.

package childproc

import (
	"fmt"
	"os"
	"sync"
	"sync/atomic"
	"syscall"
)

var (
	kernel32         = syscall.NewLazyDLL("kernel32.dll")
	createJob        = kernel32.NewProc("CreateJobObjectW")
	setJobLimits     = kernel32.NewProc("SetInformationJobObject")
	assignJob        = kernel32.NewProc("AssignProcessToJobObject")
	globalAlloc      = kernel32.NewProc("GlobalAlloc")
	globalFree       = kernel32.NewProc("GlobalFree")
	rtlFillMemory    = kernel32.NewProc("RtlFillMemory")
	allJobProcedures = []*syscall.LazyProc{createJob, setJobLimits, assignJob, globalAlloc, globalFree, rtlFillMemory}
)

const (
	// A process that asks to start outside the job may, as it may without one.
	limitBreakawayOK = 0x0800
	limitKillOnClose = 0x2000
)

// job is the job that Own made, 0 before that.
var job atomic.Uintptr

// Own makes the processes that this one starts from now on end with it, and
// those that they start. It is for the whole life of the process, and a second
// call changes nothing. On an error everything works as it does without Own.
func Own() error { return makeOwn() }

var makeOwn = sync.OnceValue(func() error {
	for _, p := range allJobProcedures {
		if err := p.Find(); err != nil {
			return err
		}
	}
	made, _, err := createJob.Call(0, 0)
	if made == 0 {
		return fmt.Errorf("CreateJobObject: %w", err)
	}
	if err := setLimits(made, limitBreakawayOK|limitKillOnClose); err != nil {
		_ = syscall.CloseHandle(syscall.Handle(made))
		return err
	}
	self, err := syscall.GetCurrentProcess()
	if err == nil {
		var r uintptr
		if r, _, err = assignJob.Call(made, uintptr(self)); r != 0 {
			job.Store(made)
			return nil
		}
	}
	_ = syscall.CloseHandle(syscall.Handle(made))
	return fmt.Errorf("AssignProcessToJobObject: %w", err)
})

// LetGo undoes Own: what still runs when this process ends runs on.
func LetGo() error {
	made := job.Load()
	if made == 0 {
		return nil
	}
	return setLimits(made, limitBreakawayOK)
}

// setLimits gives job exactly the limits of flags.
func setLimits(job uintptr, flags uint32) error {
	// JOBOBJECT_EXTENDED_LIMIT_INFORMATION, with the u32 LimitFlags at 16.
	const extendedLimits, size, flagsAt, zeroed = 9, 144, 16, 0x40
	limits, _, err := globalAlloc.Call(zeroed, size)
	if limits == 0 {
		return fmt.Errorf("GlobalAlloc: %w", err)
	}
	defer func() { _, _, _ = globalFree.Call(limits) }()
	for i := range uintptr(4) {
		_, _, _ = rtlFillMemory.Call(limits+flagsAt+i, 1, uintptr(byte(flags>>(8*i))))
	}
	if r, _, err := setJobLimits.Call(job, extendedLimits, limits, size); r == 0 {
		return fmt.Errorf("SetInformationJobObject: %w", err)
	}
	return nil
}

// frontSignals are Ctrl+C with Ctrl+Break, and the end of the console, the
// session or the system.
var frontSignals = []os.Signal{os.Interrupt, syscall.SIGTERM}

// passOn does nothing: Windows gives these events to every process of the
// console.
func passOn(*os.Process, os.Signal) {}
