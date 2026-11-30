// AV transcoder via ffmpeg_kit (bundled; Android/Windows/Ubuntu).
import 'dart:io';

import 'package:ffmpeg_kit_flutter_new_converter_gpl/ffmpeg_kit.dart';
import 'package:ffmpeg_kit_flutter_new_converter_gpl/ffmpeg_session.dart';
import 'package:ffmpeg_kit_flutter_new_converter_gpl/return_code.dart';
import 'package:path/path.dart' as p;

import 'media_spec.dart';
import 'upload_dedupe.dart';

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
  static Future<({String path, String mime, String fileName})?> convert(
    String sourcePath,
    String fileName,
    String mime,
    Directory uploadDir,
  ) async {
    final isAudio = mime.toLowerCase().startsWith('audio/');
    final isVideo = mime.toLowerCase().startsWith('video/');
    if (!isAudio && !isVideo) return null;
    _cancelled.remove(sourcePath);

    try {
      await uploadDir.create(recursive: true);
      final stem = p.basenameWithoutExtension(fileName);
      final targetExt = isAudio ? 'mp3' : 'mp4';
      final targetMime = isAudio ? 'audio/mpeg' : 'video/mp4';

      // Reserve unique final path; encode to temp then rename if deduped.
      final reserved = await UploadDedupe.reserveUniqueFile(
        uploadDir,
        '${stem.isEmpty ? 'media' : stem}_auto.$targetExt',
      );
      final tmpOut = '${reserved.path}.tmp.$targetExt';

      final cmd = isAudio
          ? '-y -i "$sourcePath" -ac 1 -ar $kAudioSampleRate -b:a $kAudioBitrate -codec:a libmp3lame "$tmpOut"'
          : '-y -i "$sourcePath" -vf "${videoFilter()}" -c:v libx264 -crf $kVideoCrf -preset $kVideoPreset '
                '-c:a aac -b:a $kVideoAudioBitrate -ac 1 -ar $kVideoAudioSampleRate '
                '-movflags +faststart "$tmpOut"';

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
        try {
          await reserved.delete();
        } catch (_) {}
        return null;
      }
      if (!ReturnCode.isSuccess(rc)) {
        try {
          await File(tmpOut).delete();
        } catch (_) {}
        try {
          await reserved.delete();
        } catch (_) {}
        return null;
      }

      final tmpFile = File(tmpOut);
      if (!await tmpFile.exists()) {
        try {
          await reserved.delete();
        } catch (_) {}
        return null;
      }
      final bytes = await tmpFile.readAsBytes();
      // Dedupe by bytes+name in upload dir.
      final hit = await UploadDedupe.findIdentical(
        uploadDir,
        bytes,
        p.basename(reserved.path),
      );
      if (hit != null) {
        try {
          await tmpFile.delete();
        } catch (_) {}
        try {
          await reserved.delete();
        } catch (_) {}
        return (path: hit, mime: targetMime, fileName: p.basename(hit));
      }
      try {
        await tmpFile.delete();
      } catch (_) {}
      await reserved.writeAsBytes(bytes, flush: true);
      return (
        path: reserved.path,
        mime: targetMime,
        fileName: p.basename(reserved.path),
      );
    } catch (_) {
      return null;
    }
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
