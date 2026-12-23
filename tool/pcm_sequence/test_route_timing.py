from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from route_timing import read, slow_checks


class RouteTimingTest(unittest.TestCase):
    def test_long_main_wait_is_not_a_slow_property_query(self):
        rows = [[1, 2_000_000, 9_000_000, 50, 0, 10, 1_999_920, 10, 10],
                [2, 2_000_001, 10, 10, 3_000_000, 10, 10, 10, 10],
                [3, 2_000_002, 10, 10, 6_000_000, 10, 10, 10, 1_990_000]]
        self.assertEqual(slow_checks(rows), {'other': 1, 'layout': 1})

    def test_partial_or_impossible_trace_cannot_certify_playback(self):
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / 'probe.log'
            header = 'boundary,checkNs,mainNs,submitNs,startNs,deviceNs,rateNs,sizeNs,layoutNs'
            lines = [header] + [f'{i},100,10,10,{i*120},10,50,10,20' for i in range(1, 299)]
            path.write_text('\n'.join(lines))
            self.assertFalse(read(path)[1])
            lines += ['checks=300 empty=0', 'PASS player node: 172800 exact samples, split=576']
            path.write_text('\n'.join(lines))
            self.assertTrue(read(path)[1])
            for parts in ('10,50,10,31', '10,50,0,20', '10,50,20'):
                lines[1] = f'1,100,10,10,120,{parts}'
                path.write_text('\n'.join(lines))
                with self.assertRaises(ValueError):
                    read(path)
