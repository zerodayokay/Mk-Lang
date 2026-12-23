// Why: a program that names the container operations must still build for a
// target that has no AppContainer.
//
// What: Derive, Register, Unregister, Folder, CreateDirectory, RemoveGranted,
// Launch and Child with the signatures of the Windows module.
//
// How: every operation fails. The public functions check the target first,
// so none of these is reached.

import src.confine.record

const NoSuchCall: i64 = 1

export Derive(a: &Arena, io: Io, name: str): record.Error!str from a {
    fail record.Failed(code: NoSuchCall, op: "Derive")
}

export Register(a: &Arena, io: Io, name: str): record.Error!str from a {
    fail record.Failed(code: NoSuchCall, op: "Register")
}

export Unregister(a: &Arena, io: Io, name: str): record.Error!int {
    fail record.Failed(code: NoSuchCall, op: "Unregister")
}

export Folder(a: &Arena, io: Io, sid: str): record.Error!?str from a {
    fail record.Failed(code: NoSuchCall, op: "Folder")
}

export CreateDirectory(
    a: &Arena,
    io: Io,
    place: &record.Place,
    container: str,
    modify: bool,
): record.Error|record.Refused!void {
    fail record.Failed(code: NoSuchCall, op: "CreateDirectory")
}

export RemoveGranted(
    a: &Arena,
    io: Io,
    place: &record.Place,
): record.Error|record.Refused!int {
    fail record.Failed(code: NoSuchCall, op: "RemoveGranted")
}

export linear struct Child {
    /// The process id, for display.
    export pid: u32
}

export Launch(a: &Arena, io: Io, request: &record.Request): record.Error!Child {
    fail record.Failed(code: NoSuchCall, op: "Launch")
}

export Child.Confinement(
    &self,
    a: &Arena,
    io: Io,
    request: &record.Request,
): record.Error!record.Confinement from a {
    fail record.Failed(code: NoSuchCall, op: "Confinement")
}

export Child.Supervise(
    mut self,
    io: Io,
    input: []u8,
    output: mut []u8,
    errors: mut []u8,
    wall_ns: i64,
    written_limit: ?u64,
    processor_limit_ns: ?i64,
): record.Failed!record.Outcome {
    fail record.Failed(code: NoSuchCall, op: "Supervise")
}

export Child.Close(self) {
    Child(..) := self
}
