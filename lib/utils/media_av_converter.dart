// AV transcoder via ffmpeg_kit (bundled; Android/Windows/Ubuntu).
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:ffmpeg_kit_flutter_new_converter_gpl/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_converter_gpl/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new_converter_gpl/ffprobe_kit.dart';
import 'package:ffmpeg_kit_flutter_new_converter_gpl/media_information.dart';
import 'package:ffmpeg_kit_flutter_new_converter_gpl/return_code.dart';
import 'package:ffmpeg_kit_flutter_new_converter_gpl/stream_information.dart';
import 'package:path/path.dart' as p;

import '../core/services/mobile_background.dart';
import 'media_spec.dart';

class MediaAvConverter {
  static final Map<String, FFmpegSession> _sessions = {};
  static final Set<String> _cancelled = {};

  /// Cancels any in-flight conversion for [sourcePath].
  static Future<void> cancel(String sourcePath) async {
    _cancelled.add(sourcePath);
    final session = _sessions.remove(sourcePath);
    if (session != null) {
      try {
        await session.cancel();
      } catch (_) {}
    }
  }

  static bool isCancelled(String sourcePath) => _cancelled.contains(sourcePath);

  /// Returns converted [DocumentAttachment]-ready path/mime/filename,
  /// or null to fall back to the original bytes (verbatim copy).
  /// Callers must check [isCancelled] to distinguish cancel from failure.
  ///
  /// Sources already at the conversion target are returned verbatim (null).
  /// Otherwise the source is hashed and the conversion is cached on disk, so
  /// re-selecting the same file never re-encodes it.
  static Future<({String path, String mime, String fileName})?> convert(
    String sourcePath,
    String fileName,
    String mime,
    Directory uploadDir, {
    String conversationId = '',
  }) async {
    final isAudio = mime.toLowerCase().startsWith('audio/');
    final isVideo = mime.toLowerCase().startsWith('video/');
    if (!isAudio && !isVideo) return null;
    _cancelled.remove(sourcePath);

    try {
      await uploadDir.create(recursive: true);

      if (await _isCompliant(isAudio: isAudio, sourcePath: sourcePath)) {
        return null;
      }
      if (_cancelled.contains(sourcePath)) return null;

      final stem = p.basenameWithoutExtension(fileName);
      final targetExt = isAudio ? 'mp3' : 'mp4';
      final targetMime = isAudio ? 'audio/mpeg' : 'video/mp4';
      final displayName = '${stem.isEmpty ? 'media' : stem}_auto.$targetExt';

      final cacheDir = _cacheDir(uploadDir);
      await cacheDir.create(recursive: true);
      final target = await _cacheFile(cacheDir, sourcePath, stem, targetExt);
      if (await target.exists()) {
        return (path: target.path, mime: targetMime, fileName: displayName);
      }

      final tmpOut = '${target.path}.tmp.$targetExt';

      final cmd = isAudio
          ? '-y -fflags +bitexact -i "$sourcePath" -vn -c:a libmp3lame -flags:a +bitexact -b:a $kAudioBitrate -ar $kAudioSampleRate -ac 1 "$tmpOut"'
          : '-y -fflags +bitexact -i "$sourcePath" -vf "${videoFilter()}" -c:v libx264 -flags:v +bitexact -crf $kVideoCrf -preset $kVideoPreset '
                '-c:a aac -flags:a +bitexact -b:a $kVideoAudioBitrate -ac 1 -ar $kVideoAudioSampleRate '
                '-movflags +faststart "$tmpOut"';

      // Keep the CPU awake with the screen off (foreground service) for the
      // whole encode, same as chat generation. Cached/compliant files return
      // above and never pay for the service.
      final backgroundId = 'conv:$sourcePath';
      try {
        await MobileBackgroundCoordinator.instance.beginConversion(
          id: backgroundId,
          title: displayName,
          detail: 'Converting media',
          conversationId: conversationId,
          cancel: () => cancel(sourcePath),
        );
      } catch (_) {}
      try {
        final session = await FFmpegKit.execute(cmd);
        // Cancel may have arrived before the session was registered.
        if (_cancelled.contains(sourcePath)) {
          try {
            await session.cancel();
          } catch (_) {}
        }
        _cancelled.remove(sourcePath);
        ReturnCode? rc;
        try {
          _sessions[sourcePath] = session;
          // A cancel arriving mid-await is honored via the check below.
          rc = await session.getReturnCode();
        } finally {
          _sessions.remove(sourcePath);
        }
        if (_cancelled.contains(sourcePath)) {
          try {
            await File(tmpOut).delete();
          } catch (_) {}
          return null;
        }
        if (!ReturnCode.isSuccess(rc)) {
          try {
            await File(tmpOut).delete();
          } catch (_) {}
          return null;
        }

        final tmpFile = File(tmpOut);
        if (!await tmpFile.exists()) {
          return null;
        }
        await tmpFile.rename(target.path);
        return (path: target.path, mime: targetMime, fileName: displayName);
      } finally {
        await MobileBackgroundCoordinator.instance
            .endConversion(backgroundId)
            .catchError((Object _) {});
      }
    } catch (_) {
      return null;
    }
  }

  /// Shared conversion cache for one upload directory: a sibling
  /// `media_cache/` directory so uploads (including `_deleteUploadDirectory`
  /// and stats) are untouched.
  static Directory _cacheDir(Directory uploadDir) =>
      Directory(p.join(p.dirname(uploadDir.path), 'media_cache'));

  /// Cache identity from the source bytes (and the conversion spec), so the
  /// same file hits the cache regardless of display name or mtime.
  static Future<File> _cacheFile(
    Directory cacheDir,
    String sourcePath,
    String stem,
    String targetExt,
  ) async {
    final digest = await sha256.bind(File(sourcePath).openRead()).first;
    final key = sha256
        .convert(utf8.encode('$kMediaSpecVersion:${digest.toString()}'))
        .toString()
        .substring(0, 10);
    final safeStem = stem.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '-');
    final trimmed = safeStem.length > 80 ? safeStem.substring(0, 80) : safeStem;
    return File(
      p.join(
        cacheDir.path,
        '${trimmed.isEmpty ? 'media' : trimmed}-$key.$targetExt',
      ),
    );
  }

  /// True when [sourcePath] already fits the conversion target. Probe
  /// failures fall through to the encoder.
  static Future<bool> _isCompliant({
    required bool isAudio,
    required String sourcePath,
  }) async {
    try {
      final session = await FFprobeKit.getMediaInformation(sourcePath);
      final info = session.getMediaInformation();
      if (info == null) return false;
      if (!ReturnCode.isSuccess(await session.getReturnCode())) return false;

      if (isAudio) {
        final stream = _firstStream(info, 'audio');
        if (stream == null) return false;
        final codec = (stream.getCodec() ?? '').toLowerCase();
        final channels = stream.getNumberProperty('channels')?.toInt();
        if (channels == null) return false;
        final bitrate = int.tryParse(info.getBitrate() ?? '') ?? 0;
        return audioCompliant(
          codec: codec,
          channels: channels,
          bitrate: bitrate,
        );
      }

      final stream = _firstStream(info, 'video');
      if (stream == null) return false;
      final width = stream.getWidth();
      final height = stream.getHeight();
      if (width == null || height == null) return false;
      var fps = frameRate(stream.getRealFrameRate() ?? '');
      if (fps == 0) fps = frameRate(stream.getAverageFrameRate() ?? '');
      if (!videoCompliant(width: width, height: height, fps: fps)) {
        return false;
      }
      // Must already be the conversion target: MP4 container, H.264 video,
      // AAC mono audio. A 540p/4fps WebM or stereo MP4 still converts.
      final format = (info.getFormat() ?? '').toLowerCase();
      if (!format.contains('mp4')) return false;
      final videoCodec = (stream.getCodec() ?? '').toLowerCase();
      if (videoCodec != 'h264') return false;
      final audioStream = _firstStream(info, 'audio');
      if (audioStream == null) return false;
      final audioCodec = (audioStream.getCodec() ?? '').toLowerCase();
      if (audioCodec != 'aac') return false;
      final channels = audioStream.getNumberProperty('channels')?.toInt();
      if (channels != 1) return false;
      return true;
    } catch (_) {
      return false;
    }
  }

  static StreamInformation? _firstStream(MediaInformation info, String type) {
    for (final stream in info.getStreams()) {
      if ((stream.getType() ?? '') == type) return stream;
    }
    return null;
  }

  static bool isVideoExtension(String name) {
    final l = name.toLowerCase();
    return l.endsWith('.mp4') ||
        l.endsWith('.avi') ||
        l.endsWith('.mkv') ||
        l.endsWith('.mov') ||
        l.endsWith('.flv') ||
        l.endsWith('.wmv') ||
        l.endsWith('.mpeg') ||
        l.endsWith('.mpg') ||
        l.endsWith('.webm') ||
        l.endsWith('.3gp') ||
        l.endsWith('.3gpp');
  }

  static bool isAudioExtension(String name) {
    final l = name.toLowerCase();
    return l.endsWith('.wav') ||
        l.endsWith('.mp3') ||
        l.endsWith('.m4a') ||
        l.endsWith('.aac') ||
        l.endsWith('.flac') ||
        l.endsWith('.ogg') ||
        l.endsWith('.oga') ||
        l.endsWith('.opus') ||
        l.endsWith('.aiff') ||
        l.endsWith('.aif') ||
        l.endsWith('.pcm');
  }
}
