version = "2.1.5"
author = "Gabriel Arrouye"
description = "Continuation-passing-style async runtime, event loop, I/O, concurrency, and multi-threaded scheduler for Nim."
license = "MIT"
srcDir = "src"
skipDirs = @["tests", "examples", "benchmarks", ".github", "scripts"]

requires "nim >= 2.0.0"


task checkDocs, "Verify developer documentation coverage":
  exec "python3 scripts/check_dev_docs.py"

task docs, "Generate the HTML API reference":
  exec "python3 scripts/build_docs.py"

task test, "Run the project test suite":
  exec "nim check src/cps.nim"
  exec "nim c -r tests/core/test_cps_core.nim"
  exec "nim c -r tests/core/test_cps_macro.nim"
  exec "nim c -r tests/core/test_cps_frame_delivery.nim"
  exec "nim c -r tests/core/test_cps_resume_registration.nim"
  exec "nim c -r tests/core/test_cps_syntax_comprehensive.nim"
  exec "nim c -r tests/core/test_try_except.nim"
  exec "nim c -r tests/core/test_try_finally.nim"
  exec "nim c -r tests/core/test_event_loop.nim"
  exec "nim c -r tests/core/test_io_batch.nim"
  exec "nim c -r tests/core/test_event_loop_timers.nim"
  exec "nim c -r tests/core/test_race.nim"
  exec "nim c -r tests/concurrency/test_broadcast_delivery.nim"
  exec "nim c -r tests/concurrency/test_broadcast_fanout.nim"
  exec "nim c -r tests/concurrency/test_waiter_drains.nim"
  exec "nim c -r tests/concurrency/test_channels.nim"
  exec "nim c -r tests/concurrency/test_sync.nim"
  exec "nim c -r tests/io/test_io_buffered.nim"
  exec "nim c -r tests/io/test_io_pending.nim"
  exec "nim c -r tests/io/test_io_timeouts.nim"
  when defined(linux) or defined(macosx):
    exec "nim c -r tests/io/test_io_tcp.nim"
    exec "nim c -r tests/io/test_io_udp.nim"
  when defined(linux):
    exec "nim c -r tests/io/test_io_syscalls.nim"
  exec "nim c -r tests/io/test_nat.nim"
  exec "nim c -r tests/io/test_nat_protocols.nim"
  exec "nim c -r tests/io/test_nat_lifecycle.nim"
  exec "nim c -r tests/io/test_nat_http.nim"
  exec "nim c -r tests/io/test_dns_ownership.nim"
  exec "nim c -r tests/io/test_dns_scoped.nim"
  when defined(macosx):
    exec "nim c -r -d:cpsDnsSystemFallback tests/io/test_dns_macos.nim"
    exec "nim c -r --threads:on --mm:atomicArc tests/io/test_socket_release.nim"
  when defined(macosx) or (defined(bsd) and not defined(openbsd)):
    exec "nim c -r tests/io/test_socket_nosigpipe.nim"
  when defined(posix):
    exec "nim c -r tests/io/test_unix_sockets.nim"
    exec "nim c -r tests/io/test_proxy_cancellation.nim"
    exec "nim c -r tests/io/test_proxy.nim"
    exec "nim c -r tests/io/test_proxy_integration.nim"

task testReactorMms, "Test isolated reactors under ARC, ORC, and AtomicARC":
  for mm in ["arc", "orc", "atomicArc"]:
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_event_loop.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_io_batch.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_event_loop_timers.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_reactor_pool.nim"

task testMtMms, "Test the work-stealing runtime under ARC, ORC, and AtomicARC":
  for mm in ["arc", "orc", "atomicArc"]:
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_basic.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_blocking.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_concurrent.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_continuation_dispatch.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_cancel_completed_await_lifetime.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_cancel_queued_resume.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_cancel_permits.nim"
    when defined(posix):
      exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_io.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_io_shards.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_lazy_blocking_pool.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_local_callback_burst_lifetime.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_local_fast_pinned.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_runtime_binding.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_peer_wake.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mpsc_publication.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_owner_fifo.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_owner_capture.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_owner_turnover.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_queue_wrap.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_empty_owner.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_last_drain.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_poll_posts.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_pinned_overflow_deferred.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_scheduler_fairness.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_turns.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_cpu_owner.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_scheduler_progress.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_nested_budget.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_nested_renew.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_queued_waiters.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_sync_wakes.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_shutdown_lifetime.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_yield_affinity.nim"

task testMms, "Run the supported memory-manager matrix":
  const managers = ["arc", "orc", "atomicArc"]
  let selected = getEnv("CPS_TEST_MM")
  if selected.len > 0 and selected notin managers:
    quit "CPS_TEST_MM must be arc, orc or atomicArc", 1
  for mm in managers:
    if selected.len > 0 and selected != mm: continue
    exec "nim check --threads:on --mm:" & mm & " src/cps.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_cps_core.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_cps_macro.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_cps_frame_delivery.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_cps_resume_registration.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_cps_syntax_comprehensive.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_try_except.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_try_finally.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_event_loop.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_io_batch.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_event_loop_timers.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/core/test_race.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/concurrency/test_broadcast_delivery.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/concurrency/test_broadcast_fanout.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/concurrency/test_waiter_drains.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/concurrency/test_channels.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/concurrency/test_sync.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_io_buffered.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_io_pending.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_io_timeouts.nim"
    when defined(linux) or defined(macosx):
      exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_io_tcp.nim"
      exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_io_udp.nim"
    when defined(linux):
      exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_io_syscalls.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_nat.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_nat_protocols.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_nat_lifecycle.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_nat_http.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_dns_ownership.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_dns_scoped.nim"
    when defined(macosx):
      exec "nim c -r --threads:on --mm:" & mm & " -d:cpsDnsSystemFallback tests/io/test_dns_macos.nim"
    when defined(macosx) or (defined(bsd) and not defined(openbsd)):
      exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_socket_nosigpipe.nim"
    when defined(posix):
      exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_unix_sockets.nim"
      exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_proxy_cancellation.nim"
      exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_proxy.nim"
      exec "nim c -r --threads:on --mm:" & mm & " tests/io/test_proxy_integration.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_reactor_pool.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_basic.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_blocking.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_concurrent.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_continuation_dispatch.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_cancel_completed_await_lifetime.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_cancel_queued_resume.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_cancel_permits.nim"
    when defined(posix):
      exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_io.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_io_shards.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_lazy_blocking_pool.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_local_callback_burst_lifetime.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_local_fast_pinned.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_runtime_binding.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_peer_wake.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mpsc_publication.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_owner_fifo.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_owner_capture.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_owner_turnover.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_queue_wrap.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_empty_owner.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_last_drain.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_poll_posts.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_pinned_overflow_deferred.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_scheduler_fairness.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_turns.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_cpu_owner.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_scheduler_progress.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_nested_budget.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_nested_renew.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_queued_waiters.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_sync_wakes.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_shutdown_lifetime.nim"
    exec "nim c -r --threads:on --mm:" & mm & " tests/mt/test_mt_yield_affinity.nim"
  # This deliberately races ordinary ref-counted futures from arbitrary raw
  # OS threads, which is specifically the AtomicARC contract.
  if selected.len == 0 or selected == "atomicArc":
    exec "nim c -r --threads:on --mm:atomicArc -d:cpsRuntimeStats tests/core/test_lockfree.nim"
