import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../utils/app_directories.dart';
import '../../../utils/sandbox_path_resolver.dart';
import '../../utils/multimodal_input_utils.dart';
import '../api/tool_call_cancellation.dart';
import '../tool_image.dart';
import '../tool_media.dart';

/// MCP-owned media snapshots for audio, video, and PDF tool results.
///
/// Mirrors [McpImageSnapshot] but without image decoding: bytes are stored
/// as-is with an extension derived from the declared MIME. Only files with a
/// known tool prefix in the images directory are treated as client-owned.
class McpMediaSnapshot {
  static const _audioPrefix = 'mcp_audio';
  static const _videoPrefix = 'mcp_video';
  static const _documentPrefix = 'mcp_pdf';
  static const List<String> ownedPrefixes = [
    'mcp_img',
    'mcp_audio',
    'mcp_video',
    'mcp_pdf',
    'view_image',
    'listen_audio',
    'watch_video',
    'read_pdf',
  ];

  /// Verify a cached client-owned preview before reuse.
  static Future<File?> reuseLocalFile(String uri) async {
    final file = await localFile(uri);
    if (file == null) return null;
    try {
      await file.setLastModified(DateTime.now());
      return file;
    } on FileSystemException {
      return null;
    }
  }

  static Future<String?> save(
    String data,
    String mime, {
    bool autoConvert = false,
    String conversationId = '',
  }) async {
    final cancellation = ToolCallCancellation.current;
    cancellation?.throwIfCancelled();
    try {
      final cleaned = data.replaceAll(RegExp(r'\s'), '');
      final normalized = mime.split(';').first.trim().toLowerCase();
      // Transcodgeable AV is converted before the snapshot cap, so its
      // pre-conversion payload is not subject to the verbatim 20 MiB bound
      // (the converted/store bound still applies in saveBytes).
      final convertible =
          autoConvert && (isAudioMime(normalized) || isVideoMime(normalized));
      if (!convertible &&
          cleaned.length > ((ToolImage.maxFileBytes + 2) ~/ 3) * 4) {
        return null;
      }
      final bytes = cleaned.contains('-') || cleaned.contains('_')
          ? base64Url.decode(cleaned)
          : base64Decode(cleaned);
      return await saveBytes(
        bytes,
        mime,
        autoConvert: autoConvert,
        conversationId: conversationId,
      );
    } catch (_) {
      cancellation?.throwIfCancelled();
      return null;
    }
  }

  static Future<String?> saveBytes(
    Uint8List bytes,
    String mime, {
    bool autoConvert = false,
    String conversationId = '',
  }) async {
    final cancellation = ToolCallCancellation.current;
    cancellation?.throwIfCancelled();
    var normalized = mime.split(';').first.trim().toLowerCase();
    var ext = _extensionForMime(normalized);
    if (ext == null || bytes.isEmpty) {
      return null;
    }
    if (autoConvert && (isAudioMime(normalized) || isVideoMime(normalized))) {
      // Convert before enforcing the snapshot cap: oversize MCP payloads
      // become small MP3/MP4s instead of being dropped up front.
      final converted = await ToolMedia.maybeConvert(
        bytes: bytes,
        mime: normalized,
        sourceName: 'mcp-media.$ext',
        autoConvert: true,
        conversationId: conversationId,
      );
      bytes = converted.bytes;
      normalized = converted.mime;
      ext = _extensionForMime(normalized);
    }
    if (ext == null || bytes.isEmpty || bytes.length > ToolImage.maxFileBytes) {
      return null;
    }
    try {
      final directory = await AppDirectories.getImagesDirectory();
      await directory.create(recursive: true);
      final prefix = isAudioMime(normalized)
          ? _audioPrefix
          : isVideoMime(normalized)
          ? _videoPrefix
          : _documentPrefix;
      final target = File(
        p.join(directory.path, '${prefix}_${const Uuid().v4()}.$ext'),
      );
      await target.writeAsBytes(bytes, flush: true);
      cancellation?.throwIfCancelled();
      return SandboxPathResolver.canonicalize(target.path);
    } catch (_) {
      cancellation?.throwIfCancelled();
      return null;
    }
  }

  /// Materialize a remote URL once, streaming to disk so oversize media can
  /// be transcoded before the 20 MiB snapshot cap (mirrors local files).
  static Future<String?> download(
    String url,
    String mime, {
    bool autoConvert = false,
    String conversationId = '',
  }) async {
    final cancellation = ToolCallCancellation.current;
    final normalized = mime.split(';').first.trim().toLowerCase();
    final ext = _extensionForMime(normalized);
    if (ext == null) return null;
    final hostPath = await _downloadToFile(url, ext);
    if (hostPath == null) return null;
    final temp = File(hostPath);
    try {
      final kind = isAudioMime(normalized)
          ? ToolMediaKind.audio
          : isVideoMime(normalized)
          ? ToolMediaKind.video
          : ToolMediaKind.document;
      cancellation?.throwIfCancelled();
      final read = await ToolMedia.readAndConvertFile(
        hostPath: temp.path,
        kind: kind,
        autoConvert: autoConvert,
        conversationId: conversationId,
      );
      return await saveBytes(read.bytes, read.mime);
    } catch (_) {
      cancellation?.throwIfCancelled();
      return null;
    } finally {
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {}
    }
  }

  /// Stream [url] to a temp file (512 MiB download bound, 5 min timeout).
  static Future<String?> _downloadToFile(String url, String ext) async {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        !(uri.isScheme('http') || uri.isScheme('https'))) {
      return null;
    }
    final cancellation = ToolCallCancellation.current;
    cancellation?.throwIfCancelled();
    Directory dlDir;
    try {
      final cacheDir = await AppDirectories.getCacheDirectory();
      dlDir = Directory(p.join(cacheDir.path, 'media_dl'));
    } catch (_) {
      dlDir = Directory(p.join(Directory.systemTemp.path, 'media_dl'));
    }
    await dlDir.create(recursive: true);
    final file = File(p.join(dlDir.path, 'dl_${const Uuid().v4()}.$ext'));
    final client = http.Client();
    // Temporary transport bound only; the snapshot cap applies after transcode.
    const downloadCap = 512 * 1024 * 1024;
    try {
      final bytes = await client
          .send(
            http.AbortableRequest(
              'GET',
              uri,
              abortTrigger: cancellation?.cancelled,
            ),
          )
          .then((response) async {
            if (response.statusCode < 200 ||
                response.statusCode >= 300 ||
                (response.contentLength ?? 0) > downloadCap) {
              return null;
            }
            final sink = file.openWrite(mode: FileMode.write);
            var written = 0;
            try {
              await for (final chunk in response.stream) {
                cancellation?.throwIfCancelled();
                if (written + chunk.length > downloadCap) {
                  await sink.close();
                  if (await file.exists()) await file.delete();
                  return null;
                }
                sink.add(chunk);
                written += chunk.length;
              }
              await sink.flush();
              await sink.close();
            } catch (_) {
              try {
                await sink.close();
              } catch (_) {}
              rethrow;
            }
            return written == 0 ? null : written;
          })
          .timeout(const Duration(minutes: 5));
      cancellation?.throwIfCancelled();
      if (bytes == null) {
        try {
          if (await file.exists()) await file.delete();
        } catch (_) {}
        return null;
      }
      return file.path;
    } catch (_) {
      cancellation?.throwIfCancelled();
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
      return null;
    } finally {
      client.close();
    }
  }

  static Future<Uint8List?> _fetch(
    String url, {
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final uri = Uri.tryParse(url);
    if (uri == null ||
        uri.host.isEmpty ||
        !(uri.isScheme('http') || uri.isScheme('https'))) {
      return null;
    }
    final cancellation = ToolCallCancellation.current;
    cancellation?.throwIfCancelled();
    final client = http.Client();
    try {
      final bytes = await client
          .send(
            http.AbortableRequest(
              'GET',
              uri,
              abortTrigger: cancellation?.cancelled,
            ),
          )
          .then((response) async {
            if (response.statusCode < 200 ||
                response.statusCode >= 300 ||
                (response.contentLength ?? 0) > ToolImage.maxFileBytes) {
              return null;
            }
            final buffer = BytesBuilder(copy: false);
            await for (final chunk in response.stream) {
              if (buffer.length + chunk.length > ToolImage.maxFileBytes) {
                return null;
              }
              buffer.add(chunk);
            }
            return buffer.isEmpty ? null : buffer.takeBytes();
          })
          .timeout(timeout);
      cancellation?.throwIfCancelled();
      return bytes;
    } catch (_) {
      cancellation?.throwIfCancelled();
      return null;
    } finally {
      client.close();
    }
  }

  static Future<String?> readDataUrl(
    String uri, {
    String? cacheKey,
    bool autoConvert = false,
    String conversationId = '',
  }) async {
    final cancellation = ToolCallCancellation.current;
    cancellation?.throwIfCancelled();
    try {
      if (uri.startsWith('http://') || uri.startsWith('https://')) {
        final bytes = await _fetch(uri);
        if (bytes == null) return null;
        final mime = inferMediaMimeFromSource(uri);
        if (mime.isEmpty) return null;
        cancellation?.throwIfCancelled();
        var outBytes = bytes;
        var outMime = mime;
        if (autoConvert && (isAudioMime(mime) || isVideoMime(mime))) {
          final converted = await ToolMedia.maybeConvert(
            bytes: bytes,
            mime: mime,
            sourceName: p.basename(uri),
            autoConvert: true,
            conversationId: conversationId,
          );
          outBytes = converted.bytes;
          outMime = converted.mime;
        }
        cancellation?.throwIfCancelled();
        return 'data:$outMime;base64,${base64Encode(outBytes)}';
      }
      if (uri.startsWith('data:')) {
        final mime = inferMediaMimeFromSource(uri);
        if (mime.isEmpty) return null;
        return uri;
      }
      final owned = await localFile(uri);
      final mimeFromUri = inferMediaMimeFromSource(uri);
      if (owned == null &&
          !(isAudioMime(mimeFromUri) ||
              isVideoMime(mimeFromUri) ||
              isPdfMime(mimeFromUri))) {
        return null;
      }
      final resolved = SandboxPathResolver.resolveForIo(uri);
      if (owned == null && resolved == null) return null;
      final file = owned ?? File(resolved!);
      if (!await file.exists()) return null;
      final bytes = await file.readAsBytes();
      if (bytes.isEmpty || bytes.length > ToolImage.maxFileBytes) return null;
      final mime = inferMediaMimeFromSource(file.path);
      if (mime.isEmpty) return null;
      cancellation?.throwIfCancelled();
      return 'data:$mime;base64,${base64Encode(bytes)}';
    } catch (_) {
      cancellation?.throwIfCancelled();
      return null;
    }
  }

  /// Resolve a client-owned snapshot for display or re-encoding. Only files
  /// with a known tool prefix directly inside the images directory qualify.
  static Future<File?> localFile(String uri) async {
    try {
      final path = SandboxPathResolver.resolveForIo(uri);
      if (path == null) return null;
      final name = p.basename(path);
      if (!ownedPrefixes.any((prefix) => name.startsWith('${prefix}_'))) {
        return null;
      }
      final root = await (await AppDirectories.getImagesDirectory())
          .resolveSymbolicLinks();
      final resolved = await File(path).resolveSymbolicLinks();
      if (!p.equals(p.dirname(resolved), root)) return null;
      final resolvedName = p.basename(resolved);
      if (!ownedPrefixes.any((prefix) => resolvedName.startsWith(prefix))) {
        return null;
      }
      return File(resolved);
    } catch (_) {
      return null;
    }
  }

  static String? _extensionForMime(String mime) {
    switch (mime) {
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
        return null;
    }
  }
}
