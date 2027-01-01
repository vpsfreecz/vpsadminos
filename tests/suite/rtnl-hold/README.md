# RTNL capture test

Run `./test-runner.sh test 'rtnl-hold#*'`. The hybrid and unified guests load the
watchdog test module against the stable kernel. Run the scripts only in
these guests. They create synthetic cgroups, move tasks and hold global RTNL.

The container case checks a real BusyBox container in each hierarchy.
The ownership case checks the four acquisition paths, failed attempts, a
blocked caller, migration during a hold, incomplete windows and reattachment.
It extends a running capture across one acquisition and verifies that the
live release and final report count the same hold once.
The load case uses one process per simulated container, two root depths
and two processes repeatedly reading `/proc/self/stat` on a four-CPU guest.
Each read exercises an unrelated kernel mutex. `read_cpu_ns` measures mean
CPU time per read including the Python loop and syscall overhead. Both
workers confirm a warmup read before request scheduling and run for
3.5 seconds from their own start. Both readers must do work and overlap
the request interval. During capture, each reader's full measurement must
fall inside the collector's window. Each simulated container sends the watchdog's
non-dump RTM_GETLINK request. Each request must yield one observed hold
in its own container during capture. The unpaced case sends 160 requests
per caller as fast as possible.

Each profile runs with tracing off and with a final-only report. The
60-caller profile, the 430 requests/s profile and the burst also sample
at 250 and 500 ms. Repeat each set in reverse order. A null
`interval_ms` means off and zero means final-only. The short benchmarks
read the datagrams after timing the callers. `max_lag_ns` measures
delay within a tick. Check `max_gap_ns` for the longest gap, including
the capture edges, so a pause over several ticks remains visible. The
service test measures actual receipt.
`cpu_us` is mean caller CPU time around send and receive, including timing
and sample collection. `p50_us` and `p99_us` are wall times for the request.
`collector_cpu_ms` covers the whole capture process including setup and
reporting. `setup_ms` is wall time until the collector announces attachment.
`elapsed_s` runs from the scheduled start through the last response.
A `rate` of zero selects the unpaced burst. The measurements include VM
scheduling noise and exclude most other host work. They do not predict
an individual production node's overhead.

The automatic capture example starts the installed oomd service with both
action gates disabled. Only the diagnostic pending threshold is shortened
to two seconds so the watchdog can trigger capture within the fixture's
nine-second safety limit. The first holder and the blocked watchdog both
entered the lock function before attachment. Their releases count as
missing starts, and the later holds make the result `observed`. In the
default 30-second window a second owner blocks three more cgroups,
twelve waiters and the next watchdog request under two busy readers.
Each of the three cgroups takes two turns holding RTNL. The fixture
confirms acquisition independently of BPF. The test joins the service
logs and checks that the offline report for the slow request identifies
all four holders, flags the single long hold and excludes the waiters.
Run the separate synthetic log cases with
`python3 tools/test_rtnl_attribution.py` from the repository root.

The diagnostic worker samples every 250 ms. Check that the first
holder remains unknown, the second is visible in the service log before
unlock and all alternating holders appear. The service test also fills
the collector inventory to 1,024 roots and repeats the 346-caller,
430 requests/s profile with those additional idle roots.

Two later requests each wait for the same pair of holders. The test
checks that oomd reports both candidates and extends the capture to
60 seconds. It suspends the collector until eight seconds past that
deadline. A further acquisition by a waiter
must leave the count at twelve. Check the structured result, continued
sampling and absence of action records in the service log.
