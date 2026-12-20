// Why: request data must never create new series on a hot path.
// What: a caller-sized set of metrics, fixed labels and histogram bounds.
// How: validate the whole table first. Borrow its names, keep one cell
// per series in the arena and lend typed handles to workers.

import std.ascii
import std.atomic

/// The supported metric types. Histogram bounds are inclusive. A final
/// bucket for all values above the last bound is implicit.
export enum Kind {
    Counter
    Gauge
    Histogram(bounds: []u64)
}

/// A name and value, both borrowed. Label order is part of the schema.
export struct Label {
    export name: str
    export value: str
}

/// An empty label set for an unlabelled series.
export const NoLabels: []Label = []

/// A single series. Place all entries for a metric next to one another
/// and give them the same kind, bounds and ordered label names.
export struct Series {
    export name: str
    export kind: Kind
    export labels: []Label
}

/// Why a declaration failed. Limit includes an exceeded series budget.
export enum Problem {
    Limit
    Name
    Label
    Bounds
    Duplicate
    Family
}

/// A rejected declaration and its zero-based position. For an invalid
/// capacity the position is zero. No label values are included.
export error Invalid(index: int, problem: Problem)

/// The largest number of finite buckets in one histogram.
export const MaxBounds = 16

const MaxSeries = 4096
const MaxLabels = 8
const MaxName = 96
const MaxValue = 256

/// Immutable declarations with one independently synchronized cell per
/// series. Share a reference or any of its typed handles across tasks.
export view struct Registry {
    series: []Series
    cells: []atomic.Spin[Reading]
}

/// Validate before allocating. At most capacity series, up to 4096,
/// eight labels per series, 96 bytes per name and 256 per label value.
/// Reject duplicate series and incompatible definitions. Borrows the
/// declarations and uses O(series) arena space. O(series squared) setup
/// with bounded names, labels and bucket lists. No later growth.
export Registry.New(
    a: &Arena, series: []Series, capacity: int,
): Invalid|OutOfMemory!Registry from a, series {
    if capacity < 0 || capacity > MaxSeries { fail Invalid(index: 0, problem: Problem.Limit) }
    if series.Len() > capacity { fail Invalid(index: capacity, problem: Problem.Limit) }
    for i, item in series {
        try Validate(i, item, series[..i])
    }
    var cells := List[atomic.Spin[Reading]].New(a)
    try cells.Reserve(series.Len())
    for _ in 0..series.Len() {
        try cells.Push(atomic.Spin[Reading].New(Zero()))
    }
    return Registry(series, cells: cells.Done()[..])
}

/// The number of series, independent of the number of updates.
export noalloc nosuspend Registry.Len(&self): int {
    return self.series.Len()
}

Name(s: str): bool {
    if s == "" || s.Len() > MaxName || s.StartsWith("__") { return false }
    for i, c in s.AsBytes() {
        if c != b'_' && !ascii.IsAlpha(c) && (i == 0 || !ascii.IsDigit(c)) { return false }
    }
    return true
}

SameKind(a: Kind, b: Kind): bool {
    match a {
        .Counter {
            return match b {
                .Counter { true }
                _ { false }
            }
        }
        .Gauge {
            return match b {
                .Gauge { true }
                _ { false }
            }
        }
        .Histogram(bounds) {
            match b {
                .Histogram(bounds: other) {
                    if bounds.Len() != other.Len() { return false }
                    for j, v in bounds {
                        if v != other[j] { return false }
                    }
                    return true
                }
                _ { return false }
            }
        }
    }
}

SameLabels(a: []Label, b: []Label): bool {
    if a.Len() != b.Len() { return false }
    for j, label in a {
        if label.name != b[j].name || label.value != b[j].value { return false }
    }
    return true
}

Validate(i: int, item: Series, previous: []Series): Invalid!void {
    name := item.name
    if !Name(name) || name.EndsWith("_bucket") || name.EndsWith("_sum") || name.EndsWith("_count") {
        fail Invalid(index: i, problem: Problem.Name)
    }
    labels := item.labels
    if labels.Len() > MaxLabels { fail Invalid(index: i, problem: Problem.Limit) }
    for j, label in labels {
        if !Name(label.name) || label.name == "le" {
            fail Invalid(index: i, problem: Problem.Label)
        }
        if label.value.Len() > MaxValue { fail Invalid(index: i, problem: Problem.Limit) }
        for other in labels[..j] {
            if other.name == label.name { fail Invalid(index: i, problem: Problem.Duplicate) }
        }
    }
    match item.kind {
        .Histogram(bounds) {
            if bounds.Len() == 0 || bounds.Len() > MaxBounds {
                fail Invalid(index: i, problem: Problem.Bounds)
            }
            for j, limit in bounds {
                if j > 0 && limit <= bounds[j - 1] {
                    fail Invalid(index: i, problem: Problem.Bounds)
                }
            }
        }
        _ {}
    }
    for earlier in previous {
        if earlier.name != name { continue }
        if previous[i - 1].name != name || !SameKind(item.kind, earlier.kind) ||
            earlier.labels.Len() != labels.Len() { fail Invalid(index: i, problem: Problem.Family) }
        for j, field in labels {
            if field.name != earlier.labels[j].name { fail Invalid(
                index: i,
                problem: Problem.Family,
            ) }
        }
        if SameLabels(labels, earlier.labels) { fail Invalid(index: i, problem: Problem.Duplicate) }
    }
}

Registry.Find(&self, name: str, labels: []Label): ?int {
    for i, item in self.series {
        if item.name == name && SameLabels(item.labels, labels) { return some(i) }
    }
    return none
}
