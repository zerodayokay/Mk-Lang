#!/usr/bin/env bash
# Why: the tests need a few programs of LLVM's official release, whose archive
# takes two minutes to unpack on Linux and most of the space caches may use.
#
# What: puts the programs named below and clang's headers in the directory
# LLVM_TREE and exits 0 when it holds the wanted version. A directory that
# already does is left alone, so the caller caches it (.github/actions/setup)
# under this file's hash: a new version, digest or program makes a new one.
#
# How: downloads the archive of this system from LLVM's release page, checks
# its SHA-256, unpacks only those files and runs each program once. LLVM
# publishes no archive for Intel Macs, and Homebrew has no built package for
# them and compiles LLVM for hours, so there the same version comes from
# conda-forge's packages, each checked against its SHA-256 below. Release
# bundles never use this tree: bundle.yml unpacks the archive itself.
#
# A test that finds a program missing may skip, so add every LLVM program a
# test runs here; tools/ci/coverage.py compares the names in the Go sources
# with this list.
set -euo pipefail

version=21.1.8
# The programs, without .exe. On Linux and macOS several are links to lld,
# llvm-ar, llvm-readobj or llvm-objcopy; those come along.
programs="clang lld ld.lld ld64.lld lld-link llvm-ar llvm-dlltool llvm-dwarfdump llvm-lib llvm-lipo llvm-nm llvm-objdump llvm-pdbutil llvm-readobj llvm-symbolizer"
# Windows only: lldb, which needs its library.
windows_extra="lldb.exe liblldb.dll"
# The programs LLVM's Windows build leaves out. Any other missing program is an
# error: the tests that need it would skip.
windows_absent="llvm-dwarfdump llvm-lipo"

# conda-forge's clang, lld and LLVM tools for Intel Macs and the libraries they
# load: "<sha256> <file>".
conda_url=https://conda.anaconda.org/conda-forge/osx-64
conda_packages="
85d6bd542a4c84b53d5d7713baab8c3b0911db6e1374598a9f1763b98191f098 clang-21-21.1.8-default_h0a1f3f9_7.conda
63983a8b24105e5898f7ea705a3aef7be27c39ed6cf0638c32630e44ab6c0cb2 libclang-cpp21.1-21.1.8-default_h0a1f3f9_7.conda
af2694e2cfcc3ae79c84fe4ff8eefda999aa212098ef3fd0172cf01846494c25 libllvm21-21.1.8-hd11396f_1.conda
93cc5faf1d0701a746d4273fcee50fe7574f99ac31fb34017855d1a85f277411 lld-21.1.8-h9313d6c_2.conda
496d2f82ea522f5252e4f5b2fba8ecaf8a235376b88ba9beac1052d42d65aa33 llvm-tools-21-21.1.8-h36529c3_1.conda
8954efe6a7d872eb10d1e8e31566c942b61a7a3b7a1a91017764a71aef892448 libcxx-21.1.8-hc69e625_4.conda
5277886d9704a624dc9b79ac985861e1e431bdb39a57c082507ab577a138ec6c zstd-1.5.7-hbc1a06c_7.conda
5aec985f2a46eee0293a8dcfb0432d2b52962cf713341268e838dc50a915eba6 libxml2-16-2.15.4-h80a421c_2.conda
6251fd09aed83011533d5ad3aa5ea3734a4f6bf930284129bc95c7963cb45e05 libzlib-1.3.2-ha1762fc_4.conda
2389e03a58ed0f5e8f2469eb4d4ba80d0af378b38854ae5eee65e5b641244082 libiconv-1.18-h4ae439b_3.conda
7915dac7c71c208e40e716e2f6d3eff41a8d5584e0e7c2d46f9bf9bd5f9aa739 liblzma-5.8.3-hbb4bfdb_1.conda
dfc9ccc744a433499c12d2db9c9523301e476dc5262f1fc17dda915f7a4dc3dd icu-79.1-py313h78459c9_0.conda
"

tree=${LLVM_TREE:?the directory to fill}
os=${RUNNER_OS:?} arch=${RUNNER_ARCH:?}
name="" sum="" exe=""
case "$os/$arch" in
  Linux/X64) name=LLVM-$version-Linux-X64.tar.xz sum=b3b7f2801d15d50736acea3c73982994d025b01c2f035b91ae3b49d1b575732b ;;
  Linux/ARM64) name=LLVM-$version-Linux-ARM64.tar.xz sum=65ce0b329514e5643407db2d02a5bd34bf33d159055dafa82825c8385bd01993 ;;
  macOS/ARM64) name=LLVM-$version-macOS-ARM64.tar.xz sum=b95bdd32a33a81ee4d40363aaeb26728a26783fcef26a4d80f65457433ea4669 ;;
  macOS/X64) ;;
  Windows/X64) name=LLVM-$version-win64.exe sum=7a5386c26497db1691f320121e5b113364dd0274b98e55f15f4dbc00c0450113 exe=.exe ;;
  *) echo "::error::no LLVM $version is known for $os $arch"; exit 1 ;;
esac

# holds_version succeeds when the tree's clang is the wanted one.
holds_version() {
  local v
  v=$("$tree/bin/clang$exe" --version) || return 1
  echo "$v"
  case "$v" in *"clang version $version"*) return 0 ;; esac
  return 1
}

# fetch URL SHA256 FILE downloads a file and checks it.
fetch() {
  curl -fsSL --retry 3 --max-time 600 -o "$3" "$1"
  if command -v sha256sum >/dev/null; then
    echo "$2  $3" | sha256sum -c -
  else
    echo "$2  $3" | shasum -a 256 -c -
  fi
}

if [ -e "$tree/complete" ] && holds_version; then
  exit 0
fi

rm -rf "$tree"
mkdir -p "$tree"
work=$(mktemp -d "${RUNNER_TEMP:-/tmp}/llvm.XXXXXX")
trap 'rm -rf "$work"' EXIT
major=${version%%.*}
if [ -n "$name" ]; then
  fetch "https://github.com/llvm/llvm-project/releases/download/llvmorg-$version/$name" "$sum" "$work/archive"
fi

case "$os/$arch" in
  Windows/*)
    members=(lib/clang)
    for p in $programs; do members+=("bin/$p.exe"); done
    for p in $windows_extra; do members+=("bin/$p"); done
    7z x -y -bd "$work/archive" -o"$tree" "${members[@]}" >/dev/null
    ;;
  macOS/X64)
    # A .conda file is a zip of compressed tar files; the one named pkg-*
    # holds the package.
    while read -r digest file; do
      [ -n "$digest" ] || continue
      fetch "$conda_url/$file" "$digest" "$work/$file"
      unzip -p "$work/$file" 'pkg-*.tar.zst' | zstd -dc | tar -xf - -C "$tree"
    done <<< "$conda_packages"
    for p in $programs; do
      if [ ! -e "$tree/bin/$p" ] && [ -e "$tree/bin/$p-$major" ]; then
        ln -s "$p-$major" "$tree/bin/$p"
      fi
    done
    ;;
  *)
    top=${name%.tar.xz}
    members=("$top/lib/clang/$major/include" "$top/bin/clang-$major" "$top/bin/llvm-objcopy")
    for p in $programs; do members+=("$top/bin/$p"); done
    # xz uses every processor when the archive was written in blocks.
    XZ_DEFAULTS=-T0 tar -xJf "$work/archive" -C "$tree" --strip-components 1 "${members[@]}"
    ;;
esac

for p in $programs; do
  if [ ! -x "$tree/bin/$p$exe" ]; then
    case "$os: $windows_absent " in
      "Windows:"*" $p "*) echo "LLVM $version for Windows has no $p"; continue ;;
    esac
    echo "::error::LLVM $version for $os $arch was unpacked without $p"
    exit 1
  fi
  # Some answer --version with a complaint, such as lld itself; only a status
  # of 126 or more means the program did not start or crashed.
  code=0
  "$tree/bin/$p$exe" --version </dev/null >/dev/null 2>&1 || code=$?
  [ "$code" -lt 126 ] || { echo "::error::$p does not run (exit $code)"; exit 1; }
done
if [ "$os" = Windows ]; then
  for p in $windows_extra; do
    [ -e "$tree/bin/$p" ] || { echo "::error::LLVM $version for Windows was unpacked without $p"; exit 1; }
  done
fi
holds_version || { echo "::error::$tree holds no clang $version"; exit 1; }
du -sh "$tree"
touch "$tree/complete"
