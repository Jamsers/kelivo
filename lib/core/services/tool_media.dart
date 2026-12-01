import 'dart:io';
import 'dart:typed_data';

import '../utils/multimodal_input_utils.dart';
import 'tool_image.dart';

enum ToolMediaKind { audio, video, document }

/// Bounded media snapshot reads for workspace tool results (audio, video,
/// PDF). Mirrors [ToolImage] limits without image decoding.
abstract final class ToolMedia {
  static const maxFileBytes = ToolImage.maxFileBytes;

  static Future<Uint8List> readBytes(String hostPath) async {
    if (await FileSystemEntity.type(hostPath) != FileSystemEntityType.file) {
      throw const ToolImageException(
        'Media path must refer to an existing file',
      );
    }
    final handle = await File(hostPath).open();
    try {
      if (await handle.length() > maxFileBytes) {
        throw const ToolImageException('Media exceeds the 20 MiB file limit');
      }
      final bytes = await handle.read(maxFileBytes + 1);
      if (bytes.length > maxFileBytes) {
        throw const ToolImageException('Media exceeds the 20 MiB file limit');
      }
      return bytes;
    } finally {
      await handle.close();
    }
  }

  /// Validate [bytes] for [kind] and return its normalized MIME. [source] is
  /// a file path or URL whose extension names the format; PDF magic is
  /// checked from bytes because extensions can mislead.
  static String validate({
    required Uint8List bytes,
    required ToolMediaKind kind,
    required String source,
  }) {
    if (bytes.isEmpty) {
      throw const ToolImageException('Media is empty');
    }
    if (bytes.length > maxFileBytes) {
      throw const ToolImageException('Media exceeds the 20 MiB file limit');
    }
    final mime = inferMediaMimeFromSource(source);
    switch (kind) {
      case ToolMediaKind.audio:
        if (!isAudioMime(mime)) {
          throw const ToolImageException(
            'Unsupported audio. Use WAV, MP3, M4A, AAC, FLAC, OGG, OPUS, AIFF, or PCM.',
          );
        }
        return mime;
      case ToolMediaKind.video:
        if (!isVideoMime(mime)) {
          throw const ToolImageException(
            'Unsupported video. Use MP4, MPG, MOV, AVI, MKV, WEBM, or 3GP.',
          );
        }
        return mime;
      case ToolMediaKind.document:
        final isPdf = isPdfMime(mime) && _looksLikePdf(bytes);
        if (!isPdf) {
          throw const ToolImageException('Unsupported PDF document.');
        }
        return 'application/pdf';
    }
  }

  static bool _looksLikePdf(Uint8List bytes) =>
      bytes.length >= 4 &&
      bytes[0] == 0x25 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x44 &&
      bytes[3] == 0x46;

  /// File extension for a validated MIME (no dot).
  static String extensionForMime(String mime) {
    switch (mime.split(';').first.trim().toLowerCase()) {
      case 'audio/wav':
      case 'audio/x-wav':
      case 'audio/wave':
        return 'wav';
      case 'audio/mpeg':
      case 'audio/mp3':
        return 'mp3';
      case 'audio/mp4':
      case 'audio/x-m4a':
        return 'm4a';
      case 'audio/aac':
        return 'aac';
      case 'audio/flac':
      case 'audio/x-flac':
        return 'flac';
      case 'audio/ogg':
      case 'audio/oga':
        return 'ogg';
      case 'audio/opus':
        return 'opus';
      case 'audio/aiff':
      case 'audio/x-aiff':
        return 'aiff';
      case 'audio/pcm':
      case 'audio/pcm16':
        return 'pcm';
      case 'video/mp4':
        return 'mp4';
      case 'video/mpeg':
        return 'mpg';
      case 'video/quicktime':
        return 'mov';
      case 'video/x-msvideo':
        return 'avi';
      case 'video/x-matroska':
        return 'mkv';
      case 'video/webm':
        return 'webm';
      case 'video/3gpp':
        return '3gp';
      case 'application/pdf':
        return 'pdf';
      default:
        return 'bin';
    }
  }
}
