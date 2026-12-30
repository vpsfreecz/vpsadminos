#!/usr/bin/env python3
"""Compare RTNL holders with slow watchdog requests in one node's logs."""
import argparse
from collections import defaultdict
import json
import sys

SECOND = 1_000_000_000


def overlap(a, b, start, end):
    return max(0, min(b, end) - max(a, start))


def exposure(row, tick, intervals):
    """Bound recorded time inside disjoint probes, assuming correct pairs.

    Each positive hold contributes [acquired + tick, released). Within
    a slice these disjoint intervals can fill at most the time outside
    the probe. The longest interval is known exactly. It is already part
    of its completion slice, so take the stronger bound, never their sum.
    """
    def inside(a, b):
        return sum(overlap(a, b, start, end) for start, end in intervals)

    left, right = row['max_offsets_ns']
    longest = inside(left + tick, right)
    total = possible = 0
    for _, minimum, first, last in row['slices']:
        if not minimum:
            continue
        available = inside(first + tick, last)
        outside = last - (first + tick) - available
        contains_max = first <= left and right <= last
        total += max(longest if contains_max else 0, minimum - outside)
        # The part of the longest hold known to be outside the probes
        # cannot contribute, even with the most favorable placement.
        excluded = max(0, right - left - tick) - longest if contains_max else 0
        possible += min(available, minimum - excluded)
    if not 0 <= longest <= total <= possible:
        raise ValueError('inconsistent slice bounds')
    return total, total - longest, possible


def compare(rows, measurements, min_ns, min_share, tick):
    """Perturb one row at a time, keeping all other observations intact."""
    values = [value for value, _, _ in measurements]
    total = sum(values)

    def qualifies(value, denominator):
        return value > 0 and value >= min_ns and value >= min_share * denominator

    containers = [i for i, row in enumerate(rows) if row['kind'] == 'container']
    members = {i for i in containers if qualifies(values[i], total)}
    group_ns = sum(values[i] for i in members)
    result = []
    uncertain = []
    for i, (row, (value, remaining, possible)) in enumerate(zip(rows, measurements)):
        item = {key: row[key] for key in ('kind', 'pool', 'id', 'cgroup_id') if key in row}
        reduced = total - value + remaining
        item.update(min_total_ns=value, possible_ns=possible, share=value / total if total else None,
                    without_longest_ns=remaining,
                    without_longest_share=remaining / reduced if reduced else None)
        if i in members:
            # The longest hold in this probe may differ from the window maximum.
            # Even in that case one hold cannot exceed this contribution.
            worst = max(0, value - max(0, row['max_ns'] - tick))
            item['evidence'] = ('retained' if qualifies(worst, total - value + worst)
                                else 'sensitive_to_one_hold')
        elif row['kind'] == 'container' and qualifies(possible, total - value + possible):
            uncertain.append(row['cgroup_id'])
        if value > remaining:
            # A smaller denominator may also bring other rows above the cutoff.
            added = [rows[j]['cgroup_id'] for j in containers
                     if j != i and j not in members and qualifies(values[j], reduced)]
            if added:
                item['additional_members_if_removed'] = added
            item['rank_change'] = sum(remaining < values[j] <= value for j in containers if j != i)
        result.append(item)
    return dict(total_ns=total, group_ns=group_ns, remaining_ns=total - group_ns,
                group_share=group_ns / total if total else None,
                contributors=[rows[i]['cgroup_id'] for i in sorted(members)],
                timing_uncertain=uncertain, rows=result)


def reassemble(batch):
    """Reject partial, duplicated, mixed or deliberately truncated rankings."""
    pages = sorted(batch, key=lambda p: p['page'])
    head = pages[0]
    if (head['type'] != 'rtnl_capture_result' or head['pages'] != len(pages)
            or head['omitted'] or any(
                p['page'] != i + 1 or p['pages'] != len(pages)
                or p['event_sequence'] != head['event_sequence'] + i
                or p['diagnostic_drops'] != head['diagnostic_drops']
                or (i and p['type'] != 'rtnl_capture_holders')
                for i, p in enumerate(pages))):
        raise ValueError('incomplete holder pages')
    rows = [r for p in pages for r in p['holders']]
    if (len(rows) != head['holder_count'] or len(rows) > head['roots']
            or any(r['kind'] != 'container' for r in rows)
            or len({r['cgroup_id'] for r in rows}) != len(rows)):
        raise ValueError('inconsistent holder inventory')
    return head, rows + [head[k] for k in ('host', 'unmapped') if k in head]


def expand_batch(batch):
    """Expand a complete healthy batch atomically, retaining both observer receipt times."""
    rows = batch['times_ns']
    first, sequence = batch['first_probe'], batch['first_event_sequence']
    common = {k: batch[k] for k in ('process_epoch', 'boot_id', 'epoch', 'observer_pid',
                                    'helper_pid', 'coverage_started_ns')}
    if (type(batch['evidence_schema']) is not int or batch['evidence_schema'] != 1
            or not isinstance(rows, list) or not 1 <= len(rows) <= 20
            or any(not isinstance(common[k], str) or not common[k]
                   for k in ('process_epoch', 'boot_id', 'epoch'))
            or type(common['coverage_started_ns']) is not int or common['coverage_started_ns'] < 0
            or any(type(n) is not int or n <= 0
                   for n in (first, sequence, common['observer_pid'], common['helper_pid']))
            or first + len(rows) > 2**64 or sequence + 3 * len(rows) > 2**64):
        raise ValueError('invalid probe batch')
    common.update(type='probe_evidence', evidence_schema=1, coverage_valid=True, paused=False,
                  reason='none', error_code=0)
    events = []
    previous = common['coverage_started_ns']
    for i, row in enumerate(rows):
        if (not isinstance(row, list) or len(row) != 5
                or any(type(t) is not int or not 0 < t < 2**64 for t in row)):
            raise ValueError('invalid probe timestamps')
        dispatch, start, announced, end, received = row
        # The helper may finish before the observer reads its start acknowledgement.
        if not (previous <= dispatch <= start <= announced <= received and start <= end <= received):
            raise ValueError('out-of-order probe timestamps')
        previous = received
        base = dict(common, probe=first + i, dispatch_ns=dispatch)
        for event, observed in [('dispatched', dispatch), ('started', announced), ('completed', received)]:
            done = event == 'completed'
            events.append(dict(base, event=event, event_sequence=sequence + len(events),
                               state='healthy' if done else 'pending', received_monotonic_ns=observed,
                               started_ns=0 if event == 'dispatched' else start,
                               completed_ns=end if done else 0, duration_ns=end - start if done else None))
    return events


def watchdog(head, events):
    """Require a continuous, valid observer sequence bracketing the window."""
    a, b = head['start_ns'], head['end_ns']
    trigger = [i for i, e in enumerate(events)
               if e['probe'] == head['probe'] and e['event'] == 'started']
    if len(trigger) != 1:
        raise ValueError('missing or ambiguous trigger')
    first = events[trigger[0]]
    if head.get('boot_id', first['boot_id']) != first['boot_id'] or first['started_ns'] > a:
        raise ValueError('unrelated trigger')
    completed = []
    pending = first
    for i in range(trigger[0], len(events)):
        e = events[i]
        if (e['event_sequence'] != first['event_sequence'] + i - trigger[0] or e['paused']
                or not e['coverage_valid'] or e['error_code']
                or e['process_epoch'] != first['process_epoch']
                or e['boot_id'] != first['boot_id']
                or e['coverage_started_ns'] != first['coverage_started_ns']):
            raise ValueError('watchdog coverage gap')
        if e['event'] == 'started' and i != trigger[0]:
            if (pending or e['probe'] != completed[-1]['probe'] + 1
                    or e['started_ns'] < completed[-1]['completed_ns']):
                raise ValueError('inconsistent probe sequence')
            pending = e
        if e['event'] == 'completed':
            if (not pending or e['probe'] != pending['probe']
                    or e['started_ns'] != pending['started_ns']
                    or e['completed_ns'] < e['started_ns']
                    or e['completed_ns'] - e['started_ns'] != e['duration_ns']):
                raise ValueError('invalid probe interval')
            pending = None
            completed.append(e)
            if e['completed_ns'] >= b:
                return first['boot_id'], completed
    raise ValueError('missing end of watchdog coverage')


def analyze(batch, events, min_ns, min_share, cutoff):
    head, rows = reassemble(batch)
    a, b, tick = head['start_ns'], head['end_ns'], head['rounding_ns']
    measurements = [(r['min_total_ns'], r['min_total_ns'] - max(0, r['max_ns'] - tick),
                     r['min_total_ns'])
                    for r in rows]
    if any(rest < 0 for _, rest, _ in measurements):
        raise ValueError('inconsistent hold times')
    window = compare(rows, measurements, min_ns, min_share, tick)
    for row, item in zip(rows, window['rows']):
        item.update(count=row['count'], zero_count=row['zero_count'],
                    total_ns=row['total_ns'], max_ns=row['max_ns'])
    output = {k: head[k] for k in ('boot_id', 'epoch', 'probe', 'result', 'start_ns', 'end_ns',
              'rounding_ns', 'diagnostic_drops', 'unmatched', 'overwritten', 'active',
              'unmatched_reasons', 'error_offsets_ns', 'recursion_misses') if k in head}
    output.update(window=window, slow_probes=None, slow_runs=None, original_holder_unknown=True)
    try:
        boot, probes = watchdog(head, events)
    except ValueError as exc:
        output['uncertainty'] = str(exc)
        return output
    output['boot_id'] = boot
    slow = [e for e in probes if e['duration_ns'] > cutoff and e['completed_ns'] > a
            and e['started_ns'] < b]
    if any('slices' not in row or 'max_offsets_ns' not in row for row in rows):
        output['uncertainty'] = 'no timing data for holders'
        return output
    def assess(group):
        intervals = [(max(p['started_ns'], a) - a, min(p['completed_ns'], b) - a)
                     for p in group]
        measured = [exposure(r, tick, intervals) for r in rows]
        report = compare(rows, measured, min_ns, min_share, tick)
        report['overlap_ns'] = sum(end - start for start, end in intervals)
        return report

    output['slow_probes'] = []
    runs = []
    for p in slow:
        report = assess([p])
        report.update(probe=p['probe'], duration_ns=p['duration_ns'])
        output['slow_probes'].append(report)
        if not runs or runs[-1][-1]['probe'] + 1 != p['probe']:
            runs.append([])
        runs[-1].append(p)
    output['slow_runs'] = []
    for run in runs:
        report = assess(run)
        report['probes'] = [p['probe'] for p in run]
        output['slow_runs'].append(report)
    # Completion rates are meaningful only for whole slices. Never prorate
    # a backlog that might have drained entirely after the slow request.
    seconds = (b - a) / SECOND / 6
    bands = []
    for i in range(6):
        left, right = a + (b - a) * i // 6, a + (b - a) * (i + 1) // 6
        span = sum(overlap(left, right, p['started_ns'], p['completed_ns']) for p in slow)
        bands.append('slow' if span == right - left else 'mixed' if span else 'other')
    output['slice_coverage'] = bands
    for row, item in zip(rows, window['rows']):
        for band in sorted(set(bands)):
            selected = [s for s, label in zip(row['slices'], bands) if label == band]
            elapsed = seconds * len(selected)
            item[band] = dict(completions_per_s=sum(s[0] for s in selected) / elapsed,
                              completed_min_ns_per_s=sum(s[1] for s in selected) / elapsed)
    return output


def reports(lines, min_ns, min_share, cutoff):
    captures = defaultdict(list)
    streams = defaultdict(list)
    for line in lines:
        if 'rtnl_capture_' not in line and 'probe_evidence' not in line:
            continue
        try:
            event = json.loads(line[line.index('{'):])
            if event['type'] == 'probe_evidence':
                streams[event['epoch']].append(event)
            elif event['type'] == 'probe_evidence_batch':
                streams[event['epoch']].extend(expand_batch(event))
            elif event['type'] in ('rtnl_capture_result', 'rtnl_capture_holders'):
                captures[event['process_epoch'], event['capture_id']].append(event)
        except (ValueError, KeyError, TypeError):
            continue  # Gaps remain visible through page and sequence checks.
    for (process, capture), batch in captures.items():
        record = dict(process_epoch=process, capture_id=capture,
                      min_ns=min_ns, min_share=min_share, slow_cutoff_ns=cutoff)
        try:
            if len(batch) == 1 and 'page' not in batch[0]:
                record.update(result=batch[0]['result'], uncertainty='no holder report')
            else:
                summary = next((p for p in batch if p.get('page') == 1), {})
                record.update(analyze(batch, streams.get(summary.get('epoch'), []),
                                      min_ns, min_share, cutoff))
        except (KeyError, ValueError, TypeError, IndexError, ZeroDivisionError) as exc:
            record.update(uncertainty=f'unusable capture: {exc}', received_pages=len(batch))
        yield record


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--min-ms', type=int, default=100, help='minimum conservative time in ms')
    parser.add_argument('--min-share', type=float, default=0.1, help='minimum share of measured time')
    parser.add_argument('--slow-ms', type=int, default=1000, help='watchdog latency cutoff in ms')
    args = parser.parse_args()
    if args.min_ms < 0 or args.slow_ms < 0 or not 0 <= args.min_share <= 1:
        parser.error('times must be nonnegative and share must be between zero and one')
    for record in reports(sys.stdin, args.min_ms * 1_000_000, args.min_share, args.slow_ms * 1_000_000):
        print(json.dumps(record, separators=(',', ':')))


if __name__ == '__main__':
    main()
