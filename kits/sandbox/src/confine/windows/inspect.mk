// Why: a restriction that was asked for is not yet one that holds. A flag
// that this Windows ignores would go unnoticed.
//
// What: Child.Confinement, the state Windows reports for a child before it
// runs.
//
// How: one query for each restriction, of the child's token, its job and its
// process policies. The caller compares the answers with its request.

import c.windows
import src.confine.record
import std.raw

// The first bit of both policies is the refusal, the second only audits.
const PolicyRefuses: u32 = 1

/// Reads the child's effective restrictions back from Windows, for a
/// comparison with request. The text lives in a.
export Child.Confinement(
    &self,
    a: &Arena,
    io: Io,
    request: &record.Request,
): record.Error!record.Confinement from a {
    unsafe "advapi32; the token is closed on every path and each query writes at most its buffer's size" {
        var token := raw.Null[void]()
        if windows.OpenProcessToken(
            Address(self.process),
            Cast[u32](windows.TokenQuery),
            raw.OfMut(mut token),
        ) == 0 {
            fail record.Failed(code: LastError(), op: "OpenProcessToken")
        }
        defer CloseRaw(raw.Addr(token))
        level := try TokenAnswer(a, token, windows.TokenIntegrityLevel)
        label := raw.Read(raw.PtrCast[u64, windows.TokenMandatoryLabel](raw.Data(level)))
        privileges := try TokenAnswer(a, token, windows.TokenPrivilegesConst)
        held := try TokenAnswer(a, token, windows.TokenCapabilities)
        return record.Confinement(
            container: try ContainerOf(a, io, token),
            capabilities: Cast[int](raw.Read(raw.PtrCast[u64, u32](raw.Data(held)))),
            has_capabilities: try HoldsAll(a, io, held, request.capabilities),
            integrity_rid: raw.Read(windows.GetSidSubAuthority(label.label.sid, 0)),
            elevated: (try TokenWord(token, windows.TokenElevationConst)) != 0,
            privileges: Cast[int](raw.Read(raw.PtrCast[u64, u32](raw.Data(privileges)))),
            in_job: try self.InJob(),
            ui_flags: try UiFlags(self.job),
            denies_children: (try self.Policy(windows.ProcessChildProcessPolicy)) & PolicyRefuses != 0,
            denies_win32k: (try self.Policy(windows.ProcessSystemCallDisablePolicy)) & PolicyRefuses != 0,
        )
    }
}

ContainerOf(a: &Arena, io: Io, token: *void): record.Error!?str from a {
    if (try TokenWord(token, windows.TokenIsAppContainer)) == 0 {
        return none
    }
    answer := try TokenAnswer(a, token, windows.TokenAppContainerSid)
    unsafe "the answer starts with the pointer to a SID that it also holds" {
        sid := raw.Read(raw.PtrCast[
            u64,
            windows.TokenAppcontainerInformation,
        ](raw.Data(answer)))
        return some(try SidText(a, io, raw.Addr(sid.token_app_container)))
    }
}

// HoldsAll is whether held, a TOKEN_GROUPS record, names every SID of texts.
HoldsAll(a: &Arena, io: Io, held: []u64, texts: []str): record.Error!bool {
    wanted := try ParseSids(a, io, texts)
    defer wanted.Close()
    for one in wanted.entries {
        var found := false
        unsafe "the count at byte 0 is of the entries from byte 8, whose SIDs the record also holds" {
            count := Cast[int](raw.Read(raw.PtrCast[u64, u32](raw.Data(held))))
            first := raw.PtrCast[u64, windows.SidAndAttributes](raw.Offset(raw.Data(held), 1))
            for i in 0..count {
                found = found || windows.EqualSid(raw.Read(raw.Offset(first, i)).sid, one.sid) != 0
            }
        }
        if !found {
            return false
        }
    }
    return true
}

Child.InJob(&self): record.Failed!bool {
    var inside: i32 = 0
    unsafe "kernel32; both handles are open" {
        if windows.IsProcessInJob(
            Address(self.process),
            Address(self.job),
            raw.OfMut(mut inside),
        ) == 0 {
            fail record.Failed(code: LastError(), op: "IsProcessInJob")
        }
    }
    return inside != 0
}

UiFlags(job: uint): record.Failed!u32 {
    var flags: u32 = 0
    unsafe "kernel32; the record is one 32-bit word" {
        if windows.QueryInformationJobObject(
            Address(job),
            windows.JobObjectBasicUiRestrictionsConst,
            raw.PtrCast[u32, void](raw.OfMut(mut flags)),
            Cast[u32](SizeOf[u32]()),
            raw.Null[u32](),
        ) == 0 {
            fail record.Failed(code: LastError(), op: "QueryInformationJobObject")
        }
    }
    return flags
}

Child.Policy(&self, policy: i32): record.Failed!u32 {
    var flags: u32 = 0
    unsafe "kernel32; both policies read here are one 32-bit word" {
        if windows.GetProcessMitigationPolicy(
            Address(self.process),
            policy,
            raw.PtrCast[u32, void](raw.OfMut(mut flags)),
            Cast[u64](SizeOf[u32]()),
        ) == 0 {
            fail record.Failed(code: LastError(), op: "GetProcessMitigationPolicy")
        }
    }
    return flags
}

TokenWord(token: *void, class: i32): record.Failed!u32 {
    var word: u32 = 0
    var used: u32 = 0
    unsafe "advapi32; word is a live 4-byte buffer" {
        if windows.GetTokenInformation(
            token,
            class,
            raw.PtrCast[u32, void](raw.OfMut(mut word)),
            Cast[u32](SizeOf[u32]()),
            raw.OfMut(mut used),
        ) == 0 {
            fail record.Failed(code: LastError(), op: "GetTokenInformation")
        }
    }
    return word
}

// TokenAnswer is a variable-sized answer about token, in a buffer of a that
// also holds every SID the answer points to.
TokenAnswer(a: &Arena, token: *void, class: i32): record.Error![]u64 from a {
    var size: u32 = 0
    unsafe "advapi32; a null buffer asks only for the size" {
        _ = windows.GetTokenInformation(token, class, raw.Null[void](), 0, raw.OfMut(mut size))
    }
    answer := try a.Slice[u64](Cast[int]((size + 7) / 8) + 1)
    try TokenRecord(token, class, answer)
    return answer[..]
}
