import 'dart:io';

import 'package:downsize/downsize.dart';
import 'package:flutter/foundation.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import '../core/services/mobile_background.dart';
import 'media_spec.dart';
import 'svg_image_provider.dart';
import 'upload_dedupe.dart';

class ImageCompressConfig {
  const ImageCompressConfig({
    required this.enabled,
    required this.quality,
    required this.maxLongEdge,
    required this.includeTransparent,
    this.webpMode = false,
    this.shortSide = kImageShortSide,
  });

  final bool enabled;
  final int quality;
  final int maxLongEdge;
  final bool includeTransparent;
  final bool webpMode;
  final int shortSide;

  /// Fixed auto-convert spec (fixed q80 / short-side 1080 / WebP).
  static const ImageCompressConfig autoConvert = ImageCompressConfig(
    enabled: true,
    quality: kImageQuality,
    maxLongEdge: kImageShortSide,
    includeTransparent: true,
    webpMode: true,
    shortSide: kImageShortSide,
  );
}

class ImageCompressor {
  static const int kMinBytesToCompress = 64 * 1024;

  /// Keeps the imported pixels as an edit baseline without making our own
  /// source copy look like a shared upload during a second dedupe pass.
  static Future<({UploadWrite source, UploadWrite? image})?> prepareForEditing(
    String sourcePath,
    Directory directory,
    ImageCompressConfig config, {
    bool ownsSource = false,
    bool reuseSourceInPlace = false,
    Future<UploadWrite> Function(String sourcePath)? renderEdits,
  }) async {
    try {
      final file = File(sourcePath);
      final svg = p.extension(sourcePath).toLowerCase() == '.svg';
      final bytes = svg
          ? await SvgImageProvider(file.absolute.path).pngBytes(scale: 1)
          : await file.readAsBytes();
      final source =
          !svg &&
              (ownsSource || reuseSourceInPlace) &&
              _inDirectory(sourcePath, directory)
          ? UploadWrite(sourcePath, reused: !ownsSource)
          : await _writeToUploadDir(
              svg ? p.setExtension(sourcePath, '.png') : sourcePath,
              directory,
              bytes,
              asJpeg: false,
            );
      try {
        if (renderEdits != null) {
          return (source: source, image: await renderEdits(source.path));
        }
        final compressed = await compressBytes(bytes, config);
        if (compressed == null) return (source: source, image: source);
        final image = await _writeToUploadDir(
          sourcePath,
          directory,
          compressed,
          asJpeg: !config.webpMode,
          asWebp: config.webpMode,
        );
        return (source: source, image: image);
      } catch (error) {
        debugPrint(
          '[ImageCompressor] Failed to prepare image $sourcePath: $error',
        );
        return (source: source, image: null);
      }
    } catch (error) {
      debugPrint('[ImageCompressor] Failed to import $sourcePath: $error');
      return null;
    }
  }

  /// Compresses [srcPath] into [dir].
  ///
  /// Images that are skipped, fail to decode, or would grow are copied
  /// unchanged; an image whose bytes are already stored in [dir] is reused.
  /// Returns `null` only when the source cannot be persisted.
  static Future<UploadWrite?> compressToUploadDir(
    String srcPath,
    Directory dir,
    ImageCompressConfig config, {
    bool reuseSourceInPlace = false,
  }) async {
    Uint8List? originalBytes;
    try {
      originalBytes = await File(srcPath).readAsBytes();
      if (reuseSourceInPlace && _inDirectory(srcPath, dir)) {
        final compressed = await compressBytes(originalBytes, config);
        if (compressed == null) return UploadWrite(srcPath, reused: true);
        return await _writeToUploadDir(
          srcPath,
          dir,
          compressed,
          asJpeg: !config.webpMode,
          asWebp: config.webpMode,
        );
      }
      return await storeEncodedImage(srcPath, dir, originalBytes, config);
    } catch (error, stackTrace) {
      debugPrint('[ImageCompressor] Failed to compress $srcPath: $error');
      debugPrintStack(stackTrace: stackTrace);
      if (originalBytes != null) {
        try {
          return await _writeToUploadDir(
            srcPath,
            dir,
            originalBytes,
            asJpeg: false,
          );
        } catch (copyError) {
          debugPrint(
            '[ImageCompressor] Failed to copy original $srcPath: $copyError',
          );
        }
      }
      return null;
    }
  }

  static bool _inDirectory(String path, Directory directory) =>
      p.equals(File(path).absolute.parent.path, directory.absolute.path);

  /// Persists already encoded pixels without introducing a second owner for
  /// the file that this operation just created.
  static Future<UploadWrite> storeEncodedImage(
    String name,
    Directory directory,
    Uint8List bytes,
    ImageCompressConfig config,
  ) async {
    final compressed = await compressBytes(bytes, config);
    return _writeToUploadDir(
      name,
      directory,
      compressed ?? bytes,
      asJpeg: compressed != null && !config.webpMode,
      asWebp: compressed != null && config.webpMode,
    );
  }

  static int _backgroundSerial = 0;

  /// Returns converted WebP/JPEG, or `null` when conversion should be
  /// skipped. Auto-convert (WebP) always converts unless already at target.
  static Future<Uint8List?> compressBytes(
    Uint8List bytes,
    ImageCompressConfig config,
  ) async {
    if (!config.enabled ||
        (!config.webpMode && bytes.lengthInBytes < kMinBytesToCompress)) {
      return null;
    }

    // Long image encodes keep the foreground service held like media
    // transcodes, so they survive the screen going off.
    final backgroundId = 'conv:img:${++_backgroundSerial}';
    try {
      await MobileBackgroundCoordinator.instance.beginConversion(
        id: backgroundId,
        title: 'Image',
        detail: 'Converting image',
        cancel: () async {},
      );
    } catch (_) {}
    try {
      return await compute(
        _compressTask,
        _CompressTaskParams(
          bytes: bytes,
          quality: config.quality,
          maxLongEdge: config.maxLongEdge,
          includeTransparent: config.includeTransparent,
          webpMode: config.webpMode,
          shortSide: config.shortSide,
        ),
      );
    } catch (error, stackTrace) {
      debugPrint('[ImageCompressor] Compression failed: $error');
      debugPrintStack(stackTrace: stackTrace);
      return null;
    } finally {
      await MobileBackgroundCoordinator.instance
          .endConversion(backgroundId)
          .catchError((Object _) {});
    }
  }

  static Future<UploadWrite> _writeToUploadDir(
    String srcPath,
    Directory dir,
    Uint8List bytes, {
    required bool asJpeg,
    bool asWebp = false,
  }) async {
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }

    final originalName = p.basename(srcPath);
    final baseName = p.basenameWithoutExtension(originalName);
    final String outputName;
    if (asWebp) {
      outputName = '${baseName.isEmpty ? 'image' : baseName}.webp';
    } else if (asJpeg) {
      outputName = '${baseName.isEmpty ? 'image' : baseName}.jpg';
    } else {
      outputName = originalName.isEmpty ? 'image' : originalName;
    }

    // Reuse an already stored image with the same name and bytes instead of
    // piling up copies; this also covers re-importing a file from [dir].
    final existing = await UploadDedupe.findIdentical(dir, bytes, outputName);
    if (existing != null) return UploadWrite(existing, reused: true);

    final reserved = await UploadDedupe.reserveUniqueFile(dir, outputName);
    try {
      await reserved.writeAsBytes(bytes, flush: true);
      return UploadWrite(reserved.path, reused: false);
    } catch (_) {
      try {
        await reserved.delete();
      } catch (_) {}
      rethrow;
    }
  }
}

enum _DetectedImageFormat { jpeg, png, gif, other }

class _CompressTaskParams {
  const _CompressTaskParams({
    required this.bytes,
    required this.quality,
    required this.maxLongEdge,
    required this.includeTransparent,
    this.webpMode = false,
    this.shortSide = kImageShortSide,
  });

  final Uint8List bytes;
  final int quality;
  final int maxLongEdge;
  final bool includeTransparent;
  final bool webpMode;
  final int shortSide;
}

Uint8List? _compressTask(_CompressTaskParams params) {
  if (params.webpMode) return _compressWebpTask(params);

  final format = _detectFormat(params.bytes);

  switch (format) {
    case _DetectedImageFormat.jpeg:
      break;
    case _DetectedImageFormat.png:
      if (!params.includeTransparent && _pngNeedsOptIn(params.bytes)) {
        return null;
      }
      break;
    case _DetectedImageFormat.gif:
    case _DetectedImageFormat.other:
      if (!params.includeTransparent) {
        return null;
      }
      break;
  }

  final compressed = Downsize().compress(
    Config(
      data: params.bytes,
      quality: params.quality,
      maxLongEdge: params.maxLongEdge,
    ),
  );
  if (compressed == null ||
      compressed.lengthInBytes >= params.bytes.lengthInBytes) {
    return null;
  }
  return compressed;
}

Uint8List? _compressWebpTask(_CompressTaskParams params) {
  try {
    var image = img.decodeImage(params.bytes);
    if (image == null) return null;
    image = img.bakeOrientation(image);
    image.exif.clear();

    // Already at the conversion target (WebP, small): re-encoding would be
    // lossy for no benefit.
    if (_isWebp(params.bytes) &&
        imageCompliant(
          mime: 'image/webp',
          width: image.width,
          height: image.height,
          shortSide: params.shortSide,
        )) {
      return null;
    }

    // Short-side resize, preserving animation frames + alpha.
    final short = image.width < image.height ? image.width : image.height;
    if (short > params.shortSide) {
      final scale = params.shortSide / short;
      final w = (image.width * scale).round().clamp(1, image.width);
      final h = (image.height * scale).round().clamp(1, image.height);
      image = img.copyResize(
        image,
        width: w,
        height: h,
        interpolation: img.Interpolation.average,
      );
    }

    final out = img.encodeWebP(
      image,
      lossless: false,
      quality: params.quality.clamp(0, 100),
    );
    // Auto-convert always emits the WebP target (even when marginally larger
    // than a tiny source) so every model-bound image meets the spec.
    return out;
  } catch (_) {
    return null;
  }
}

bool _isWebp(Uint8List bytes) {
  return bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50;
}

_DetectedImageFormat _detectFormat(Uint8List bytes) {
  if (bytes.lengthInBytes >= 3 &&
      bytes[0] == 0xff &&
      bytes[1] == 0xd8 &&
      bytes[2] == 0xff) {
    return _DetectedImageFormat.jpeg;
  }
  if (bytes.lengthInBytes >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4e &&
      bytes[3] == 0x47 &&
      bytes[4] == 0x0d &&
      bytes[5] == 0x0a &&
      bytes[6] == 0x1a &&
      bytes[7] == 0x0a) {
    return _DetectedImageFormat.png;
  }
  if (bytes.lengthInBytes >= 6 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x38 &&
      (bytes[4] == 0x37 || bytes[4] == 0x39) &&
      bytes[5] == 0x61) {
    return _DetectedImageFormat.gif;
  }
  return _DetectedImageFormat.other;
}

bool _pngNeedsOptIn(Uint8List bytes) {
  const ihdrChunkEnd = 33;
  if (bytes.lengthInBytes < ihdrChunkEnd ||
      _readUint32(bytes, 8) != 13 ||
      !_isChunkType(bytes, 12, 0x49, 0x48, 0x44, 0x52)) {
    return false;
  }

  // This is intentionally conservative: color types 4/6 and tRNS mean the
  // image can contain transparency. An all-opaque alpha channel is therefore
  // skipped too; proving otherwise would require the full pixel scan avoided
  // here.
  final colorType = bytes[25];
  if (colorType == 4 || colorType == 6) return true;

  var offset = ihdrChunkEnd;
  while (offset + 12 <= bytes.lengthInBytes) {
    final dataLength = _readUint32(bytes, offset);
    if (dataLength > bytes.lengthInBytes - offset - 12) return false;

    final typeOffset = offset + 4;
    if (_isChunkType(bytes, typeOffset, 0x74, 0x52, 0x4e, 0x53) ||
        _isChunkType(bytes, typeOffset, 0x61, 0x63, 0x54, 0x4c)) {
      return true;
    }
    if (_isChunkType(bytes, typeOffset, 0x49, 0x44, 0x41, 0x54) ||
        _isChunkType(bytes, typeOffset, 0x49, 0x45, 0x4e, 0x44)) {
      return false;
    }
    offset += dataLength + 12;
  }
  return false;
}

int _readUint32(Uint8List bytes, int offset) {
  return bytes[offset] << 24 |
      bytes[offset + 1] << 16 |
      bytes[offset + 2] << 8 |
      bytes[offset + 3];
}

bool _isChunkType(Uint8List bytes, int offset, int a, int b, int c, int d) {
  return bytes[offset] == a &&
      bytes[offset + 1] == b &&
      bytes[offset + 2] == c &&
      bytes[offset + 3] == d;
}
