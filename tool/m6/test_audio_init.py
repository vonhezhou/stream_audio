"""Match initialization events without equating report creation with a live lookup."""
import json
import unittest

from audio_init import ROOT, connection_event, summarize


class AudioInitTest(unittest.TestCase):
    def test_address_reuse_and_concurrent_processes_do_not_extend_lookup(self):
        pending = set()
        row = {}
        start = '[0xaaa] activating connection: name=com.apple.cmio.registerassistantservice'
        failed = '[0xaaa] failed to do a bootstrap look-up: xpc_error'
        invalid = '[0xaaa] invalidated after a failed init'
        connection_event(pending, row, 1, invalid, 1)
        connection_event(pending, row, 1, start, 2)
        connection_event(pending, {}, 2, invalid, 3)
        connection_event(pending, row, 1, failed, 4)
        connection_event(pending, row, 1, invalid, 5)
        connection_event(pending, row, 1, invalid, 6)
        self.assertEqual(row, dict(activationUs=2, lookupFailedUs=4, invalidatedUs=5))
        other = {}
        connection_event(pending, other, 1, start, 7)
        connection_event(pending, other, 1, '[0xaaa] activating connection: name=other', 8)
        connection_event(pending, other, 1, invalid, 9)
        self.assertEqual(other, dict(activationUs=7))

    def test_query_finished_before_playback_even_when_report_arrived_later(self):
        rows = json.loads((ROOT/'2026-12-22/audio-init.json').read_text())
        result = summarize(rows)
        self.assertEqual(len(rows), 105)
        self.assertEqual(sum(bool(r.get('hal')) for r in rows), 74)
        self.assertEqual(result['injected']['missing'], 3)
        self.assertEqual(result['noReport']['count'], 29)
        self.assertEqual(result['beforePlaying']['missing'], 0)
        during = result['duringPlayback']
        self.assertEqual((during['missing'], during['intactTags'], during['untagged']), (20, 1, 2))
        self.assertEqual(during['leadUs'], [115274, 297670])
        self.assertEqual(during['reportMinusInvalidationUs'][2], 5672942)
        rows[0]['invalidatedUs'] = rows[0]['activationUs'] - 1
        with self.assertRaisesRegex(ValueError, 'initialization timing'):
            summarize(rows)
