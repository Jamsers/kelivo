import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../utils/app_directories.dart';
import '../../utils/media_av_converter.dart';
import '../utils/multimodal_input_utils.dart';
import 'api/tool_call_cancellation.dart';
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

  /// Read a local AV file, converting it before the size cap when enabled.
  ///
  /// The composer converts whole files on disk (no pre-cap); doing the same
  /// here keeps oversize workspace videos conveyable instead of failing with
  /// "exceeds the 20 MiB file limit" before the converter ever runs. The
  /// original file stays untouched. Verbatim (converted/compliant/absent)
  /// reads enforce the cap via [readBytes].
  static Future<({Uint8List bytes, String mime})> readAndConvertFile({
    required String hostPath,
    required ToolMediaKind kind,
    required bool autoConvert,
    required String conversationId,
  }) async {
    final declaredMime = inferMediaMimeFromSource(hostPath);
    final categoryOk = switch (kind) {
      ToolMediaKind.audio => isAudioMime(declaredMime),
      ToolMediaKind.video => isVideoMime(declaredMime),
      ToolMediaKind.document => isPdfMime(declaredMime),
    };
    if (!categoryOk) {
      final bytes = await readBytes(hostPath);
      return (
        bytes: bytes,
        mime: validate(bytes: bytes, kind: kind, source: hostPath),
      );
    }
    if (autoConvert &&
        (isAudioMime(declaredMime) || isVideoMime(declaredMime))) {
      ToolCallCancellation.current?.throwIfCancelled();
      final cancellation = ToolCallCancellation.current;
      final unregister = cancellation?.onCancel(
        () => MediaAvConverter.cancel(hostPath),
      );
      late final ({String path, String mime, String fileName})? converted;
      try {
        converted = await MediaAvConverter.convert(
          hostPath,
          p.basename(hostPath),
          declaredMime,
          await AppDirectories.getUploadDirectory(),
          conversationId: conversationId,
        );
      } finally {
        unregister?.call();
      }
      cancellation?.throwIfCancelled();
      if (converted != null && !MediaAvConverter.isCancelled(hostPath)) {
        final out = await readBytes(converted.path);
        return (bytes: out, mime: converted.mime);
      }
    }
    final bytes = await readBytes(hostPath);
    return (
      bytes: bytes,
      mime: validate(bytes: bytes, kind: kind, source: hostPath),
    );
  }

  /// Bring audio/video bytes to the composer auto-convert target (mono MP3 /
  /// 540p MP4) when [autoConvert] is on. PDFs and compliant/absent-converter
  /// inputs return verbatim; converter failure never fails the tool call.
  static Future<({Uint8List bytes, String mime})> maybeConvert({
    required Uint8List bytes,
    required String mime,
    required String sourceName,
    required bool autoConvert,
    required String conversationId,
  }) async {
    final normalized = mime.split(';').first.trim().toLowerCase();
    if (!autoConvert ||
        bytes.isEmpty ||
        !(isAudioMime(normalized) || isVideoMime(normalized))) {
      return (bytes: bytes, mime: normalized);
    }
    ToolCallCancellation.current?.throwIfCancelled();
    final ext = extensionForMime(normalized);
    final baseName = sourceName.trim().isEmpty ? 'media' : sourceName.trim();
    final fileName = p.extension(baseName).isEmpty
        ? '$baseName.$ext'
        : p.basename(baseName);
    File? source;
    try {
      final cacheDir = await AppDirectories.getCacheDirectory();
      final srcDir = Directory(p.join(cacheDir.path, 'media_src'));
      await srcDir.create(recursive: true);
      source = File(p.join(srcDir.path, 'src_${const Uuid().v4()}.$ext'));
      await source.writeAsBytes(bytes);
      final cancellation = ToolCallCancellation.current;
      final unregister = cancellation?.onCancel(
        () => MediaAvConverter.cancel(source!.path),
      );
      late final ({String path, String mime, String fileName})? converted;
      try {
        converted = await MediaAvConverter.convert(
          source.path,
          fileName,
          normalized,
          await AppDirectories.getUploadDirectory(),
          conversationId: conversationId,
        );
      } finally {
        unregister?.call();
      }
      cancellation?.throwIfCancelled();
      if (converted == null || MediaAvConverter.isCancelled(source.path)) {
        return (bytes: bytes, mime: normalized);
      }
      final out = await File(converted.path).readAsBytes();
      if (out.isEmpty || out.length > maxFileBytes) {
        return (bytes: bytes, mime: normalized);
      }
      return (bytes: out, mime: converted.mime);
    } catch (_) {
      // A cancelled conversion must still surface; every converter failure
      // (missing ffmpeg, undecodable stream) falls back to verbatim bytes.
      ToolCallCancellation.current?.throwIfCancelled();
      return (bytes: bytes, mime: normalized);
    } finally {
      try {
        await source?.delete();
      } catch (_) {}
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
