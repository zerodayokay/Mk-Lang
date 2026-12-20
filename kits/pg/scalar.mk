// Why: PostgreSQL text results can be parsed by several getters. A typed
// projection also needs to check the server's column type, even for NULL.
//
// What: ScalarKind and ColDesc.Scalar.
//
// How: group built-in type identifiers by their lossless scalar getter.
// Driver-specific and user-defined values keep their type identifiers.

/// Families of simple values, or Other for values that need an explicit
/// application conversion such as NUMERIC, dates and arrays.
export enum ScalarKind {
    Bool
    Integer
    Float
    Text
    Bytes
    Other
}

/// Identify a supported scalar from its server type in constant time,
/// independently of text or binary encoding. Does not read a row.
export noalloc ColDesc.Scalar(&self): ScalarKind {
    return match self.type_oid {
        OidBool { ScalarKind.Bool }
        OidInt2 | OidInt4 | OidInt8 | OidOid { ScalarKind.Integer }
        OidFloat4 | OidFloat8 { ScalarKind.Float }
        OidText | OidName | OidVarchar | OidBpchar | OidJson | OidJsonb { ScalarKind.Text }
        OidBytea { ScalarKind.Bytes }
        _ { ScalarKind.Other }
    }
}
