// Why: a buffered response and a streaming response have identical TDS
// descriptors, null bitmaps, output parameters and statement boundaries.
//
// What: readers for one COLMETADATA, ROW, NBCROW, DONE, ERROR, INFO or
// RETURNVALUE token body.
//
// How: keep the packet cursor separate from the arena that owns a decoded
// field. Each count belongs to exactly one statement.

ReadColumns(r: mut TokReader, a: &Arena, lim: Limits): Error!?[]Column from a {
    count := try r.ReadU16LE()
    if count == 0xFFFF {
        return none
    }
    n := int(count)
    if n > lim.max_columns {
        fail Protocol(detail: "COLMETADATA column count exceeds max_columns")
    }
    // Even a fixed-width column with no name needs eight descriptor bytes.
    if n > r.Rem() / 8 {
        fail Protocol(detail: "column descriptors exceed remaining bytes")
    }
    var cols := try List[Column].WithCapacity(a, n)
    for _ in 0..n {
        _ = try r.ReadU32LE() // UserType
        flags := try r.ReadU16LE()
        var col := Column(name: "", nullable: (flags & 1) != 0, ..zero)
        try DecodeTypeInfo(r, a, mut col)
        col.name = try r.ReadBVarChar(a)
        try cols.Push(col)
    }
    return some(cols.Done()[..])
}

ReadRow(
    r: mut TokReader,
    a: &Arena,
    cols: []Column,
    bitmap: bool,
    lim: Limits,
): Error!Row from a, cols {
    n := cols.Len()
    if n == 0 {
        fail Protocol(detail: "TDS row without column metadata")
    }
    off := if bitmap { try r.TakeRange((n + 7) / 8) } else { 0 }
    var vals := try List[Value].WithCapacity(a, n)
    for i in 0..n {
        if bitmap && (r.Bytes()[off + i / 8] & (u8(1) << Trunc[u8](i % 8))) != 0 {
            try vals.Push(Value.Null)
        } else {
            try vals.Push(try DecodeColValue(r, a, &cols[i], lim))
        }
    }
    return Row(cols, values: vals.Done()[..])
}

ReadDone(r: mut TokReader, total: mut i64): Error!(status: u16, rows: i64) {
    status := try r.ReadU16LE()
    _ = try r.ReadU16LE() // CurCmd
    count := try r.ReadU64LE()
    if (status & DoneCount) == 0 {
        return (status, rows: 0)
    }
    if count > 0x7FFF_FFFF_FFFF_FFFF - Cast[u64](*total) {
        fail Protocol(detail: "TDS affected row count exceeds i64")
    }
    rows := Cast[i64](count)
    *total += rows
    return (status, rows)
}

ReadNotice(r: mut TokReader, a: &Arena): Error!ServerInfo from a {
    size := int(try r.ReadU16LE())
    start := r.pos
    number := Trunc[i32](try r.ReadU32LE())
    state := try r.ReadU8()
    class := try r.ReadU8()
    message := try r.ReadUsVarChar(a)
    server := try r.ReadBVarChar(a)
    proc := try r.ReadBVarChar(a)
    line := Trunc[i32](try r.ReadU32LE())
    if r.pos - start != size {
        fail Protocol(detail: "incorrect TDS notice length")
    }
    return ServerInfo(number, state, class, message, server, proc, line)
}

ReadFailure(r: mut TokReader, a: &Arena): Error!ServerError {
    var sc := try a.Sub()
    defer sc.Free()
    e := try ReadNotice(r, &sc)
    return MakeServerError(e.number, e.state, e.class, e.message, e.server, e.proc, e.line)
}

ReadOutput(r: mut TokReader, a: &Arena, lim: Limits): Error!ReturnParam from a {
    ordinal := try r.ReadU16LE()
    name := try r.ReadBVarChar(a)
    status := try r.ReadU8()
    _ = try r.ReadU32LE() // UserType
    flags := try r.ReadU16LE()
    var col := Column(name, nullable: (flags & 1) != 0, ..zero)
    try DecodeTypeInfo(r, a, mut col)
    value := try DecodeColValue(r, a, &col, lim)
    return ReturnParam(ordinal, name, status, value)
}

SkipAuxiliary(r: mut TokReader, token: u8): Error!void {
    match token {
        TokOrder | TokTabName | TokColInfo {
            n := int(try r.ReadU16LE())
            try r.Skip(n)
        }
        TokSessionState | TokFedAuthInfo {
            n := int(try r.ReadU32LE())
            try r.Skip(n)
        }
        TokFeatureExtAck {
            for {
                if try r.ReadU8() == 0xFF {
                    break
                }
                n := int(try r.ReadU32LE())
                try r.Skip(n)
            }
        }
        _ { fail Protocol(detail: "unknown TDS token in server response") }
    }
}
