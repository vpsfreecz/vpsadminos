"""Paired RTM_GETLINK runs in nested container cgroups in a disposable guest."""
import errno
import json
import os
import resource
import socket
import struct
import time

from ownership import FORK, capture, finish, join, leaf, move


def caller(index, count, rounds, rate, barrier, start, results, runs):
    move(leaf('bench', str(index), 'group.sub' if index % 2 else ''))
    route = socket.socket(socket.AF_NETLINK, socket.SOCK_RAW, socket.NETLINK_ROUTE)
    route.bind((0, 0))
    # Same non-dump request as the watchdog. Use a single outstanding request.
    request = struct.pack('=IHHII16x', 32, 18, 1, 1, route.getsockname()[0])
    for _ in range(runs):
        barrier.wait()
        barrier.wait()
        latencies = []
        cpu = 0
        for n in range(rounds):
            offset = (index + n * count) / rate if rate else 0
            remaining = start.value + offset - time.monotonic()
            if remaining > 0:
                time.sleep(remaining)
            before = time.process_time_ns()
            begin = time.monotonic_ns()
            route.send(request)
            reply = route.recv(4096)
            latencies.append(time.monotonic_ns() - begin)
            cpu += time.process_time_ns() - before
            if n == 0:
                first = begin / 1e9
            assert struct.unpack_from('=i', reply, 16)[0] == -errno.EINVAL, reply
        results.put((cpu, latencies, first, time.monotonic()))


def child_cpu():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def background(barrier, costs, runs):
    # seq_read_iter takes an unrelated mutex on every read. Keep two CPUs
    # busy during every profile and measure the indirect tracing cost.
    with open('/proc/self/stat', 'rb') as stat:
        for _ in range(runs):
            barrier.wait()
            # Confirm both readers can run before scheduling any requests.
            os.pread(stat.fileno(), 4096, 0)
            barrier.wait()
            started = time.monotonic_ns()
            end = started + 3_500_000_000
            before = time.process_time_ns()
            reads = 0
            while time.monotonic_ns() < end:
                for _ in range(256):
                    os.pread(stat.fileno(), 4096, 0)
                reads += 256
            costs.put((reads, time.process_time_ns() - before, started, time.monotonic_ns()))


def profile(count, rounds, rate):
    # Repeat in reverse order, keeping the smaller intermediate profiles
    # as final-only controls.
    modes = [None, 0, 250, 500] if rate in (30, 430, 0) else [None, 0]
    runs = len(modes) * 2
    barrier = FORK.Barrier(count + 1, timeout=30)
    reader_barrier = FORK.Barrier(3, timeout=30)
    start = FORK.Value('d')
    results = FORK.SimpleQueue()
    costs = FORK.SimpleQueue()
    workers = [FORK.Process(target=caller, args=(
        i, count, rounds, rate, barrier, start, results, runs)) for i in range(count)]
    readers = [FORK.Process(target=background, args=(reader_barrier, costs, runs)) for _ in range(2)]
    for worker in workers + readers:
        worker.start()
    samples = []
    try:
        for interval in modes + modes[::-1]:
            enabled = interval is not None
            barrier.wait()
            cpu_before = child_cpu()
            setup = time.monotonic()
            tool = capture(5, interval) if enabled else None
            setup_ms = (time.monotonic() - setup) * 1000
            reader_barrier.wait()
            reader_barrier.wait()
            start.value = time.monotonic() + 0.2
            barrier.wait()
            cpu, latencies, starts, ends = zip(*(results.get() for _ in workers))
            reads, reader_cpu, began, finished = zip(*(costs.get() for _ in readers))
            result = finish(tool) if tool else None
            assert all(reads) and max(began) / 1e9 < max(ends) and min(finished) / 1e9 > min(starts), (
                'missing reader load', count, rate, enabled, reads, began, finished, min(starts), max(ends))
            times = sorted(t for batch in latencies for t in batch)
            n = len(times)
            sample = dict(callers=count, rate=rate, enabled=enabled, interval_ms=interval, requests=n,
                          reads=sum(reads), read_cpu_ns=sum(reader_cpu) / sum(reads),
                          elapsed_s=max(ends) - start.value, cpu_us=sum(cpu) / n / 1000,
                          p50_us=times[n // 2] / 1000, p99_us=times[n * 99 // 100] / 1000)
            if tool:
                assert result['start_ns'] <= min(began) and max(finished) <= result['end_ns'], (
                    'reader outside capture', count, rate, result['start_ns'], began, finished, result['end_ns'])
                rows = [r for r in result['completed'] if r.get('pool') == 'bench']
                assert len(rows) == count and all(r['count'] == rounds for r in rows), (
                    len(rows), result['unmatched'], result['overwritten'], rows[:3])
                assert result['overwritten'] == 0, result['overwritten']
                if interval:
                    observed = [result['start_ns'], *(r['sampled_ns'] for r in tool.records), result['end_ns']]
                    sample.update(live=result['live'], max_lag_ns=max(
                        r['sampled_ns'] - r['scheduled_ns'] for r in tool.records),
                        max_gap_ns=max(b - a for a, b in zip(observed, observed[1:])))
                sample.update(roots=result['roots'], setup_ms=setup_ms,
                              collector_cpu_ms=(child_cpu() - cpu_before) * 1000,
                              hold_us=sum(r['total_ns'] for r in rows) / n / 1000)
            samples.append(sample)
        for worker in workers + readers:
            join(worker)
        return samples
    finally:
        for worker in workers + readers:
            if worker.is_alive():
                worker.kill()
                worker.join()


if __name__ == '__main__':
    samples = []
    for args in [(60, 1, 30), (200, 1, 70), (346, 2, 230), (346, 4, 430), (346, 160, 0)]:
        samples.extend(profile(*args))
    print(json.dumps(samples))
