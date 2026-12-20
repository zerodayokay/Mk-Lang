// Why: before enabling a native worker an embedder needs to know that
// abandoned metadata cannot be published and its observer can be removed.
// What: two isolated preflight checks for the current process.
// How: reject a table in an uncommitted page and briefly install a
// pass-through observer. The register sample is a local value. The
// observer never resumes execution or changes an OS record.

import std.atomic
import std.runtime
import std.vm

/// A table cannot outlive its backing pages. Check the application can
/// discard a pending registration after a decommit. No entry point or
/// table contents are needed for this rejection.
export CheckUnwind(): vm.Error!bool {
    unsafe "only this call owns the region, and all registration ends before release" {
        page := vm.PageSize()
        var r := try vm.CodeRegion.Reserve(page)
        defer r.Release()
        try r.Commit(0, page)
        try r.Decommit(0, page)
        defer r.UnregisterUnwind()
        r.RegisterUnwind(0, 12) else e {
            match e {
                vm.Os(code) { return code == 487 }
                _ { fail e }
            }
        }
        return false
    }
}

// Keep only a category. The callback needs neither allocation nor a lock
// and passes any real fault to the runtime without touching its context.
var Category: atomic.Atomic[u32] = atomic.Atomic[u32].New(0)

Observe(c: &runtime.FaultContext): runtime.FaultAction {
    n: u32 = match c.Kind() {
        runtime.FaultKind.Stack { 1 }
        runtime.FaultKind.Access { 2 }
        runtime.FaultKind.Illegal { 3 }
    }
    Category.Store(n, atomic.Release)
    return runtime.FaultAction.Pass
}

/// Exercise a copy of a recorded sample. Check the program counter, stack
/// pointer and a general register independently, leaving the original
/// record unchanged. The sample is never installed in a thread.
export CheckObserver(): bool {
    unsafe "the static observer only stores a category atomically and always passes the original fault" {
        id := runtime.AddFaultFilter(Observe)
        defer runtime.RemoveFaultFilter(id)
        original := Zero[runtime.FaultContext]()
        var copy := original
        copy.SetPc(128)
        copy.SetSp(4096)
        copy.SetReg(0, 37)
        if copy.Pc() != 128 || copy.Sp() != 4096 || copy.Reg(0) != 37 || copy.Addr() != original.Addr() {
            return false
        }
        if original.Pc() != 0 || original.Sp() != 0 || original.Reg(0) != 0 { return false }
        Category.Store(0, atomic.Release)
        match Observe(&copy) {
            .Pass { return Category.Load(atomic.Acquire) == 1 }
            .Resume(..) { return false }
        }
    }
}
