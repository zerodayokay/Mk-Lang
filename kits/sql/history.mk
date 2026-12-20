// Why: a version number alone cannot distinguish an applied migration from
// a later edit or a different schema at the same version.
//
// What: Migration, Stamp, History and Pending.
//
// How: validate the ordered plan and check the stored history as a prefix.
// A streaming check retains just the plan and the next index. Drivers own
// locking, transaction boundaries, DDL, parameter syntax and persistence.

import std.binary
import std.hash

/// One ordered change. Supply complete statements, including any embedded
/// semicolons. Versions are positive, strictly increasing and may have gaps.
export struct Migration {
    export version: i64
    export name: str
    export statements: []str
}

/// Persist these three fields together with the change, in one transaction
/// where the database supports transactional DDL. Name borrows its source.
export struct Stamp {
    export version: i64
    export name: str
    export digest: [32]u8
}

/// A missing or edited change, extra history or invalid application plan.
export enum Drift {
    PlanOrder
    EmptyName
    EmptyChange
    InvalidStatement
    Extra
    Version
    Name
    Digest
}

impl Format for Drift {
    Format(&self, w: mut Writer): WriteError!void {
        try w.Str(match *self {
            .PlanOrder { "versions must be positive and increasing" }
            .EmptyName { "migration needs a name without NUL" }
            .EmptyChange { "migration needs a statement" }
            .InvalidStatement { "empty statement or embedded NUL" }
            .Extra { "database has an additional migration" }
            .Version { "migration missing or out of order" }
            .Name { "migration name changed" }
            .Digest { "migration contents changed" }
        })
    }
}

/// The zero-based plan or history index of the first discrepancy.
export error Conflict(reason: Drift, index: int)

/// SHA-256 of each statement in order, framed by its byte length as an
/// unsigned big-endian 64-bit word. Version and name are compared separately.
/// O(bytes + statements), fixed stack space, no normalization.
export Migration.Stamp(self): Stamp from self {
    var h := hash.Sha256State.New()
    var len: [8]u8 = [0; 8]
    for text in self.statements {
        binary.Big.PutU64(mut len, 0, Trunc[u64](text.Len())).Must()
        h.Bytes(&len)
        h.Bytes(text.AsBytes())
    }
    return Stamp(version: self.version, name: self.name, digest: h.Sum())
}

/// Verification state. Feed existing stamps in increasing version order
/// and use Remaining only after the driver reports successful end of rows.
export plain view struct History {
    plan: []Migration
    next: int
}

// Reject blank input and NULs without assigning SQL grammar to this layer.
Nonempty(s: str): bool {
    var visible := false
    for b in s.AsBytes() {
        if b == 0 { return false }
        if b != 32 && (b < 9 || b > 13) { visible = true }
    }
    return visible
}

/// Validate all migrations before applying any, including unapplied ones.
/// O(bytes + statements + migrations). Borrows plan, no allocation.
export History.Start(plan: []Migration): Conflict!History from plan {
    var version: i64 = 0
    for i, change in plan {
        if change.version <= version { fail Conflict(reason: Drift.PlanOrder, index: i) }
        version = change.version
        if !Nonempty(change.name) { fail Conflict(reason: Drift.EmptyName, index: i) }
        if change.statements.Len() == 0 { fail Conflict(reason: Drift.EmptyChange, index: i) }
        for text in change.statements {
            if !Nonempty(text) { fail Conflict(reason: Drift.InvalidStatement, index: i) }
        }
    }
    return History(plan, next: 0)
}

/// Check the next persisted stamp and advance only on success. Does not
/// retain the stamp or its name. Cost is the size of one migration.
export History.Accept(mut self, applied: Stamp): Conflict!void {
    i := self.next
    if i >= self.plan.Len() { fail Conflict(reason: Drift.Extra, index: i) }
    change := self.plan[i]
    if change.version != applied.version { fail Conflict(reason: Drift.Version, index: i) }
    if change.name != applied.name { fail Conflict(reason: Drift.Name, index: i) }
    expected := change.Stamp()
    for j, b in &expected.digest {
        if *b != applied.digest[j] { fail Conflict(reason: Drift.Digest, index: i) }
    }
    self.next += 1
}

/// Untouched plan suffix after the stamps verified so far. O(1).
export History.Remaining(self): []Migration from self {
    return self.plan[self.next..]
}

/// Validate a complete, ordered history and return the changes still to run.
/// O(plan bytes + history name bytes), constant auxiliary space. The result
/// borrows only plan. A driver must still serialize inspection and application.
export Pending(plan: []Migration, applied: []Stamp): Conflict![]Migration from plan {
    var state := try History.Start(plan)
    for stamp in applied { try state.Accept(stamp) }
    return state.Remaining()
}
