// Why: the recorder envelope and std.hash differential tests use BLAKE3.
// What: a 32-byte checksum of a byte slice.
// How: fold the left subtrees of completed chunks before the root compression.

// Package blake3 implements unkeyed BLAKE3.
package blake3

import (
	"encoding/binary"
	"math/bits"
)

// ---- BLAKE3 (the specification's reference_impl.rs, hash mode, 32 bytes) ----

var b3IV = [8]uint32{0x6A09E667, 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C, 0x1F83D9AB, 0x5BE0CD19}

var b3Perm = [16]int{2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8}

const (
	b3ChunkStart = 1
	b3ChunkEnd   = 2
	b3Parent     = 4
	b3Root       = 8
)

func b3G(s *[16]uint32, a, b, c, d int, x, y uint32) {
	s[a] = s[a] + s[b] + x
	s[d] = bits.RotateLeft32(s[d]^s[a], -16)
	s[c] = s[c] + s[d]
	s[b] = bits.RotateLeft32(s[b]^s[c], -12)
	s[a] = s[a] + s[b] + y
	s[d] = bits.RotateLeft32(s[d]^s[a], -8)
	s[c] = s[c] + s[d]
	s[b] = bits.RotateLeft32(s[b]^s[c], -7)
}

func b3Compress(cv [8]uint32, m [16]uint32, counter uint64, blen uint32, flags uint32) [16]uint32 {
	s := [16]uint32{cv[0], cv[1], cv[2], cv[3], cv[4], cv[5], cv[6], cv[7],
		b3IV[0], b3IV[1], b3IV[2], b3IV[3], uint32(counter), uint32(counter >> 32), blen, flags}
	for r := 0; r < 7; r++ {
		b3G(&s, 0, 4, 8, 12, m[0], m[1])
		b3G(&s, 1, 5, 9, 13, m[2], m[3])
		b3G(&s, 2, 6, 10, 14, m[4], m[5])
		b3G(&s, 3, 7, 11, 15, m[6], m[7])
		b3G(&s, 0, 5, 10, 15, m[8], m[9])
		b3G(&s, 1, 6, 11, 12, m[10], m[11])
		b3G(&s, 2, 7, 8, 13, m[12], m[13])
		b3G(&s, 3, 4, 9, 14, m[14], m[15])
		if r < 6 {
			var p [16]uint32
			for i := range p {
				p[i] = m[b3Perm[i]]
			}
			m = p
		}
	}
	for i := 0; i < 8; i++ {
		s[i] ^= s[i+8]
		s[i+8] ^= cv[i]
	}
	return s
}

func b3Words(block []byte) [16]uint32 {
	var buf [64]byte
	copy(buf[:], block)
	var m [16]uint32
	for i := range m {
		m[i] = binary.LittleEndian.Uint32(buf[4*i:])
	}
	return m
}

func b3First8(s [16]uint32) (cv [8]uint32) {
	copy(cv[:], s[:8])
	return
}

// Sum is BLAKE3(b), 32 bytes, written as the reference's incremental
// hasher fed in one piece (chunk state, CV stack merged by the chunk count).
func Sum(b []byte) [32]byte {
	var stack [][8]uint32
	cv := b3IV
	var chunk uint64
	var block []byte
	blocks := 0
	feed := func(p []byte) {
		for len(p) > 0 {
			if len(block) == 64 {
				flags := uint32(0)
				if blocks == 0 {
					flags |= b3ChunkStart
				}
				cv = b3First8(b3Compress(cv, b3Words(block), chunk, 64, flags))
				blocks++
				block = block[:0]
			}
			if blocks*64+len(block) == 1024 {
				panic("unreachable")
			}
			take := min(64-len(block), len(p))
			block = append(block, p[:take]...)
			p = p[take:]
		}
	}
	chunkFlags := func() uint32 {
		f := uint32(b3ChunkEnd)
		if blocks == 0 {
			f |= b3ChunkStart
		}
		return f
	}
	for len(b) > 0 {
		if blocks*64+len(block) == 1024 {
			out := b3First8(b3Compress(cv, b3Words(block), chunk, uint32(len(block)), chunkFlags()))
			total := chunk + 1
			for total&1 == 0 {
				left := stack[len(stack)-1]
				stack = stack[:len(stack)-1]
				var m [16]uint32
				copy(m[:8], left[:])
				copy(m[8:], out[:])
				out = b3First8(b3Compress(b3IV, m, 0, 64, b3Parent))
				total >>= 1
			}
			stack = append(stack, out)
			chunk++
			cv = b3IV
			block = block[:0]
			blocks = 0
		}
		take := min(1024-(blocks*64+len(block)), len(b))
		feed(b[:take])
		b = b[take:]
	}
	// The output node: the chunk's last block, then parents down the stack.
	ocv, om, ocount, olen, oflags := cv, b3Words(block), chunk, uint32(len(block)), chunkFlags()
	for k := len(stack) - 1; k >= 0; k-- {
		child := b3First8(b3Compress(ocv, om, ocount, olen, oflags))
		var m [16]uint32
		copy(m[:8], stack[k][:])
		copy(m[8:], child[:])
		ocv, om, ocount, olen, oflags = b3IV, m, 0, 64, b3Parent
	}
	s := b3Compress(ocv, om, 0, olen, oflags|b3Root)
	var out [32]byte
	for i := 0; i < 8; i++ {
		binary.LittleEndian.PutUint32(out[4*i:], s[i])
	}
	return out
}
