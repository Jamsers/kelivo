import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import '../../providers/settings_provider.dart';
import '../../utils/media_probe.dart';
import '../../utils/token_estimator.dart';
import 'request_history_context.dart';

Future<int> estimateRequestInputAsync(
  Map<String, dynamic> body,
  ProviderKind kind,
) => Isolate.run(() => estimateRequestInput(body, kind));

/// Counts the actual wire projection, including tools, but never tokenizes
/// base64 image/video/audio/PDF bytes as text. Call after the existing
/// image planner.
int estimateRequestInput(Map<String, dynamic> body, ProviderKind kind) {
  final wire = RequestHistoryContext.stripSources(body);
  var images = 0;
  var mediaTokens = 0;
  Uint8List? decodeDataUri(String? value) {
    if (value == null || value.isEmpty) return null;
    var encoded = value;
    final marker = encoded.indexOf(';base64,');
    if (marker >= 0) encoded = encoded.substring(marker + 8);
    if (encoded.startsWith('data:')) return null;
    try {
      return base64Decode(encoded);
    } on FormatException {
      return null;
    }
  }

  dynamic countable(dynamic value) {
    if (value is List) return value.map(countable).toList();
    if (value is! Map) return value;
    final type = value['type'];
    // Encrypted state is not text tokens. Callers need a provider measurement
    // for a complete native-context count; never tokenize its base64 payload.
    if (type == 'compaction') return '[opaque native context]';
    final inline = value['inline_data'] ?? value['inlineData'];
    final inlineMime = inline is Map
        ? (inline['mime_type'] ?? inline['mimeType'] ?? '').toString()
        : '';
    final file = value['file'];
    final fileMime = file is Map
        ? (file['mime_type'] ?? file['mimeType'] ?? file['mime'] ?? '')
              .toString()
        : '';
    final videoUrl = value['video_url'];
    final url = videoUrl is Map ? videoUrl['url']?.toString() : null;
    final fileName = file is Map
        ? (file['filename'] ?? file['fileName'] ?? '').toString()
        : '';
    if (type == 'image' ||
        type == 'image_url' ||
        type == 'input_image' ||
        inlineMime.startsWith('image/')) {
      images++;
      return '[image]';
    }
    final pdfMime =
        inlineMime == 'application/pdf' ||
        fileMime == 'application/pdf' ||
        fileName.toLowerCase().endsWith('.pdf');
    if (type == 'input_file' ||
        (type == 'file' && file is Map && pdfMime) ||
        type == 'document' ||
        pdfMime) {
      final bytes = decodeDataUri(
        file is Map
            ? (file['file_data'] ?? file['data'] ?? file['file_url'])
                  ?.toString()
            : inline is Map
            ? (inline['data'] ?? inline['fileData'])?.toString()
            : value['source'] is Map
            ? (value['source']['data'] as Object?)?.toString()
            : null,
      );
      mediaTokens += estimatePdfTokens(
        kind,
        pages: bytes == null ? null : probePdfPageCount(bytes),
      );
      return '[pdf]';
    }
    if (type == 'video_url' || inlineMime.startsWith('video/')) {
      final bytes = decodeDataUri(
        url ?? (inline is Map ? inline['data']?.toString() : null),
      );
      mediaTokens += estimateVideoTokens(
        kind,
        durationSec: bytes == null ? null : probeVideoDurationSec(bytes),
      );
      return '[video]';
    }
    if (type == 'input_audio' || inlineMime.startsWith('audio/')) {
      final audio = value['input_audio'];
      final bytes = decodeDataUri(
        audio is Map
            ? audio['data']?.toString()
            : inline is Map
            ? inline['data']?.toString()
            : null,
      );
      mediaTokens += estimateAudioTokens(
        kind,
        durationSec: bytes == null ? null : probeAudioDurationSec(bytes),
      );
      return '[audio]';
    }
    return {
      for (final entry in value.entries)
        entry.key.toString(): countable(entry.value),
    };
  }

  final input = {
    for (final key in [
      'messages',
      'input',
      'contents',
      'system',
      'instructions',
      'systemInstruction',
      'system_instruction',
      'tools',
      'functions',
    ])
      if (wire[key] != null) key: countable(wire[key]),
  };
  return estimateTokens(jsonEncode(input)) +
      images * estimateImageTokens(kind) +
      mediaTokens;
}

/// Read the provider-normalized output reservation from the actual request.
int normalizedRequestOutputReserve(
  Map<String, dynamic> body,
  int? modelMaximum,
) {
  final generation = body['generationConfig'];
  final raw =
      body['max_completion_tokens'] ??
      body['max_output_tokens'] ??
      body['max_tokens'] ??
      (generation is Map ? generation['maxOutputTokens'] : null);
  final configured = raw is num
      ? raw.toInt()
      : int.tryParse(raw?.toString() ?? '');
  if (configured != null && configured > 0) return configured;
  return modelMaximum == null ? 4096 : modelMaximum.clamp(1, 4096);
}
