"""Recheck the local Ogg / MP3 / ADTS handoff study including CoreAudio order."""
import gzip
import json
from pathlib import Path
import sys

from converter_clock import markers, load_events
from sequence_timing import correlate


def analyze(root):
    traces = load_events(root/'events-us.txt.gz')
    result = {}
    for trigger in ('lead', 'adts', 'paired'):
        directory = root/(trigger+'-320')
        records = list(map(json.loads, (directory/'playback.jsonl').read_text().splitlines()))
        with gzip.open(directory/'stderr.log.gz', 'rt') as stream:
            report = correlate(records, stream.read().splitlines())
        status = int((directory/'exit-code').read_text())
        if (report['trigger'] != trigger or report['batches'] != 33
                or status != int(report['playbackFailed']) or bool(status) != bool(report['gaps'])):
            raise ValueError('Unexpected trigger, length or playback status')
        starts, notices = markers(traces.pop(records[0]['pid']), report['batches'])
        for trial in report['trials']:
            index = trial['segment']
            trial['mp3NoticeMinusAdtsStartUs'] = notices[index]-starts[index+1]
        result[trigger] = dict(exitCode=status, blocks=report['blocks'], gaps=report['gaps'],
                               trials=report['trials'], details=report['details'])
    if traces:
        raise ValueError('Unexpected process')
    return result


if __name__ == '__main__':
    print(json.dumps(analyze(Path(sys.argv[1])), indent=2))
