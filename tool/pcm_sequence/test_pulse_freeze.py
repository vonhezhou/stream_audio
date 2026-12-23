import unittest

import numpy as np

from pulse_freeze import analyze, analyze_three
from pulse_native_freeze import summary


class ThreeStreamTest(unittest.TestCase):
    def setUp(self):
        source = np.arange(1, 24001, dtype=np.int16)
        parts = [source[12000:], np.r_[source[4800:12000], source[19200:]], source[4800:19200]]
        signal = np.concatenate([np.r_[source[:4800], 0, part, 0] for part in parts])
        self.raw = np.column_stack([signal, signal])
        self.log = '\n'.join(f'PULSE_THREE round=0 removed={i} frozen=4800 returnedBytes=9400 '
                             f'prefixBytes=200 drainedBytes={part.size * 2}'
                             for i, part in enumerate(parts))

    def test_recovery_must_match_both_channels_and_device(self):
        self.assertTrue(all(r['passed'] for r in analyze_three(self.raw, self.log, 1)))
        rows = analyze_three(self.raw, self.log.replace('prefixBytes=200', 'prefixBytes=198'), 1)
        self.assertTrue(all(r['monitorPassed'] and not r['devicePassed'] for r in rows))

    def test_server_rewinds_explain_only_exact_samples_and_leave_wave_failed(self):
        runs = np.split(self.raw, np.flatnonzero(self.raw[:, 0] == 0)[:-1] + 1)
        shifted = np.concatenate([np.r_[r[2:-1], [[4801, 4801], [0, 0]]] if not i % 2
                                  else r[3:] for i, r in enumerate(runs)])
        frames = [2, 1, 3] * 3
        rows = analyze_three(shifted, self.log, 1, rewinds=frames)
        self.assertTrue(all(r['rewindMatches'] and not r['passed'] for r in rows))
        for damaged in (np.delete(shifted, 10, axis=0), np.insert(shifted, 10, shifted[10], axis=0)):
            self.assertFalse(analyze_three(damaged, self.log, 1, rewinds=frames)[0]['rewindMatches'])
        with self.assertRaises(ValueError):
            analyze_three(shifted, self.log, 1, rewinds=frames[:-1])
        wrong = [2, 1, 4] + frames[3:]
        self.assertFalse(analyze_three(shifted, self.log, 1, rewinds=wrong)[0]['rewindMatches'])
        shifted[5100, 1] += 1
        rows = analyze_three(shifted, self.log, 1, rewinds=frames)
        self.assertEqual([r['channel'] for r in rows if not r['rewindMatches']], [1])

    def test_reject_lost_repeated_or_withdrawn_frames(self):
        # 删去中段后，首段剩余与尾段之间必须直接从帧 12000 跳到 19201。
        join = 4800 + 1 + 12000 + 1 + 4800 + 1 + 7200
        for raw in (np.delete(self.raw, join, axis=0), np.insert(self.raw, join, self.raw[join], axis=0)):
            self.assertFalse(analyze_three(raw, self.log, 1)[1]['passed'])
        self.raw[join, 1] = 12001
        rows = analyze_three(self.raw, self.log, 1)
        self.assertTrue(rows[1]['passed'])
        self.assertFalse(rows[4]['passed'])


class FreezeTest(unittest.TestCase):
    def check(self, offset=0, cursor=4800, leak=False, device=None):
        source = np.arange(1, 24001, dtype=np.int16)
        silence = np.zeros(3000, dtype=np.int16)
        before = np.r_[source[:4800], silence]
        runs = np.r_[before, source[4800:], silence, before, source[4800+offset:]]
        stereo = np.column_stack([runs, runs])
        if leak:
            stereo[-1, 1] = -15000
        log = ('PULSE_FREEZE withdraw=false positionUs=90000 frozen=null\n'
               f'PULSE_FREEZE withdraw=true positionUs=90000 frozen={cursor}')
        if device is None:
            return analyze(stereo, log)
        return analyze(stereo, log+'\n'+device, rounds=1)

    def test_missing_or_repeated_frame_when_withdrawing(self):
        self.assertTrue(all(r['passed'] for r in self.check()))
        for delta in (-1, 1):
            row = self.check(delta, 4800 + delta)[1]
            self.assertEqual(row['gapFrames'], delta)
            self.assertFalse(row['passed'])

    def test_wrong_cursor_and_removed_audio_are_independent_failures(self):
        self.assertFalse(self.check(cursor=4801)[1]['passed'])
        self.assertEqual([r['passed'] for r in self.check(leak=True)], [True, True, True, False])

    def test_monitor_continuity_cannot_hide_incomplete_device_drain(self):
        log = ('PULSE_DEVICE round=0 withdraw=false returnedBytes=48000 prefixBytes=0 drainedBytes=0\n'
               'PULSE_DEVICE round=0 withdraw=true returnedBytes=9000 prefixBytes=600 drainedBytes=38400')
        self.assertTrue(all(row['passed'] for row in self.check(device=log)))
        odd = log.replace('9000 prefixBytes=600', '9600 prefixBytes=1')
        self.assertFalse(self.check(device=odd)[1]['device']['passed'])
        bad = self.check(device=log.replace('38400', '38398'))
        self.assertEqual(summary(bad), dict(rows=4, device=1, monitor=4))
        self.assertTrue(bad[1]['monitorPassed'])
        shifted = self.check(offset=1, device=log)[1]
        self.assertTrue(shifted['device']['passed'])
        self.assertFalse(shifted['monitorPassed'])
        self.assertFalse(shifted['passed'])
        self.assertFalse(bad[1]['device']['passed'])
        self.assertFalse(bad[1]['passed'])
        with self.assertRaisesRegex(ValueError, 'Incomplete device'):
            self.check(device=log.splitlines()[0])
        with self.assertRaisesRegex(ValueError, 'out of order'):
            self.check(device=log.replace('round=0', 'round=1'))
