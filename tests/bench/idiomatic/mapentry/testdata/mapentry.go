// mapentry, Go, idiomatic standard library.
// Why: use the built-in map for interning.
// What: mapentry, Go, uint64 keys and tokens. The runtime seeds each map.
// How: look up each key and write only on a miss. Start empty and sum
// the tokens in visit order with unsigned wraparound.
package main

import (
	"fmt"
	"os"
	"strconv"
)

func arg(i int) uint64 {
	x, err := strconv.ParseUint(os.Args[i], 10, 64)
	if err != nil {
		panic(err)
	}
	return x
}

func mix(z uint64) uint64 {
	z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9
	z = (z ^ (z >> 27)) * 0x94d049bb133111eb
	return z ^ (z >> 31)
}

func round(keys, passes int, seed uint64) uint64 {
	ids := make(map[uint64]uint64)
	var sum, pos uint64
	for range passes {
		st := seed
		for range keys {
			st += 0x9e3779b97f4a7c15
			k := mix(st)
			pos++
			token, found := ids[k]
			if !found {
				token = mix(k ^ pos)
				ids[k] = token
			}
			sum += pos * token
		}
	}
	return sum + uint64(len(ids))
}

func main() {
	keys, passes, rounds, seed := int(arg(1)), int(arg(2)), arg(3), arg(4)
	var total uint64
	for i := range rounds {
		total += round(keys, passes, seed+i)
	}
	fmt.Println(total)
}
