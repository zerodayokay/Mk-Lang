# Readings

Readings checks batches of metered data without opening a database. It reads one JSON array, verifies sequence numbers, and prints a summary after the last record passes. Run the examples from this folder. The shell examples use single quotes to keep JSON intact.

```sh
mk run -- read '[{"id":"00112233-4455-6677-8899-aabbccddeeff","seq":0,"value":2.75,"rate":2,"samples":3}]'
```

```text
records 1 streams 1 active 1 days 0..0
units 6 charge 12
```

## Import contract

`read RECORDS [MAX_RECORDS]` accepts unknown fields and validates the values it skips. `strict` rejects unknown fields. Both reject duplicate keys. A batch defaults to 4,096 records. An optional limit from 0 to 4,096 can lower it. Objects have at most 32 keys and nesting is limited to 16 levels. Each stream keeps its latest sequence in a map. The temporary arena is rewound after a record and trimmed periodically.

| Field | Accepted values |
|---|---|
| `id` | Required nonzero UUID, 32 hexadecimal digits with or without the four standard hyphens |
| `seq` | Required unsigned 64-bit sequence. Must increase for a given UUID and numeric rate, including inactive rows. |
| `value` | Required finite binary64 reading |
| `rate` | Nonnegative decimal fraction or integer. Defaults to zero. |
| `samples` | Number of identical samples, 0 through 65,535, default 1 |
| `scale`, `bias` | Finite binary32 multiplier and signed 16-bit adjustment, default 1 and 0 |
| `active`, `day` | Billing switch and civil day relative to 1970-01-01, default true and zero |
| `unit`, `name` | Optional `Wh`, `L` or `count` and a nonblank name of at most 128 bytes or null |
| `retired`, `meta` | A reserved null and any well-formed JSON value |

For active readings, multiply the value by the scale, add the bias and reject nonfinite results. Truncate toward zero and clamp to the unsigned 32-bit range. Multiply by the sample count. The charge is the exact decimal product of the units and rate. A stream with a different rate starts its own sequence. Changes of case, hyphens or trailing fractional zeroes do not split a stream.

## Conversions

| Command | Result |
|---|---|
| `id UUID [BUFFER]` | Canonical grouped form and nil flag, optionally using at most BUFFER bytes of output space |
| `quote PREVIOUS CURRENT UNIT_PRICE` | Exact difference and charge. The meter must not decrease. |
| `share COUNT FACTOR CREDIT DIVISOR` | Divide COUNT × FACTOR + CREDIT by DIVISOR, reporting quotient, remainder and whether the numerator needed more than 64 bits. Inputs and quotient must fit unsigned 64 bits. |
| `day DAY OFFSET_SECONDS` | Local date, month length and midnight in Unix seconds for a fixed offset within one day of UTC. Check the result through the nanosecond clock when representable. |
| `decimal READING PLACES` | Sign, shortest digits and exact digits rounded to 0 through 18 places using ties to even. Each exponent describes a decimal point after the first digit. |
| `convert READING` | 32-bit wrapping and saturating conversions, including the effect of rounding the input to binary32 first |
| `label HEX_UTF8` | Strict UTF-8 decoding and Unicode properties of the final slash-separated path part. The input limit is 512 bytes. |

## Wire format and storage

```sh
mk run -- frame le -1 -2 -3
mk run -- unframe le fffffefffffffdffffffffffffffb22a9fe6
```

```text
fffffefffffffdffffffffffffffb22a9fe6
channel -1 bias -2 stamp -3
```

The frame stores a signed 16-bit channel, signed 32-bit bias and signed 64-bit timestamp followed by CRC-32C of those 14 bytes. `le` and `be` select the order of all four fields. The decoder rejects truncation, extra bytes and checksum errors.

`spool BYTE_BUDGET '1 2 -1'` estimates a controller's allocation needs for up to 4,096 samples. The limit is at most 1 MiB. Each allocation consumes part of that grant, even when the buffer is later freed. The controller refuses in-place growth. The report counts packed samples and checks the streamed CRC against their local native-order memory image. A refused allocation returns `budget exhausted` and releases the entire partial list.

## Audit and replay

`audit plain|clock|sink LABEL VALUE` emits one JSON record. The clock and sink variants use the same simulated clock. The sink writes to a file inside the simulation, closes it and checks the parsed label before printing the line.

`replay '1 4 3' '1 4'` compares sampling schedules. Each argument gives up to 256 intervals of 1 to 60,000 milliseconds in simulated time. The named task records its operations once. The inspector checks their identities and completion order and replays the original plan before comparing the second plan. A shorter matching prefix is incomplete. Changed or additional operations diverge.

Exit status 2 means bad data or usage, 3 a consistency check failure and 4 an allocation or write failure. Run `mk test --run readings` here for the arithmetic and binary checks. Run `go run ./tools/dogfood run -only readings` from the repository root for the command cases.

## Section 18 lines

```text
// prelude
struct System {
System.Stdout(&self): Writer
System.Print[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void
System.PrintErr[A: Fields[Format] + Plain](&self, const f: str, args: A): WriteError!void
nosuspend noalloc noblock nopanic nocallback nocollect str.Len(self): int
nosuspend noalloc noblock nopanic nocallback nocollect str.AsBytes(self): []u8
str.Trim(self): str
str.Words(self): Words
str.Scalars(self): Scalars
str.ParseInt(self): ParseError!i64
str.ParseFloat(self): ParseError!f64
str.ParseFloatPrefix(self): (value: f64, used: int)
str.From(bytes: []u8): Utf8Error!str
Words.Next(mut self): ?str from self.text
Scalars.Next(mut self): ?char
nosuspend noalloc noblock nopanic nocallback nocollect Slice[T].Len(&self): int
List[T].New(a: &Arena): List[T]
List[T].Push(mut self, x: T into self): OutOfMemory!void
List[T].Len(&self): int
List[T].Done(self): mut []T
Map[K, V].New(a: &Arena): Map[K, V]
Map[K, V].Entry(mut self, k: &K): MapEntry[K, V] from self, k
MapEntry[K, V].Found(&self): bool
MapEntry[K, V].Value(mut self): ?mut V from self
MapEntry[K, V].Insert(mut self, k: K into self, v: V into self): OutOfMemory!mut V from self
HeapList[T].New(a: &Alloc): HeapList[T]
HeapList[T].Push(mut self, a: &Alloc, x: T into self): OutOfMemory!void
HeapList[T].Len(&self): int
HeapList[T].Free(self, a: &Alloc)
Arena.New(h: &Heap): OutOfMemory!Arena
Arena.Mark(&self): ArenaMark
Arena.Rewind(mut self, mark: ArenaMark) ends self
Arena.Trim(mut self) ends self
Arena.Free(self) ends self
Heap.Alloc(&self): &Alloc
Alloc.Bytes(&self, n: int, align: int): *u8
Alloc.FreeBytes(&self, p: *u8, n: int, align: int)
Writer.Bytes(mut self, b: []u8): WriteError!void
Writer.Buffered(&self): []u8 from self
Writer.Flush(mut self): WriteError!void
interface Format {
interface Eq {
interface Ord {
interface Hash {
interface Free {
interface Slice[T] {
struct Cell[T: Plain] {
Cell[T].New(x: T): Cell[T]
Cell[T].Load(&self): T
Cell[T].Store(&self, x: T into self)
Io.Sleep(self, d: time.Duration): Canceled!void

// std.fs
fs.ReadText(a: &Arena, io: Io, p: str): fs.Error|OutOfMemory!str from a
fs.Create(io: Io, p: str): fs.Error!File
File.Close(self, io: Io): fs.Error!void
File.Abandon(self)

// std.sync
Mutex[T].New(x: T): Mutex[T]
Mutex[T].Into(self): T

// std.time
time.Millis(n: i64): Duration
Time.Unix(self): i64
const MinCivilDay: i64 = -784_353_015_833
const MaxCivilDay: i64 = 784_351_576_776
CivilDate.FromDays(days: i64): OutOfRange!CivilDate
CivilDate.Fields(self): (year: i32, month: int, day: int)
CivilDate.DaysInMonth(self): int
time.FromDate(year: i32, month: int, day: int, hour: int, minute: int, second: int, nanos: int, z: &Zone): time.Error!Time
Zone.Fixed(offset_seconds: i32): Zone
Zone.OffsetAtSec(&self, unix_sec: i64): i32
Zone.PeriodAtSec(&self, unix_sec: i64): Period
Zone.ResolveSec(&self, local_sec: i64): time.Error!i64
struct Period {
const PeriodNoStart: i64 = NoStart
const PeriodNoEnd: i64 = NoEnd

// std.math
math.AddOverflow[T: Integer](a: T, b: T): (value: T, overflow: bool)
math.SubOverflow[T: Integer](a: T, b: T): (value: T, overflow: bool)
math.MulOverflow[T: Integer](a: T, b: T): (value: T, overflow: bool)
math.WrapI32(x: f64): i32
math.WrapU32(x: f64): u32
math.CastSat[T: Integer](x: f64): T
math.CastSatF32[T: Integer](x: f32): T
math.MulWide(a: u64, b: u64): (hi: u64, lo: u64)
math.DivWide(hi: u64, lo: u64, d: u64): (q: u64, r: u64)
math.AddCarry(x: u64, y: u64, c: u64): (sum: u64, carry: u64)
math.SubBorrow(x: u64, y: u64, b: u64): (diff: u64, borrow: u64)
math.IsFinite(x: f64): bool
math.IsFiniteF32(x: f32): bool
math.ShortestDigits(x: f64): Digits
math.ShortestDigitsInto(out: mut []u8, x: f64): (len: int, exp: int)
math.ExactDigits(x: f64, n: int, mode: DigitMode): Digits
struct Digits {
enum DigitMode {
interface Integer {

// std.decimal
struct Decimal {
error Syntax(offset: int)
error InvalidScale(scale: int)
error Overflow
decimal.New(coefficient: i64, scale: int): InvalidScale!Decimal
decimal.Parse(s: str): Syntax|InvalidScale|Overflow!Decimal
Decimal.Coefficient(self): i64
Decimal.Add(self, other: Decimal): Overflow!Decimal
Decimal.Sub(self, other: Decimal): Overflow!Decimal
Decimal.Mul(self, other: Decimal): InvalidScale|Overflow!Decimal
Decimal.Eq(&self, other: &Decimal): bool
Decimal.Less(&self, other: &Decimal): bool
Decimal.Hash(&self, h: mut Hasher)
Decimal.Format(&self, w: mut Writer): WriteError!void

// std.simd
simd.ValidWtf8(s: []u8): bool
simd.IsAscii(s: []u8): bool
simd.Utf16Len(s: str): int
simd.Utf16LenBytes(b: []u8): int
simd.LastIndexByte(s: []u8, b: u8): ?int

// std.mem
type AllocTable = core.AllocTable
mem.OffsetOf[T](field: str): int
mem.Prefetch[T](p: &T, write: bool)
mem.AsBytes[T](p: &T): []u8 from p
mem.SliceAsBytes[T](xs: []T): []u8 from xs
mem.Custom(ctx: *u8, table: &AllocTable): Alloc from table

// std.text
Sink[S].New(write: fn(mut S, []u8): WriteError!void): Sink[S]
Sink[S].Writer(&self, s: mut S, buf: mut []u8): Writer from self, s, buf
text.CategoryOf(c: char): Category
text.ScriptOf(c: char): Script
text.ScriptExtensions(c: char): []Script
text.Has(c: char, p: Property): bool
text.UnicodeVersion(): str

// std.ascii
nosuspend noalloc ascii.Lower(c: u8): u8
nosuspend noalloc ascii.HexValue(c: u8): ?u8

// std.binary
struct Order {
error Bounds(offset: int, needed: int, remaining: int)
Order.I16(self, src: []u8, at: int): Bounds!i16
Order.I32(self, src: []u8, at: int): Bounds!i32
Order.I64(self, src: []u8, at: int): Bounds!i64
Order.PutU32(self, dst: mut []u8, at: int, x: u32): Bounds!void
Order.PutI16(self, dst: mut []u8, at: int, x: i16): Bounds!void
Order.PutI32(self, dst: mut []u8, at: int, x: i32): Bounds!void
Order.PutI64(self, dst: mut []u8, at: int, x: i64): Bounds!void
view struct Cursor {
Cursor.New(data: []u8, order: Order): Cursor from data
Cursor.Remaining(&self): int
Cursor.U32(mut self): Bounds!u32
Cursor.I16(mut self): Bounds!i16
Cursor.I32(mut self): Bounds!i32
Cursor.I64(mut self): Bounds!i64
view struct Writer {
Writer.New(data: mut []u8, order: Order): Writer from data
Writer.Position(&self): int
Writer.Remaining(&self): int
Writer.PutI16(mut self, x: i16): Bounds!void
Writer.PutI32(mut self, x: i32): Bounds!void
Writer.PutI64(mut self, x: i64): Bounds!void

// std.hash
hash.Crc32c(data: []u8): u32
Crc32cState.New(): Crc32cState
Crc32cState.Bytes(mut self, data: []u8)
Crc32cState.Sum(self): u32

// std.json
error Syntax(offset: int)
error Mismatch(offset: int)
error Depth(offset: int)
error DuplicateKey(offset: int)
error TooManyKeys(offset: int)
error UnknownKey(offset: int)
type Error = Syntax | Mismatch | Depth | DuplicateKey | TooManyKeys | UnknownKey | OutOfMemory
json.ParseDom(a: &Arena, text: str into a): json.Error!DomValue from a, text
DomValue.Get(&self, key: str): ?&DomValue
DomValue.F32(&self): ?f32
DomValue.Str(&self): ?str
nosuspend noalloc Decoder.New(text: str): Decoder from text
nosuspend noalloc Decoder.With(text: str, opts: DecodeOptions): Decoder from text
nosuspend noalloc Decoder.Offset(&self): int
Decoder.Peek(mut self): json.Syntax!Kind
Decoder.End(mut self): json.Syntax!void
Decoder.Mismatched(mut self): json.Error
Decoder.ReadNull(mut self): json.Error!void
Decoder.TryNull(mut self): json.Syntax!bool
Decoder.ReadBool(mut self): json.Error!bool
Decoder.ReadIntRange(mut self, lo: i64, hi: i64): json.Error!i64
Decoder.ReadUintRange(mut self, hi: u64): json.Error!u64
Decoder.ReadI64(mut self): json.Error!i64
Decoder.ReadU64(mut self): json.Error!u64
Decoder.ReadNumber(mut self): json.Error!str from self.text
Decoder.ReadF64(mut self): json.Error!f64
Decoder.ReadF32(mut self): json.Error!f32
Decoder.ReadStr(mut self, a: &Arena): json.Error!str from a
Decoder.ReadStrBorrowed(mut self, a: &Arena): json.Error!str from a, self.text
Decoder.BeginObject(mut self, a: &Arena): json.Error!ObjectCursor from a
Decoder.NextKey(mut self, a: &Arena, o: mut ObjectCursor): json.Error!?str from a, self.text
Decoder.Repeated(&self, o: &ObjectCursor): json.DuplicateKey!void
Decoder.SkipUnknown(mut self, a: &Arena into o, o: mut ObjectCursor, key: str): json.Error!void
Decoder.BeginArray(mut self): json.Error!ArrayCursor
Decoder.NextElem(mut self, c: mut ArrayCursor): json.Syntax!bool
Decoder.SkipValue(mut self, a: &Arena): json.Error!void
nosuspend noalloc ObjectCursor.Open(&self): int
ObjectCursor.Key(&self): int
nosuspend noalloc ObjectCursor.Count(&self): int
nosuspend noalloc ArrayCursor.Open(&self): int
nosuspend noalloc ArrayCursor.Count(&self): int
enum Kind {
struct DecodeOptions {
interface Decode {

// std.log
Logger.NewJson(w: mut Writer, level: Level): Logger from w
Logger.NewJsonTimed(io: Io, w: mut Writer, level: Level): Logger from w
Logger.WithFormat(self, format: LogFormat): Logger from self
Logger.Json(mut self, level: Level, msg: str, attrs: []Field): WriteError!void
Field.Str(key: str, value: str): Field from key, value
Field.Int(key: str, value: i64): Field from key
Field.Bool(key: str, value: bool): Field from key
Field.Float(key: str, value: f64): Field from key
log.ToFile(f: &Mutex[fs.File], level: Level): Sink from f
Sink.WithFormat(self, format: LogFormat): Sink from self
Sink.WithClock(self, io: Io): Sink from self
Sink.Json(&self, io: Io, level: Level, msg: str, attrs: []Field): WriteError!void
enum Level {
enum LogFormat {
enum FieldValue {
struct Field {

// std.sim
error ReplayDiverged
const DefaultRecordOptions: RecordOptions = RecordOptions(ordered_concurrent: false, sealed: 0)
const DefaultReplayOptions: ReplayOptions = ReplayOptions(ordered_concurrent: true, barrier_timeout: core.DurationOf(DefaultBarrierTimeoutNs), sealed: 0)
Sim.New(a: &Arena, seed: u64): OutOfMemory!Sim from a
Sim.Io(&self): Io
Sim.Advance(mut self, d: time.Duration)
Sim.Free(self)
Recorder.NewWith(inner: Io, opts: RecordOptions): OutOfMemory!Recorder
Recorder.Io(&self): Io
Recorder.Log(&self, a: &Arena): OutOfMemory![]u8 from a
Recorder.Free(self)
Replayer.NewWith(log: []u8, opts: ReplayOptions): OutOfMemory!Replayer
Replayer.WithOrderedReplay(log: []u8): OutOfMemory!Replayer
Replayer.Io(&self): Io
Replayer.Check(&self): ReplayDiverged!void
Replayer.Events(&self, a: &Arena): OutOfMemory![]OpEvent from a
Replayer.Done(&self): bool
Replayer.Free(self)
sim.TagTask(io: Io, label: str)
struct RecordOptions {
struct ReplayOptions {
struct OpEvent {

// std.encoding
Encoding.DecodeStrict(self, a: &Arena, bytes: []u8): encoding.BadInput|OutOfMemory!str from a

// std.uuid
struct Uuid {
const TextLen: int = 36
error BadLength(want: int, got: int)
error BadSeparator(offset: int)
error BadDigit(offset: int)
error TooSmall(got: int)
uuid.FromBytes(octets: [16]u8): Uuid
Uuid.Bytes(&self): [16]u8
Uuid.IsNil(&self): bool
uuid.Parse(s: str): BadLength|BadSeparator|BadDigit!Uuid
uuid.ParseCompact(s: str): BadLength|BadDigit!Uuid
Uuid.WriteText(&self, dst: mut []u8): TooSmall!str from dst
Uuid.Eq(&self, other: &Uuid): bool
Uuid.Hash(&self, h: mut Hasher)
Uuid.Format(&self, w: mut Writer): WriteError!void
```
