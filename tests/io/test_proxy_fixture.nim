## Shared loopback relay for the proxy tests.
import cps/[runtime, eventloop, transform]
import cps/io/[buffered, streams, tcp, timeouts]
from std/posix import shutdown, SHUT_WR

const FixtureTimeoutMs* = 5_000

proc relayOneDir(src, dst: TcpStream): CpsVoidFuture {.cps.} =
  try:
    while true:
      let data = await src.AsyncStream.read(4096)
      if data.len == 0: break
      await dst.AsyncStream.write(data)
  finally:
    # Propagate EOF through a chain without interrupting the reverse direction.
    discard shutdown(dst.fd, SHUT_WR)

proc relayBidi*(client, target: TcpStream, reader: BufferedReader): CpsVoidFuture {.cps.} =
  try:
    let leftover = reader.drainBuffer()
    if leftover.len > 0:
      await target.AsyncStream.write(leftover)
    let forward = relayOneDir(client, target)
    let reverse = relayOneDir(target, client)
    await waitAll(forward, reverse)
    forward.read()
    reverse.read()
  finally:
    client.AsyncStream.close()
    target.AsyncStream.close()

proc finishProxyFixture*[T](client: CpsFuture[T], target: CpsFuture[string],
                            relays: varargs[CpsVoidFuture]) =
  ## Check all participants before the next test can reuse the event loop.
  discard runCps(withTimeout(client, FixtureTimeoutMs))
  discard runCps(withTimeout(target, FixtureTimeoutMs))
  for relay in relays:
    runCps(withTimeout(relay, FixtureTimeoutMs))
