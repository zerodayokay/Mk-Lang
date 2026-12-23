// Why: a program's own surface should look like its neighbours, and a program
// without a window library still needs one font to begin with.
//
// What: SystemFont and FontFile.
//
// How: Windows is asked for the font of its messages. Elsewhere the usual
// directories are walked for the interface fonts of the common desktops, the
// most telling name first. A file counts only when this kit can draw it.

import src.chosen
import std.fs

/// No font of the system could be used.
export error NoSystemFont

/// A font file in memory and the face to open in it.
export view struct FontFile {
    export data: []u8
    export index: int
}

const LinuxRoots: []str = [
    "/usr/share/fonts",
    "/usr/local/share/fonts",
    "/run/current-system/sw/share/X11/fonts",
]

// The interface fonts of GNOME, KDE and the large distributions, then fonts
// that nearly every one of them installs.
const LinuxNames: []str = [
    "AdwaitaSans-Regular.ttf",
    "Ubuntu[wdth,wght].ttf",
    "Ubuntu-R.ttf",
    "NotoSans-Regular.ttf",
    "NotoSans[wght].ttf",
    "NotoSans[wdth,wght].ttf",
    "Roboto-Regular.ttf",
    "OpenSans-Regular.ttf",
    "DejaVuSans.ttf",
    "LiberationSans-Regular.ttf",
    "FreeSans.ttf",
]

const MacRoots: []str = ["/System/Library/Fonts", "/Library/Fonts"]
const MacNames: []str = [
    "SFNS.ttf",
    "HelveticaNeue.ttc",
    "Helvetica.ttc",
    "Geneva.ttf",
    "Arial.ttf",
]

/// The usual font of the system's own surface, read into a: what Windows draws
/// messages with, or else the first of the common interface fonts that is
/// installed. Open it with Face.Open(f.data, f.index).
///
/// On Linux this looks for file names in the system's font directories and
/// does not read the person's desktop settings. Fails with NoSystemFont when
/// nothing fits; a program that must show text brings a font of its own for
/// that case. O(files in the font directories) and the size of the font; h
/// holds the walk meanwhile.
export SystemFont(
    h: &Heap,
    a: &Arena,
    io: Io,
): NoSystemFont|Canceled|OutOfMemory!FontFile from a {
    if f := try chosen.Chosen(a) {
        if try Usable(a, f.data, f.index) {
            return FontFile(data: f.data, index: f.index)
        }
    }
    match Target.os {
        .Linux { return try Search(h, a, io, LinuxRoots, LinuxNames) }
        .Macos { return try Search(h, a, io, MacRoots, MacNames) }
        _ { fail NoSystemFont }
    }
}

// Hit is a file with the name at rank in the list.
plain view struct Hit {
    rank: int
    path: str
}

// Search is the file under roots whose name is first in names. Of two with one
// name, the smaller path wins, so that the order of a listing does not matter.
Search(
    h: &Heap,
    a: &Arena,
    io: Io,
    roots: []str,
    names: []str,
): NoSystemFont|Canceled|OutOfMemory!FontFile from a {
    var work := try a.Sub()
    defer work.Free()
    var hits := List[Hit].New(&work)
    for root in roots {
        var w := fs.Walk(h, io, root) else e {
            match e {
                OutOfMemory { fail OutOfMemory }
                Canceled { fail Canceled }
                _ { continue }
            }
        }
        defer w.Close()
        for true {
            next := w.Next(&work, io) else e {
                match e {
                    OutOfMemory { fail OutOfMemory }
                    Canceled { fail Canceled }
                    _ { continue }
                }
            }
            entry := next else break
            if entry.kind == fs.Kind.Dir {
                continue
            }
            path := entry.path.Str() else continue
            name := entry.path.Base().Str() else continue
            for i in 0..names.Len() {
                if name == names[i] {
                    try hits.Push(Hit(rank: i, path))
                }
            }
        }
    }
    for rank in 0..names.Len() {
        var path := ""
        for hit in hits {
            if hit.rank == rank && (path == "" || hit.path < path) {
                path = hit.path
            }
        }
        if path == "" {
            continue
        }
        data := fs.ReadBytes(a, io, path) else e {
            match e {
                OutOfMemory { fail OutOfMemory }
                Canceled { fail Canceled }
                _ { continue }
            }
        }
        if try Usable(a, data, 0) {
            return FontFile(data, index: 0)
        }
    }
    fail NoSystemFont
}

// Usable tells whether this kit draws the face's letters.
Usable(a: &Arena, data: []u8, index: int): OutOfMemory!bool {
    var work := try a.Sub()
    defer work.Free()
    face := Face.Open(data, index) else return false
    o := face.Outline(&work, face.Glyph('x') else return false) else e {
        match e {
            OutOfMemory { fail OutOfMemory }
            _ { return false }
        }
    }
    return o.points.Len() > 0
}
