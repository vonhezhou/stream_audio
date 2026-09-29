import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:stream_audio/stream_audio.dart';

import 'fixtures/pcm_tone.dart';

void main() => runApp(const MaterialApp(home: StreamAudioExample()));

class StreamAudioExample extends StatefulWidget {
  const StreamAudioExample({super.key});
  @override
  State<StreamAudioExample> createState() => _StreamAudioExampleState();
}

class _StreamAudioExampleState extends State<StreamAudioExample> {
  StreamAudioPlayer? _player;
  AudioStream? _stream;
  bool _running = false;
  bool _jitter = false;
  String _format = 'PCM';
  String _status = 'Choose a format and play the generated test tone.';

  void _show(String status) {
    if (mounted) {
      setState(() {
        _status = status;
      });
    }
  }

  Future<void> _play() async {
    setState(() {
      _running = true;
    });
    StreamSubscription<AudioSnapshot>? subscription;
    try {
      final player = await StreamAudioPlayer.create();
      _player = player;
      if (!mounted) {
        await player.dispose();
        return;
      }
      final stream = await player.start(
        AudioStreamConfig(
          input: switch (_format) {
            'MP3' => const Mp3Input(),
            'AAC-ADTS' => const AdtsInput(),
            _ => PcmInput(sampleRate: 24000, channels: 1),
          },
        ),
      );
      _stream = stream;
      subscription = stream.snapshots.listen(
        (s) => _show(
          '${s.state.name} · position ${s.position.inMilliseconds} ms · buffered ${s.buffered.inMilliseconds} ms',
        ),
      );
      final data = _format == 'PCM'
          ? pcmTone(frames: 72000)
          : (await rootBundle.load(
              'assets/audio/tone.${_format == 'MP3' ? 'mp3' : 'aac'}',
            )).buffer.asUint8List();
      final random = Random(42);
      for (var offset = 0; offset < data.length;) {
        final end = min(data.length, offset + 1 + random.nextInt(4096));
        await stream.write(Uint8List.sublistView(data, offset, end));
        offset = end;
        if (_jitter) {
          await Future<void>.delayed(
            Duration(milliseconds: random.nextInt(180)),
          );
        }
      }
      await stream.endInput();
      final result = await stream.done;
      _show(
        '${result.outcome.name} · ${stream.snapshot.position.inMilliseconds} ms${result.error == null ? '' : '\n${result.error}'}',
      );
    } catch (error) {
      _show('$error');
    } finally {
      await subscription?.cancel();
      await _player?.dispose();
      _player = null;
      _stream = null;
      if (mounted) {
        setState(() {
          _running = false;
        });
      }
    }
  }

  Future<void> _togglePause() async {
    final stream = _stream;
    if (stream == null) return;
    try {
      if (stream.snapshot.state == AudioState.paused) {
        await stream.resume();
      } else {
        await stream.pause();
      }
    } catch (error) {
      _show('$error');
    }
  }

  @override
  void dispose() {
    unawaited(_player?.dispose());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('stream_audio')),
    body: Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(_status),
          const SizedBox(height: 24),
          DropdownButton<String>(
            value: _format,
            items: [
              'PCM',
              'MP3',
              'AAC-ADTS',
            ].map((f) => DropdownMenuItem(value: f, child: Text(f))).toList(),
            onChanged: _running
                ? null
                : (value) => setState(() {
                    _format = value!;
                  }),
          ),
          SwitchListTile(
            title: const Text('Simulate irregular input'),
            value: _jitter,
            onChanged: _running
                ? null
                : (v) => setState(() {
                    _jitter = v;
                  }),
          ),
          Wrap(
            spacing: 12,
            children: [
              FilledButton(
                onPressed: _running ? null : _play,
                child: const Text('Play'),
              ),
              OutlinedButton(
                onPressed: _running ? _togglePause : null,
                child: Text(
                  _stream?.snapshot.state == AudioState.paused
                      ? 'Resume'
                      : 'Pause',
                ),
              ),
              OutlinedButton(
                onPressed: _running
                    ? () async {
                        await _stream?.stop();
                      }
                    : null,
                child: const Text('Stop'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}
