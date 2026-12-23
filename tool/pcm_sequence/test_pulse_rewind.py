import unittest

from pulse_rewind import compare, prefilled_frames, rewind_frames


def trace():
    lines = []
    for initial, pause, resume in [(32, 4, 8), (12, 24, 4)]:
        for event, size in [('end of underrun', initial), ('corking', pause),
                            ('end of underrun', resume)]:
            lines.append(f'[null-sink] Requesting rewind due to {event}')
            if event == 'corking':
                lines.append(f'[null-sink] Have to rewind {size//2} bytes on implementor.')
            lines.append(f'[null-sink] module-null-sink.c: Rewound {size} bytes.')
            lines.append('[null-sink] module-null-sink.c: Rewound 100 bytes.')
    return '\n'.join(lines)


class RewindTest(unittest.TestCase):
    def test_withdrawal_uses_mono_cursor_and_signed_stereo_gap(self):
        rows = []
        for channel in range(2):
            rows.extend([dict(channel=channel, round=0, start=9, frozen=None, gapFrames=1),
                         dict(channel=channel, round=0, start=4, frozen=94, before=100,
                              gapFrames=-5)])
        rows[-1].update(start=3, frozen=95, gapFrames=-4)
        result = list(compare(rows, trace()))
        self.assertEqual([(r['startResidual'], r['gapResidual'], r['cursorResidual'])
                          for r in result], [(0, 0, None), (0, 0, 0), (0, 0, None), (-1, 1, 1)])

    def test_reject_incomplete_or_conflicting_trace(self):
        for log in [trace().replace('12 bytes on implementor', '10 bytes on implementor'),
                    trace().replace('Rewound 32', 'Rewound 31'),
                    trace().split('due to corking')[0]]:
            with self.assertRaises(ValueError):
                rewind_frames(log)

    def test_prefilled_start_coalesces_requests_and_excludes_close(self):
        def log(tokens):
            labels = {'C': 'due to corking', 'U': 'due to end of underrun',
                      'P': 'Have to rewind 8 bytes on implementor'}
            return '\n'.join('[null-sink] '+labels.get(t, f'module-null-sink.c: Rewound {t} bytes')
                             for t in tokens.split())

        pair = 'C U U 12 U 4 C P 16 U 8 100 C U U 20 C P 16 100 C U U 24 100'
        self.assertEqual(prefilled_frames(log(pair)), [4, 4, 2, 5, 4, 6])
        for bad in [pair.replace('P 16', 'P 12'), pair.replace('U 8', 'U 7'),
                    pair.replace('U 8 100', 'U 100'), pair[:-4], pair+' C']:
            with self.assertRaises(ValueError):
                prefilled_frames(log(bad))
