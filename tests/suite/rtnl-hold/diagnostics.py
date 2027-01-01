"""Exercise the installed services and a renewed 30-second window in a disposable guest."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

from load import profile
from ownership import FORK, OSCTL, join, leaf, release, task, wait_slot

sys.path.insert(0, '/etc/rtnl-analysis')
from rtnl_attribution import SECOND, reports

LOG = Path('/var/log/osctl-oomd/current')
WATCHDOG = Path('/run/rtnl-watchdog.json')


def oomd_cpu(pid):
    fields = Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()
    return (int(fields[11]) + int(fields[12])) / os.sysconf('SC_CLK_TCK')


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


def shared_holds(after, groups, waiting, capture_id):
    # Queue the alternating owners before the next watchdog dispatch. Use
    # fixture timeouts because an explicit release also wakes queued callers.
    earliest = time.monotonic_ns()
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
    # Verify delivery before the fixture releases the lock, independently
    # of the sample's own timestamp and the end-of-window report.
    while second.is_alive():
        if any(r.get('type') == 'rtnl_capture_sample' and r['capture_id'] == capture_id
               and r['active'] and r['active']['tid'] == second.pid
               and r['active'].get('id') == 'after' for r in events()):
            wait_slot(second, True)
            break
        time.sleep(0.05)
    else:
        raise AssertionError('no live observation before unlock')
    join(second)
    bounds = {second.pid: ('after', earliest, time.monotonic_ns())}
    witnessed = {name: 0 for name in groups}
    for name, process in queue:
        wait_slot(process, True)
        acquired = time.monotonic_ns()
        join(process)
        finished = time.monotonic_ns()
        bounds[process.pid] = (name, earliest, finished)
        earliest = acquired
        witnessed[name] += finished - acquired
    for waiter in waiters:
        join(waiter)
    return witnessed, len(waiters), bounds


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
    # The first completion covering the end of the capture can still be
    # in a healthy batch. Allow one 20-second flush plus delivery time.
    directory = Path('/var/log/rtnl-watchdog')
    deadline = time.monotonic() + 25
    while True:
        evidence = lines.copy()
        for log in sorted(directory.glob('@*.s')) + [directory / 'current']:
            evidence.extend(log.read_text().splitlines())
        report, = [r for r in reports(evidence, SECOND // 10, 0.1, SECOND)
                   if r['capture_id'] == summary['capture_id']
                   and r['process_epoch'] == summary['process_epoch']]
        if report.get('uncertainty') != 'missing end of watchdog coverage':
            break
        if time.monotonic() >= deadline:
            raise AssertionError(report)
        time.sleep(0.5)
    assert report.get('slow_probes'), report
    holders = {r['id']: r for r in report['window']['rows'] if r.get('pool') == 'diagnostic'}
    assert 'before' not in holders, holders
    assert holders['after']['min_total_ns'] >= 2 * SECOND, holders
    assert holders['waiting']['count'] == waiter_count, holders
    assert report['window']['rows'][0]['id'] == 'after', holders
    # Require the full set in one real slow request. The first long hold
    # in this queue should be sensitive to removing a single acquisition.
    shared = next(p for p in report['slow_probes'] if p['probe'] > summary['probe'])
    evidence = {r['cgroup_id']: r for r in shared['rows'] if 'evidence' in r}
    assert set(evidence) == {holders[k]['cgroup_id'] for k in [*witnessed, 'after']}, shared
    assert evidence[holders['after']['cgroup_id']]['evidence'] == 'sensitive_to_one_hold'
    for name, elapsed in witnessed.items():
        row = evidence[holders[name]['cgroup_id']]
        assert holders[name]['count'] == 2 and row['evidence'] == 'retained', row
        # The independent wall timer includes exit and join scheduling.
        assert elapsed > SECOND and row['min_total_ns'] >= SECOND, (row, elapsed)


def trigger_renewal(start, first, second):
    # Align to a healthy completion. Queue both holders before the next
    # dispatch, so each request waits for the tail of one and all of the
    # other. Repeat after the queue drains, across the renewal threshold.
    time.sleep(max(0, (start + 20 * SECOND - time.monotonic_ns()) / SECOND))
    while True:
        frame = json.loads(WATCHDOG.read_text())
        now = time.monotonic_ns()
        assert now < start + 22 * SECOND, frame
        if frame['state'] == 'healthy' and now - frame['completed_monotonic_ns'] < SECOND // 3:
            break
        time.sleep(0.02)

    for _ in range(2):
        leader = task(first, 'lock 2200')
        wait_slot(leader, True)
        follower = task(second, 'lock 1400')
        wait_slot(follower, False)
        join(leader)
        join(follower)


def check():
    before = leaf('diagnostic', 'before')
    other = leaf('diagnostic', 'other')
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
        pid = int(subprocess.check_output(['pgrep', '-x', 'rtnl-hold']))
        parent = int(Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[1])
        cpu_start = oomd_cpu(parent)
        initial = wait_event('rtnl_capture_sample', 3, previous)
        assert initial['observation'] == 'unobserved' and initial['active'] is None, initial
        assert first.is_alive(), 'initial lock expired before capture'
    finally:
        release()
    join(first)
    results = FORK.SimpleQueue()
    readers = [FORK.Process(target=reader, args=(results,)) for _ in range(2)]
    for process in readers:
        process.start()
    witnessed, waiter_count, bounds = shared_holds(after, shared, waiting, started['capture_id'])
    trigger_renewal(initial['start_ns'], after, other)
    next_period = initial['start_ns'] + 60 * SECOND
    while time.monotonic_ns() < initial['start_ns'] + 35 * SECOND:
        seen = [r for r in events() if r.get('capture_id') == started['capture_id']]
        if any(r.get('deadline_ns') == next_period for r in seen) and any(
                {c['id'] for c in r.get('candidates', [])} == {'after', 'other'} for r in seen):
            break
        time.sleep(0.1)
    else:
        raise AssertionError(('missing renewal or joint assessment', seen[-3:]))
    # Simulate the collector being descheduled across the end of the
    # measurement and past the old 35-second supervisor and alarm limits.
    cpu_seconds = oomd_cpu(parent) - cpu_start
    fd = os.pidfd_open(pid)
    try:
        signal.pidfd_send_signal(fd, signal.SIGSTOP)
        try:
            time.sleep(max(0, attached + 68 - time.monotonic()))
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
    assert summary['end_ns'] - summary['start_ns'] == 60_000_000_000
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
    samples = [r for r in rows if r.get('type') == 'rtnl_capture_sample']
    live = summary['live']
    assert live['status'] == 'reported' and live['interval_ms'] == 250, live
    assert live['skipped'] > 0 and live['sent'] + live['skipped'] == 239, live
    assert live['received'] == live['sent'] == len(samples) and live['log_drops'] == 0, live
    assert all(r['capture_id'] == summary['capture_id'] and r['sampled_ns'] < summary['end_ns']
               and r['event_sequence'] < summary['event_sequence'] for r in samples)
    owners = [r['active'] for r in samples if r['active'] and r['active'].get('pool') == 'diagnostic'
              and r['sampled_ns'] < summary['start_ns'] + 20 * SECOND]
    # Bound each turn independently by fixture observation and process exit.
    # Check every long-holding thread, including both turns of each group.
    assert {r['tid'] for r in owners if r['id'] != 'waiting'} == set(bounds), owners
    for sample in samples:
        owner = sample['active']
        if owner and owner['tid'] in bounds:
            name, earliest, finished = bounds[owner['tid']]
            assert owner['id'] == name and earliest <= sample['sampled_ns'] <= finished, sample
    assert all(r['id'] != 'before' for r in owners)
    repeated = [r for r in owners if r['id'] == 'after']
    assert len({r['acquisition_id'] for r in repeated}) == 1 and len(repeated) > 1, repeated
    assert repeated[-1]['age_ns'] > repeated[0]['age_ns']
    releases = [h for s in samples if s.get('paired') for h in s['paired']['holds']
                if h['acquisition_id'] == repeated[0]['acquisition_id']]
    assert len(releases) == 1 and releases[0]['id'] == 'after', releases
    assert releases[0]['ended_ns'] >= repeated[0]['started_ns'] + 2 * SECOND, releases
    assert any(s.get('paired') and s['paired']['errors']['missing_start'] >= 1 for s in samples)
    assessments = [r for r in rows if r.get('type') == 'rtnl_capture_assessment']
    assert assessments and all(r['mode'] == 'permissive' and r['would_freeze'] == r['candidates'][0]['cgroup_id']
                               and r['sampled_ns'] >= summary['start_ns'] + 20 * SECOND for r in assessments), assessments
    # Fill the inventory after the service measurement. No caller scan is needed.
    extra = OSCTL / 'pool.extra/group.default/user.test'
    extra.mkdir(parents=True)
    for i in range(1024 - summary['roots']):
        (extra / f'ct.{i}').mkdir()
    full = profile(346, 4, 430)
    assert all(r['roots'] == 1024 for r in full if r['enabled']), full
    print(json.dumps(dict(summary=summary, full=full, reads=sum(counts), read_cpu_ns=sum(cpu) / sum(counts),
                          oomd_cpu_s=cpu_seconds, first_sample_ns=initial['received_ns'] - summary['start_ns'],
                          max_delay_ns=max(r['received_ns'] - r['scheduled_ns'] for r in samples),
                          sample_bytes=sum(len(json.dumps(r, separators=(',', ':'))) + 1 for r in samples))))


if __name__ == '__main__':
    check()
