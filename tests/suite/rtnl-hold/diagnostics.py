"""Exercise the installed services and a 30-second window in a disposable guest."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

from ownership import FORK, join, leaf, release, task, wait_slot

sys.path.insert(0, '/etc/rtnl-analysis')
from rtnl_attribution import SECOND, reports

LOG = Path('/var/log/osctl-oomd/current')
WATCHDOG = Path('/run/rtnl-watchdog.json')


def events():
    if not LOG.exists():
        return []
    rows = []
    for line in LOG.read_text().splitlines():
        try:
            rows.append(json.loads(line[line.index('{'):]))
        except ValueError:
            continue  # unrelated output or incomplete final line
    return rows


def wait_event(name, timeout, previous=()):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        for record in events():
            if record.get('type') == name and record.get('process_epoch') not in previous:
                return record
        time.sleep(0.1)
    raise AssertionError((name, LOG.read_text()[-3000:]))


def reader(results):
    with open('/proc/self/stat', 'rb') as stat:
        reads = 0
        start = time.process_time_ns()
        end = time.monotonic() + 30
        while time.monotonic() < end:
            for _ in range(256):
                os.pread(stat.fileno(), 4096, 0)
            reads += 256
        results.put((reads, time.process_time_ns() - start))


def shared_holds(after, groups, waiting):
    # Queue the alternating owners before the next watchdog dispatch. Use
    # fixture timeouts because an explicit release also wakes queued callers.
    second = task(after, 'lock 2600')
    wait_slot(second, True)
    queue = []
    for _ in range(2):
        for name, group in groups.items():
            process = task(group, 'lock 650')
            wait_slot(process, False)
            queue.append((name, process))
    waiters = [task(waiting, 'lock 0') for _ in range(12)]
    for waiter in waiters:
        wait_slot(waiter, False)
    join(second)
    witnessed = {name: 0 for name in groups}
    for name, process in queue:
        wait_slot(process, True)
        acquired = time.monotonic_ns()
        join(process)
        witnessed[name] += time.monotonic_ns() - acquired
    for waiter in waiters:
        join(waiter)
    return witnessed, len(waiters)


def check_shared_holds(summary, witnessed, waiter_count):
    # Feed the actual service logs, including host and unmapped rows, through
    # the operator's reader. A summary can arrive before its final page.
    deadline = time.monotonic() + 10
    while time.monotonic() < deadline:
        lines = LOG.read_text().splitlines()
        if sum(summary['capture_id'] in line and '"page":' in line
               for line in lines) == summary['pages']:
            break
        time.sleep(0.1)
    directory = Path('/var/log/rtnl-watchdog')
    for log in sorted(directory.glob('@*.s')) + [directory / 'current']:
        lines.extend(log.read_text().splitlines())
    report, = [r for r in reports(lines, SECOND // 10, 0.1, SECOND)
               if r['capture_id'] == summary['capture_id']]
    assert report.get('slow_probes'), report
    holders = {r['id']: r for r in report['window']['rows'] if r.get('pool') == 'diagnostic'}
    assert 'before' not in holders, holders
    assert holders['after']['min_total_ns'] >= 2 * SECOND, holders
    assert holders['waiting']['count'] == waiter_count, holders
    assert report['window']['rows'][0]['id'] == 'after', holders
    # Require the full set in one real slow request. The first long hold
    # in this queue should be sensitive to removing a single acquisition.
    shared, = [p for p in report['slow_probes'] if p['probe'] > summary['probe']]
    evidence = {r['cgroup_id']: r for r in shared['rows'] if 'evidence' in r}
    assert set(evidence) == {holders[k]['cgroup_id'] for k in [*witnessed, 'after']}, shared
    assert evidence[holders['after']['cgroup_id']]['evidence'] == 'sensitive_to_one_hold'
    for name, elapsed in witnessed.items():
        row = evidence[holders[name]['cgroup_id']]
        assert holders[name]['count'] == 2 and row['evidence'] == 'retained', row
        # The independent wall timer includes exit and join scheduling.
        assert elapsed > SECOND and row['min_total_ns'] >= SECOND, (row, elapsed)


def check():
    before = leaf('diagnostic', 'before')
    after = leaf('diagnostic', 'after', 'group.nested')
    waiting = leaf('diagnostic', 'waiting')
    shared = {name: leaf('diagnostic', name) for name in ('alpha', 'beta', 'gamma')}
    previous = {r.get('process_epoch') for r in events()}
    subprocess.run(['sv', 'start', 'osctl-oomd'], check=True, stdout=subprocess.DEVNULL)
    wait_event('sample_begin', 60, previous)
    # Force the watchdog to block on an acquisition that precedes attachment.
    first = task(before, 'lock 9000')
    try:
        wait_slot(first, True)
        # The service only emits this after the helper reports attachment.
        started = wait_event('rtnl_capture_started', 9, previous)
        attached = time.monotonic()
        assert started['reason'] == 'pending' and started['capture_seconds'] == 30, started
        assert started['preexisting_holder_unknown'], started
        assert first.is_alive(), 'initial lock expired before capture'
    finally:
        release()
    join(first)
    results = FORK.SimpleQueue()
    readers = [FORK.Process(target=reader, args=(results,)) for _ in range(2)]
    for process in readers:
        process.start()
    witnessed, waiter_count = shared_holds(after, shared, waiting)
    # Simulate the collector being descheduled across the end of the
    # measurement and past the old 35-second supervisor and alarm limits.
    pid = int(subprocess.check_output(['pgrep', '-x', 'rtnl-hold']))
    fd = os.pidfd_open(pid)
    try:
        signal.pidfd_send_signal(fd, signal.SIGSTOP)
        try:
            time.sleep(max(0, attached + 38 - time.monotonic()))
            # The BPF deadline must exclude this extra acquisition even
            # while the userspace collector cannot disarm the probes.
            join(task(waiting, 'lock 0'))
        finally:
            signal.pidfd_send_signal(fd, signal.SIGCONT)
    finally:
        os.close(fd)
    summary = wait_event('rtnl_capture_result', 40, previous)
    assert summary['capture_id'] == started['capture_id'], summary
    assert summary['result'] == 'observed' and summary['overwritten'] == 0, summary
    # Both the holder and the blocked watchdog entered the lock before attachment.
    assert summary['unmatched'] == summary['unmatched_reasons']['missing_start'] >= 2, summary
    assert summary['end_ns'] - summary['start_ns'] == 30_000_000_000
    assert set(summary['recursion_misses']) == {'locked', 'killable', 'tried', 'releasing'}
    assert all(isinstance(n, int) and n >= 0 for n in summary['recursion_misses'].values())
    assert 'missing_start' in summary['error_offsets_ns']
    check_shared_holds(summary, witnessed, waiter_count)
    rows = [r for r in events() if r.get('process_epoch') == started['process_epoch']]
    assert len([r for r in rows if r.get('type') == 'rtnl_capture_started']) == 1
    assert not any(r.get('type', '').startswith('action_') for r in rows)
    assert any(r.get('type') == 'sample_begin' and started['event_sequence'] < r['event_sequence']
               < summary['event_sequence'] for r in rows), 'controller stalled'
    assert json.loads(WATCHDOG.read_text())['probe_sequence'] > started['probe']
    for process in readers:
        join(process)
    counts, cpu = zip(*(results.get() for _ in readers))
    print(json.dumps(dict(summary=summary, reads=sum(counts), read_cpu_ns=sum(cpu) / sum(counts))))


if __name__ == '__main__':
    check()
