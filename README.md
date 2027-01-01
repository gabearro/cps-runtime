# CPS Runtime

A high-performance async runtime for Nim built around continuation-passing style
(CPS) transformation. The `{.cps.}` macro splits procedures at `await`
points into explicit continuation steps, then runs those steps through a
trampoline without growing the native stack.

This repository is the foundation of the CPS ecosystem. It contains the
transform, futures, event loop, async I/O, concurrency primitives, and the
multi-threaded work-stealing runtime. Protocols such as TLS, HTTP, IRC, and
BitTorrent live in their own packages.

## Features

- Lock-free `CpsFuture[T]` and `CpsVoidFuture`
- Selector-based event loop using kqueue or epoll
- Async TCP, UDP, Unix sockets, files, DNS, subprocesses, and proxy tunnels
- Cancellation, races, timeouts, and future combinators
- Channels, broadcast/watch channels, task groups, signals, and async iterators
- Multi-threaded work-stealing scheduler and blocking thread pool
- Graceful shutdown and optional runtime tracing

## Requirements

- Nim 2.4.4 or newer
- macOS or Linux

## Install

```sh
nimble install https://github.com/gabearro/cps-runtime@3.0.0
```

### Upgrading from 2.x

Ordinary calls such as `fut.complete(payload)` still work. A final use can
transfer the value into the future. Use `move(payload)` to give up the
value explicitly. If a copyable argument is used again, Nim keeps it
available to the caller.

If you store a completion procedure in a variable or a callback table,
include `sink` in the procedure type. For example, a string publisher is
now declared as follows.

```nim
import cps

let publish: proc(fut: CpsFuture[string], val: sink string) {.nimcall.} =
  complete[string]
let message = newCpsFuture[string]()
publish(message, "ready")
doAssert message.read() == "ready"
```

See [value ownership](docs/development.md#value-ownership) for the affected
procedure types, move-only payloads and cross-thread restrictions. Use
matching 3.x releases of CPS TLS, QUIC and HTTP in the same dependency tree.

## Hello async

```nim
import cps

proc greet(name: string): CpsFuture[string] {.cps.} =
  await cpsSleep(100)
  return "Hello, " & name & "!"

echo runCps(greet("world"))
```

The important pieces are:

- `{.cps.}` marks a procedure for CPS transformation.
- `await` suspends the current continuation until its future finishes.
- `runCps` drives the event loop and returns the future's value.
- CPS procedures return `CpsFuture[T]` or `CpsVoidFuture`.

## Run work concurrently

```nim
import cps

proc fetch(id: int): CpsFuture[string] {.cps.} =
  await cpsSleep(50)
  return "result-" & $id

proc main(): CpsVoidFuture {.cps.} =
  let first = fetch(1)
  let second = fetch(2)
  await waitAll(first, second)
  echo first.read()
  echo second.read()

runCps(main())
```

Available combinators include `waitAll`, `allTasks`, `race`, `raceCancel`,
and `select`. Cancellation is propagated through futures and structured task
groups.

## Async I/O

```nim
import cps
import cps/io

proc echoOnce(): CpsVoidFuture {.cps.} =
  let listener = tcpListen("127.0.0.1", 9000)
  let client = await listener.accept()
  let data = await client.AsyncStream.read(4096)
  await client.AsyncStream.write("echo: " & data)
  client.AsyncStream.close()
  listener.close()

runCps(echoOnce())
```

The `AsyncStream` interface is shared by TCP, Unix sockets, proxy tunnels,
TLS, and the higher-level protocol packages. Buffered readers and writers can
wrap any stream implementation.

## Module map

| Import | Functionality |
| --- | --- |
| `cps` | Futures, CPS transform, event loop, and concurrency |
| `cps/io` | TCP, UDP, Unix sockets, files, DNS, subprocesses, proxying |
| `cps/concurrency` | Channels, task groups, synchronization, signals, iterators |
| `cps/mt` | Work-stealing scheduler and blocking thread pool |
| `cps/trace` | Runtime metrics and tracing hooks |

## Multi-threaded runtime

`cps/mt` supports regular ARC, ORC, and AtomicARC. Put one memory manager in
the consuming project's `nim.cfg`:

```cfg
--threads:on
--mm:arc
```

Use `--mm:orc` when application graphs need cycle collection, or
`--mm:atomicArc` when application-owned references are deliberately shared
outside the runtime's owner-affine APIs.

Core single-threaded programs do not need to import `cps/mt`.

Worker-local continuations and callbacks pinned by their owner share a
first-in, first-out queue. It grows for bursts and releases large buffers
when the worker becomes idle. Workers take turns among this queue, work
from other threads and CPU jobs. Socket callbacks can yield the rest of
a ready batch when timers or posted callbacks need service. See
[Scheduling under load](docs/development.md#scheduling-under-load).

On macOS, programs that open many short-lived sockets can check
`loop.socketReleaseLoad()` before scheduling more work. For a shared limit,
call `tryAcquireSocketCredit` on the owning I/O loop before opening a
socket. If it returns false, yield or cancel the operation. Balance each
successful acquisition with `releaseSocketCredit` after closing the socket
or failing to open it. This is cooperative admission. Existing callers
can still close without a credit, and synchronous closes remain available
for immediate port reuse.

### Idle TCP handoff

On POSIX, services with interchangeable workers can opt into
[idle TCP handoff](docs/idle-tcp.md). On Linux with native epoll, a worker
about to sleep can watch for peer input alongside its own I/O. Readiness
and available capacity drive sharing without a timer. A service can
transfer a connection at an explicit message boundary or lend execution
to a peer through an [exclusive lease](docs/idle-tcp.md#execution-leases).
A lease keeps the primary registration and descriptor on the owner.
The experimental [progress policy](docs/idle-tcp.md#preferring-the-owner)
gives the owner first choice on new input while it drains its batch.
The worker that starts a request keeps it through suspension and pending
writes. The periodic API remains available for compatibility. Sharing is
off by default and requires interchangeable handlers.

### Isolated reactor pools

`cps/reactorpool` keeps each runtime, selector, future, callback, and
application state on one owning reactor thread. Reactor-pool executables can
therefore use regular ARC or ORC:

```sh
nim c --threads:on --mm:arc server.nim
nim c --threads:on --mm:orc server.nim
```

`newMultiThreadRuntime` keeps resumed CPS and I/O graphs on their owner worker.
Stealable closure tasks use a move-only two-word envelope and return destruction
to the source worker. Blocking-pool completions use the same owner-return rule,
so regular ARC and ORC do not require atomic refcounts.

## Compiler switches

| Define | Effect |
| --- | --- |
| `-d:cpsTrace` | Enable event-loop metrics and task tracing |

## Current constraints

- CPS procedures must be declared at module scope.
- Use explicit `return` values instead of assigning to `result`.
- Await targets in generic CPS procedures should have explicit type annotations.
- Mutable state crossing task boundaries should use channels, references, or
  another explicit shared-state primitive.

## Related packages

| Package | What it adds |
| --- | --- |
| [cps-tls](https://github.com/gabearro/cps-tls) | TLS client/server streams and fingerprints |
| [cps-quic](https://github.com/gabearro/cps-quic) | QUIC transport |
| [cps-http](https://github.com/gabearro/cps-http) | HTTP clients and servers |
| [cps-irc](https://github.com/gabearro/cps-irc) | IRC, SASL, DCC, and XDCC |
| [cps-irc-bouncer](https://github.com/gabearro/cps-irc-bouncer) | Persistent IRC sessions |
| [cps-bittorrent](https://github.com/gabearro/cps-bittorrent) | BitTorrent client |
| [cps-tui](https://github.com/gabearro/cps-tui) | Declarative terminal UI |
| [cps-web-ui](https://github.com/gabearro/cps-web-ui) | WebAssembly frontend framework |
| [cps-native-gui](https://github.com/gabearro/cps-native-gui) | Native SwiftUI generator |
| [cps-wasm](https://github.com/gabearro/cps-wasm) | WebAssembly VM and WASI |

The complete pre-split tree is preserved on the
[`monorepo-archive`](https://github.com/gabearro/cps-runtime/tree/monorepo-archive)
branch.

## Development

Read the [runtime developer guide](docs/development.md) before changing public
APIs, ownership, protocol state, or execution behavior.

```sh
nimble install -d -y
nimble checkDocs
nimble docs
nimble test
```

`nimble docs` writes the generated API reference to
[`docs/api/theindex.html`](docs/api/theindex.html).

Tests are standalone Nim programs and use `assert` plus explicit
`PASS: ...` output. There is no external test framework.

## License

MIT
