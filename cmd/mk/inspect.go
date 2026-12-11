// Why: source-level abstractions need evidence about their concrete cost.
// What: inspect and inspect-dispatch, also backing query instances.
// How: build into scratch space and report the driver's per-instance measurements.
package main

import (
	"encoding/json"
	"fmt"
	"io"

	"mk/internal/driver"
)

func init() {
	for _, name := range []string{"inspect", "inspect-dispatch"} {
		register(command{name, name + "  F [--root path] [--release] [--json]   inspect native instances and calls", func(args []string, out, stderr io.Writer) int {
			var cf compileFlags
			fs := newFlagSet(name, stderr, &cf)
			root := fs.String("root", "", "package directory or source file")
			release := fs.Bool("release", false, "use the optimized profile with LTO off")
			subject, _, err := parseArgs(fs, args, false)
			if err != nil {
				return usageErr(stderr, fs, err)
			}
			return inspectWithFlags(name, []string{subject}, cf, *root, *release, out, stderr)
		}})
	}
}

func inspectWithFlags(name string, args []string, cf compileFlags, root string, release bool, out, stderr io.Writer) int {
	if len(args) != 1 || args[0] == "" {
		fmt.Fprintln(stderr, "mk", name, "requires a function name")
		return 2
	}
	cfg, ok := cf.config(root, stderr)
	if !ok {
		return 2
	}
	if release {
		cfg.Profile = driver.ProfileRelease
	}
	report, res, err := driver.Inspect(cfg, args[0], name != "instances")
	if err != nil {
		fmt.Fprintln(stderr, err)
		return 2
	}
	if status := driver.ExitStatus(res.Report); status != 0 {
		_ = res.WriteReport(stderr, false)
		return status
	}
	if cf.json {
		if err := json.NewEncoder(out).Encode(report); err != nil {
			return 2
		}
	} else {
		fmt.Fprintf(out, "%s optimized=%t LTO=off, %d instances\n", report.Target, report.Optimized, len(report.Instances))
		for _, instance := range report.Instances {
			fmt.Fprintf(out, "%s %s %s\n", instance.Bin, instance.Name, instance.Symbol)
			fmt.Fprintf(out, "  MIR calls: %d direct, %d indirect\n", instance.StaticCalls, instance.DynamicCalls)
			if instance.Dispatch != "" {
				fmt.Fprintln(out, "  tail dispatch:", instance.Dispatch)
			}
			if instance.Note != "" {
				fmt.Fprintln(out, " ", instance.Note, instance.Shared)
			}
			for _, b := range instance.Bodies {
				fmt.Fprintf(out, "  %s: %d instructions, %d bytes, %d indirect calls, %d indirect jumps, %d x86 vector-register instructions\n", b.Symbol, b.Instructions, b.Bytes, b.Indirect, b.IndirectJumps, b.VectorRegisters)
				if name == "inspect" {
					fmt.Fprintln(out, "  sha256", b.Digest)
				}
			}
		}
	}
	if len(report.Instances) == 0 {
		return 1
	}
	return 0
}
