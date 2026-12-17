// Why: ECMA-262 character escapes, Unicode property escapes (\p{...}/\P{...}),
// word boundary checks, line terminators, and ES2024 string properties require
// spec-accurate UCD classification and lookup tables.
//
// What: UnicodePropKind, UnicodeProp, StrPropKind, ParseUnicodeProp,
// MatchUnicodeProp, MatchStringProp, IsLineTerminator, IsWordChar, and IsEcmaWhitespace.
//
// How: wraps std.text CategoryOf, ScriptOf, ScriptExtensions, and Has with sorted
// ECMA-262 alias tables binary-searched in O(log n) plus UTS #51 string sequence rules.

import std.text

/// PropKind identifies the predicate family of a parsed \p{...} / \P{...} escape.
export enum PropKind {
    None
    CatMask
    Binary
    ScriptEq
    ScriptExt
    Any
    Ascii
    Assigned
    Surrogate
    StringProp
}

/// StrPropKind identifies ES2024 Unicode properties of strings allowed under v mode.
export enum StrPropKind {
    None
    BasicEmoji
    EmojiKeycap
    EmojiMod
    EmojiFlag
    EmojiTag
    EmojiZwj
    RgiEmoji
}

/// UnicodeProp holds a parsed Unicode scalar or string property specification.
export struct UnicodeProp {
    export kind: PropKind
    export mask: u32
    export bin: text.Property
    export script: text.Script
    export str_kind: StrPropKind
}

/// EmptyProp returns a sentinel empty UnicodeProp.
export EmptyProp(): UnicodeProp {
    return UnicodeProp(script: text.Script.Unknown, ..zero)
}

/// IsLineTerminator returns true for ECMA-262 LineTerminator characters (LF, CR, LS, PS).
export IsLineTerminator(cp: u32): bool {
    return cp == 0x0A || cp == 0x0D || cp == 0x2028 || cp == 0x2029
}

/// IsWordChar returns true for ECMA-262 IsWordChar (ASCII word chars plus U+017F and U+212A when extra_i).
export IsWordChar(cp: u32, extra_i: bool): bool {
    if (cp >= 0x30 && cp <= 0x39) || (cp >= 0x41 && cp <= 0x5A) || (cp >= 0x61 && cp <= 0x7A) || cp == 0x5F {
        return true
    }
    if extra_i && (cp == 0x017F || cp == 0x212A) {
        return true
    }
    return false
}

/// IsEcmaWhitespace returns true for ECMA-262 \s (WhiteSpace + LineTerminator).
export IsEcmaWhitespace(cp: u32): bool {
    if cp == 0x09 || cp == 0x0A || cp == 0x0B || cp == 0x0C || cp == 0x0D || cp == 0x20 {
        return true
    }
    if cp == 0xA0 || cp == 0xFEFF || cp == 0x1680 || cp == 0x2028 || cp == 0x2029 || cp == 0x202F || cp == 0x205F || cp == 0x3000 {
        return true
    }
    if cp >= 0x2000 && cp <= 0x200A {
        return true
    }
    if cp >= 0xD800 && cp <= 0xDFFF || cp > 0x10FFFF {
        return false
    }
    return text.CategoryOf(Cast[char](cp)) == text.Category.SpaceSeparator
}

const CatKeys: []str = [
    "C", "Cc", "Cf", "Close_Punctuation", "Cn", "Co",
    "Connector_Punctuation", "Control", "Cs", "Currency_Symbol",
    "Dash_Punctuation", "Decimal_Number", "Enclosing_Mark",
    "Final_Punctuation", "Format", "Initial_Punctuation",
    "L", "LC", "Letter", "Letter_Number", "Line_Separator", "Ll", "Lm", "Lo",
    "Lowercase_Letter", "Lt", "Lu", "M", "Mark", "Math_Symbol", "Mc", "Me", "Mn",
    "Modifier_Letter", "Modifier_Symbol", "N", "Nd", "Nl", "No", "Nonspacing_Mark",
    "Number", "Open_Punctuation", "Other", "Other_Letter", "Other_Number",
    "Other_Punctuation", "Other_Symbol", "P", "Paragraph_Separator", "Pc", "Pd",
    "Pe", "Pf", "Pi", "Po", "Private_Use", "Ps", "Punctuation", "S", "Sc",
    "Separator", "Sk", "Sm", "So", "Space_Separator", "Spacing_Mark", "Surrogate",
    "Symbol", "Titlecase_Letter", "Unassigned", "Uppercase_Letter", "Z", "Zl", "Zp",
    "Zs", "cntrl", "digit", "punct",
]

// Bitmask over Category ordinals 0..29 matching std.text.Category order.
const CatMasks: []u32 = [
    0x3E000000, 0x02000000, 0x04000000, 0x00004000, 0x20000000, 0x10000000,
    0x00000800, 0x02000000, 0x08000000, 0x00080000,
    0x00001000, 0x00000100, 0x00000080,
    0x00010000, 0x04000000, 0x00008000,
    0x0000001F, 0x00000007, 0x0000001F, 0x00000200, 0x00800000, 0x00000002, 0x00000008, 0x00000010,
    0x00000002, 0x00000004, 0x00000001, 0x000000E0, 0x000000E0, 0x00040000, 0x00000040, 0x00000080, 0x00000020,
    0x00000008, 0x00100000, 0x00000700, 0x00000100, 0x00000200, 0x00000400, 0x00000020,
    0x00000700, 0x00002000, 0x3E000000, 0x00000010, 0x00000400,
    0x00020000, 0x00200000, 0x0003F800, 0x01000000, 0x00000800, 0x00001000,
    0x00004000, 0x00010000, 0x00008000, 0x00020000, 0x10000000, 0x00002000, 0x0003F800, 0x003C0000, 0x00080000,
    0x01C00000, 0x00100000, 0x00040000, 0x00200000, 0x00400000, 0x00000040, 0x08000000,
    0x003C0000, 0x00000004, 0x20000000, 0x00000001, 0x01C00000, 0x00800000, 0x01000000,
    0x00400000, 0x02000000, 0x00000100, 0x0003F800,
]

// Also recognize Cased_Letter long form alongside LC.
CatLookup(name: str): u32 {
    if name == "Cased_Letter" {
        return 0x00000007
    }
    if name == "Combining_Mark" {
        return 0x000000E0
    }
    idx := FindStr(CatKeys, name)
    if idx >= 0 {
        return CatMasks[idx]
    }
    return 0
}

CatBit(c: text.Category): u32 {
    if c == text.Category.UppercaseLetter { return u32(1) << 0 }
    if c == text.Category.LowercaseLetter { return u32(1) << 1 }
    if c == text.Category.TitlecaseLetter { return u32(1) << 2 }
    if c == text.Category.ModifierLetter { return u32(1) << 3 }
    if c == text.Category.OtherLetter { return u32(1) << 4 }
    if c == text.Category.NonspacingMark { return u32(1) << 5 }
    if c == text.Category.SpacingMark { return u32(1) << 6 }
    if c == text.Category.EnclosingMark { return u32(1) << 7 }
    if c == text.Category.DecimalNumber { return u32(1) << 8 }
    if c == text.Category.LetterNumber { return u32(1) << 9 }
    if c == text.Category.OtherNumber { return u32(1) << 10 }
    if c == text.Category.ConnectorPunctuation { return u32(1) << 11 }
    if c == text.Category.DashPunctuation { return u32(1) << 12 }
    if c == text.Category.OpenPunctuation { return u32(1) << 13 }
    if c == text.Category.ClosePunctuation { return u32(1) << 14 }
    if c == text.Category.InitialPunctuation { return u32(1) << 15 }
    if c == text.Category.FinalPunctuation { return u32(1) << 16 }
    if c == text.Category.OtherPunctuation { return u32(1) << 17 }
    if c == text.Category.MathSymbol { return u32(1) << 18 }
    if c == text.Category.CurrencySymbol { return u32(1) << 19 }
    if c == text.Category.ModifierSymbol { return u32(1) << 20 }
    if c == text.Category.OtherSymbol { return u32(1) << 21 }
    if c == text.Category.SpaceSeparator { return u32(1) << 22 }
    if c == text.Category.LineSeparator { return u32(1) << 23 }
    if c == text.Category.ParagraphSeparator { return u32(1) << 24 }
    if c == text.Category.Control { return u32(1) << 25 }
    if c == text.Category.Format { return u32(1) << 26 }
    if c == text.Category.Surrogate { return u32(1) << 27 }
    if c == text.Category.PrivateUse { return u32(1) << 28 }
    return u32(1) << 29
}

const ScriptKeys: []str = [
    "Adlam", "Adlm", "Aghb", "Ahom", "Anatolian_Hieroglyphs", "Arab",
    "Arabic", "Armenian", "Armi", "Armn", "Avestan", "Avst",
    "Bali", "Balinese", "Bamu", "Bamum", "Bass", "Bassa_Vah",
    "Batak", "Batk", "Beng", "Bengali", "Berf", "Beria_Erfe",
    "Bhaiksuki", "Bhks", "Bopo", "Bopomofo", "Brah", "Brahmi",
    "Brai", "Braille", "Bugi", "Buginese", "Buhd", "Buhid",
    "Cakm", "Canadian_Aboriginal", "Cans", "Cari", "Carian", "Caucasian_Albanian",
    "Chakma", "Cham", "Cher", "Cherokee", "Chorasmian", "Chrs",
    "Common", "Copt", "Coptic", "Cpmn", "Cprt", "Cuneiform",
    "Cypriot", "Cypro_Minoan", "Cyrillic", "Cyrl", "Deseret", "Deva",
    "Devanagari", "Diak", "Dives_Akuru", "Dogr", "Dogra", "Dsrt",
    "Dupl", "Duployan", "Egyp", "Egyptian_Hieroglyphs", "Elba", "Elbasan",
    "Elym", "Elymaic", "Ethi", "Ethiopic", "Gara", "Garay",
    "Geor", "Georgian", "Glag", "Glagolitic", "Gong", "Gonm",
    "Goth", "Gothic", "Gran", "Grantha", "Greek", "Grek",
    "Gujarati", "Gujr", "Gukh", "Gunjala_Gondi", "Gurmukhi", "Guru",
    "Gurung_Khema", "Han", "Hang", "Hangul", "Hani", "Hanifi_Rohingya",
    "Hano", "Hanunoo", "Hatr", "Hatran", "Hebr", "Hebrew",
    "Hira", "Hiragana", "Hluw", "Hmng", "Hmnp", "Hrkt",
    "Hung", "Imperial_Aramaic", "Inherited", "Inscriptional_Pahlavi", "Inscriptional_Parthian", "Ital",
    "Java", "Javanese", "Jurc", "Jurchen", "Kaithi", "Kali",
    "Kana", "Kannada", "Katakana", "Katakana_Or_Hiragana", "Kawi", "Kayah_Li",
    "Khar", "Kharoshthi", "Khitan_Small_Script", "Khmer", "Khmr", "Khoj",
    "Khojki", "Khudawadi", "Kirat_Rai", "Kits", "Knda", "Krai",
    "Kthi", "Lana", "Lao", "Laoo", "Latin", "Latn",
    "Lepc", "Lepcha", "Limb", "Limbu", "Lina", "Linb",
    "Linear_A", "Linear_B", "Lisu", "Lyci", "Lycian", "Lydi",
    "Lydian", "Mahajani", "Mahj", "Maka", "Makasar", "Malayalam",
    "Mand", "Mandaic", "Mani", "Manichaean", "Marc", "Marchen",
    "Masaram_Gondi", "Medefaidrin", "Medf", "Meetei_Mayek", "Mend", "Mende_Kikakui",
    "Merc", "Mero", "Meroitic_Cursive", "Meroitic_Hieroglyphs", "Miao", "Mlym",
    "Modi", "Mong", "Mongolian", "Mro", "Mroo", "Mtei",
    "Mult", "Multani", "Myanmar", "Mymr", "Nabataean", "Nag_Mundari",
    "Nagm", "Nand", "Nandinagari", "Narb", "Nbat", "New_Tai_Lue",
    "Newa", "Nko", "Nkoo", "Nshu", "Nushu", "Nyiakeng_Puachue_Hmong",
    "Ogam", "Ogham", "Ol_Chiki", "Ol_Onal", "Olck", "Old_Hungarian",
    "Old_Italic", "Old_North_Arabian", "Old_Permic", "Old_Persian", "Old_Sogdian", "Old_South_Arabian",
    "Old_Turkic", "Old_Uyghur", "Onao", "Oriya", "Orkh", "Orya",
    "Osage", "Osge", "Osma", "Osmanya", "Ougr", "Pahawh_Hmong",
    "Palm", "Palmyrene", "Pau_Cin_Hau", "Pauc", "Pcun", "Perm",
    "Phag", "Phags_Pa", "Phli", "Phlp", "Phnx", "Phoenician",
    "Plrd", "Proto_Cuneiform", "Prti", "Psalter_Pahlavi", "Rejang", "Rjng",
    "Rohg", "Runic", "Runr", "Samaritan", "Samr", "Sarb",
    "Saur", "Saurashtra", "Seal", "Sgnw", "Sharada", "Shavian",
    "Shaw", "Shrd", "Sidd", "Siddham", "Sidetic", "Sidt",
    "Sign_Writing", "Sind", "Sinh", "Sinhala", "Sogd", "Sogdian",
    "Sogo", "Sora", "Sora_Sompeng", "Soyo", "Soyombo", "Sund",
    "Sundanese", "Sunu", "Sunuwar", "Sylo", "Syloti_Nagri", "Syrc",
    "Syriac", "Tagalog", "Tagb", "Tagbanwa", "Tai_Le", "Tai_Tham",
    "Tai_Viet", "Tai_Yo", "Takr", "Takri", "Tale", "Talu",
    "Tamil", "Taml", "Tang", "Tangsa", "Tangut", "Tavt",
    "Tayo", "Telu", "Telugu", "Tfng", "Tglg", "Thaa",
    "Thaana", "Thai", "Tibetan", "Tibt", "Tifinagh", "Tirh",
    "Tirhuta", "Tnsa", "Todhri", "Todr", "Tolong_Siki", "Tols",
    "Toto", "Tulu_Tigalari", "Tutg", "Ugar", "Ugaritic", "Unknown",
    "Vai", "Vaii", "Vith", "Vithkuqi", "Wancho", "Wara",
    "Warang_Citi", "Wcho", "Xpeo", "Xsux", "Yezi", "Yezidi",
    "Yi", "Yiii", "Zanabazar_Square", "Zanb", "Zinh", "Zyyy",
    "Zzzz",
]

const ScriptVals: []text.Script = [
    text.Script.Adlam, text.Script.Adlam, text.Script.CaucasianAlbanian, text.Script.Ahom,
    text.Script.AnatolianHieroglyphs, text.Script.Arabic, text.Script.Arabic, text.Script.Armenian,
    text.Script.ImperialAramaic, text.Script.Armenian, text.Script.Avestan, text.Script.Avestan,
    text.Script.Balinese, text.Script.Balinese, text.Script.Bamum, text.Script.Bamum,
    text.Script.BassaVah, text.Script.BassaVah, text.Script.Batak, text.Script.Batak,
    text.Script.Bengali, text.Script.Bengali, text.Script.BeriaErfe, text.Script.BeriaErfe,
    text.Script.Bhaiksuki, text.Script.Bhaiksuki, text.Script.Bopomofo, text.Script.Bopomofo,
    text.Script.Brahmi, text.Script.Brahmi, text.Script.Braille, text.Script.Braille,
    text.Script.Buginese, text.Script.Buginese, text.Script.Buhid, text.Script.Buhid,
    text.Script.Chakma, text.Script.CanadianAboriginal, text.Script.CanadianAboriginal, text.Script.Carian,
    text.Script.Carian, text.Script.CaucasianAlbanian, text.Script.Chakma, text.Script.Cham,
    text.Script.Cherokee, text.Script.Cherokee, text.Script.Chorasmian, text.Script.Chorasmian,
    text.Script.Common, text.Script.Coptic, text.Script.Coptic, text.Script.CyproMinoan,
    text.Script.Cypriot, text.Script.Cuneiform, text.Script.Cypriot, text.Script.CyproMinoan,
    text.Script.Cyrillic, text.Script.Cyrillic, text.Script.Deseret, text.Script.Devanagari,
    text.Script.Devanagari, text.Script.DivesAkuru, text.Script.DivesAkuru, text.Script.Dogra,
    text.Script.Dogra, text.Script.Deseret, text.Script.Duployan, text.Script.Duployan,
    text.Script.EgyptianHieroglyphs, text.Script.EgyptianHieroglyphs, text.Script.Elbasan, text.Script.Elbasan,
    text.Script.Elymaic, text.Script.Elymaic, text.Script.Ethiopic, text.Script.Ethiopic,
    text.Script.Garay, text.Script.Garay, text.Script.Georgian, text.Script.Georgian,
    text.Script.Glagolitic, text.Script.Glagolitic, text.Script.GunjalaGondi, text.Script.MasaramGondi,
    text.Script.Gothic, text.Script.Gothic, text.Script.Grantha, text.Script.Grantha,
    text.Script.Greek, text.Script.Greek, text.Script.Gujarati, text.Script.Gujarati,
    text.Script.GurungKhema, text.Script.GunjalaGondi, text.Script.Gurmukhi, text.Script.Gurmukhi,
    text.Script.GurungKhema, text.Script.Han, text.Script.Hangul, text.Script.Hangul,
    text.Script.Han, text.Script.HanifiRohingya, text.Script.Hanunoo, text.Script.Hanunoo,
    text.Script.Hatran, text.Script.Hatran, text.Script.Hebrew, text.Script.Hebrew,
    text.Script.Hiragana, text.Script.Hiragana, text.Script.AnatolianHieroglyphs, text.Script.PahawhHmong,
    text.Script.NyiakengPuachueHmong, text.Script.KatakanaOrHiragana, text.Script.OldHungarian, text.Script.ImperialAramaic,
    text.Script.Inherited, text.Script.InscriptionalPahlavi, text.Script.InscriptionalParthian, text.Script.OldItalic,
    text.Script.Javanese, text.Script.Javanese, text.Script.Jurchen, text.Script.Jurchen,
    text.Script.Kaithi, text.Script.KayahLi, text.Script.Katakana, text.Script.Kannada,
    text.Script.Katakana, text.Script.KatakanaOrHiragana, text.Script.Kawi, text.Script.KayahLi,
    text.Script.Kharoshthi, text.Script.Kharoshthi, text.Script.KhitanSmallScript, text.Script.Khmer,
    text.Script.Khmer, text.Script.Khojki, text.Script.Khojki, text.Script.Khudawadi,
    text.Script.KiratRai, text.Script.KhitanSmallScript, text.Script.Kannada, text.Script.KiratRai,
    text.Script.Kaithi, text.Script.TaiTham, text.Script.Lao, text.Script.Lao,
    text.Script.Latin, text.Script.Latin, text.Script.Lepcha, text.Script.Lepcha,
    text.Script.Limbu, text.Script.Limbu, text.Script.LinearA, text.Script.LinearB,
    text.Script.LinearA, text.Script.LinearB, text.Script.Lisu, text.Script.Lycian,
    text.Script.Lycian, text.Script.Lydian, text.Script.Lydian, text.Script.Mahajani,
    text.Script.Mahajani, text.Script.Makasar, text.Script.Makasar, text.Script.Malayalam,
    text.Script.Mandaic, text.Script.Mandaic, text.Script.Manichaean, text.Script.Manichaean,
    text.Script.Marchen, text.Script.Marchen, text.Script.MasaramGondi, text.Script.Medefaidrin,
    text.Script.Medefaidrin, text.Script.MeeteiMayek, text.Script.MendeKikakui, text.Script.MendeKikakui,
    text.Script.MeroiticCursive, text.Script.MeroiticHieroglyphs, text.Script.MeroiticCursive, text.Script.MeroiticHieroglyphs,
    text.Script.Miao, text.Script.Malayalam, text.Script.Modi, text.Script.Mongolian,
    text.Script.Mongolian, text.Script.Mro, text.Script.Mro, text.Script.MeeteiMayek,
    text.Script.Multani, text.Script.Multani, text.Script.Myanmar, text.Script.Myanmar,
    text.Script.Nabataean, text.Script.NagMundari, text.Script.NagMundari, text.Script.Nandinagari,
    text.Script.Nandinagari, text.Script.OldNorthArabian, text.Script.Nabataean, text.Script.NewTaiLue,
    text.Script.Newa, text.Script.Nko, text.Script.Nko, text.Script.Nushu,
    text.Script.Nushu, text.Script.NyiakengPuachueHmong, text.Script.Ogham, text.Script.Ogham,
    text.Script.OlChiki, text.Script.OlOnal, text.Script.OlChiki, text.Script.OldHungarian,
    text.Script.OldItalic, text.Script.OldNorthArabian, text.Script.OldPermic, text.Script.OldPersian,
    text.Script.OldSogdian, text.Script.OldSouthArabian, text.Script.OldTurkic, text.Script.OldUyghur,
    text.Script.OlOnal, text.Script.Oriya, text.Script.OldTurkic, text.Script.Oriya,
    text.Script.Osage, text.Script.Osage, text.Script.Osmanya, text.Script.Osmanya,
    text.Script.OldUyghur, text.Script.PahawhHmong, text.Script.Palmyrene, text.Script.Palmyrene,
    text.Script.PauCinHau, text.Script.PauCinHau, text.Script.ProtoCuneiform, text.Script.OldPermic,
    text.Script.PhagsPa, text.Script.PhagsPa, text.Script.InscriptionalPahlavi, text.Script.PsalterPahlavi,
    text.Script.Phoenician, text.Script.Phoenician, text.Script.Miao, text.Script.ProtoCuneiform,
    text.Script.InscriptionalParthian, text.Script.PsalterPahlavi, text.Script.Rejang, text.Script.Rejang,
    text.Script.HanifiRohingya, text.Script.Runic, text.Script.Runic, text.Script.Samaritan,
    text.Script.Samaritan, text.Script.OldSouthArabian, text.Script.Saurashtra, text.Script.Saurashtra,
    text.Script.Seal, text.Script.SignWriting, text.Script.Sharada, text.Script.Shavian,
    text.Script.Shavian, text.Script.Sharada, text.Script.Siddham, text.Script.Siddham,
    text.Script.Sidetic, text.Script.Sidetic, text.Script.SignWriting, text.Script.Khudawadi,
    text.Script.Sinhala, text.Script.Sinhala, text.Script.Sogdian, text.Script.Sogdian,
    text.Script.OldSogdian, text.Script.SoraSompeng, text.Script.SoraSompeng, text.Script.Soyombo,
    text.Script.Soyombo, text.Script.Sundanese, text.Script.Sundanese, text.Script.Sunuwar,
    text.Script.Sunuwar, text.Script.SylotiNagri, text.Script.SylotiNagri, text.Script.Syriac,
    text.Script.Syriac, text.Script.Tagalog, text.Script.Tagbanwa, text.Script.Tagbanwa,
    text.Script.TaiLe, text.Script.TaiTham, text.Script.TaiViet, text.Script.TaiYo,
    text.Script.Takri, text.Script.Takri, text.Script.TaiLe, text.Script.NewTaiLue,
    text.Script.Tamil, text.Script.Tamil, text.Script.Tangut, text.Script.Tangsa,
    text.Script.Tangut, text.Script.TaiViet, text.Script.TaiYo, text.Script.Telugu,
    text.Script.Telugu, text.Script.Tifinagh, text.Script.Tagalog, text.Script.Thaana,
    text.Script.Thaana, text.Script.Thai, text.Script.Tibetan, text.Script.Tibetan,
    text.Script.Tifinagh, text.Script.Tirhuta, text.Script.Tirhuta, text.Script.Tangsa,
    text.Script.Todhri, text.Script.Todhri, text.Script.TolongSiki, text.Script.TolongSiki,
    text.Script.Toto, text.Script.TuluTigalari, text.Script.TuluTigalari, text.Script.Ugaritic,
    text.Script.Ugaritic, text.Script.Unknown, text.Script.Vai, text.Script.Vai,
    text.Script.Vithkuqi, text.Script.Vithkuqi, text.Script.Wancho, text.Script.WarangCiti,
    text.Script.WarangCiti, text.Script.Wancho, text.Script.OldPersian, text.Script.Cuneiform,
    text.Script.Yezidi, text.Script.Yezidi, text.Script.Yi, text.Script.Yi,
    text.Script.ZanabazarSquare, text.Script.ZanabazarSquare, text.Script.Inherited, text.Script.Common,
    text.Script.Unknown,
]

const PropKeys: []str = [
    "AHex", "ASCII", "ASCII_Hex_Digit", "Alpha", "Alphabetic", "Any",
    "Ascii", "Assigned", "Bidi_C", "Bidi_Control", "Bidi_M", "Bidi_Mirrored",
    "CI", "CWCF", "CWCM", "CWKCF", "CWL", "CWT",
    "CWU", "Case_Ignorable", "Cased", "Changes_When_Casefolded", "Changes_When_Casemapped", "Changes_When_Lowercased",
    "Changes_When_NFKC_Casefolded", "Changes_When_Titlecased", "Changes_When_Uppercased", "DI", "Dash", "Default_Ignorable_Code_Point",
    "Dep", "Deprecated", "Dia", "Diacritic", "EBase", "EComp",
    "EMod", "EPres", "Emoji", "Emoji_Component", "Emoji_Modifier", "Emoji_Modifier_Base",
    "Emoji_Presentation", "Ext", "ExtPict", "Extended_Pictographic", "Extender", "Gr_Base",
    "Gr_Ext", "Grapheme_Base", "Grapheme_Extend", "Hex", "Hex_Digit", "IDC",
    "IDS", "IDSB", "IDST", "IDS_Binary_Operator", "IDS_Trinary_Operator", "ID_Continue",
    "ID_Start", "Ideo", "Ideographic", "Join_C", "Join_Control", "LOE",
    "Logical_Order_Exception", "Lower", "Lowercase", "Math", "NChar", "Noncharacter_Code_Point",
    "Pat_Syn", "Pat_WS", "Pattern_Syntax", "Pattern_White_Space", "QMark", "Quotation_Mark",
    "RI", "Radical", "Regional_Indicator", "SD", "STerm", "Sentence_Terminal",
    "Soft_Dotted", "Term", "Terminal_Punctuation", "UIdeo", "Unified_Ideograph", "Upper",
    "Uppercase", "VS", "Variation_Selector", "WSpace", "White_Space", "XIDC",
    "XIDS", "XID_Continue", "XID_Start", "space",
]

const PropVals: []text.Property = [
    text.Property.AsciiHexDigit, text.Property.Ascii, text.Property.AsciiHexDigit, text.Property.Alphabetic,
    text.Property.Alphabetic, text.Property.Any, text.Property.Ascii, text.Property.Assigned,
    text.Property.BidiControl, text.Property.BidiControl, text.Property.BidiMirrored, text.Property.BidiMirrored,
    text.Property.CaseIgnorable, text.Property.ChangesWhenCasefolded, text.Property.ChangesWhenCasemapped, text.Property.ChangesWhenNfkcCasefolded,
    text.Property.ChangesWhenLowercased, text.Property.ChangesWhenTitlecased, text.Property.ChangesWhenUppercased, text.Property.CaseIgnorable,
    text.Property.Cased, text.Property.ChangesWhenCasefolded, text.Property.ChangesWhenCasemapped, text.Property.ChangesWhenLowercased,
    text.Property.ChangesWhenNfkcCasefolded, text.Property.ChangesWhenTitlecased, text.Property.ChangesWhenUppercased, text.Property.DefaultIgnorableCodePoint,
    text.Property.Dash, text.Property.DefaultIgnorableCodePoint, text.Property.Deprecated, text.Property.Deprecated,
    text.Property.Diacritic, text.Property.Diacritic, text.Property.EmojiModifierBase, text.Property.EmojiComponent,
    text.Property.EmojiModifier, text.Property.EmojiPresentation, text.Property.Emoji, text.Property.EmojiComponent,
    text.Property.EmojiModifier, text.Property.EmojiModifierBase, text.Property.EmojiPresentation, text.Property.Extender,
    text.Property.ExtendedPictographic, text.Property.ExtendedPictographic, text.Property.Extender, text.Property.GraphemeBase,
    text.Property.GraphemeExtend, text.Property.GraphemeBase, text.Property.GraphemeExtend, text.Property.HexDigit,
    text.Property.HexDigit, text.Property.IdContinue, text.Property.IdStart, text.Property.IdsBinaryOperator,
    text.Property.IdsTrinaryOperator, text.Property.IdsBinaryOperator, text.Property.IdsTrinaryOperator, text.Property.IdContinue,
    text.Property.IdStart, text.Property.Ideographic, text.Property.Ideographic, text.Property.JoinControl,
    text.Property.JoinControl, text.Property.LogicalOrderException, text.Property.LogicalOrderException, text.Property.Lowercase,
    text.Property.Lowercase, text.Property.Math, text.Property.NoncharacterCodePoint, text.Property.NoncharacterCodePoint,
    text.Property.PatternSyntax, text.Property.PatternWhiteSpace, text.Property.PatternSyntax, text.Property.PatternWhiteSpace,
    text.Property.QuotationMark, text.Property.QuotationMark, text.Property.RegionalIndicator, text.Property.Radical,
    text.Property.RegionalIndicator, text.Property.SoftDotted, text.Property.SentenceTerminal, text.Property.SentenceTerminal,
    text.Property.SoftDotted, text.Property.TerminalPunctuation, text.Property.TerminalPunctuation, text.Property.UnifiedIdeograph,
    text.Property.UnifiedIdeograph, text.Property.Uppercase, text.Property.Uppercase, text.Property.VariationSelector,
    text.Property.VariationSelector, text.Property.WhiteSpace, text.Property.WhiteSpace, text.Property.XidContinue,
    text.Property.XidStart, text.Property.XidContinue, text.Property.XidStart, text.Property.WhiteSpace,
]

/// ParseUnicodeProp parses an ECMA-262 \p{...} expression into UnicodeProp.
export ParseUnicodeProp(expr: str, allow_strings: bool): (ok: bool, prop: UnicodeProp) {
    if eq := expr.Find("=") {
        lhs := expr[..eq]
        rhs := expr[eq + 1..]
        if lhs == "General_Category" || lhs == "gc" {
            m := CatLookup(rhs)
            if m != 0 {
                var p := EmptyProp()
                p.kind = PropKind.CatMask
                p.mask = m
                return (ok: true, prop: p)
            }
            return (ok: false, prop: EmptyProp())
        }
        if lhs == "Script" || lhs == "sc" {
            si := FindStr(ScriptKeys, rhs)
            if si >= 0 {
                var p := EmptyProp()
                p.kind = PropKind.ScriptEq
                p.script = ScriptVals[si]
                return (ok: true, prop: p)
            }
            return (ok: false, prop: EmptyProp())
        }
        if lhs == "Script_Extensions" || lhs == "scx" {
            si := FindStr(ScriptKeys, rhs)
            if si >= 0 {
                var p := EmptyProp()
                p.kind = PropKind.ScriptExt
                p.script = ScriptVals[si]
                return (ok: true, prop: p)
            }
            return (ok: false, prop: EmptyProp())
        }
        return (ok: false, prop: EmptyProp())
    }
    if allow_strings {
        sk := LookupStrProp(expr)
        if sk != StrPropKind.None {
            var p := EmptyProp()
            p.kind = PropKind.StringProp
            p.str_kind = sk
            return (ok: true, prop: p)
        }
    }
    if expr == "Any" {
        var p := EmptyProp()
        p.kind = PropKind.Any
        return (ok: true, prop: p)
    }
    if expr == "ASCII" {
        var p := EmptyProp()
        p.kind = PropKind.Ascii
        return (ok: true, prop: p)
    }
    if expr == "Assigned" {
        var p := EmptyProp()
        p.kind = PropKind.Assigned
        return (ok: true, prop: p)
    }
    cm := CatLookup(expr)
    if cm != 0 {
        var p := EmptyProp()
        p.kind = PropKind.CatMask
        p.mask = cm
        return (ok: true, prop: p)
    }
    pi := FindStr(PropKeys, expr)
    if pi >= 0 {
        var p := EmptyProp()
        p.kind = PropKind.Binary
        p.bin = PropVals[pi]
        return (ok: true, prop: p)
    }
    return (ok: false, prop: EmptyProp())
}

LookupStrProp(name: str): StrPropKind {
    if name == "Basic_Emoji" {
        return StrPropKind.BasicEmoji
    }
    if name == "Emoji_Keycap_Sequence" {
        return StrPropKind.EmojiKeycap
    }
    if name == "RGI_Emoji_Modifier_Sequence" {
        return StrPropKind.EmojiMod
    }
    if name == "RGI_Emoji_Flag_Sequence" {
        return StrPropKind.EmojiFlag
    }
    if name == "RGI_Emoji_Tag_Sequence" {
        return StrPropKind.EmojiTag
    }
    if name == "RGI_Emoji_ZWJ_Sequence" {
        return StrPropKind.EmojiZwj
    }
    if name == "RGI_Emoji" {
        return StrPropKind.RgiEmoji
    }
    return StrPropKind.None
}

/// MatchUnicodeProp checks whether scalar cp matches prop (excluding multi-codepoint string properties).
export MatchUnicodeProp(prop: UnicodeProp, cp: u32): bool {
    if cp > 0x10FFFF {
        return false
    }
    if prop.kind == PropKind.Any {
        return true
    }
    if prop.kind == PropKind.Ascii {
        return cp <= 0x7F
    }
    is_surr := cp >= 0xD800 && cp <= 0xDFFF
    if is_surr {
        if prop.kind == PropKind.CatMask {
            // Surrogate (Cs) is bit 27 (0x08000000); Unassigned (Cn) is not surrogate.
            return (prop.mask & 0x08000000) != 0
        }
        return false
    }
    c := Cast[char](cp)
    if prop.kind == PropKind.Assigned {
        return text.CategoryOf(c) != text.Category.Unassigned
    }
    if prop.kind == PropKind.CatMask {
        return (prop.mask & CatBit(text.CategoryOf(c))) != 0
    }
    if prop.kind == PropKind.Binary {
        return text.Has(c, prop.bin)
    }
    if prop.kind == PropKind.ScriptEq {
        return text.ScriptOf(c) == prop.script
    }
    if prop.kind == PropKind.ScriptExt {
        if text.ScriptOf(c) == prop.script {
            return true
        }
        exts := text.ScriptExtensions(c)
        for s in exts {
            if s == prop.script {
                return true
            }
        }
        return false
    }
    return false
}

// ReadScalarFwd reads one Unicode scalar (pairing valid surrogates) at pos in units.
export ReadScalarFwd(units: []u16, pos: int, unicode_mode: bool): (cp: u32, next: int) {
    u := u32(units[pos])
    if unicode_mode && u >= 0xD800 && u <= 0xDBFF && pos + 1 < units.Len() {
        lo := u32(units[pos + 1])
        if lo >= 0xDC00 && lo <= 0xDFFF {
            cp := 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00)
            return (cp, next: pos + 2)
        }
    }
    return (cp: u, next: pos + 1)
}

// ReadScalarRev reads one Unicode scalar backwards ending at pos in units.
export ReadScalarRev(units: []u16, pos: int, unicode_mode: bool): (cp: u32, prev: int) {
    u := u32(units[pos - 1])
    if unicode_mode && u >= 0xDC00 && u <= 0xDFFF && pos >= 2 {
        hi := u32(units[pos - 2])
        if hi >= 0xD800 && hi <= 0xDBFF {
            cp := 0x10000 + ((hi - 0xD800) << 10) + (u - 0xDC00)
            return (cp, prev: pos - 2)
        }
    }
    return (cp: u, prev: pos - 1)
}

IsEmojiChar(cp: u32, p: text.Property): bool {
    if cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) {
        return false
    }
    return text.Has(Cast[char](cp), p)
}

// MatchBasicEmojiAt checks UTS #51 Basic_Emoji at pos (single EmojiPresentation, or Emoji + FE0F).
MatchBasicEmojiAt(units: []u16, pos: int): int {
    if pos >= units.Len() {
        return -1
    }
    r := ReadScalarFwd(units, pos, true)
    if IsEmojiChar(r.cp, text.Property.EmojiPresentation) {
        // Optional FE0F on Basic_Emoji presentation characters is handled cleanly,
        // while EmojiPresentation alone is Basic_Emoji.
        if r.next < units.Len() && units[r.next] == 0xFE0F {
            return r.next + 1 - pos
        }
        return r.next - pos
    }
    if IsEmojiChar(r.cp, text.Property.Emoji) && r.next < units.Len() && units[r.next] == 0xFE0F {
        return r.next + 1 - pos
    }
    return -1
}

MatchKeycapAt(units: []u16, pos: int): int {
    if pos + 2 >= units.Len() {
        return -1
    }
    u0 := units[pos]
    is_base := u0 == 0x23 || u0 == 0x2A || (u0 >= 0x30 && u0 <= 0x39)
    if is_base && units[pos + 1] == 0xFE0F && units[pos + 2] == 0x20E3 {
        return 3
    }
    return -1
}

MatchEmojiModAt(units: []u16, pos: int): int {
    if pos >= units.Len() {
        return -1
    }
    r1 := ReadScalarFwd(units, pos, true)
    if !IsEmojiChar(r1.cp, text.Property.EmojiModifierBase) || r1.next >= units.Len() {
        return -1
    }
    r2 := ReadScalarFwd(units, r1.next, true)
    if IsEmojiChar(r2.cp, text.Property.EmojiModifier) {
        return r2.next - pos
    }
    return -1
}

MatchEmojiFlagAt(units: []u16, pos: int): int {
    if pos >= units.Len() {
        return -1
    }
    r1 := ReadScalarFwd(units, pos, true)
    if !IsEmojiChar(r1.cp, text.Property.RegionalIndicator) || r1.next >= units.Len() {
        return -1
    }
    r2 := ReadScalarFwd(units, r1.next, true)
    if IsEmojiChar(r2.cp, text.Property.RegionalIndicator) {
        return r2.next - pos
    }
    return -1
}

MatchEmojiTagAt(units: []u16, pos: int): int {
    if pos >= units.Len() {
        return -1
    }
    r0 := ReadScalarFwd(units, pos, true)
    if r0.cp != 0x1F3F4 {
        return -1
    }
    var cur := r0.next
    var tags := 0
    for cur < units.Len() {
        rc := ReadScalarFwd(units, cur, true)
        if rc.cp >= 0xE0020 && rc.cp <= 0xE007E {
            tags += 1
            cur = rc.next
            continue
        }
        if rc.cp == 0xE007F && tags > 0 {
            return rc.next - pos
        }
        break
    }
    return -1
}

MatchZwjComponentAt(units: []u16, pos: int): int {
    m := MatchEmojiModAt(units, pos)
    if m > 0 {
        return m
    }
    b := MatchBasicEmojiAt(units, pos)
    if b > 0 {
        return b
    }
    if pos < units.Len() {
        r := ReadScalarFwd(units, pos, true)
        if IsEmojiChar(r.cp, text.Property.Emoji) {
            return r.next - pos
        }
    }
    return -1
}

MatchEmojiZwjAt(units: []u16, pos: int): int {
    first := MatchZwjComponentAt(units, pos)
    if first <= 0 {
        return -1
    }
    var cur := pos + first
    var parts := 1
    for cur < units.Len() && units[cur] == 0x200D {
        nxt := MatchZwjComponentAt(units, cur + 1)
        if nxt <= 0 {
            break
        }
        cur = cur + 1 + nxt
        parts += 1
    }
    if parts >= 2 {
        return cur - pos
    }
    return -1
}

/// MatchStringPropAt attempts to match an ES2024 Unicode string property starting at pos
/// (returning matched UTF-16 length > 0 or -1).
export MatchStringPropAt(kind: StrPropKind, units: []u16, pos: int): int {
    if kind == StrPropKind.BasicEmoji {
        return MatchBasicEmojiAt(units, pos)
    }
    if kind == StrPropKind.EmojiKeycap {
        return MatchKeycapAt(units, pos)
    }
    if kind == StrPropKind.EmojiMod {
        return MatchEmojiModAt(units, pos)
    }
    if kind == StrPropKind.EmojiFlag {
        return MatchEmojiFlagAt(units, pos)
    }
    if kind == StrPropKind.EmojiTag {
        return MatchEmojiTagAt(units, pos)
    }
    if kind == StrPropKind.EmojiZwj {
        return MatchEmojiZwjAt(units, pos)
    }
    if kind == StrPropKind.RgiEmoji {
        zwj := MatchEmojiZwjAt(units, pos)
        if zwj > 0 {
            return zwj
        }
        tag := MatchEmojiTagAt(units, pos)
        if tag > 0 {
            return tag
        }
        flag := MatchEmojiFlagAt(units, pos)
        if flag > 0 {
            return flag
        }
        kc := MatchKeycapAt(units, pos)
        if kc > 0 {
            return kc
        }
        mod := MatchEmojiModAt(units, pos)
        if mod > 0 {
            return mod
        }
        return MatchBasicEmojiAt(units, pos)
    }
    return -1
}

/// MatchStringPropRev checks for the longest match of kind ending at pos (lookbehind).
export MatchStringPropRev(kind: StrPropKind, units: []u16, pos: int): int {
    min_start := if pos > 40 { pos - 40 } else { 0 }
    var s := min_start
    for s < pos {
        ml := MatchStringPropAt(kind, units, s)
        if ml > 0 && s + ml == pos {
            return ml
        }
        s += 1
    }
    return -1
}

FindStr(xs: []str, target: str): int {
    var lo := 0
    var hi := xs.Len()
    for lo < hi {
        mid := lo + (hi - lo) / 2
        v := xs[mid]
        if v == target {
            return mid
        }
        if v < target {
            lo = mid + 1
        } else {
            hi = mid
        }
    }
    return -1
}
