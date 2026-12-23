"""Capture only the dedicated sequence_wave AVD's emulator output."""
import argparse
from pathlib import Path

import grpc
from emulator_controller_pb2 import AudioFormat
from emulator_controller_pb2_grpc import EmulatorControllerStub

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('discovery', type=Path)
parser.add_argument('output', type=Path)
parser.add_argument('--rate', type=int, choices=(44100, 48000), default=48000)
parser.add_argument('--packets', type=Path, help='Optional timestamp (us) and stereo frame count per line')
parser.add_argument('--seconds', type=int, default=45)
args = parser.parse_args()
config = dict(line.split('=', 1) for line in args.discovery.read_text().splitlines() if '=' in line)
if config['avd.name'] != 'sequence_wave':
    parser.error('Use the dedicated sequence_wave AVD')
port = int(config['grpc.port'])
metadata = (('authorization', 'Bearer ' + config['grpc.token']),)
with grpc.insecure_channel(f'127.0.0.1:{port}') as channel:
    audio = AudioFormat(samplingRate=args.rate, channels=AudioFormat.Stereo, format=AudioFormat.AUD_FMT_S16)
    call = EmulatorControllerStub(channel).streamAudio(audio, timeout=args.seconds, metadata=metadata)
    packets = []
    with args.output.open('xb') as output:
        try:
            for packet in call:
                if packet.format != audio or len(packet.audio) % 4:
                    raise ValueError('Unexpected PCM format')
                if args.packets:
                    packets.append((packet.timestamp, len(packet.audio) // 4))
                output.write(packet.audio)
        except grpc.RpcError as error:
            if error.code() != grpc.StatusCode.DEADLINE_EXCEEDED:
                raise
        if not output.tell():
            raise ValueError('No emulator playback received')
if args.packets:
    with args.packets.open('x') as log:
        log.write('\n'.join(f'{timestamp} {frames}' for timestamp, frames in packets))
