// mapentry, Rust, idiomatic standard library.
// Why: the entry API computes the token once per distinct key.
// What: mapentry, Rust, HashMap<u64, u64> using RandomState.
// How: grow from empty, use or_insert_with on each visit and sum the
// tokens in visit order with unsigned wraparound.

use std::collections::HashMap;

fn mix(mut z: u64) -> u64 {
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d049bb133111eb);
    z ^ (z >> 31)
}

fn round(keys: usize, passes: usize, seed: u64) -> u64 {
    let mut ids = HashMap::new();
    let mut sum = 0u64;
    let mut pos = 0u64;
    for _ in 0..passes {
        let mut st = seed;
        for _ in 0..keys {
            st = st.wrapping_add(0x9e3779b97f4a7c15);
            let k = mix(st);
            pos = pos.wrapping_add(1);
            let token = ids.entry(k).or_insert_with(|| mix(k ^ pos));
            sum = sum.wrapping_add(pos.wrapping_mul(*token));
        }
    }
    sum.wrapping_add(ids.len() as u64)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let keys = args[1].parse().unwrap();
    let passes = args[2].parse().unwrap();
    let rounds: u64 = args[3].parse().unwrap();
    let seed: u64 = args[4].parse().unwrap();
    let mut total = 0u64;
    for i in 0..rounds {
        total = total.wrapping_add(round(keys, passes, seed.wrapping_add(i)));
    }
    println!("{total}");
}
