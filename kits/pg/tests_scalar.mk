// Why: a typeless null and numeric text may look like other scalar values.
// What: server type families recognized by the projection adapter.
// How: vary both protocol encodings without creating a connection.

test "PG-Scalar checks the type identifier independently of encoding" {
    for format in 0..2 {
        var desc := ColDesc(name: "x", table_oid: 0, attr_num: 0, type_oid: 0,
            type_size: -1, type_mod: -1, format: Trunc[i16](format))
        for oid in [OidInt2, OidInt4, OidInt8, OidOid] {
            desc.type_oid = oid
            Assert(desc.Scalar() == ScalarKind.Integer)
        }
        for oid in [OidFloat4, OidFloat8] {
            desc.type_oid = oid
            Assert(desc.Scalar() == ScalarKind.Float)
        }
        for oid in [OidText, OidName, OidJson, OidJsonb, OidBpchar, OidVarchar] {
            desc.type_oid = oid
            Assert(desc.Scalar() == ScalarKind.Text)
        }
        for oid in [OidNumeric, OidInt4Array, OidDate, OidTimestamp, OidUuid] {
            desc.type_oid = oid
            Assert(desc.Scalar() == ScalarKind.Other)
        }
        desc.type_oid = OidBytea
        Assert(desc.Scalar() == ScalarKind.Bytes)
        desc.type_oid = OidBool
        Assert(desc.Scalar() == ScalarKind.Bool)
    }
}
