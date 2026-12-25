// Why: the edits of a chain belong together. With one file written and
// another not, a rename has changed a declaration and left its uses.
//
// What: writeTogether, which gives a set of files their new text, all of
// them or none.
//
// How: every file is first opened for writing and gets, in its own directory,
// a temporary with the new text and one with the old. Only then are the files
// replaced, one rename each. When one cannot be, those before it are renamed
// back from the copies of their old text, and a copy that cannot be put back
// is kept and named.

package driver

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"mk/internal/source"
)

// newText is a file to replace and what it is to hold.
type newText struct {
	path string
	text string
	was  string // what the fixes were made from, normalized; "" when unknown
}

// writeTogether writes all files or, with an error, none. rename is os.Rename.
func writeTogether(files []newText, rename func(from, to string) error) error {
	type step struct {
		path, next, old string
	}
	var steps []step
	keep := map[string]bool{} // copies of an old text that could not go back
	defer func() {
		for _, st := range steps {
			for _, p := range []string{st.next, st.old} {
				if p != "" && !keep[p] {
					_ = os.Remove(p) // gone already when it was renamed
				}
			}
		}
	}()
	for _, f := range files {
		// A link stays a link: the file it names is replaced.
		path := f.path
		fi, err := os.Lstat(path)
		if err == nil && fi.Mode()&os.ModeSymlink != 0 {
			path, err = filepath.EvalSymlinks(path)
		}
		if err != nil {
			return usagef("cannot write %s: %v; the fixes changed no file", f.path, err)
		}
		mode, old, err := readForReplace(path)
		if err != nil {
			return usagef("cannot write %s: %v; the fixes changed no file", f.path, err)
		}
		if f.was != "" && source.Normalize(old) != f.was {
			return usagef("%s was changed while the fixes were made; they changed no file, run mk fix again", f.path)
		}
		steps = append(steps, step{path: path})
		st := &steps[len(steps)-1]
		if st.next, err = writeBeside(path, []byte(f.text), mode); err == nil {
			st.old, err = writeBeside(path, old, mode)
		}
		if err != nil {
			return usagef("cannot write beside %s: %v; the fixes changed no file", f.path, err)
		}
	}
	for i, st := range steps {
		err := rename(st.next, st.path)
		if err == nil {
			continue
		}
		var lost []string
		for k := i - 1; k >= 0; k-- {
			if back := rename(steps[k].old, steps[k].path); back != nil {
				keep[steps[k].old] = true
				lost = append(lost, fmt.Sprintf("%s has its new text (%v), its old text is in %s", files[k].path, back, steps[k].old))
			}
		}
		if len(lost) > 0 {
			return usagef("cannot write %s: %v; %s", files[i].path, err, strings.Join(lost, "; "))
		}
		return usagef("cannot write %s: %v; the fixes changed no file", files[i].path, err)
	}
	return nil
}

// readForReplace is a file's mode and text, or why it cannot be written.
func readForReplace(path string) (os.FileMode, []byte, error) {
	f, err := os.OpenFile(path, os.O_WRONLY, 0)
	if err != nil {
		return 0, nil, err
	}
	fi, err := f.Stat()
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return 0, nil, err
	}
	if !fi.Mode().IsRegular() {
		return 0, nil, errors.New("it is not a regular file")
	}
	b, err := os.ReadFile(path)
	return fi.Mode().Perm(), b, err
}

// writeBeside writes a temporary file in path's directory and names it, also
// when it is left behind half written.
func writeBeside(path string, text []byte, mode os.FileMode) (string, error) {
	f, err := os.CreateTemp(filepath.Dir(path), ".mkfix-*")
	if err != nil {
		return "", err
	}
	_, err = f.Write(text)
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err == nil {
		err = os.Chmod(f.Name(), mode)
	}
	return f.Name(), err
}
