// Why: a glyph's place is wrong once its atlas has forgotten the glyph, and a
// face dies with the bytes it was opened on.
// What: TestFontKitClient draws a line of text with a vendored copy of the Kit
// and compiles two callers that keep a view for too long. TestFontKit_Blocks
// and _BlocksLinux run the Kit's own test blocks with every fuzz input.
// How: install, relocate and compile the client with an empty Kit path. Run the
// blocks in a copy of the Kit and match every input marker.

package std

import (
	"path/filepath"
	"testing"
)

func TestFontKitClient(t *testing.T) {
	check := vendoredKitClient(t, "font", "Font client", 1)
	t.Run("pixels", func(t *testing.T) {
		check(t, `import font

export Keep(atlas: mut font.Atlas): u8 {
    pixels := atlas.Pixels()
    atlas.Clear()
    return pixels[0]
}
`, "E0501")
	})
	t.Run("bytes", func(t *testing.T) {
		check(t, `import font

export Keep(data: mut []u8): font.Error!int {
    face := try font.Face.Open(data[..], 0)
    data[0] = 1
    return try face.Advance(0)
}
`, "E0502")
	})
}

func fontBlocks(t *testing.T, flags ...string) {
	t.Helper()
	const fuzz = "fuzz_font"
	kit := filepath.Join("..", "kits", "font")
	seeds := fsrSeeds(t, filepath.Join(kit, "testdata", "fuzz", fuzz), "collection", "extension", "rich")
	root := t.TempDir()
	dir := filepath.Join(root, "font")
	fsrCopyDir(t, kit, dir)
	stdDir := ""
	if !mkIsInternal(t) {
		stdDir = copyStd(t, root, nil)
	}
	args := append([]string{"test", "--strict", "--show-output"}, flags...)
	out, status := mkCmdEnv(t, dir, stdDir, fsrCache(dir), args...)
	fsrCheck(t, out, status, "main", fuzz, []string{
		"a sound font draws, and one cut anywhere is refused or draws",
	}, seeds)
}

func TestFontKit_Blocks(t *testing.T) {
	t.Parallel()
	fontBlocks(t)
}

func TestFontKit_BlocksLinux(t *testing.T) {
	needWSL(t)
	wslGuard()
	fontBlocks(t, "--target=x86_64-linux")
}
