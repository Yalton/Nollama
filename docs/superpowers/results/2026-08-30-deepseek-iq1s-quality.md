# Does the 1-bit DeepSeek quant hold up?

DeepSeek-V4-Flash is served from `UD-IQ1_S` (82.5 GB). Published guidance puts
`UD-IQ3_XXS` (103 GB) at the "minimum threshold for decent local results", which
would place the served quant below the usable line and argue for a re-download.

The host has 125 GB of RAM, so IQ3_XXS is reachable. It is not free: generation
here is memory-bandwidth bound on expert weights streamed from RAM, so 25% more
bytes per token should cost roughly 20% of throughput, and the 103 GB download
clears only 25 GB of disk while IQ1_S still has to stay in place until the new
weights verify.

That trade is only worth making if the 1-bit weights actually fail at something.
This measures whether they do, rather than reasoning from the size table.

## Method

Eight tasks with objectively checkable answers -- no subjective grading. All at
`temperature: 0`, context 262144, `n_cpu_moe:36`. Generated code was executed
against edge cases rather than eyeballed.

## Results

| Test | Checks | Result |
| --- | --- | --- |
| Multi-step arithmetic | rate change, then percentage over the combined total | pass, 374 |
| Unit tracking | drain then refill, with a capacity figure that is a red herring | pass, 234 |
| Long-document aggregation | sum 5 values scattered through ~1900 words of filler | pass, 678 |
| Needle retrieval | exact token recalled from the midpoint of a 24482-token prompt | pass |
| Code generation | `merge_intervals`, executed against 6 edge cases | 6/6 correct |
| Format compliance | exactly 3 lines, 4 words each, correct content | pass |
| Logic puzzle | unique solution requiring case elimination | pass, Cara |
| Unsatisfiable puzzle | contradictory constraints, must be detected | pass, IMPOSSIBLE |

The reasoning traces are the more informative part. On the unit-tracking task
the model noticed that "a tank holds 240 liters" is ambiguous between capacity
and starting volume, worked both readings, and chose the sensible one. On the
unsatisfiable puzzle it derived the forced ordering, observed that it violates
the remaining constraint, and reported the contradiction instead of inventing a
name -- the failure mode a degraded model is most prone to.

The one genuine defect is in the generated code, which mutates its argument:
`intervals.sort()` sorts the caller's list in place, and the first element of
the result aliases the input, so merging writes through to it. The merge logic
itself is correct on touching intervals, unsorted input, full nesting, and the
empty list. This is an ordinary code-review finding, not an artifact of
quantization.

## Two corrections to the record

The first version of the logic test was unsatisfiable by mistake: "Dev after Ana
but before Ben" plus "Ben before Cara" forces Ana into first place, which the
third clause forbade. The model spent its whole token budget on it and returned
nothing, which was initially read as a model failure. It was a broken test. Given
the same constraints with enough budget and an explicit option to declare the
puzzle impossible, the model diagnosed it correctly.

An earlier claim that IQ3_XXS would be "similar or slightly better" on speed was
also wrong, in the wrong direction. More bits per weight means more bytes read
per token for a memory-bound MoE; the upgrade should be expected to cost
throughput, not gain it.

## Conclusion

No measurable degradation across eight tasks, including two that target where
1-bit quantization is supposed to hurt most: long-horizon multi-step reasoning
and refusing to confabulate under contradictory input.

Stay on IQ1_S. The download costs about 20% of generation throughput and most of
the free disk to fix a problem that has not appeared. Revisit if a real workload
produces errors that look like quantization damage -- reasoning that degrades
over long horizons rather than arithmetic that comes out wrong.
