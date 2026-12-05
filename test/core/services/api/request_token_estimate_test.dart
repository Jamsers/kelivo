import 'dart:convert';
import 'dart:typed_data';

import 'package:Kelivo/core/models/native_compaction.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/api/request_history_context.dart';
import 'package:Kelivo/core/services/api/request_token_estimate.dart';
import 'package:Kelivo/core/utils/token_estimator.dart';
import 'package:flutter_test/flutter_test.dart';

String _b64(Uint8List bytes) => base64Encode(bytes);

/// Minimal WAV: 1s of 8kHz mono 16-bit silence (RIFF/WAVE + fmt + data).
Uint8List _wav1s() {
  final data = Uint8List(16000);
  final bytes = Uint8List(44 + data.length);
  final bd = ByteData.sublistView(bytes);
  _writeAscii(bytes, 0, 'RIFF');
  bd.setUint32(4, 36 + data.length, Endian.little);
  _writeAscii(bytes, 8, 'WAVE');
  _writeAscii(bytes, 12, 'fmt ');
  bd.setUint32(16, 16, Endian.little);
  bd.setUint16(20, 1, Endian.little);
  bd.setUint16(22, 1, Endian.little);
  bd.setUint32(24, 8000, Endian.little);
  bd.setUint32(28, 16000, Endian.little);
  bd.setUint16(32, 2, Endian.little);
  bd.setUint16(34, 16, Endian.little);
  _writeAscii(bytes, 36, 'data');
  bd.setUint32(40, data.length, Endian.little);
  return bytes;
}

/// Minimal MP4: ftyp + moov(mvhd v0, timescale 1000, duration 9500).
Uint8List _mp4_95s() {
  final mvhdPayload = Uint8List(100);
  final bd = ByteData.sublistView(mvhdPayload);
  bd.setUint32(0, 0, Endian.big); // version/flags
  bd.setUint32(4, 0, Endian.big); // creation
  bd.setUint32(8, 0, Endian.big); // modification
  bd.setUint32(12, 1000, Endian.big); // timescale
  bd.setUint32(16, 9500, Endian.big); // duration
  final moov = _box('moov', _box('mvhd', mvhdPayload));
  final ftyp = _box('ftyp', ascii.encode('isom\x00\x00\x00\x00isomiso2'));
  final bytes = Uint8List(ftyp.length + moov.length);
  bytes.setRange(0, ftyp.length, ftyp);
  bytes.setRange(ftyp.length, bytes.length, moov);
  return bytes;
}

Uint8List _box(String type, List<int> payload) {
  final size = 8 + payload.length;
  final bytes = Uint8List(size);
  final bd = ByteData.sublistView(bytes);
  bd.setUint32(0, size, Endian.big);
  _writeAscii(bytes, 4, type);
  bytes.setRange(8, size, payload);
  return bytes;
}

void _writeAscii(Uint8List bytes, int pos, String value) {
  for (var i = 0; i < value.length; i++) {
    bytes[pos + i] = value.codeUnitAt(i);
  }
}

Uint8List _pdf(int pages) {
  final tree = List.filled(pages, '<< /Type /Page >>\n');
  final bytes = Uint8List.fromList(
    ascii.encode('%PDF-1.4\n${tree.join()}<< /Type /Pages >>\n'),
  );
  return bytes;
}

void main() {
  test('native replay metadata does not change the input estimate', () {
    final user = {'role': 'user', 'content': 'the same user text'};
    int estimate(Map item) => estimateRequestInput({
      'input': [item],
    }, ProviderKind.openai);

    expect(estimate({...user, historySourceKey: 'original'}), estimate(user));
    expect(
      estimate({
        ...user,
        historySourceKey: 'compacted',
        nativeCompactionWireKey: true,
      }),
      estimate(user),
    );
  });

  test('tool provenance is excluded only where the wire removes it', () {
    Map<String, dynamic> body({required bool tagged, bool native = false}) => {
      'input': [
        {
          'role': 'user',
          if (native) nativeCompactionWireKey: true,
          'content': [
            {
              'type': 'input_text',
              'text': 'tool result',
              if (tagged) toolSourceKey: 'tool-call-provenance',
            },
          ],
        },
      ],
    };
    final plain = estimateRequestInput(
      body(tagged: false),
      ProviderKind.openai,
    );
    expect(
      estimateRequestInput(body(tagged: true), ProviderKind.openai),
      plain,
    );
    // Canonical provider content is passed through, including nested fields
    // that happen to share a local metadata name.
    expect(
      estimateRequestInput(
        body(tagged: true, native: true),
        ProviderKind.openai,
      ),
      greaterThan(plain),
    );
  });

  group('video/audio/pdf sizing', () {
    test('base64 payload length does not scale the estimate', () {
      int estimateOf(String url) => estimateRequestInput({
        'messages': [
          {
            'role': 'user',
            'content': [
              {
                'type': 'video_url',
                'video_url': {'url': url},
              },
            ],
          },
        ],
      }, ProviderKind.google);
      final small = _b64(Uint8List(2048));
      final large = _b64(Uint8List(2048 * 64));
      expect(
        estimateOf('data:video/mp4;base64,$small'),
        estimateOf('data:video/mp4;base64,$large'),
      );
      // And the estimate matches the duration rate for a probeable MP4.
      // (Closed with a small tolerance for placeholder text.)
      final mp4 = _b64(_mp4_95s());
      final sized = estimateOf('data:video/mp4;base64,$mp4');
      final plain = estimateRequestInput({
        'messages': [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'watch'},
            ],
          },
        ],
      }, ProviderKind.google);
      expect(
        sized - plain,
        closeTo(estimateVideoTokens(ProviderKind.google, durationSec: 9.5), 10),
      );
    });

    test('audio sizes by duration, remote audio falls back', () {
      int estimateOf(String data) => estimateRequestInput({
        'messages': [
          {
            'role': 'user',
            'content': [
              {
                'type': 'input_audio',
                'input_audio': {'data': data, 'format': 'wav'},
              },
            ],
          },
        ],
      }, ProviderKind.google);
      final audioBase = estimateRequestInput({
        'messages': [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'x'},
            ],
          },
        ],
      }, ProviderKind.google);
      expect(
        estimateOf(_b64(_wav1s())) - audioBase,
        closeTo(estimateAudioTokens(ProviderKind.google, durationSec: 1.0), 10),
      );
      expect(
        estimateOf('https://example.com/a.mp3') - audioBase,
        closeTo(estimateAudioTokens(ProviderKind.google), 10),
      );
    });

    test('pdf sizes by page count, remote pdf falls back', () {
      Map<String, dynamic> body(String data) => {
        'messages': [
          {
            'role': 'user',
            'content': [
              {
                'type': 'file',
                'file': {
                  'filename': 'doc.pdf',
                  'file_data': 'data:application/pdf;base64,$data',
                },
              },
            ],
          },
        ],
      };
      final base = estimateRequestInput({
        'messages': [
          {
            'role': 'user',
            'content': [
              {'type': 'text', 'text': 'x'},
            ],
          },
        ],
      }, ProviderKind.google);
      int delta(int sized) => sized - base;
      expect(
        delta(estimateRequestInput(body(_b64(_pdf(3))), ProviderKind.google)),
        closeTo(estimatePdfTokens(ProviderKind.google, pages: 3), 10),
      );
      expect(
        delta(
          estimateRequestInput({
            'messages': [
              {
                'role': 'user',
                'content': [
                  {
                    'type': 'input_file',
                    'file_url': 'https://example.com/a.pdf',
                  },
                ],
              },
            ],
          }, ProviderKind.google),
        ),
        closeTo(estimatePdfTokens(ProviderKind.google), 10),
      );
    });

    test('gemini inline video/audio/pdf are not tokenized as text', () {
      int estimateOf(Map<String, dynamic> part) => estimateRequestInput({
        'contents': [
          {
            'role': 'user',
            'parts': [part],
          },
        ],
      }, ProviderKind.google);
      final base = estimateRequestInput({
        'contents': [
          {
            'role': 'user',
            'parts': [
              {'text': 'x'},
            ],
          },
        ],
      }, ProviderKind.google);
      expect(
        estimateOf({
              'inlineData': {'mimeType': 'video/mp4', 'data': _b64(_mp4_95s())},
            }) -
            base,
        closeTo(estimateVideoTokens(ProviderKind.google, durationSec: 9.5), 10),
      );
      expect(
        estimateOf({
              'inlineData': {'mimeType': 'audio/wav', 'data': _b64(_wav1s())},
            }) -
            base,
        closeTo(estimateAudioTokens(ProviderKind.google, durationSec: 1.0), 10),
      );
      expect(
        estimateOf({
              'inlineData': {
                'mimeType': 'application/pdf',
                'data': _b64(_pdf(2)),
              },
            }) -
            base,
        closeTo(estimatePdfTokens(ProviderKind.google, pages: 2), 10),
      );
    });
  });

  test('background compression estimates the full projected input', () async {
    final body = {
      'messages': [
        {'role': 'user', 'content': 'long text ' * 20000 + '最后一条'},
      ],
    };
    expect(
      await estimateRequestInputAsync(body, ProviderKind.openai),
      estimateRequestInput(body, ProviderKind.openai),
    );
  });
}
