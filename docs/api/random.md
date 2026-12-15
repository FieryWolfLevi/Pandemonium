# Deterministic seeds (`Mod.random`)

`Mod.random` provides deterministic, seeded pseudo-random number generation based on SplitMix64 over
Lua's 64-bit integers. The same seed produces the exact same sequence across sessions and platforms.

## Quick start

```lua
Mod.random.seed("daily-2026-12-15")

local roll = Mod.random.int(1, 6)
local loot = Mod.random.stream("loot")
local drop = loot.weighted({ common = 7, rare = 2, epic = 1 })

Mod.random.save() -- persists root seed and stream positions in Mod.data
```

## Named streams

`Mod.random.stream(name)` derives an independent stream from the root seed. Drawing from one stream
never shifts another stream, so adding a draw in one subsystem does not alter unrelated RNG outcomes.
Module-level helpers (`Mod.random.next`, `Mod.random.float`, `Mod.random.int`, `Mod.random.range`,
`Mod.random.chance`, `Mod.random.pick`, `Mod.random.shuffle`, `Mod.random.weighted`) draw from the
`"main"` stream.

## API

| Call | Description |
|---|---|
| `Mod.random.seed(value?)` | Sets the root seed (integer, number, or non-empty string) and resets all streams. With no argument, draws a fresh seed. |
| `Mod.random.getSeed()` | Returns the normalized 64-bit integer root seed. |
| `Mod.random.seedInput()` | Returns the original input passed to `Mod.random.seed`, or `nil`. |
| `Mod.random.seedFromRun(salt?)` | Seeds from `Mod.run.id()` plus an optional salt string. |
| `Mod.random.stream(name)` | Returns a cached named stream (`next`, `float`, `int`, `range`, `chance`, `pick`, `shuffle`, `weighted`, `state`, `setState`, `reset`, `draws`). |
| `Mod.random.next()` / `Mod.random.float()` | Uniform float in `[0, 1)`. |
| `Mod.random.int(lo, hi?)` | Uniform inclusive integer in `[lo, hi]` (or `[1, lo]` when `hi` is omitted). |
| `Mod.random.range(lo, hi)` | Uniform float in `[lo, hi)`. |
| `Mod.random.chance(p)` | Returns `true` with probability `p`. |
| `Mod.random.pick(list)` | Returns a random element from a list, or `nil` if empty. |
| `Mod.random.shuffle(list)` | In-place Fisher-Yates shuffle; returns `list`. |
| `Mod.random.weighted(entries)` | Weighted draw from `{ {item, weight}, ... }` or `{ key = weight, ... }` (keys sorted for determinism). |
| `Mod.random.save(key?)` | Saves the root seed and every active stream's state to `Mod.data`. |
| `Mod.random.restore(key?)` | Restores saved seed and stream positions from `Mod.data`. |
| `Mod.random.info()` | Returns `{ seed, seeded, input, streams }`. |
