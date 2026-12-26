## Work limits shared by the scheduler, reactor and TCP listener.
import std/monotimes

# Worker callbacks are cooperative. Limit both the number of short
# callbacks and the time occupied by expensive ones. Sample the clock
# periodically so small ready batches need no extra clock reads.
const
  MaxWorkerCallbacks = 64
  SampleEvery* = 2
  ReactorSliceNs* = 150_000'i64

proc endBatch*(done: int, started: var int64): bool {.inline.} =
  ## Start a callback budget at zero completions and test its count and elapsed time thereafter.
  if done >= MaxWorkerCallbacks: return true
  if done mod SampleEvery != 0: return false
  let now = getMonoTime().ticks
  if done == 0:
    started = now
  else:
    result = now - started >= ReactorSliceNs
