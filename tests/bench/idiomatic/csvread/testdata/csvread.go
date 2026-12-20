// csvread, Go, idiomatic standard library.
// Why: encoding/csv can consume an io.Reader returning short reads.
// What: check every byte of three decoded fields with uint64 weights.
// How: configure ReuseRecord and three fields. Use a fresh csv.Reader
// per pass, with its own buffering, over the same in-memory input.
package main

import (
	"encoding/csv"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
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

func input(n int, seed uint64) string {
	long := strings.Repeat("0123456789abcdef", 512)
	var buf strings.Builder
	for range n {
		seed += 0x9e3779b97f4a7c15
		k := mix(seed) & 63
		switch {
		case k == 0:
			buf.WriteString("invoice,\"")
			buf.WriteString(long)
			buf.WriteString("\",net\r\n")
		case k < 16:
			buf.WriteString("refund,\"a\"\"b\n松\",card\r\n")
		case k < 32:
			buf.WriteString("fee,,cash\r\n")
		default:
			buf.WriteString("sale,\"Bristol, UK\",wire\r\n")
		}
	}
	return buf.String()
}

type fragments struct {
	data string
	step int
}

func (src *fragments) Read(dst []byte) (int, error) {
	if len(src.data) == 0 {
		return 0, io.EOF
	}
	n := copy(dst, src.data[:min(len(src.data), src.step)])
	src.data = src.data[n:]
	return n, nil
}

func read(data string, step, expected int) uint64 {
	rows := csv.NewReader(&fragments{data, step})
	rows.ReuseRecord = true
	rows.FieldsPerRecord = 3
	var pos, sum uint64
	count := 0
	for {
		row, err := rows.Read()
		if err == io.EOF {
			break
		}
		if err != nil {
			panic(err)
		}
		for _, field := range row {
			value := uint64(1)
			for i := 0; i < len(field); i++ {
				value += uint64(i+1) * (uint64(field[i]) + 1)
			}
			pos++
			sum += pos * value
		}
		count++
	}
	if count != expected {
		panic("record count")
	}
	return sum
}

func main() {
	n, step, rounds, seed := int(arg(1)), int(arg(2)), arg(3), arg(4)
	data := input(n, seed)
	var total uint64
	for range rounds {
		total += read(data, step, n)
	}
	fmt.Println(total)
}
