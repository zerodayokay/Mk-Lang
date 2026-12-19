# topk

`topk <levels> <k> <rounds> <seed>` selects the busiest prices. The task starts with a flat table of rows of three `u64` fields, matching the width of the orderbook's depth rows. It includes restoring the input, ranking and checking the result. The application also walks a B-tree and filters candidates as it goes. The existing `app/orderbook` row runs with `--quiet`, which omits this price report.

Each input is in ascending price order, with ticks from 0 to `levels - 1` and a zero order count. In turn, the program prepares five tables with the following volume at index `i`.

1. The high 16 bits of the next splitmix64 word, plus one.
2. A sawtooth of `i % 7 + 1`.
3. Decreasing volume, `levels - i`.
4. Increasing volume, `i + 1`.
5. Equal volume, one at every price.

For each table, every round restores the input by copying it to the same work buffer. Rank the rows in place by volume descending, breaking ties by lower price, and sort the first `k` in that order. Both programs check that each adjacent pair in the prefix is strictly ordered. Leave the tail in any order. Mk uses `Slice.TopK`. Rust uses `select_nth_unstable_by` at index `k` when there is a tail, then `sort_unstable_by` on the prefix.

The checksum adds `(price + (volume << 32) + orders) * (i + 1)` at each selected position in every round, modulo 2⁶⁴. A full stable sort of each input by descending volume gives the reference prefix because the original prices are ascending. Multiply the sum over those five prefixes by the round count to reproduce the expected checksum.

| Row | Levels | Selected | Purpose |
|---|---:|---:|---|
| `topk-tiny` | 6 | 3 | A full candidate buffer for a three-price report |
| `topk-book` | 257 | 3 | A small price range with repeated volumes |
| `topk-deep` | 65,537 | 3 | A narrow prefix of a deep table |
| `topk-wide` | 65,537 | 65,536 | The cost of requesting nearly the whole order |

Run the checksum checks from the repository root with `go run ./tools/bench verify topk-tiny topk-book topk-deep topk-wide`. The quick variants use the same levels, prefix sizes and seed as their publish inputs, with two rounds each.
