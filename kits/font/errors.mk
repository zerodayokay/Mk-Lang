// Why: a font file is input from anywhere, so every way it can be wrong needs
// a name, and what this kit leaves out must not look like a broken file.
//
// What: BadFont with Table, Unsupported with Feature, TooLarge and the union
// Error.
//
// How: BadFont carries the table and the offset inside it, which is enough to
// find the place with any font tool.

/// The bytes break the format, or refer to a place outside them. at is the
/// offset inside the table where the read failed.
export error BadFont(table: Table, at: int)

/// The font or the glyph is sound and needs something this kit does not have.
export error Unsupported(what: Feature)

/// A glyph with more points or parts, or a picture with more pixels, than the
/// kit takes: MaxPoints, MaxParts, MaxPixels.
export error TooLarge

/// Every way reading or drawing a font can fail.
export type Error = BadFont | Unsupported | TooLarge | OutOfMemory

/// The parts of a font file that this kit reads.
export open enum Table {
    /// The header with the list of tables, or of the fonts in a collection.
    Directory
    /// `head`: units per em and the form of `loca`.
    Head
    /// `maxp`: the number of glyphs.
    Maxp
    /// `hhea`: line metrics and the number of widths.
    Hhea
    /// `hmtx`: the widths.
    Hmtx
    /// `loca`: where each glyph starts.
    Loca
    /// `glyf`: the outlines.
    Glyf
    /// `cmap`: from characters to glyphs.
    Cmap
    /// `kern`: kerning in its old form.
    Kern
    /// `GPOS`: kerning in its new form.
    Gpos
    /// `OS/2`: more line metrics.
    Os2
}

/// What a font can hold that this kit does not use. Face.LeavesOut tells
/// which of them a font has.
export open enum Feature {
    /// Cubic outlines, in `CFF ` or `CFF2`. A font without `glyf` fails.
    CubicOutlines
    /// A font packed as WOFF or WOFF2. It fails.
    Packed
    /// A `cmap` with no table for Unicode in form 4, 6 or 12. It fails.
    CharacterMap
    /// Glyphs as pictures: `sbix`, `CBDT`, `EBDT`. The outlines are used.
    Pictures
    /// Glyphs in colour or as SVG: `COLR`, `SVG `. The outlines are used.
    Color
    /// The axes of a variable font, `fvar`. Its default form is drawn.
    Variations
    /// Instructions that move an outline to the pixels, `fpgm`. They are not
    /// run. RowFit is the kit's own way to clear rows.
    Instructions
    /// Substitution of glyphs, `GSUB`: ligatures, joined and reordered forms.
    Substitution
    /// Marks placed by the font, in `GPOS`. A mark stands where its own
    /// outline puts it.
    MarkPositions
    /// Lines from top to bottom, `vhea`.
    VerticalLines
}
