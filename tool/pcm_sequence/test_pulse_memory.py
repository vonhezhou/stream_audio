import json
from pathlib import Path
import tempfile
import unittest

from pulse_memory_report import flutter, native


class PulseMemoryTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)

    def test_monitor_gap_and_wrong_boundary_are_not_complete(self):
        events = [json.dumps(dict(completed=n, pid=32, outputs=1, marks=n, decoders=n,
                                  elapsedMs=n*384)) for n in range(30, 2401, 30)]
        events.append('All tests passed!')
        log = self.root / 'flutter.log'
        log.write_text('\n'.join(events))
        usage = self.root / 'usage.txt'
        samples = [f'{n//60}:{n%60} 0:01.2 1024 1048576' for n in range(10, 921, 10)]
        usage.write_text('\n'.join(samples))
        self.assertEqual(flutter(self.root, False)['windows'][1]['medianFootprintMiB'], 1)
        usage.write_text('\n'.join(samples[:50] + samples[51:]))
        with self.assertRaisesRegex(ValueError, 'sampling'):
            flutter(self.root, False)
        log.write_text('\n'.join(events).replace('"marks": 2400', '"marks": 2399'))
        with self.assertRaisesRegex(ValueError, 'boundary'):
            flutter(self.root, False)

    def test_hour_transition_and_missing_tail(self):
        events = [json.dumps(dict(completed=n, pid=32, outputs=1, marks=n, decoders=n,
                                  elapsedMs=n*384)) for n in range(30, 9601, 30)]
        (self.root / 'flutter.log').write_text('\n'.join([*events, 'All tests passed!']))
        usage = self.root / 'usage.txt'
        samples = [f'{n//60:02}:{n%60:02} 1:00.00 1024 1048576' for n in range(10, 3600, 10)]
        samples += [f'01:{n//60:02}:{n%60:02} 1:00.50 2048 2097152' for n in range(0, 81, 10)]
        usage.write_text('\n'.join(samples))
        report = flutter(self.root, False, 9600)
        self.assertEqual(report['samples'], 368)
        self.assertEqual(report['windows'][-1]['samples'], 30)
        usage.write_text('\n'.join(samples[:-8]))
        with self.assertRaisesRegex(ValueError, 'sampling'):
            flutter(self.root, False, 9600)

    def test_native_must_drain_and_stay_within_capacity(self):
        log = self.root / 'cycle5.csv'
        rows = ['pollMs,playedSeconds,writes,returnedBytes,elapsedMs,pendingPolls,polls,footprintBytes']
        rows += [f'5,{n},{n*50},{n*96000},{n*1000},0,{n*200},1048576' for n in range(10, 481, 10)]
        log.write_text('\n'.join(rows))
        self.assertEqual(native(log, 5)['returnedBytes'], 46080000)
        for before, after in [('10,500,', '10,526,'), ('480,24000,', '480,24001,')]:
            log.write_text('\n'.join(rows).replace(before, after))
            with self.assertRaises(ValueError):
                native(log, 5)
        log.write_text('\n'.join(rows[:-1]))
        with self.assertRaisesRegex(ValueError, 'sampling'):
            native(log, 5)
