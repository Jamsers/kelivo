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
      if (cleaned.length > ((ToolImage.maxFileBytes + 2) ~/ 3) * 4) {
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

  /// Materialize a remote URL once. The caller-supplied [mime] names the
  /// expected category; download aborts when the payload exceeds the cap.
  static Future<String?> download(
    String url,
    String mime, {
    bool autoConvert = false,
    String conversationId = '',
  }) async {
    final cancellation = ToolCallCancellation.current;
    try {
      final bytes = await _fetch(url);
      if (bytes == null) return null;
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

  static Future<String?> readDataUrl(String uri, {String? cacheKey}) async {
    final cancellation = ToolCallCancellation.current;
    cancellation?.throwIfCancelled();
    try {
      if (uri.startsWith('http://') || uri.startsWith('https://')) {
        final bytes = await _fetch(uri);
        if (bytes == null) return null;
        final mime = inferMediaMimeFromSource(uri);
        if (mime.isEmpty) return null;
        cancellation?.throwIfCancelled();
        return 'data:$mime;base64,${base64Encode(bytes)}';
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
