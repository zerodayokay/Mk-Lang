// Why: hand-written shaders can share a directory with compiler output.
// What: only replace or retire the unchanged files of a previous shader build.
// How: collect all shaders first and check their names and content against the
// last successful dump before changing any file.
package driver

import (
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"

	"mk/internal/source"
)

type gpuDump map[string][]byte

const gpuManifest = ".mk-gpu.json"

var gpuArtifactName = regexp.MustCompile(`^[a-zA-Z0-9_.-]+_[a-f0-9]{8}\.(gpuir|spv|spvasm|hlsl|dxil)$`)

func publishGPUDumps(dir string, dumps []gpuDump) error {
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	path := filepath.Join(dir, gpuManifest)
	var prev map[string]string
	if data, err := os.ReadFile(path); err == nil {
		if err := json.Unmarshal(data, &prev); err != nil || prev == nil {
			return fmt.Errorf("invalid %s", path)
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return err
	}

	next := make(map[string]string)
	for _, files := range dumps {
		for name, data := range files {
			if next[name] != "" || !gpuArtifactName.MatchString(name) {
				return fmt.Errorf("invalid or duplicate shader output %q", name)
			}
			next[name] = gpuDumpHash(data)
		}
	}
	// Check each destination by path so that case-insensitive aliases count
	// as collisions too. Only compiler-shaped basenames may be retired.
	var stale []string
	for name, digest := range prev {
		if !gpuArtifactName.MatchString(name) {
			return fmt.Errorf("invalid shader name in %s", path)
		}
		file := filepath.Join(dir, name)
		ok, err := matchesGPUDump(file, digest)
		if err != nil {
			return err
		}
		if !ok {
			delete(prev, name)
		} else if next[name] == "" {
			stale = append(stale, file)
		}
	}
	for name := range next {
		if prev[name] != "" {
			continue
		}
		file := filepath.Join(dir, name)
		if _, err := os.Lstat(file); err == nil {
			return fmt.Errorf("refusing to overwrite %s, choose another output directory", file)
		} else if !errors.Is(err, os.ErrNotExist) {
			return err
		}
	}
	for _, files := range dumps {
		for name, data := range files {
			if err := writeFileAtomic(filepath.Join(dir, name), data); err != nil {
				return err
			}
		}
	}
	for _, file := range stale {
		if err := os.Remove(file); err != nil {
			return err
		}
	}
	encoded, err := json.Marshal(next)
	if err != nil {
		return err
	}
	return writeFileAtomic(path, encoded)
}

func gpuDumpHash(data []byte) string {
	return source.HashBytes("mk.gpu.dump.v1", data).String()
}

func matchesGPUDump(path, digest string) (bool, error) {
	info, err := os.Lstat(path)
	if errors.Is(err, os.ErrNotExist) {
		return false, nil
	}
	if err != nil {
		return false, err
	}
	if !info.Mode().IsRegular() {
		return false, nil
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return false, err
	}
	return gpuDumpHash(data) == digest, nil
}
