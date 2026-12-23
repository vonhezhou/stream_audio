import json
from pathlib import Path
import unittest

from scheduler_power import extract, overlap_state, report


class SystemTimingTest(unittest.TestCase):
    def test_local_timestamp_and_indeterminate_edges(self):
        line = ('2026-12-22 12:23:19.321 Df runningboardd[1:2] '
                '[anon<stream_audio_example>(501):123] Set AppNap state: '
                '<state enabled:Y active:N socket:N timer:Tier0>')
        changes = extract([line], 480)['nap']
        stamp = 1797913399321000
        self.assertEqual(changes, [dict(epochUs=stamp, pid=123, active=False, tier=0)])
        self.assertIsNone(overlap_state(changes, stamp-50, stamp))
        self.assertIsNone(overlap_state(changes, stamp+999, stamp+1100))
        self.assertIs(overlap_state(changes, stamp+1000, stamp+1100), False)
        changes.append(dict(epochUs=stamp+2000, active=True))
        self.assertIsNone(overlap_state(changes, stamp+1000, stamp+2100))
        self.assertIs(overlap_state(changes, stamp+3000, stamp+3100), True)

    def test_missing_pid_cannot_count_as_inactive(self):
        root = Path(__file__).parent/'results/2026-12-22/mixed-window-5760'
        source = json.loads((root/'power.json').read_text())
        result = report(root, source)
        self.assertEqual(json.loads(json.dumps(result)), json.loads((root/'power-report.json').read_text()))
        source['nap'] = [e for e in source['nap'] if e['pid'] != result['modes'][0]['pid']]
        with self.assertRaisesRegex(ValueError, 'Missing App Nap'):
            report(root, source)
