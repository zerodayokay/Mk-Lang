// topk, Rust, idiomatic std. See README.md for the distributions.
// Why: a price report needs a sorted prefix of a table with ties.
// What: topk <levels> <k> <rounds> <seed> prints a positional checksum.
// How: copy each table, select by rank, sort the prefix and fold its rows.
// Both the input generator and the checksum use wrapping u64 arithmetic.

use std::cmp::Ordering;

#[derive(Clone, Copy, Default)]
struct Level {
    price: u64,
    qty: u64,
    orders: u64,
}

fn busier(x: &Level, y: &Level) -> Ordering {
    y.qty.cmp(&x.qty).then_with(|| x.price.cmp(&y.price))
}

fn next(state: &mut u64) -> u64 {
    *state = state.wrapping_add(0x9e3779b97f4a7c15);
    let mut z = *state;
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58476d1ce4e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d049bb133111eb);
    z ^ (z >> 31)
}

fn main() {
    let args: Vec<_> = std::env::args().collect();
    let n: usize = args[1].parse().unwrap();
    let k: usize = args[2].parse().unwrap();
    let rounds: usize = args[3].parse().unwrap();
    let mut seed: u64 = args[4].parse().unwrap();
    assert!(k > 0 && k <= n);
    let mut source = vec![Level::default(); n];
    let mut work = vec![Level::default(); n];
    let mut total = 0u64;
    for pattern in 0..5 {
        for (i, row) in source.iter_mut().enumerate() {
            let qty = match pattern {
                0 => (next(&mut seed) >> 48) + 1,
                1 => (i % 7 + 1) as u64,
                2 => (n - i) as u64,
                3 => (i + 1) as u64,
                _ => 1,
            };
            *row = Level {
                price: i as u64,
                qty,
                orders: 0,
            };
        }
        for _ in 0..rounds {
            work.copy_from_slice(&source);
            if k < n {
                work.select_nth_unstable_by(k, busier);
            }
            work[..k].sort_unstable_by(busier);
            for i in 0..k {
                assert!(i == 0 || busier(&work[i - 1], &work[i]) == Ordering::Less);
                let row = work[i];
                let value = row
                    .price
                    .wrapping_add(row.qty << 32)
                    .wrapping_add(row.orders);
                total = total.wrapping_add(value.wrapping_mul((i + 1) as u64));
            }
        }
    }
    println!("{total}");
}
