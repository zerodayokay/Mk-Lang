if exists('b:current_syntax')
  finish
endif

syntax case match
syntax keyword mkDeclaration import export const var struct enum error interface impl type fn gen test extern
syntax keyword mkKeyword linear view quote if else for in match return break continue defer onerr fail try
syntax keyword mkKeyword scope go unsafe asm become mut is requires ensures invariant
syntax match mkKeyword /\v<(nosuspend|noalloc|noblock|nopanic|nocallback|nocollect|collects)>\ze\s+\h/
syntax match mkKeyword /\v<(valid_until|invalidates)>\ze\s+\h\w*\./
syntax match mkKeyword /\v\.\.zero>/
syntax match mkBuiltin /\v\.@<!<Zero>/
syntax keyword mkType i8 i16 i32 i64 u8 u16 u32 u64 int uint f32 f64 bool char void never str
syntax keyword mkBoolean true false

syntax match mkNumber /\v<\d[0-9_]*>/
syntax match mkNumber /\v<0x[[:xdigit:]_]+>/
syntax match mkNumber /\v<0o[0-7_]+>/
syntax match mkNumber /\v<0b[01_]+>/
syntax match mkFloat /\v<\d[0-9_]*\.\d[0-9_]*([eE][+-]?\d[0-9_]*)?>/
syntax match mkFloat /\v<\d[0-9_]*[eE][+-]?\d[0-9_]*>/

syntax match mkComment +//.*+
syntax match mkDocComment +///.*+
syntax region mkCharacter start=+\%(\<b\)\?'+ skip=+\\.+ end=+'+ end=+$+ oneline
syntax region mkString start=+\%(\<b\)\?"+ skip=+\\.+ end=+"+ end=+$+ oneline
syntax region mkRawString start=+\<r"+ end=+"+ end=+$+ oneline
syntax region mkMultilineString start=+"""\s*$+ end=+^\s*"""+

" A triple-quoted string can start arbitrarily far above the viewport.
syntax sync fromstart

highlight default link mkDeclaration Statement
highlight default link mkKeyword Keyword
highlight default link mkBuiltin Special
highlight default link mkType Type
highlight default link mkBoolean Boolean
highlight default link mkNumber Number
highlight default link mkFloat Float
highlight default link mkComment Comment
highlight default link mkDocComment Comment
highlight default link mkCharacter Character
highlight default link mkString String
highlight default link mkRawString String
highlight default link mkMultilineString String

let b:current_syntax = 'mk'
