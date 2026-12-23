import unittest

from short_joins import edge_trials, joins, recovery, supply_path


class ShortJoinsTest(unittest.TestCase):
    lines = [
        'PCM_RENDER 0 512 1 10 11 12',
        'PCM_RENDER 512 64 2 30 31 32',
        'PCM_RENDER 576 576 25 50 51 52',
        'PCM_RENDER 1152 576 51 70 71 72',
        'PCM_RENDER 1728 576 70 90 91 92',
    ]
    node = dict(frames=2304, zeroFrames=30, unobservedFrames=0,
                outsideGaps=[dict(frame=576, zeros=10)])
    gaps = [dict(positionUs=36000, node=dict(zeros=20))]

    def test_split_request_and_late_callback_do_not_mask_silence(self):
        value = joins(self.lines, 576, 4, self.node, self.gaps)
        self.assertEqual(value['silent'], [
            dict(frame=576, relativeUs=-5, zeros=10, reported=False, callbackToQueueUs=1),
            dict(frame=1728, relativeUs=0, zeros=20, reported=True, callbackToQueueUs=1,
                 callbackWindowUs=20, previousCallbackToSubmitUs=20)])
        self.assertEqual(value['atOrAfterCallback'], 2)
        self.assertEqual(value['callbackWindowsUnder1ms'], 2)
        self.assertEqual(value['latestContinuousUs'], 1)

    def test_incomplete_capture_or_crossing_block_cannot_prove_seam(self):
        for change in (dict(unobservedFrames=1), dict(replacements=[dict(first=52, frames=1)]),
                       dict(zeroFrames=31), dict(outsideGaps=[dict(frame=575, zeros=10)])):
            with self.subTest(change=change), self.assertRaises(ValueError):
                joins(self.lines, 576, 4, dict(self.node, **change), self.gaps)
        with self.assertRaisesRegex(ValueError, 'Missing request boundary'):
            joins(self.lines[:1] + self.lines[2:], 576, 4, self.node, self.gaps)

    def test_schedule_return_can_follow_previous_callback(self):
        stamps = ['PCM_SUBMIT 0 2', 'PCM_SUBMIT 512 3',
                  'PCM_SUBMIT 576 32', 'PCM_SUBMIT 1152 55', 'PCM_SUBMIT 1728 71']
        rows = joins(self.lines + stamps, 576, 4, self.node, self.gaps)['silent']
        self.assertEqual(rows[0]['returnRelativeUs'], 2)
        self.assertEqual(rows[0]['submitDurationUs'], 7)
        self.assertEqual(rows[0]['returnRelativeToQueueUs'], 1)
        delayed = [self.lines[0], 'PCM_RENDER 512 64 2 30 40 41', *self.lines[2:]]
        row = joins(delayed + stamps, 576, 4, self.node, self.gaps)['silent'][0]
        self.assertEqual(row['returnRelativeUs'], 2)
        self.assertEqual(row['returnRelativeToQueueUs'], -8)
        for invalid in (stamps[1:], stamps + stamps[:1], stamps[:-1] + ['PCM_SUBMIT 1728 69']):
            with self.assertRaises(ValueError):
                joins(self.lines + invalid, 576, 4, self.node, self.gaps)

    def test_recovery_mode_must_match_native_evidence(self):
        self.assertIsNone(recovery([]))
        self.assertEqual(recovery(['PCM_RESUME 4 2', 'PCM_EXPIRED 1'], 4),
                         dict(mode=4, warm=2, expired=1))
        with self.assertRaises(ValueError):
            recovery(['PCM_RESUME 4 2'], 4)
        self.assertEqual(recovery(['PCM_RESUME 3 2', 'PCM_EXPIRED 1'], 3),
                         dict(mode=3, warm=2, expired=1))
        self.assertEqual(recovery(['PCM_RESUME 0 0'], 0)['mode'], 0)
        for rows in ([], ['PCM_RESUME 0 0'], ['PCM_RESUME 3 0'],
                     ['PCM_RESUME 3 1', 'PCM_RESUME 3 1', 'PCM_EXPIRED 0'],
                     ['PCM_RESUME 3 0', 'PCM_EXPIRED -1']):
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                recovery(rows, 3)

    def test_edge_trial_maps_the_next_write_to_the_preceding_seam(self):
        events = [dict(phase='start', fixedSupply=True, segmentUs=12000, requests=630)]
        events.extend(dict(phase='supply', segment=4 + k * 3, delayMs=7 + k % 4,
                           beginUs=k * 20000 + 1, endUs=k * 20000 + 11001) for k in range(208))
        data = dict(scheduleReturns=True, silent=[
            dict(frame=3 * 576, reported=False, relativeUs=-12, returnRelativeUs=-3),
            dict(frame=6 * 576, reported=False, relativeUs=-12, returnRelativeUs=1),
            dict(frame=7 * 576, reported=True, relativeUs=10, returnRelativeUs=15)])
        report = edge_trials(events, data)
        self.assertEqual(report['silentOtherSeams'], 1)
        self.assertEqual(report['delays'][0]['returnedBefore'], 1)
        self.assertEqual(report['delays'][1]['crossed'], 1)
        self.assertEqual(report['delays'][1]['trials'], 52)
        events[-1]['segment'] += 1
        with self.assertRaises(ValueError):
            edge_trials(events, data)

    def test_supply_path_separates_worker_wait_from_observed_silence(self):
        events = [dict(phase='start', workerTiming=True, supplyWriteTiming=True, requests=2),
                  dict(phase='input', segment=1, submitUs=1),
                  dict(phase='input', segment=2, submitUs=30),
                  dict(phase='supply', segment=2, endUs=29, submitUs=30)]
        lines = ['PCM_RENDER 0 576 10 50 51 52', 'PCM_RENDER 576 576 80 90 91 92',
                 'PCM_INIT 1 1 2 3 4', 'PCM_INIT 2 12 13 31 33',
                 'PCM_BLOCK oggOpus 0 1152 5 6 7', 'PCM_BLOCK oggOpus 0 1152 53 60 70',
                 'PCM_ADMIT 1152 1152 8', 'PCM_ADMIT 2304 1152 75']
        data = supply_path(events, lines, dict(silent=[]))
        self.assertEqual(data['firstAtOrAfterCallback'], {'ready': dict(trials=1, silent=0)})
        self.assertEqual(data['elapsedToStageUs']['ready']['p50'], 20)
        with self.assertRaisesRegex(ValueError, 'Reversed'):
            supply_path(events, lines[:-1] + ['PCM_ADMIT 2304 1152 81'], dict(silent=[]))
        events[-1]['submitUs'] = 31
        with self.assertRaisesRegex(ValueError, 'Mismatched'):
            supply_path(events, lines, dict(silent=[]))
