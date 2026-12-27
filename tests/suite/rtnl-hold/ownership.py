"""Disposable vpsAdminOS guest only. Use the real global mutex in caller context."""
import json
import multiprocessing as mp
import os
from pathlib import Path
import subprocess
import time

CONTROL = Path('/proc/rtnl_monitor_fixture')
HIERARCHY = Path('/run/osctl/cgroup')
if (HIERARCHY / 'unified').is_dir():
    HIERARCHY /= 'unified'
OSCTL = HIERARCHY / 'osctl'
FORK = mp.get_context('fork')


def leaf(pool, container, extra=''):
    root = OSCTL / f'pool.{pool}/group.default' / extra / f'user.test/ct.{container}'
    path = root / f'user-owned/lxc.payload.{container}/system.slice/ct.fake'
    path.mkdir(parents=True, exist_ok=True)
    return path


def move(path):
    (path / 'cgroup.procs').write_text(str(os.getpid()))


def capture(seconds):
    tool = subprocess.Popen(['rtnl-hold', str(seconds)], stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True)
    line = tool.stderr.readline()
    assert line.startswith('Collecting RTNL'), (line, tool.stderr.read())
    return tool


def finish(tool):
    output, errors = tool.communicate(timeout=12)
    assert tool.returncode == 0, errors
    return json.loads(output)


def acquire(group, commands):
    move(group)
    for command in commands:
        (CONTROL / 'call').write_text(command)


def task(group, *commands):
    process = FORK.Process(target=acquire, args=(group, commands))
    process.start()
    return process


def join(process):
    process.join(5)
    assert process.exitcode == 0, process.exitcode


def wait_slot(process, acquired):
    until = time.monotonic() + 3
    while time.monotonic() < until:
        for line in (CONTROL / 'status').read_text().splitlines()[1:]:
            pid, _, active, held, _ = line.split()
            if int(pid) == process.pid and active == '1' and held == str(int(acquired)):
                return
        time.sleep(0.01)
    raise AssertionError((process.pid, acquired))


def release():
    (CONTROL / 'release').write_text('release')


def check():
    a = leaf('first', 'same')
    b = leaf('second', 'same', 'group.nested')
    killed = capture(10)
    killed.kill()
    killed.wait()

    tool = capture(3)
    late = leaf('second', 'late')
    join(task(late, 'lock 0'))
    (CONTROL / 'call').write_text('lock 0')
    join(task(a, 'try 0', 'killable 0', 'ref1 0', 'ref2 0'))
    holder = task(a, 'lock 9000')
    try:
        wait_slot(holder, True)
        join(task(b, 'try 0', 'ref2 0'))
        waiter = task(b, 'lock 0')
        wait_slot(waiter, False)
        # Reclassification while held must not transfer the interval.
        (b / 'cgroup.procs').write_text(str(holder.pid))
        time.sleep(0.4)
    finally:
        release()
    join(holder)
    join(waiter)
    result = finish(tool)
    assert result['active'] is None and not result['overwritten'], result
    rows = result['completed']
    assert {'host', 'unmapped'} <= {r['kind'] for r in rows}, rows
    owners = {r['pool']: r for r in rows if r['kind'] == 'container'}
    assert set(owners) == {'first', 'second'}, rows
    assert all(r['id'] == 'same' for r in owners.values()), rows
    assert owners['first']['count'] == 4 and owners['first']['max_ns'] >= 400_000_000, rows
    assert 390_000_000 <= owners['first']['min_total_ns'] <= owners['first']['total_ns'], rows
    assert owners['second']['count'] == 1 and owners['second']['max_ns'] < 400_000_000, rows
    for row in rows:
        start, end = row['max_offsets_ns']
        assert end - start == row['max_ns'], row
        assert len(row['slices']) == 6 and sum(s[0] for s in row['slices']) == row['count'], row
        assert sum(s[1] for s in row['slices']) == row['min_total_ns'], row

    tool = capture(2)
    holder = task(b, 'lock 9000')
    try:
        wait_slot(holder, True)
        opened = finish(tool)
        active = opened['active']
        assert active['pool'] == 'second' and active['tid'] == holder.pid, opened
        assert active['age_ns'] > 0 and not any(
            row.get('pool') == 'second' for row in opened['completed']), opened
        # The next window begins midway through this hold.
        tool = capture(2)
    finally:
        release()
    join(holder)
    partial = finish(tool)
    assert partial['unmatched'] >= 1 and partial['active'] is None, partial
    first, last = partial['error_offsets_ns']['missing_start']
    assert -partial['rounding_ns'] <= first <= last < 2_000_000_000, partial
    assert partial['unmatched_reasons'] == {
        'missing_start': partial['unmatched'], 'owner_mismatch': 0,
        'invalid_timestamp': 0, 'invalid_slot': 0,
    }, partial
    print(json.dumps(dict(coverage='ok', completed=rows, active=active)))


if __name__ == '__main__':
    check()
