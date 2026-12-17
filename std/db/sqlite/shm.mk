// Why: SQLite's WAL mode requires version-2 sqlite3_io_methods shared-memory
// callbacks (xShmMap, xShmLock, xShmBarrier, xShmUnmap) to coordinate
// concurrent readers and a single writer over the WAL index without touching
// OS mmap files directly, so WAL runs both concurrently on native threads and
// deterministically across std.sim power-loss restarts.
//
// What: FreeShmRegions, FShmMap, FShmLock, FShmBarrier, FShmUnmap, and the
// SQLITE_SHM_* flag constants.
//
// How: each Inode (keyed by (WorldKey(io), cleaned path)) owns an array of
// heap-allocated zeroed WAL-index regions and 8 lock counters protected by
// InodeLockWord(n). Readers acquire shared locks concurrently, writers acquire
// exclusive locks, FShmBarrier issues raw.Fence(), and the last connection to
// unmap or drop the Inode frees all WAL-index memory. Because each Sim run and
// Sim.Restart carries a distinct WorldKey, rebooted worlds start with empty
// WAL shared memory and force SQLite's full WAL recovery path from disk.
// The WAL index is process memory, never a file, so a connection whose
// database file is read-only (SQLITE_OPEN_READONLY, or a file the OS will
// not let it write) maps it writable, as SQLite's unix VFS opens -shm
// read-write for read-only connections: its readers set read marks like any
// other instead of falling back to SQLite's read-only-shm path.

import std.raw
import std.rt

// WAL shared-memory lock flags, limits, and error codes (sqlite3.h SQLITE_SHM_*).
const ShmUnlock: i32 = 1
const ShmLock: i32 = 2
const ShmShared: i32 = 4
const ShmExclusive: i32 = 8
const ShmNLock: int = 8
const ShmAlign: int = 16
const MaxShmPages: i32 = 0x7FFF_FFFF

// FreeShmRegions releases all allocated WAL-index regions on inode n.
// The caller holds InodeLockWord(n) or owns the last reference to n.
FreeShmRegions(n: *Inode) {
    unsafe "n is a live Inode whose shm_regions holds shm_count heap buffers of shm_size bytes" {
        cnt := int((*n).shm_count)
        sz := (*n).shm_size
        regs := (*n).shm_regions
        if !raw.IsNull(regs) {
            for i in 0..cnt {
                p := raw.Read(raw.Offset(regs, i))
                if !raw.IsNull(p) {
                    rt.HeapFree(p, sz, ShmAlign)
                }
            }
            rt.HeapFree(raw.PtrCast[*u8, u8](regs), cnt * SizeOf[*u8](), PtrAlign)
        }
        (*n).shm_regions = raw.Null[*u8]()
        (*n).shm_count = 0
        (*n).shm_size = 0
        for k in 0..ShmNLock {
            (*n).shm_locks[k] = 0
        }
    }
}

// FShmMap is xShmMap: maps or extends zeroed WAL-index region pg of pgsz bytes
// on the Inode, shared across all connections of the same world.
FShmMap(f: *File, pg: i32, pgsz: i32, is_write: i32, out: **u8): i32 {
    unsafe "f is open and out is sqlite's" {
        raw.Write(out, raw.Null[u8]())
        if pg < 0 || pg >= MaxShmPages || pgsz <= 0 {
            return IoErrShmMap
        }
        n := (*f).inode
        rt.Lock(InodeLockWord(n))
        if !(*f).shm_open {
            (*f).shm_open = true
            (*n).shm_refs += 1
        }
        if (*n).shm_count > 0 && (*n).shm_size != int(pgsz) {
            rt.Unlock(InodeLockWord(n))
            return IoErrShmMap
        }
        if pg >= (*n).shm_count {
            if is_write == 0 {
                rt.Unlock(InodeLockWord(n))
                return Ok
            }
            want := int(pg) + 1
            old_cnt := int((*n).shm_count)
            arr_raw := rt.HeapAlloc(want * SizeOf[*u8](), PtrAlign)
            if raw.IsNull(arr_raw) {
                rt.Unlock(InodeLockWord(n))
                return NoMem
            }
            arr := raw.PtrCast[u8, *u8](arr_raw)
            if old_cnt > 0 {
                raw.Copy(arr, (*n).shm_regions, old_cnt)
            }
            for k in old_cnt..want {
                raw.Write(raw.Offset(arr, k), raw.Null[u8]())
            }
            var alloc_ok := true
            for k in old_cnt..want {
                blk := rt.HeapAlloc(int(pgsz), ShmAlign)
                if raw.IsNull(blk) {
                    alloc_ok = false
                    break
                }
                raw.Fill(blk, 0, int(pgsz))
                raw.Write(raw.Offset(arr, k), blk)
            }
            if !alloc_ok {
                for k in old_cnt..want {
                    blk := raw.Read(raw.Offset(arr, k))
                    if !raw.IsNull(blk) {
                        rt.HeapFree(blk, int(pgsz), ShmAlign)
                    }
                }
                rt.HeapFree(arr_raw, want * SizeOf[*u8](), PtrAlign)
                rt.Unlock(InodeLockWord(n))
                return NoMem
            }
            if !raw.IsNull((*n).shm_regions) {
                rt.HeapFree(
                    raw.PtrCast[*u8, u8]((*n).shm_regions),
                    old_cnt * SizeOf[*u8](),
                    PtrAlign,
                )
            }
            (*n).shm_regions = arr
            (*n).shm_count = Trunc[i32](want)
            (*n).shm_size = int(pgsz)
        }
        raw.Write(out, raw.Read(raw.Offset((*n).shm_regions, int(pg))))
        rt.Unlock(InodeLockWord(n))
    }
    return Ok
}

// FShmLock is xShmLock: implements SQLite's 8-slot WAL shared/exclusive locks
// per Inode, allowing N concurrent WAL readers alongside 1 WAL writer.
FShmLock(f: *File, offset: i32, n: i32, flags: i32): i32 {
    if offset < 0 || n < 1 || int(offset) + int(n) > ShmNLock {
        return IoErrShmLock
    }
    unsafe "f is open" {
        node := (*f).inode
        rt.Lock(InodeLockWord(node))
        if !(*f).shm_open {
            rt.Unlock(InodeLockWord(node))
            return IoErrShmOpen
        }
        first := int(offset)
        end := int(offset) + int(n)
        if (flags & ShmUnlock) != 0 {
            if (flags & ShmShared) != 0 {
                for i in first..end {
                    bit := Trunc[u16](1 << i)
                    if ((*f).shm_shared & bit) != 0 {
                        (*f).shm_shared = (*f).shm_shared & ~bit
                        if (*node).shm_locks[i] > 0 {
                            (*node).shm_locks[i] -= 1
                        }
                    }
                }
            } else if (flags & ShmExclusive) != 0 {
                for i in first..end {
                    bit := Trunc[u16](1 << i)
                    if ((*f).shm_excl & bit) != 0 {
                        (*f).shm_excl = (*f).shm_excl & ~bit
                        if (*node).shm_locks[i] < 0 {
                            (*node).shm_locks[i] = 0
                        }
                    }
                }
            }
            rt.Unlock(InodeLockWord(node))
            return Ok
        }
        if (flags & ShmShared) != 0 {
            for i in first..end {
                bit := Trunc[u16](1 << i)
                if ((*f).shm_shared & bit) == 0 && (*node).shm_locks[i] < 0 {
                    rt.Unlock(InodeLockWord(node))
                    return BusyCode
                }
            }
            for i in first..end {
                bit := Trunc[u16](1 << i)
                if ((*f).shm_shared & bit) == 0 {
                    (*node).shm_locks[i] += 1
                    (*f).shm_shared = (*f).shm_shared | bit
                }
            }
            rt.Unlock(InodeLockWord(node))
            return Ok
        }
        if (flags & ShmExclusive) != 0 {
            for i in first..end {
                if (*node).shm_locks[i] != 0 {
                    rt.Unlock(InodeLockWord(node))
                    return BusyCode
                }
            }
            for i in first..end {
                bit := Trunc[u16](1 << i)
                (*node).shm_locks[i] = -1
                (*f).shm_excl = (*f).shm_excl | bit
            }
            rt.Unlock(InodeLockWord(node))
            return Ok
        }
        rt.Unlock(InodeLockWord(node))
    }
    return IoErrShmLock
}

// FShmBarrier is xShmBarrier: full memory barrier ordering WAL-index writes.
FShmBarrier(f: *File) {
    raw.Fence()
}

// FShmUnmap is xShmUnmap: releases any SHM locks held by f and frees the
// Inode's WAL-index memory once the last connection unmaps it.
FShmUnmap(f: *File, delete_flag: i32): i32 {
    unsafe "f is open" {
        if !(*f).shm_open {
            return Ok
        }
        node := (*f).inode
        rt.Lock(InodeLockWord(node))
        for i in 0..ShmNLock {
            bit := Trunc[u16](1 << i)
            if ((*f).shm_shared & bit) != 0 {
                (*f).shm_shared = (*f).shm_shared & ~bit
                if (*node).shm_locks[i] > 0 {
                    (*node).shm_locks[i] -= 1
                }
            }
            if ((*f).shm_excl & bit) != 0 {
                (*f).shm_excl = (*f).shm_excl & ~bit
                if (*node).shm_locks[i] < 0 {
                    (*node).shm_locks[i] = 0
                }
            }
        }
        (*f).shm_open = false
        (*node).shm_refs -= 1
        if (*node).shm_refs <= 0 {
            (*node).shm_refs = 0
            FreeShmRegions(node)
        }
        rt.Unlock(InodeLockWord(node))
    }
    return Ok
}
