// Why: every number in a font file can point outside it.
//
// What: Bytes, a table's bytes whose reads fail with the table's name.
//
// How: std.binary checks each read. Offsets are sums of at most a few 32-bit
// numbers, which an int holds.

import std.binary

plain view struct Bytes {
    d: []u8
    table: Table
}

Bytes.U8(&self, at: int): BadFont!int {
    if at < 0 || at >= self.d.Len() {
        fail BadFont(table: self.table, at)
    }
    return int(self.d[at])
}

Bytes.U16(&self, at: int): BadFont!int {
    x := binary.Big.U16(self.d, at) else fail BadFont(table: self.table, at)
    return int(x)
}

Bytes.I16(&self, at: int): BadFont!int {
    x := binary.Big.I16(self.d, at) else fail BadFont(table: self.table, at)
    return int(x)
}

Bytes.U32(&self, at: int): BadFont!int {
    x := binary.Big.U32(self.d, at) else fail BadFont(table: self.table, at)
    return int(x)
}

// Part is the table's bytes from at on.
Bytes.Part(&self, at: int): BadFont!Bytes from self.d {
    if at < 0 || at > self.d.Len() {
        fail BadFont(table: self.table, at)
    }
    return Bytes(d: self.d[at..], table: self.table)
}
