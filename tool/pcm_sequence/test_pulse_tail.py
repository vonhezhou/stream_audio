import struct
import unittest

from pulse_tail import compare, response


class TailTest(unittest.TestCase):
    def test_silence_is_a_result_only_with_an_intact_control(self):
        self.assertEqual(response(bytes(16)), [])
        self.assertFalse(compare([], [1], [1])['complete'])
        for args in [([], [], []), ([1], [1], [2]), ([2], [1], [1])]:
            with self.assertRaises(ValueError):
                compare(*args)

    def test_keep_signed_samples_and_zero_crossings(self):
        raw = b''.join(struct.pack('<hh', n, n) for n in (0, -7, 0, 9, 0))
        self.assertEqual(response(raw), [-7, 0, 9])
        for damaged in (b'', raw[:-1], raw+struct.pack('<hh', 1, 2)):
            with self.assertRaises(ValueError):
                response(damaged)


class TimingTest(unittest.TestCase):
    def test_delayed_and_missing_tail_are_distinct_failures(self):
        from pulse_tail_timing import inspect
        ref = [-1, 0, 0, 0, 2, 3]
        self.assertTrue(inspect(ref, ref)['equal'])
        delayed = inspect(ref, [-1, 0, 0, 0, 0, 2, 3])
        self.assertFalse(delayed['equal'])
        self.assertEqual(delayed['tailPeak'], 3)
        self.assertEqual(delayed['delayedFrames'], 1)
        for damaged in ([-1, 0, 0, 0, 1, 2, 3], [-1, 0, 0, 0, 0, 1, 3]):
            self.assertIsNone(inspect(ref, damaged)['delayedFrames'])
        partial = inspect(ref, ref[:-1])
        self.assertFalse(partial['equal'])
        self.assertEqual(partial['tailPeak'], 2)
        with self.assertRaises(ValueError):
            inspect(ref, [1, 0, 0, 0, 2, 3])


class FallbackTest(unittest.TestCase):
    def test_different_gaps_never_turn_missing_response_into_success(self):
        from pulse_fallback import diagnose
        ref = [3, -2, 0, 1, -1]
        controls = [[], ref, ref]
        delayed = ref[:4] + [0, 0] + ref[4:]
        result = diagnose([[], delayed, ref], controls)
        self.assertTrue(result['samePlain'])
        self.assertFalse(result['exact'])
        self.assertEqual(result['extended'], [dict(prefix=4, gap=2), dict(prefix=5, gap=None)])
        with self.assertRaises(ValueError):
            diagnose([[], delayed, ref], [[], ref, delayed])
        for damaged in [delayed[:-1], delayed[:-1]+[2], ref[:-1]]:
            with self.assertRaises(ValueError):
                diagnose([[], delayed, damaged], controls)
