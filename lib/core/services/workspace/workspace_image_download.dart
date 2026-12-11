import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../providers/settings_provider.dart';
import '../api/tool_call_cancellation.dart';
import '../mcp/kelivo_fetch/kelivo_fetch_server.dart';
import '../network/media_http_log.dart';
import '../network/pinned_http_socket.dart';
import '../network/public_internet_address.dart';
import '../network/request_logger.dart';
import '../tool_image.dart';

const _downloadTimeout = Duration(seconds: 10);
const _mediaDownloadTimeout = Duration(seconds: 300);
const _connectAttemptTimeout = Duration(seconds: 2);
const _maxRedirects = 3;

/// Pre-conversion download bound for media tools. The snapshot cap stays at
/// 20 MiB; a large download only needs to survive until transcoding shrinks
/// it, so it streams to disk instead of memory.
const maxMediaDownloadBytes = 512 * 1024 * 1024;

Future<Uint8List> downloadWorkspaceImage(
  Uri uri, {
  required void Function() checkAccess,
  bool logMediaRequest = false,
}) async {
  checkAccess();
  final client = HttpClient()
    ..userAgent = KelivoFetcher.userAgent
    ..autoUncompress = false
    ..findProxy = (_) => 'DIRECT';
  var closed = false;

  void checkRequestAccess() {
    checkAccess();
    if (closed) throw const SocketException('Image download stopped');
  }

  client.connectionFactory = (url, _, _) =>
      _connectToPublicAddress(url, checkRequestAccess);
  final stopped = Completer<Uint8List>();
  final unregister = ToolCallCancellation.current?.onCancel(
    () => stopped.completeError(StateError('tool_call_cancelled')),
  );
  try {
    return await Future.any([
      _download(client, uri, checkRequestAccess, logMediaRequest),
      stopped.future,
    ]).timeout(_downloadTimeout);
  } on TimeoutException {
    throw const ToolImageException('Image download timed out');
  } on FormatException {
    throw const ToolImageException('Invalid image URL or redirect');
  } on IOException {
    checkAccess();
    throw const ToolImageException('Could not download the image');
  } finally {
    unregister?.call();
    closed = true;
    client.close(force: true);
  }
}

/// Stream an image to a temp file (512 MiB transport bound) so the decoder
/// can normalize it before the 20 MiB snapshot limit.
Future<File> downloadWorkspaceImageToFile(
  Uri uri, {
  required void Function() checkAccess,
  required Directory destDir,
}) async {
  checkAccess();
  final client = HttpClient()
    ..userAgent = KelivoFetcher.userAgent
    ..autoUncompress = false
    ..findProxy = (_) => 'DIRECT';
  var closed = false;

  void checkRequestAccess(Uri url) {
    checkAccess();
    if (closed) throw const SocketException('Image download stopped');
    if (HttpClient.findProxyFromEnvironment(url) != 'DIRECT') {
      throw const ToolImageException(
        'Image download requires a direct connection under the current proxy settings',
      );
    }
  }

  client.connectionFactory = (url, _, _) =>
      _connectToPublicAddress(url, () => checkRequestAccess(url));
  final stopped = Completer<File>();
  final unregister = ToolCallCancellation.current?.onCancel(
    () => stopped.completeError(StateError('tool_call_cancelled')),
  );
  try {
    return await Future.any([
      _downloadMediaToFile(client, uri, destDir, checkRequestAccess, ''),
      stopped.future,
    ]).timeout(_mediaDownloadTimeout);
  } on TimeoutException {
    throw const ToolImageException('Image download timed out');
  } on FormatException {
    throw const ToolImageException('Invalid image URL or redirect');
  } on IOException {
    checkAccess();
    throw const ToolImageException('Could not download the image');
  } finally {
    unregister?.call();
    closed = true;
    client.close(force: true);
  }
}

/// Download media to a temp file under [destDir] with the same protected
/// direct-connection / public-address rules as [downloadWorkspaceImage].
/// The file is large (possibly hundreds of MiB); it exists for transcoding
/// and must be deleted by the caller.
Future<File> downloadWorkspaceMediaToFile(
  Uri uri, {
  required void Function() checkAccess,
  required Directory destDir,
  required String fileExtension,
}) async {
  checkAccess();
  final client = HttpClient()
    ..userAgent = KelivoFetcher.userAgent
    ..autoUncompress = false
    ..findProxy = (_) => 'DIRECT';
  var closed = false;

  void checkRequestAccess(Uri url) {
    checkAccess();
    if (closed) throw const SocketException('Media download stopped');
    if (HttpClient.findProxyFromEnvironment(url) != 'DIRECT') {
      throw const ToolImageException(
        'Media download requires a direct connection under the current proxy settings',
      );
    }
  }

  client.connectionFactory = (url, _, _) =>
      _connectToPublicAddress(url, () => checkRequestAccess(url));
  final stopped = Completer<File>();
  final unregister = ToolCallCancellation.current?.onCancel(
    () => stopped.completeError(StateError('tool_call_cancelled')),
  );
  try {
    return await Future.any([
      _downloadMediaToFile(
        client,
        uri,
        destDir,
        checkRequestAccess,
        fileExtension,
      ),
      stopped.future,
    ]).timeout(_mediaDownloadTimeout);
  } on TimeoutException {
    throw const ToolImageException('Media download timed out');
  } on FormatException {
    throw const ToolImageException('Invalid media URL or redirect');
  } on IOException {
    checkAccess();
    throw const ToolImageException('Could not download the media');
  } finally {
    unregister?.call();
    closed = true;
    client.close(force: true);
  }
}

Future<ConnectionTask<Socket>> _connectToPublicAddress(
  Uri uri,
  void Function() checkAccess,
) async {
  final literal = InternetAddress.tryParse(uri.host);
  final addresses = literal == null
      ? await InternetAddress.lookup(uri.host)
      : [literal];
  checkAccess();
  final https = uri.isScheme('https');
  // VPN fake-IP DNS still requires HTTPS to authenticate the original host.
  final allowFakeIp = https && literal == null;
  final public = addresses
      .where(
        (address) =>
            isPublicInternetAddress(address, allowProxyFakeIp: allowFakeIp),
      )
      .toList();
  if (public.isEmpty) {
    throw const ToolImageException(
      'Image URL must resolve to a public address',
    );
  }

  ConnectionTask<Socket>? pending;
  var stopped = false;
  Future<Socket> connect() async {
    final Uri? proxy;
    try {
      proxy = SettingsProvider.proxyForUrl(uri);
    } on FormatException {
      throw const ToolImageException(
        'Invalid proxy address for image download',
      );
    }
    if (proxy != null) {
      if (!(proxy.isScheme('http') || proxy.isScheme('https'))) {
        throw const ToolImageException(
          'Image downloads require an HTTP(S) proxy',
        );
      }
      if (proxy.host.isEmpty || proxy.port < 1 || proxy.port > 65535) {
        throw const ToolImageException(
          'Invalid proxy address for image download',
        );
      }
    }
    HttpException? proxyFailure;
    for (final address in public) {
      if (stopped) break;
      checkAccess();
      try {
        final task = await startPinnedHttpSocket(
          address,
          uri.port,
          tlsHostname: https ? uri.host : null,
          proxy: proxy,
        );
        pending = task;
        if (stopped) task.cancel();
        final socket = public.length == 1
            ? await task.socket
            : await task.socket.timeout(
                _connectAttemptTimeout,
                onTimeout: () {
                  task.cancel();
                  unawaited(
                    task.socket.then<void>(
                      (socket) => socket.destroy(),
                      onError: (Object _) {},
                    ),
                  );
                  throw const SocketException(
                    'Image server connection timed out',
                  );
                },
              );
        if (!stopped) return socket;
        socket.destroy();
      } on HttpException catch (error) {
        proxyFailure = error;
      } on IOException {
        // Try the next validated address when one route fails.
      }
    }
    if (proxyFailure != null) throw ToolImageException(proxyFailure.message);
    if (proxy != null) {
      throw const ToolImageException(
        'Could not download the image through the proxy',
      );
    }
    throw const SocketException('Could not connect to the image server');
  }

  return ConnectionTask.fromSocket(connect(), () {
    stopped = true;
    pending?.cancel();
  });
}

Future<Uint8List> _download(
  HttpClient client,
  Uri uri,
  void Function() checkAccess,
  bool logMediaRequest,
) async {
  int? logId;
  try {
    for (var redirects = 0; ; redirects++) {
      if (!(uri.isScheme('http') || uri.isScheme('https')) ||
          uri.host.isEmpty ||
          uri.port < 1 ||
          uri.port > 65535 ||
          uri.userInfo.isNotEmpty) {
        throw const ToolImageException('Use a public HTTP(S) image URL');
      }
      checkAccess();
      logId = logMediaRequest && RequestLogger.enabled
          ? RequestLogger.nextRequestId()
          : null;
      if (logId != null) {
        RequestLogger.logLine('[REQ $logId] GET ${MediaHttpLog.url(uri)}');
      }
      final request = await client.getUrl(uri);
      checkAccess();
      request
        ..followRedirects = false
        ..persistentConnection = false;
      request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      final response = await request.close();
      if (logId != null && RequestLogger.enabled) {
        RequestLogger.logLine('[RES $logId] status=${response.statusCode}');
        final headers = <String, String>{};
        response.headers.forEach(
          (name, values) => headers[name] = values.join(','),
        );
        RequestLogger.logLine(
          '[RES $logId] headers=${RequestLogger.encodeObject(MediaHttpLog.headers(headers))}',
        );
      }
      if (response.isRedirect) {
        await response.listen(null).cancel();
        final location = response.headers.value(HttpHeaders.locationHeader);
        if (location == null || location.trim().isEmpty) {
          throw const ToolImageException('Image redirect has no location');
        }
        if (redirects == _maxRedirects) {
          throw const ToolImageException('Image URL redirected too many times');
        }
        uri = uri.resolve(location);
        if (logId != null) RequestLogger.logLine('[RES $logId] done');
        logId = null;
        continue;
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        await response.listen(null).cancel();
        throw ToolImageException(
          'Image download returned HTTP ${response.statusCode}',
        );
      }

      if (response.contentLength > ToolImage.maxFileBytes) {
        throw ToolImage.fileTooLarge;
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response) {
        if (bytes.length + chunk.length > ToolImage.maxFileBytes) {
          throw ToolImage.fileTooLarge;
        }
        bytes.add(chunk);
      }
      if (logId != null && RequestLogger.enabled && RequestLogger.saveOutput) {
        final description = MediaHttpLog.describeBytes(
          bytes.length,
          response.headers.contentType?.mimeType,
          null,
        );
        RequestLogger.logLine('[RES $logId] body=$description');
      }
      return bytes.takeBytes();
    }
  } catch (error) {
    if (logId != null && RequestLogger.enabled) {
      RequestLogger.logLine(
        '[RES $logId] error=${RequestLogger.escape(MediaHttpLog.text(error.toString()))}',
      );
    }
    rethrow;
  } finally {
    if (logId != null) RequestLogger.logLine('[RES $logId] done');
  }
}

Future<File> _downloadMediaToFile(
  HttpClient client,
  Uri uri,
  Directory destDir,
  void Function(Uri url) checkAccess,
  String fileExtension,
) async {
  for (var redirects = 0; ; redirects++) {
    if (!(uri.isScheme('http') || uri.isScheme('https')) ||
        uri.host.isEmpty ||
        uri.port < 1 ||
        uri.port > 65535 ||
        uri.userInfo.isNotEmpty) {
      throw const ToolImageException('Use a public HTTP(S) media URL');
    }
    checkAccess(uri);
    final request = await client.getUrl(uri);
    checkAccess(uri);
    request
      ..followRedirects = false
      ..persistentConnection = false;
    request.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
    final response = await request.close();
    if (response.isRedirect) {
      await response.listen(null).cancel();
      final location = response.headers.value(HttpHeaders.locationHeader);
      if (location == null || location.trim().isEmpty) {
        throw const ToolImageException('Media redirect has no location');
      }
      if (redirects == _maxRedirects) {
        throw const ToolImageException('Media URL redirected too many times');
      }
      uri = uri.resolve(location);
      continue;
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await response.listen(null).cancel();
      throw ToolImageException(
        'Media download returned HTTP ${response.statusCode}',
      );
    }

    const tooLarge = ToolImageException(
      'Media exceeds the 512 MiB download limit',
    );
    if (response.contentLength > maxMediaDownloadBytes) throw tooLarge;
    await destDir.create(recursive: true);
    final safeExtension = fileExtension.startsWith('.')
        ? fileExtension.toLowerCase()
        : '';
    final file = File(
      p.join(destDir.path, 'media_dl_${const Uuid().v4()}$safeExtension'),
    );
    final sink = file.openWrite(mode: FileMode.write);
    var written = 0;
    try {
      await for (final chunk in response) {
        checkAccess(uri);
        if (written + chunk.length > maxMediaDownloadBytes) throw tooLarge;
        sink.add(chunk);
        written += chunk.length;
      }
      await sink.flush();
      await sink.close();
      // Empty bodies cannot hold media; surface them like other bad input.
      if (written == 0) {
        await file.delete();
        throw const ToolImageException('Media download was empty');
      }
      checkAccess(uri);
      return file;
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      try {
        if (await file.exists()) await file.delete();
      } catch (_) {}
      rethrow;
    }
  }
}
