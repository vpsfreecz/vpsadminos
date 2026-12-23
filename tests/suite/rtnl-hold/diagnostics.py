"""Exercise the installed services and a 30-second window in a disposable guest."""
import json
import os
from pathlib import Path
import signal
import subprocess
import time

from ownership import FORK, join, leaf, release, task, wait_slot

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


def check():
    before = leaf('diagnostic', 'before')
    after = leaf('diagnostic', 'after', 'group.nested')
    waiting = leaf('diagnostic', 'waiting')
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
    # Observe a different holder after attachment and many victims behind it.
    second = task(after, 'lock 9000')
    try:
        wait_slot(second, True)
        waiters = [task(waiting, 'lock 0') for _ in range(12)]
        for waiter in waiters:
            wait_slot(waiter, False)
        time.sleep(2.5)
    finally:
        release()
    join(second)
    for waiter in waiters:
        join(waiter)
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
    holders = {r['id']: r for r in summary['holders'] if r['pool'] == 'diagnostic'}
    assert 'before' not in holders, holders
    assert holders['after']['min_total_ns'] >= 2_000_000_000, holders
    assert holders['waiting']['count'] == len(waiters), holders
    assert summary['holders'][0]['id'] == 'after', summary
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
