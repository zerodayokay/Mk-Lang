// Why: gives consumers a single root entry point for loading CLDR 47 + UCA 16
// data providers alongside direct imports of intl.{locale,segmenter,plural,
// number,list,relative,duration,display,calendar,datetime,collator}.
//
// What: BakedFull, BakedMinimal, FromBytes, and Provider re-export helpers.
//
// How: thin zero-cost wrappers over intl.blob.

import blob

/// Returns the full demand-paged CLDR 47 + UCA 16 zero-copy `blob.Provider`
/// (~3.94 MiB static read-only blob; zero startup cost).
export BakedFull(): blob.Provider {
    return blob.BakedFull()
}

/// Returns the compact (<100 KiB) minimal CLDR 47 + UCA 16 `blob.Provider`.
export BakedMinimal(): blob.Provider {
    return blob.BakedMinimal()
}

/// Validates and wraps externally loaded or mmap'd `MKCLDR01` bytes.
export FromBytes(data: []u8): blob.InvalidBlob!blob.Provider from data {
    return try blob.Provider.FromBytes(data)
}
