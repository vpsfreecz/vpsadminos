"""Run with python3 -m unittest discover -s tools -p test_rtnl_attribution.py."""
import json
import unittest

from rtnl_attribution import SECOND, expand_batch, exposure, reports

MS = SECOND // 1000


def holder(identity, holds, short=0):
    """Build the same six completion slices from known millisecond intervals."""
    slices = [[0, 0, None, None] for _ in range(6)]
    longest = (0, 0)
    total = 0
    for start, end in holds:
        bucket = slices[end // 5000]
        bucket[0] += 1
        total += end - start
        if end - start > longest[1] - longest[0]:
            longest = (start, end)
        if end - start > 5:
            bucket[1] += (end - start - 5) * MS
            if bucket[2] is None:
                bucket[2] = start * MS
            bucket[3] = end * MS
    slices[0][0] += short
    return dict(kind='container', pool='test', id=str(identity), cgroup_id=identity,
                count=len(holds) + short, zero_count=short, total_ns=total * MS,
                max_ns=(longest[1] - longest[0]) * MS,
                max_offsets_ns=[n * MS for n in longest],
                min_total_ns=sum(s[1] for s in slices), slices=slices)


def evidence(rows, probes=((5, 12), (13, 16), (39, 41))):
    base = dict(process_epoch='osguard', capture_id='one', diagnostic_drops=0, pages=2)
    head = dict(base, type='rtnl_capture_result', result='observed', page=1, event_sequence=11,
                epoch='helper', boot_id='boot', probe=1, roots=len(rows), holder_count=len(rows),
                omitted=0, start_ns=10 * SECOND, end_ns=40 * SECOND, rounding_ns=5 * MS,
                holders=rows[:1])
    tail = dict(base, type='rtnl_capture_holders', page=2, event_sequence=12, holders=rows[1:])
    events = []
    for i, (start, end) in enumerate(probes, 1):
        for event in ('started', 'completed'):
            events.append(dict(type='probe_evidence', event=event, process_epoch='observer',
                               event_sequence=len(events) + 1, epoch='helper', boot_id='boot',
                               paused=False, coverage_valid=True, coverage_started_ns=0,
                               probe=i, started_ns=start * SECOND, completed_ns=end * SECOND,
                               duration_ns=(end - start) * SECOND, error_code=0))
    return [tail, head, *events]


def analyze(events):
    lines = ('prefix ' + json.dumps(event) for event in events)
    return list(reports(lines, 100 * MS, 0.1, SECOND))[0]


class Attribution(unittest.TestCase):
    def test_mixed_probe_batches_restore_exact_timings_and_split_runs(self):
        rows = [holder(1, [(50, 450)])]
        legacy = evidence(rows, [(5, 12), (13, 14), (15, 16), (39, 41)])
        batch = dict(type='probe_evidence_batch', evidence_schema=1, process_epoch='observer',
                     boot_id='boot', epoch='helper', observer_pid=7, helper_pid=8,
                     first_probe=2, first_event_sequence=3, coverage_started_ns=0,
                     times_ns=[[s - 9, s, s + 3, s + SECOND, s + SECOND + 4]
                               for s in (13 * SECOND, 15 * SECOND)])
        # Legacy fixture omits dispatches. Account for the two restored records.
        tail = [dict(e, event_sequence=e['event_sequence'] + 2) for e in legacy[-2:]]
        mixed = [*legacy[:4], batch, *tail]
        self.assertEqual(analyze(mixed), analyze(legacy))
        restored = expand_batch(batch)
        self.assertEqual([e['event_sequence'] for e in restored], list(range(3, 9)))
        self.assertEqual([e['event'] for e in restored], ['dispatched', 'started', 'completed'] * 2)
        for i, (dispatch, start, announced, end, received) in enumerate(batch['times_ns']):
            d, a, b = restored[i * 3:i * 3 + 3]
            self.assertEqual((d['dispatch_ns'], a['started_ns'], a['received_monotonic_ns'],
                              b['completed_ns'], b['received_monotonic_ns']),
                             (dispatch, start, announced, end, received))
            self.assertEqual(b['duration_ns'], end - start)
        for bad in ([], [batch, batch], [dict(batch, evidence_schema=2)],
                    [dict(batch, times_ns=batch['times_ns'][:1])],
                    [dict(batch, times_ns=[[1, 2, 3, 4, 5], [6, 8, 7, 9, 10]])]):
            report = analyze([*legacy[:4], *bad, *tail])
            self.assertIsNone(report['slow_probes'])
            self.assertIn('window', report)

    def test_batch_with_delayed_start_receipt_and_invalid_rows(self):
        batch = dict(type='probe_evidence_batch', evidence_schema=1, process_epoch='observer',
                     boot_id='boot', epoch='helper', observer_pid=7, helper_pid=8,
                     first_probe=1, first_event_sequence=1, coverage_started_ns=1,
                     times_ns=[[1, 2, 4, 3, 5]])
        self.assertEqual(expand_batch(batch)[2]['duration_ns'], 1)
        for times in ([], [[1, 2, 3, 4]], [[1, 2, 3, 5, 4]], [[1, 2, 3, 3.5, 4]],
                      [[1, 2, 3, 3, 2**64]], [[1, 2, 3, 3, 4]] * 21):
            with self.assertRaises(ValueError):
                expand_batch(dict(batch, times_ns=times))

    def test_live_samples_never_contribute_to_completed_totals(self):
        events = evidence([holder(1, [(50, 450)])])
        sample = dict(type='rtnl_capture_sample', process_epoch='osguard', capture_id='one',
                      observation='open', active=dict(id='1', age_ns=300 * MS))
        self.assertEqual(analyze([sample, *events]), analyze(events))

    def test_multiple_holders_and_recovery(self):
        # The first two share one slowdown. A third leads later. The busiest
        # waiter and a large hold after recovery should appear in neither.
        rows = [holder(1, [(50, 450), (900, 1300)]),
                holder(2, [(460, 750), (1400, 1710)]),
                holder(3, [(3200, 4550), (5100, 5500)]),
                holder(4, [], short=12000), holder(5, [(7000, 13000)])]
        result = analyze(evidence(rows))
        first, second, last = result['slow_probes']
        self.assertEqual(first['contributors'], [1, 2])
        self.assertEqual(first['group_ns'], 1380 * MS)
        self.assertEqual(first['rows'][1]['evidence'], 'retained')
        self.assertEqual(second['contributors'], [3])
        self.assertEqual(last['contributors'], [])
        self.assertEqual(result['window']['rows'][3]['zero_count'], 12000)
        self.assertEqual(result['slice_coverage'][0], 'mixed')

    def test_group_survives_one_bad_pair_and_many_waiters(self):
        rows = [holder(i, [(i * 200, i * 200 + 160), (i * 200 + 800, i * 200 + 960)])
                for i in (1, 2, 3)]
        rows += [holder(4, [(1600, 1910)]), holder(5, [], short=50000)]
        events = evidence(rows)
        events[1].update(result='incomplete', overwritten=2)
        result = analyze(events)
        items = result['slow_probes'][0]['rows']
        self.assertEqual([r['cgroup_id'] for r in items if r.get('evidence') == 'retained'], [1, 2, 3])
        self.assertEqual(items[3]['evidence'], 'sensitive_to_one_hold')
        self.assertNotIn('evidence', items[4])

    def test_partial_slice_does_not_assign_unknown_time_or_double_count_longest(self):
        r = holder(1, [(50, 350), (4200, 4700)])
        self.assertEqual(exposure(r, 5 * MS, [(0, 2000 * MS)]), (0, 0, 295 * MS))
        self.assertEqual(exposure(r, 5 * MS, [(4000 * MS, 5000 * MS)]),
                         (495 * MS, 0, 700 * MS))
        self.assertEqual(exposure(r, 5 * MS, [(0, 5000 * MS)]),
                         (790 * MS, 295 * MS, 790 * MS))

    def test_recovery_in_same_slice_preserves_uncertainty(self):
        rows = [holder(1, [(50, 350), (4200, 4700)]),
                holder(2, [(360, 610), (3200, 4000)]),
                holder(3, [(2500, 3100)]), holder(4, [], short=3000)]
        first = analyze(evidence(rows))['slow_probes'][0]
        self.assertEqual(first['contributors'], [])
        self.assertEqual(first['timing_uncertain'], [1, 2])
        self.assertEqual([r['possible_ns'] for r in first['rows']], [295 * MS, 245 * MS, 0, 0])

    def test_runs_exclude_idle_intervals_and_split_on_fast_responses(self):
        rows = [holder(1, [(50, 450)]), holder(2, [(550, 4050)]),
                holder(3, [(4100, 4700)]), holder(4, [(29100, 29900)])]
        result = analyze(evidence(rows, [(5, 12), (13, 16), (17, 18), (39, 41)]))
        first, last = result['slow_runs']
        self.assertEqual(first['probes'], [1, 2])
        self.assertEqual(first['contributors'], [1, 2, 3])
        self.assertEqual(first['overlap_ns'], 5 * SECOND)
        self.assertEqual(first['rows'][1]['min_total_ns'], 2495 * MS)
        self.assertEqual(first['rows'][1]['possible_ns'], 2495 * MS)
        self.assertEqual(first['rows'][1]['without_longest_ns'], 0)
        self.assertEqual(last['contributors'], [4])

    def test_disordered_probe_times_disable_comparisons(self):
        events = evidence([holder(1, [(50, 450)])], [(5, 13), (12, 16), (39, 41)])
        self.assertIsNone(analyze(events)['slow_runs'])

    def test_diffuse_or_host_work(self):
        events = evidence([holder(i, [(100 * i, 100 * i + 55)]) for i in range(12)])
        host = holder(99, [(1250, 1800)])
        events[1]['host'] = dict(host, kind='host')
        result = analyze(events)['slow_probes'][0]
        self.assertEqual(result['contributors'], [])
        self.assertEqual(result['remaining_ns'], 1145 * MS)

    def test_legacy_and_lost_watchdog_coverage_keep_only_window(self):
        events = evidence([holder(4, [(1, 400)])])
        for bad in [events[:4] + events[5:], events[:-1], events[:2],
                    events[:2] + [dict(events[2], boot_id='other')] + events[3:]]:
            result = analyze(bad)
            self.assertIsNone(result['slow_probes'])
            self.assertIn('window', result)
        del events[1]['holders'][0]['slices']
        self.assertIn('no timing', analyze(events)['uncertainty'])

    def test_missing_duplicate_truncated_and_dropped_pages(self):
        events = evidence([holder(1, [(0, 250)])])
        for bad in [events[1:], events + [events[0]],
                    [dict(events[0], diagnostic_drops=1)] + events[1:],
                    [events[0], dict(events[1], omitted=1)] + events[2:]]:
            result = analyze(bad)
            self.assertNotIn('window', result)
            self.assertIn('uncertainty', result)


if __name__ == '__main__':
    unittest.main()
