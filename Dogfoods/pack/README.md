# pack

An archiver with signing and sealing, in the manner of `tar` plus `age`. It packs a directory tree behind a manifest of BLAKE3 digests, signs the manifest with Ed25519, and can seal the whole archive to a recipient's X25519 key. It also reads tar archives (plain, zstd, gzip or zlib) and writes and reads zlib streams. It shows std's compression, hashing and cryptography, crash-safe file writing, and a memory budget enforced by an allocator.

## Running it

From the program's folder:

```
cd Dogfoods/pack
mk run -- list cases/data/plain.pk
```

```text
cases/data/plain.pk: 5 files, 361278 bytes, deflate, signed by 34750f98bd59fcfc, manifest a3be7ca88a1e260e
f         15  README.txt
d          -  docs/
f         49  docs/guide.txt
d          -  docs/notes/
f         17  docs/notes/todo.txt
d          -  src/
f     262893  src/big.txt
f      98304  src/noise.bin
```

The commands:

```
pack keygen alice                        # alice.key, alice.pub
pack create --sign alice.key --to bob.pub --out site.pk site/
pack create --to bob.pub --cipher aes-256-gcm --out site.pk site/
pack list --key bob.key site.pk
pack list --dups site.pk                 # files whose contents another repeats
pack verify --key bob.key --signer alice.pub site.pk
pack extract --key bob.key --signer alice.pub --dest restored site.pk
pack sum --sha512 plain.pk               # sha256sum-style lines
pack fingerprint alice.pub
pack archive create zip site/ site.zip
pack archive list zip site.zip
pack archive extract --times zip site.zip new-site/
pack archive create tar site/ site.tar
pack archive extract --max 10485760 tar site.tar another-copy/
pack untar release.tar.zst               # list
pack untar --dest out release.tar.zst    # extract, times and modes restored
pack zlib --out big.zz big.bin
pack unzlib --max 100000000 --out big.bin big.zz
pack sizes --cap 4096 record.bin
pack doctor --only ed25519
```

`pack --help` lists the commands and `pack <command> --help` a command's options. Exit status: 0 success, 1 an archive that is damaged, forged or does not open, 2 a usage error, 3 a file system error, 4 the memory budget exhausted.

### Interchange archives

`pack archive` uses the [archive Kit](../../kits/archive/README.md) for ordinary tar and ZIP files. The first positional argument selects `create`, `list` or `extract`. The next selects `tar` or `zip`. These commands do not sign or seal the data. The existing `create`, `list`, `verify`, `extract` and `untar` commands keep their own formats and behavior.

Create writes a new file outside a stable source directory. List verifies every file and the entire directory before printing any names. Extract takes a new directory under a trusted parent. Keep that destination private until the operation completes. On failure the command attempts to remove its own partial output. No command replaces an existing file or directory in this mode.

`--max` changes the total decoded byte limit and `--entries` sets the maximum entry count. Other limits keep the Kit defaults. `--times` restores modification times after verification. The host chooses permissions. Use `--stats` to see the allocator peak or `--mem-limit` to cap the backing storage.

### Formats

- **Archive**: the magic `MKPK`, a version, flags, the manifest's length, the manifest, a signature block when signed (the signer's Ed25519 public key and the signature of the manifest), then one DEFLATE or gzip stream of every file's bytes in manifest order.
- **Manifest**: text. The codec, the total size, the compressed size and its BLAKE3, then one line per directory or file, sorted by path, each file with its size and BLAKE3. Paths that could leave the extraction directory are refused when the manifest is read.
- **Sealed archive**: the magic `MKPE`, the cipher (ChaCha20-Poly1305 or AES-256-GCM), an ephemeral X25519 point, the plain length and an HMAC-SHA-256 of the header, then the plain archive in 64 KiB chunks. Keys come from HKDF-SHA-256 over the shared secret; each chunk's nonce holds its index and a last-chunk flag. pack also reads version 1 archives, whose keys come from SHA-512.
- **Key files**: three lines of text: a header, the Ed25519 key and the X25519 key, in padded base64. pack also reads version 1 files, in hex. `keygen --seed` derives both keys from a seed, for tests.

## Design

- Every file pack writes is built in a temporary file beside its path (`fs.CreateTemp`, named `.pack-` and 16 hex digits), synced and renamed into place. An archive's header is written last, so a file cut short never reads as an archive.
- `zlib` and `unzlib` keep one Adler-32 state across every file and buffer in each stream. Decompression compares the result with the trailer before replacing the destination.
- `sizes` reads up to 65,536 bytes. Its Zstandard decoder takes history space from each frame header. It checks every completed stream by decoding and comparing with the input, then reports sizes in bytes. The flushed column uses the default level and flushes halfway through the file. `over` means it could not keep the whole stream within `--cap` bytes. No files are written.
- `--mem-limit N` runs a command on a `mem.Fixed` buffer under a `mem.Counting` allocator; `--stats` prints the counts. While packing, the compressor works in an arena made with `Arena.NewIn` over that allocator, so its memory counts too. `keygen` and `fingerprint` run with `mem.Null()`, which refuses every request.
- Entries are checked as they stream: each piece is hashed with BLAKE3 on its way out of the inflater, so no entry is held whole to verify it.
- Secrets (the shared secret, the ephemeral key, derived keys, AES key objects, a secret key file's bytes) are cleared with `crypto.Wipe` or the object's `Wipe` once used.
- `untar` reads the decoder's `Reader` as a stream, tells the framing from the first bytes, and refuses a zstd frame whose window is over `--window-limit` (8 MiB by default) before allocating for it. Links and special files are listed as skipped, never made; set-user-id, set-group-id and sticky bits are never restored.
- `list --dups` groups entries by their digests in a `Map` keyed with `HashKey.New`, from the manifest alone.

## Limits

- `create` reads files whole into memory before compressing, since the manifest records the compressed data's size and digest before the data. A sealed archive is opened whole.
- No key comes from a passphrase: a key is a file `keygen` makes.
- pack's own archives keep no symbolic links, permissions or times; `untar` restores times and permission bits from tar archives and skips links. On Windows only the owner's write bit is kept.
- Names must be UTF-8 without a newline, `\` or `:`.

## Tests

The cases in `cases/` run every command on its happy path and its errors: archives damaged or cut at each section, wrong keys and signers, unsafe paths, missing files, memory budgets that run out, and crashes and write faults under `std.sim`. A series of signed DEFLATE and gzip archives exercises one cached `Ed25519Public` key across valid, stale and damaged signatures. Each file is hashed in varying pieces and checked against BLAKE3, SHA-256 and SHA-512 of the original bytes. Run them from the repository root with `go run ./tools/dogfood run -only pack`.

## Installation checks

`pack doctor` checks the installed binary against built-in public test
records. It takes no input files and prints one result per group. Use
`--only` to isolate a failure. The command never opens an archive or a
user key. It does not change the archive format or select its algorithms.

| Group | Comparison |
| --- | --- |
| `aes` | Block, CBC, CTR and key wrap outputs from the standard library fixtures, including RFC 3394. |
| `tags` | Incremental and whole-record HMAC, PBKDF2 and the RFC 9106 Argon2id example through both synchronous and asynchronous APIs. A rejected cost must leave the tag intact. |
| `streams` | Published ChaCha20 and HKDF label outputs from RFC 8439 and RFC 9001. |
| `ed25519` | A prepared public key verifies the RFC 8032 empty message and rejects a different record. |
| `p384` | RFC 6979 public key and signature, then agreement with a fresh local peer. |
| `rsa` | The Go reference signature from Mk’s library tests, PSS verification and a local OAEP round trip. |

The [public vectors](src/interop/vectors.mk) come from
[the WebCrypto compatibility tests](../../std/crypto/tests_webcrypto.mk)
and [Ed25519 tests](../../std/crypto/tests_ed25519.mk). The costs and
sample keys are for reproducible checks only. No key or derived value
is printed.

## Section 18 lines
The standard-library lines this program uses, as `doc/reference.md` lists them; `go run ./tools/dogfood cover` reads this block.

```
Reader.Of(b: []u8): Reader from b
Hasher.Bytes(mut self, b: []u8)
// std.fs
error Os(code: i64)
error Unsupported
type Error = NotFound | Exists | Denied | IsDirectory | NotDirectory | NoSpace | InvalidPath | Utf8Error | Os | Canceled | Unsupported
fs.Rename(io: Io, src: str, dst: str): fs.Error!void
fs.Remove(io: Io, p: str): fs.Error!void
fs.ReadText(a: &Arena, io: Io, p: str): fs.Error|OutOfMemory!str from a
fs.ReadBytes(a: &Arena, io: Io, p: str): fs.Error|OutOfMemory![]u8 from a
fs.WriteAll(io: Io, p: str, data: []u8): fs.Error!void
fs.Open(io: Io, p: str): fs.Error!File
fs.Create(io: Io, p: str): fs.Error!File
File.Read(mut self, io: Io, buf: mut []u8): fs.Error!int
File.Write(mut self, io: Io, data: []u8): fs.Error!int
File.ReadAt(&self, io: Io, pos: i64, buf: mut []u8): fs.Error!int
File.WriteAt(&self, io: Io, pos: i64, data: []u8): fs.Error!int
File.WriteAll(mut self, io: Io, data: []u8): fs.Error!void
File.Sync(mut self, io: Io): fs.Error!void
File.Writer(mut self, io: Io, buf: mut []u8): Writer from self, buf
File.Reader(mut self, io: Io, buf: mut []u8): Reader from self, buf
File.Close(self, io: Io): fs.Error!void
File.Abandon(self)
fs.MakeDir(io: Io, p: str): fs.Error!void
fs.Stat(io: Io, p: str): fs.Error!Info
Dir.Open(io: Io, p: str): fs.Error!Dir
Dir.Next(mut self, a: &Arena, io: Io): fs.Error|OutOfMemory!?Entry from a
Dir.Close(self)
fs.CreateTemp(a: &Arena, io: Io, dir: str, prefix: str): fs.Error|OutOfMemory!(file: File, path: str) from a
fs.SetModified(io: Io, p: str, t: time.Time): fs.Error!void
fs.SetPermissions(io: Io, p: str, perm: Permissions): fs.Error!void
struct Permissions {
struct Entry {
struct Info {
enum Kind {
// std.mem
Counting.New(inner: &Alloc): Counting
Counting.Alloc(&self): &Alloc from self
Counting.Bytes(&self): int
Counting.Live(&self): int
Counting.Peak(&self): int
mem.Null(): &Alloc
// std.hash
hash.Sha384(data: []u8): [48]u8
hash.Sha256(data: []u8): [32]u8
hash.Sha512(data: []u8): [64]u8
hash.Blake3(data: []u8): [32]u8
Sha256State.New(): Sha256State
Sha256State.Bytes(mut self, data: []u8)
Sha256State.Sum(self): [32]u8
Sha512State.New(): Sha512State
Sha512State.Bytes(mut self, data: []u8)
Sha512State.Sum(self): [64]u8
Blake3State.New(): Blake3State
Blake3State.Bytes(mut self, data: []u8)
Blake3State.Sum(self): [32]u8
// std.crypto
error BadCost
crypto.ChaCha20Block(key: &[32]u8, counter: u32, nonce: &[12]u8): [64]u8
crypto.HkdfExpandLabel(prk: &Prk, label: str, context: []u8, out: mut []u8): crypto.BadKey|crypto.BadLength!void
crypto.Argon2id(h: &Heap, c: Argon2Cost, password: []u8, salt: []u8, secret: []u8, ad: []u8, out: mut []u8): crypto.BadLength|crypto.BadCost|OutOfMemory!void
crypto.Argon2idVerify(h: &Heap, c: Argon2Cost, password: []u8, salt: []u8, secret: []u8, ad: []u8, tag: []u8): crypto.BadLength|crypto.BadCost|OutOfMemory!bool
HmacState.New(h: HashKind, key: []u8): HmacState
HmacState.Write(mut self, data: []u8)
HmacState.Sum(&self, out: mut []u8): crypto.BadLength!int
HmacState.Reset(mut self)
HmacState.Wipe(mut self)
crypto.Pbkdf2(h: HashKind, password: []u8, salt: []u8, iterations: int, out: mut []u8): crypto.BadLength|crypto.BadCost!void
Aes.New(key: []u8): crypto.BadLength!Aes
Aes.Encrypt(&self, block: &[16]u8): crypto.BadKey![16]u8
Aes.Decrypt(&self, block: &[16]u8): crypto.BadKey![16]u8
Aes.Wipe(mut self)
crypto.AesCbcEncrypt(key: []u8, iv: &[16]u8, plain: []u8, out: mut []u8): crypto.BadLength!int
crypto.AesCbcDecrypt(key: []u8, iv: &[16]u8, cipher: []u8, out: mut []u8): crypto.BadLength|crypto.BadTag!int
crypto.AesCtr(key: []u8, counter: &[16]u8, counter_bits: int, src: []u8, out: mut []u8): crypto.BadLength!void
crypto.AesKeyWrap(kek: []u8, plain: []u8, out: mut []u8): crypto.BadLength!int
crypto.AesKeyUnwrap(kek: []u8, wrapped: []u8, out: mut []u8): crypto.BadLength|crypto.BadTag!int
EcP384Secret.Generate(io: Io): Canceled|crypto.Error!EcP384Secret
EcP384Secret.FromBytes(b: []u8): crypto.Error!EcP384Secret
EcP384Secret.Public(&self, out: mut []u8): crypto.Error!int
EcP384Secret.Wipe(mut self)
crypto.EcdhP384(secret: &EcP384Secret, peer: []u8, out: mut []u8): crypto.Error!void
crypto.EcdsaP384Sign(secret: &EcP384Secret, digest: []u8, format: SigFormat, out: mut []u8): crypto.Error!int
crypto.EcdsaP384Verify(public: []u8, digest: []u8, format: SigFormat, sig: []u8): bool
RsaPrivate.New(modulus: []u8, exponent: u64, private_exponent: []u8): crypto.Error!RsaPrivate
RsaPrivate.Public(&self): crypto.Error!RsaPublic from self
RsaPrivate.Wipe(mut self)
crypto.RsaOaepEncrypt(io: Io, public: &RsaPublic, h: HashKind, label: []u8, plain: []u8, out: mut []u8): Canceled|crypto.Error!int
crypto.RsaOaepDecrypt(private: &RsaPrivate, h: HashKind, label: []u8, cipher: []u8, out: mut []u8): crypto.Error!int
crypto.RsaPssSign(io: Io, private: &RsaPrivate, h: HashKind, digest: []u8, out: mut []u8): Canceled|crypto.Error!int
crypto.RsaPkcs1v15Sign(private: &RsaPrivate, h: HashKind, digest: []u8, out: mut []u8): crypto.Error!int
crypto.RsaVerifyPkcs1(public: &RsaPublic, h: HashKind, digest: []u8, sig: []u8): bool
crypto.RsaVerifyPss(public: &RsaPublic, h: HashKind, digest: []u8, sig: []u8): bool
crypto.Argon2idAsync(h: &Heap, io: Io, c: Argon2Cost, password: []u8, salt: []u8, secret: []u8, ad: []u8, out: mut []u8): Canceled|crypto.BadLength|crypto.BadCost|OutOfMemory!void
crypto.Argon2idVerifyAsync(h: &Heap, io: Io, c: Argon2Cost, password: []u8, salt: []u8, secret: []u8, ad: []u8, tag: []u8): Canceled|crypto.BadLength|crypto.BadCost|OutOfMemory!bool
struct Argon2Cost {
enum SigFormat {
error BadTag
error BadLength
crypto.Hmac256(key: []u8, data: []u8): [32]u8
crypto.X25519(secret: &[32]u8, point: &[32]u8): [32]u8
crypto.Random(io: Io, buf: mut []u8): Canceled!void
crypto.Equal(a: []u8, b: []u8): bool
ChaCha20Poly1305.Seal(key: &[32]u8, nonce: &[12]u8, aad: []u8, plain: []u8, out: mut []u8): crypto.Error!void
ChaCha20Poly1305.Open(key: &[32]u8, nonce: &[12]u8, aad: []u8, sealed: []u8, out: mut []u8): crypto.Error!void
Ed25519.Keypair(io: Io): Canceled![64]u8
Ed25519.FromSeed(seed: &[32]u8): [64]u8
Ed25519.Sign(secret: &[64]u8, msg: []u8): [64]u8
Ed25519.Verify(public: &[32]u8, msg: []u8, sig: &[64]u8): bool
Ed25519Public.New(public: &[32]u8): crypto.BadKey!Ed25519Public
Ed25519Public.Verify(&self, msg: []u8, sig: &[64]u8): bool
crypto.HkdfExtract(salt: []u8, ikm: []u8, h: HashKind): Prk
crypto.HkdfExpand(prk: &Prk, info: []u8, out: mut []u8): crypto.Error!void
Prk.Wipe(mut self)
AesGcm.New(key: []u8): crypto.Error!AesGcm
AesGcm.Seal(&self, nonce: &[12]u8, aad: []u8, plain: []u8, out: mut []u8): crypto.Error!int
AesGcm.Open(&self, nonce: &[12]u8, aad: []u8, sealed: []u8, out: mut []u8): crypto.Error!int
AesGcm.Wipe(mut self)
crypto.Wipe(buf: mut []u8)
enum HashKind {
// std.compress
*
// std.encoding
type Error = BadInput | UnknownLabel | Unsupported | TooLarge
encoding.HexDecode(a: &Arena, s: str): encoding.Error|OutOfMemory![]u8 from a
encoding.Base64Encode(a: &Arena, data: []u8, alphabet: Alphabet): OutOfMemory!str from a
encoding.Base64EncodeTo(dst: mut []u8, data: []u8, alphabet: Alphabet): int
encoding.Base64DecodeTo(dst: mut []u8, s: str, alphabet: Alphabet): encoding.Error!int
encoding.Base64Len(n: int, alphabet: Alphabet): int
// std.cli
*

// std.text
Capped.New(buf: mut []u8): Capped from buf
Capped.Writer(mut self): Writer from self
Capped.Bytes(&self): []u8 from self
Capped.Dropped(&self): int
```
