// Why: the access list of a directory made for a container is also the only
// sign that the Kit made it, so making one and recognizing one must agree.
//
// What: Place, Refused, and GrantSddl with the list in text form.
//
// How: plain text, so every target compiles and tests it.

// FILE_GENERIC_READ | FILE_GENERIC_EXECUTE, and what changing adds: write
// everywhere, and delete everywhere below the directory itself. Neither
// changing the access list nor taking ownership is ever in it.
const ReadMask: str = "0x1200a9"
const ModifyRootMask: str = "0x1201bf"
const ModifyBelowMask: str = "0x1301bf"

/// A path was refused, and nothing was changed.
export error Refused(reason: str)

/// Where a directory lies: the root of a drive as "C:\", and the parts below
/// it with one backslash between two. No part is empty, holds a colon or
/// ends in a dot or a space.
export struct Place {
    export drive: str
    export below: str
}

/// A protected access list that names three identities: the user, who also
/// owns the directory even when an elevated process creates it, the system
/// and the container. All are SIDs in text form.
export GrantSddl(
    a: &Arena,
    user: str,
    container: str,
    modify: bool,
): OutOfMemory!str from a {
    entries := if modify {
        try a.Fmt(
            "(A;;{root};;;{sid})(A;OICIIO;{below};;;{sid})",
            (root: ModifyRootMask, below: ModifyBelowMask, sid: container),
        )
    } else {
        try a.Fmt("(A;OICI;{m};;;{sid})", (m: ReadMask, sid: container))
    }
    return try a.Fmt(
        "O:{user}D:P(A;OICI;FA;;;{user})(A;OICI;FA;;;SY){entries}",
        (user, entries),
    )
}
