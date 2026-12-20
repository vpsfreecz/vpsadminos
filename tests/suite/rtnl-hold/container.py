"""Check actual osctld and LXC placement in each guest mode."""
import json
from pathlib import Path
import subprocess
import sys

from ownership import capture, finish

sys.path.insert(0, '/etc/rtnl-watchdog-test')
from runtime import Containers, info, until

ct = 'rtnl-test'
containers = Containers([ct])
try:
    containers.start()
    current = info(ct)
    pid = current['init_pid']
    paths = Path(f'/proc/{pid}/cgroup').read_text().splitlines()
    assert any(p.startswith('0::/osctl/pool.tank/') and f'/ct.{ct}/' in p
               for p in paths), paths

    # Starting the attach runner can take longer than the entire capture.
    root = Path(current['rootfs']) / 'root'
    script = """
        set -e
        : > /root/ready
        while [ ! -f /root/go ]; do /bin/busybox sleep 1; done
        exec /bin/busybox ip link show
    """
    child = subprocess.Popen(['osctl', 'ct', 'exec', ct, '/bin/busybox', 'sh',
                              '-c', script], stdout=subprocess.PIPE, text=True)
    try:
        until(lambda: (root / 'ready').exists() or child.poll() is not None, timeout=30)
        assert child.poll() is None, child.returncode
        tool = capture(5)
        (root / 'go').touch()
        output, _ = child.communicate(timeout=30)
        assert child.returncode == 0 and 'lo:' in output, output
        result = finish(tool)
    finally:
        if child.poll() is None:
            (root / 'go').touch()
            child.communicate(timeout=30)
    rows = [r for r in result['completed'] if r.get('id') == ct]
    assert len(rows) == 1 and rows[0]['pool'] == 'tank', result
    row = rows[0]
    quantum = result['rounding_ns']
    assert quantum == int(Path('/proc/sys/kernel/sysctl_unprivileged_bpf_time_adjust_nsec').read_text())
    assert quantum > 0 and row['count'] > 0, result
    assert row['total_ns'] % quantum == row['max_ns'] % quantum == 0, result
    assert row['min_total_ns'] == row['total_ns'] - (row['count'] - row['zero_count']) * quantum, result
    print(json.dumps(row))
finally:
    containers.finish()
