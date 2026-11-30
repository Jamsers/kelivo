/// Pure-Dart media probes for the estimator.
///
/// Container parsing only; no platform codecs. `estimateRequestInput` can
/// size video/audio/PDF parts from their wire bytes without I/O, which keeps
/// the estimator sync for isolate and compaction call sites. Returns null on
/// unrecognized or unsupported containers so callers apply bounded defaults.
library;

import 'dart:convert';
import 'dart:typed_data';

/// Duration of an MP4/MOV file from its `mvhd` box, in seconds (timescale
/// normalized). Fast-start files keep `moov` near the front; trailing `moov`
/// is still found. Convention: `mvhd` inside `moov` is the source of truth.
double? probeVideoDurationSec(Uint8List bytes) {
  if (bytes.length < 16) return null;
  if (_ascii(bytes, 4, 8) != 'ftyp' && _ascii(bytes, 4, 8) != 'wide') {
    return null;
  }
  var pos = 0;
  var guard = 0;
  while (pos + 8 <= bytes.length && guard++ < 128) {
    final box = _readBox(bytes, pos);
    if (box == null) return null;
    final type = box.type;
    if (type == 'moov') {
      final duration = _probeMvhd(
        bytes,
        box.payloadStart,
        box.payloadStart + box.payloadLength,
      );
      if (duration != null) return duration;
    }
    if (box.header == 0) return null;
    pos = box.next;
    if (box.payloadLength == 0) return null;
  }
  return null;
}

/// Duration of a WAV file from its RIFF chunks, in seconds.
double? probeAudioDurationSec(Uint8List bytes) {
  if (bytes.length < 44) return null;
  if (_ascii(bytes, 0, 4) != 'RIFF' || _ascii(bytes, 8, 12) != 'WAVE') {
    return null;
  }
  var audioFormat = 0;
  var byteRate = 0;
  var dataBytes = 0;
  var pos = 12;
  var guard = 0;
  while (pos + 8 <= bytes.length && guard++ < 256) {
    final chunk = _readWavChunk(bytes, pos);
    if (chunk == null) return null;
    switch (chunk.type) {
      case 'fmt ':
        if (chunk.payloadLength >= 16) {
          audioFormat = _u16le(bytes, chunk.payloadStart);
          byteRate = _u32le(bytes, chunk.payloadStart + 8);
        }
      case 'data':
        dataBytes = chunk.payloadLength.clamp(0, bytes.length);
      case 'fact':
      case 'LIST':
      case 'JUNK':
      case 'PAD ':
      default:
    }
    if (chunk.header == 0) return null;
    pos = chunk.next;
    if (chunk.payloadLength == 0) return null;
  }
  if (audioFormat == 0 || byteRate <= 0 || dataBytes <= 0) {
    return null;
  }
  final duration = dataBytes / byteRate;
  if (!duration.isFinite || duration <= 0) return null;
  return duration;
}

/// Page count of a PDF by scanning its object tree markers.
///
/// Counts `/Type /Page` object dicts (`/Pages` excluded). Compressed object
/// streams are invisible to this scan; unparseable documents return null.
int? probePdfPageCount(Uint8List bytes) {
  if (bytes.length < 5 || _ascii(bytes, 0, 5) != '%PDF-') {
    return null;
  }
  var hits = 0;
  for (final pat in const ['/Type /Page', '/Type/Page']) {
    hits += _countAscii(bytes, pat);
  }
  if (hits <= 0) return null;
  return hits;
}

class _Box {
  const _Box(
    this.type,
    this.header,
    this.payloadStart,
    this.payloadLength,
    this.next,
  );
  final String type;
  final int header;
  final int payloadStart;
  final int payloadLength;
  final int next;
}

_Box? _readBox(Uint8List bytes, int pos) => _readBoxEndian(bytes, pos, false);

/// WAV chunks are id(4) + LE size(4), unlike MP4 boxes (size then type).
_Box? _readWavChunk(Uint8List bytes, int pos) {
  if (pos < 0 || pos + 8 > bytes.length) return null;
  final type = _ascii(bytes, pos, pos + 4);
  final size = _u32le(bytes, pos + 4);
  if (size > bytes.length - pos - 8) return null;
  return _Box(type, 8, pos + 8, size, pos + 8 + size);
}

_Box? _readBoxEndian(Uint8List bytes, int pos, bool le) {
  if (pos < 0 || pos + 8 > bytes.length) return null;
  final type = _ascii(bytes, pos + 4, pos + 8);
  var size = le ? _u32le(bytes, pos) : _u32be(bytes, pos);
  var header = 8;
  if (size == 1) {
    // 64-bit large size.
    if (pos + 16 > bytes.length) return null;
    final high = _u32be(bytes, pos + 8);
    final low = _u32be(bytes, pos + 12);
    if (high != 0 || low <= 0xFFFFFFFF) {
      if (high != 0) return null;
    }
    size = low;
    header = 16;
  } else if (size == 0) {
    size = bytes.length - pos;
  }
  if (size < header || pos + size > bytes.length) return null;
  return _Box(type, header, pos + header, size - header, pos + size);
}

double? _probeMvhd(Uint8List bytes, int start, int end) {
  var pos = start;
  var guard = 0;
  while (pos + 8 <= end && guard++ < 128) {
    final box = _readBox(bytes, pos);
    if (box == null || box.next > end + 1) {
      return null;
    }
    if (box.type == 'mvhd') {
      final payload = box.payloadStart;
      if (box.payloadLength < 8 || payload + 20 > bytes.length) {
        return null;
      }
      final version = bytes[payload];
      var timescale = 0;
      var duration = 0;
      if (version == 0) {
        // creation(4) mod(4) timescale(4) duration(4)
        timescale = _u32be(bytes, payload + 12);
        duration = _u32be(bytes, payload + 16);
      } else if (version == 1) {
        // creation(8) mod(8) timescale(4) duration(8)
        timescale = _u32be(bytes, payload + 20);
        final high = _u32be(bytes, payload + 24);
        final low = _u32be(bytes, payload + 28);
        if (high != 0) return null;
        duration = low;
      } else {
        return null;
      }
      if (timescale <= 0 || duration <= 0) return null;
      final seconds = duration / timescale;
      if (!seconds.isFinite || seconds <= 0) return null;
      return seconds;
    }
    if (box.header == 0) return null;
    pos = box.next;
    if (box.payloadLength == 0) return null;
  }
  return null;
}

String _ascii(Uint8List bytes, int start, int end) {
  if (start < 0 || end > bytes.length || start >= end) {
    return '';
  }
  return ascii.decode(bytes.sublist(start, end), allowInvalid: true);
}

int _countAscii(Uint8List bytes, String pat) {
  final needle = ascii.encode(pat);
  var hits = 0;
  var from = 0;
  while (true) {
    final idx = _indexOf(bytes, needle, from);
    if (idx < 0) break;
    // Exclude /Pages tree entries: /Type /Page[s] should not count.
    final after = idx + needle.length;
    if (after < bytes.length && bytes[after] == 0x73) {
      // 's' → tree entry head, skip.
    } else {
      hits++;
    }
    from = idx + needle.length;
  }
  return hits;
}

int _indexOf(Uint8List haystack, List<int> needle, int from) {
  if (needle.isEmpty || from < 0 || from >= haystack.length) return -1;
  final to = haystack.length - needle.length;
  outer:
  for (var i = from; i <= to; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) continue outer;
    }
    return i;
  }
  return -1;
}

int _u32be(Uint8List bytes, int pos) {
  return (bytes[pos] << 24) |
      (bytes[pos + 1] << 16) |
      (bytes[pos + 2] << 8) |
      bytes[pos + 3];
}

int _u32le(Uint8List bytes, int pos) {
  return bytes[pos] |
      (bytes[pos + 1] << 8) |
      (bytes[pos + 2] << 16) |
      (bytes[pos + 3] << 24);
}

int _u16le(Uint8List bytes, int pos) {
  return bytes[pos] | (bytes[pos + 1] << 8);
}
