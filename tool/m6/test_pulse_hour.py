import unittest

from pulse_hour import summarize


class PulseHourTest(unittest.TestCase):
    def setUp(self):
        self.rows = [dict(completed=i, pid=1, serverPid=2, elapsedMs=384*i,
                          outputs=1, marks=i, decoders=min(i+1, 9600),
                          rssBytes=2**26, footprintBytes=2**24, serverFootprintBytes=2**22)
                     for i in range(30, 9601, 30)]
        del self.rows[-1]['footprintBytes'], self.rows[-1]['serverFootprintBytes']

    def test_distinct_processes_and_final_drain(self):
        trends = summarize(self.rows)['trendsMiB']
        self.assertEqual(trends['footprintBytes']['fiveMinuteMediansFromMinute5'], [16]*11)
        self.assertEqual(trends['serverFootprintBytes']['steadyMax'], 4)

    def test_reject_partial_or_mixed_runs(self):
        for rows in (self.rows[:-1], self.rows[:3]+self.rows[4:]):
            with self.assertRaises(ValueError):
                summarize(rows)
        for key, value in [('serverPid', 3), ('outputs', 2), ('decoders', 9601),
                           ('marks', 9599), ('elapsedMs', 2000000)]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                summarize(self.rows[:-1]+[dict(self.rows[-1], **{key: value})])
