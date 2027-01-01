## Ownership of scratch storage used for native file, pipe and socket reads.

proc takeReadBuffer*(storage: sink string, count: int): string {.inline.} =
  ## Transfer the allocation when at least half of it holds useful bytes.
  ## EOF and short reads must not retain an oversized scratch buffer.
  assert count >= 0 and count <= storage.len
  if count == 0: return default(string)
  let reserved = when declared(capacity): storage.capacity else: storage.len
  if count < reserved - count:
    return storage.substr(0, count - 1)
  storage.setLen(count)
  result = move(storage)
