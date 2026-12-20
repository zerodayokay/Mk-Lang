// Why: settings generators are used outside their own module.
// What: install, offline use and malformed schema checks.
// How: exercise the relocated client with and without a valid declaration.

package std

import "testing"

func TestConfigKitClient(t *testing.T) {
	check := vendoredKitClient(t, "config", "Config", 4)
	for name, field := range map[string]string{
		"type":    "export port: []str",
		"bounds":  "/// config: range 12 8\n    export port: int",
		"rule":    "/// config: optional\n    export port: int",
		"empty":   "/// config: oneof\n    export port: str",
		"private": "port: int",
	} {
		t.Run(name, func(t *testing.T) {
			src := "import config\n\nstruct Bad {\n    " + field + "\n}\n\ngen config.Settings(Bad)\n"
			check(t, src, "E0903")
		})
	}
}
