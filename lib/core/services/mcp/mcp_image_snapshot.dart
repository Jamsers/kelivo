import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../utils/app_directories.dart';
import '../../../utils/sandbox_path_resolver.dart';
import '../api/tool_call_cancellation.dart';
import '../tool_image.dart';

/// MCP-local paths may only name images saved by the client. A server's file
/// URI (including one persisted before this check) is never a local attachment.

/// A disk location could not be resolved before any request was sent.
/// Only this setup error triggers the in-memory fallback in
/// [McpImageSnapshot.download].
final class _DownloadSetupError implements Exception {
  const _DownloadSetupError();
}

class McpImageSnapshot {
  static const _prefix = 'mcp_img';

  /// Verify a cached client-owned preview before reuse. Generation ownership
  /// protects the file until the tool result has been checkpointed.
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
    String data, {
    bool autoConvert = false,
    String conversationId = '',
  }) async {
    final cancellation = ToolCallCancellation.current;
    cancellation?.throwIfCancelled();
    try {
      final cleaned = data.replaceAll(RegExp(r'\s'), '');
      // Images are resized before the snapshot limit, so their transport
      // bound overlaps the AV download bound rather than the 20 MiB store cap.
      if (cleaned.length > ((ToolImage.maxTransportBytes + 2) ~/ 3) * 4) {
        return null;
      }
      return (await saveBytes(
        base64Decode(cleaned),
        autoConvert: autoConvert,
        conversationId: conversationId,
      ))?.uri;
    } catch (_) {
      cancellation?.throwIfCancelled();
      return null;
    }
  }

  /// Return the stored dimensions so screenshot coordinates describe the
  /// bounded image sent to the model, rather than the original native bitmap.
  static Future<({String uri, int width, int height})?> saveBytes(
    Uint8List bytes, {
    bool deduplicate = false,
    bool autoConvert = false,
    String conversationId = '',
  }) async {
    final cancellation = ToolCallCancellation.current;
    cancellation?.throwIfCancelled();
    try {
      final image = await ToolImage.fromBytes(
        bytes,
        maxInputBytes: ToolImage.maxTransportBytes,
        compressWebP: autoConvert,
      );
      final uri = await _store(image, deduplicate: deduplicate);
      return (uri: uri, width: image.width, height: image.height);
    } catch (_) {
      cancellation?.throwIfCancelled();
      return null;
    }
  }

  static Future<String> _store(
    ToolImage image, {
    bool deduplicate = false,
  }) async {
    final cancellation = ToolCallCancellation.current;
    cancellation?.throwIfCancelled();
    final directory = await AppDirectories.getImagesDirectory();
    await directory.create(recursive: true);
    final extension = switch (image.mime) {
      'image/png' => 'png',
      'image/webp' => 'webp',
      _ => 'jpg',
    };
    final id = deduplicate
        ? sha256.convert(image.bytes).toString()
        : const Uuid().v4();
    final target = File(p.join(directory.path, '${_prefix}_$id.$extension'));
    if (deduplicate && await target.exists()) {
      try {
        await target.setLastModified(DateTime.now());
        cancellation?.throwIfCancelled();
        return SandboxPathResolver.canonicalize(target.path);
      } on FileSystemException {
        // GC may have isolated the old file between exists and reuse.
        if (await target.exists()) rethrow;
      }
    }
    // Publish content-addressed previews atomically. A cancelled concurrent
    // save must never delete an existing image owned by another message.
    final file = deduplicate
        ? File(p.join(directory.path, '${_prefix}_${const Uuid().v4()}.tmp'))
        : target;
    try {
      await file.writeAsBytes(image.bytes, flush: true);
      cancellation?.throwIfCancelled();
      if (deduplicate) {
        if (await target.exists()) {
          await file.delete();
        } else {
          try {
            await file.rename(target.path);
          } on FileSystemException {
            if (!await target.exists()) rethrow;
            await file.delete();
          }
        }
        await target.setLastModified(DateTime.now());
      }
      return SandboxPathResolver.canonicalize(target.path);
    } catch (_) {
      if (await file.exists()) await file.delete();
      rethrow;
    }
  }

  /// Materialize URL-only image results once, streaming to disk so oversize
  /// images can be resized before the snapshot limit (mirrors media paths).
  /// When a disk location is unavailable (e.g. unit tests without the
  /// platform binding), fall back to the in-memory fetch.
  static Future<String?> download(
    String url, {
    Duration timeout = const Duration(seconds: 60),
    bool autoConvert = false,
    String conversationId = '',
  }) async {
    File? temp;
    try {
      final hostPath = await _downloadToFile(url, timeout: timeout);
      if (hostPath == null) return null;
      temp = File(hostPath);
      final bytes = await ToolImage.readBytes(
        temp.path,
        maxBytes: ToolImage.maxTransportBytes,
      );
      final uri = await _store(
        await ToolImage.fromBytes(
          bytes,
          maxInputBytes: ToolImage.maxTransportBytes,
          compressWebP: autoConvert,
        ),
      );
      try {
        if (await temp.exists()) await temp.delete();
      } catch (_) {}
      return uri;
    } on _DownloadSetupError {
      // Disk location unavailable (unit tests without a platform binding):
      // fall back to the in-memory fetch. Network outcomes are unaffected.
      final bytes = await _fetch(url, timeout: timeout);
      if (bytes == null) return null;
      try {
        return await _store(
          await ToolImage.fromBytes(
            bytes,
            maxInputBytes: ToolImage.maxTransportBytes,
            compressWebP: autoConvert,
          ),
        );
      } catch (_) {
        ToolCallCancellation.current?.throwIfCancelled();
        return null;
      }
    } catch (_) {
      ToolCallCancellation.current?.throwIfCancelled();
      return null;
    }
  }

  /// Stream [url] to a temp file. The 512 MiB cap is transport-only; the
  /// decoder bounds pixels and the store keeps <= [ToolImage.maxEncodedBytes].
  static Future<String?> _downloadToFile(
    String url, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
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
      // Signal [download] to use its in-memory fallback: a setup failure
      // happened before any request was sent.
      throw const _DownloadSetupError();
    }
    await dlDir.create(recursive: true);
    final file = File(p.join(dlDir.path, 'dl_${const Uuid().v4()}'));
    final client = http.Client();
    try {
      final size = await client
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
                (response.contentLength ?? 0) > ToolImage.maxTransportBytes) {
              return null;
            }
            final sink = file.openWrite(mode: FileMode.write);
            var written = 0;
            try {
              await for (final chunk in response.stream) {
                cancellation?.throwIfCancelled();
                if (written + chunk.length > ToolImage.maxTransportBytes) {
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
          .timeout(timeout);
      cancellation?.throwIfCancelled();
      if (size == null) {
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

  /// In-memory fetch fallback when a disk location is unavailable (unit
  /// tests without the platform binding). Bounded at the snapshot limit.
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

  /// Share URL materialization without sharing a generation's cancellation.
  /// A surviving reader retries an aborted owner's read through the same slot.
  static final _urlReads =
      <String, ({Future<String?> future, ToolCallCancellation? owner})>{};

  static Future<String?> readDataUrl(
    String uri, {
    String? cacheKey,
    bool autoConvert = false,
    String conversationId = '',
  }) async {
    if (cacheKey == null ||
        !(uri.startsWith('http://') || uri.startsWith('https://'))) {
      return _readDataUrl(
        uri,
        cacheKey: cacheKey,
        autoConvert: autoConvert,
        conversationId: conversationId,
      );
    }
    final cancellation = ToolCallCancellation.current;
    // The URL-read slot is per occurrence + conversion choice: a chat whose
    // toggle flips must not inherit a concurrently cached PNG.
    final key = '$cacheKey|$uri|${autoConvert ? 'a' : 'v'}';
    while (true) {
      cancellation?.throwIfCancelled();
      final existing = _urlReads[key];
      if (existing != null) {
        try {
          final result = await (cancellation == null
              ? existing.future
              : Future.any<String?>([
                  existing.future,
                  cancellation.cancelled.then<String?>((_) {
                    cancellation.throwIfCancelled();
                    return null;
                  }),
                ]));
          cancellation?.throwIfCancelled();
          return result;
        } catch (_) {
          cancellation?.throwIfCancelled();
          var ownerCancelled = false;
          try {
            existing.owner?.throwIfCancelled();
          } on StateError {
            ownerCancelled = true;
          }
          if (!ownerCancelled) rethrow;
          // Another survivor may already have installed the retry. Never
          // remove that new slot or start an independent competing download.
          if (identical(_urlReads[key]?.future, existing.future)) {
            _urlReads.remove(key);
          }
          continue;
        }
      }
      final read = _readDataUrl(
        uri,
        cacheKey: cacheKey,
        autoConvert: autoConvert,
        conversationId: conversationId,
      );
      _urlReads[key] = (future: read, owner: cancellation);
      try {
        final result = await read;
        cancellation?.throwIfCancelled();
        return result;
      } finally {
        if (identical(_urlReads[key]?.future, read)) _urlReads.remove(key);
      }
    }
  }

  static Future<String?> _readDataUrl(
    String uri, {
    String? cacheKey,
    bool autoConvert = false,
    String conversationId = '',
  }) async {
    final cancellation = ToolCallCancellation.current;
    cancellation?.throwIfCancelled();
    try {
      final parsed = Uri.tryParse(uri);
      if (parsed?.isScheme('http') == true ||
          parsed?.isScheme('https') == true) {
        final cache = cacheKey == null
            ? null
            : File(
                p.join(
                  (await AppDirectories.getCacheDirectory()).path,
                  'image_context',
                  sha256
                      .convert(
                        utf8.encode(
                          '$cacheKey|$uri|${autoConvert ? 'a' : 'v'}',
                        ),
                      )
                      .toString(),
                ),
              );
        if (cache != null && await cache.exists()) {
          return await cache.readAsString();
        }
        String? hostPath;
        try {
          hostPath = await _downloadToFile(uri);
        } on _DownloadSetupError {
          hostPath = null;
        }
        final bytes = hostPath == null
            ? await _fetch(uri)
            : await ToolImage.readBytes(
                hostPath,
                maxBytes: ToolImage.maxTransportBytes,
              );
        if (bytes == null) return null;
        try {
          if (hostPath != null) await File(hostPath).delete();
        } catch (_) {}
        // Stored snapshots replay verbatim (never re-encode); fresh remote
        // bytes convert to the composer WebP target when auto-convert is on,
        // otherwise keep the bounded PNG/JPEG normalization.
        final image = await ToolImage.fromBytes(
          bytes,
          maxInputBytes: ToolImage.maxTransportBytes,
          compressWebP: autoConvert,
        );
        cancellation?.throwIfCancelled();
        final data = 'data:${image.mime};base64,${base64Encode(image.bytes)}';
        if (cache != null) {
          await cache.parent.create(recursive: true);
          final temporary = File('${cache.path}.${const Uuid().v4()}.tmp');
          try {
            await temporary.writeAsString(data, flush: true);
            if (!await cache.exists()) {
              await temporary.rename(cache.path);
            }
          } finally {
            if (await temporary.exists()) await temporary.delete();
          }
          return await cache.readAsString();
        }
        return data;
      }
      final file = await localFile(uri);
      if (file == null) return null;
      final image = await ToolImage.read(file.path);
      cancellation?.throwIfCancelled();
      return 'data:${image.mime};base64,${base64Encode(image.bytes)}';
    } catch (_) {
      cancellation?.throwIfCancelled();
      return null;
    }
  }

  /// Resolve a client-owned snapshot for local UI display without loading its
  /// full pixels into Dart or fetching a URL supplied by a page/tool result.
  static Future<File?> localFile(String uri) async {
    try {
      final path = SandboxPathResolver.resolveForIo(uri);
      if (path == null || !p.basename(path).startsWith('${_prefix}_')) {
        return null;
      }
      final root = await (await AppDirectories.getImagesDirectory())
          .resolveSymbolicLinks();
      final resolved = await File(path).resolveSymbolicLinks();
      if (!p.equals(p.dirname(resolved), root) ||
          !p.basename(resolved).startsWith('${_prefix}_')) {
        return null;
      }
      return File(resolved);
    } catch (_) {
      return null;
    }
  }
}
