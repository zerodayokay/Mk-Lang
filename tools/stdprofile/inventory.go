// Why: a count change is easier to interpret alongside the compiler's
// actual decisions about the workload.
// What: a compact index into mk inspect's complete inventory.
// How: accept the release inspection schema, count the direct MIR sites
// and preserve the distinction between a successful and a missed remark.

package main

import (
	"encoding/json"
	"fmt"
)

type inventory struct {
	Target         string         `json:"target"`
	CPU            string         `json:"cpu"`
	Instances      int            `json:"instances"`
	AllocatorSites int            `json:"direct_mir_allocator_sites"`
	Remarks        map[string]int `json:"remarks"`
}

func summarizeInspection(data []byte) (inventory, error) {
	var input struct {
		Version              int
		Target, CPU, Profile string
		Optimized, LTO       bool
		Instances            []struct {
			Symbol     string
			Allocators []string `json:"mir_allocators"`
			Remarks    []struct{ Pass, Kind, Name string }
		}
	}
	var info inventory
	if err := json.Unmarshal(data, &input); err != nil {
		return info, err
	}
	if input.Version != 1 || input.Profile != "release" || !input.Optimized || input.LTO ||
		input.Target == "" || input.CPU == "" || len(input.Instances) == 0 {
		return info, fmt.Errorf("expected a version 1 release inspection with LTO off, target, CPU and instances")
	}
	info.Target, info.CPU = input.Target, input.CPU
	info.Instances = len(input.Instances)
	info.Remarks = make(map[string]int)
	for _, instance := range input.Instances {
		if instance.Symbol == "" {
			return info, fmt.Errorf("inspection contains an unnamed instance")
		}
		info.AllocatorSites += len(instance.Allocators)
		for _, r := range instance.Remarks {
			if r.Pass == "" || r.Kind == "" || r.Name == "" {
				return info, fmt.Errorf("incomplete optimization record for %s", instance.Symbol)
			}
			info.Remarks[r.Pass+"/"+r.Kind+"/"+r.Name]++
		}
	}
	return info, nil
}
