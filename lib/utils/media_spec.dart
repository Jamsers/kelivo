// Auto media conversion spec (port of media-spec constants).
//
// Only the transform targets are kept here. Per-chat default is ON.

/// Bump to invalidate every cached conversion when the spec changes.
const int kMediaSpecVersion = 1;

const int kImageShortSide = 1080;
const int kImageQuality = 80;

const String kAudioBitrate = '64k';
const int kAudioSampleRate = 44100;

/// Already-compliant audio may sit a little above 64k without a re-encode.
const int kAudioMaxBitrate = 96000;

const int kVideoShortSide = 540;
const int kVideoFps = 4;
const int kVideoCrf = 32;
const String kVideoPreset = 'slow';
const String kVideoAudioBitrate = '48k';
const int kVideoAudioSampleRate = 48000;

/// ffmpeg video filter: fps + even-dimension scale to short-side 540.
String videoFilter() {
  const fit = 'min(1,$kVideoShortSide/min(iw,ih))';
  return 'fps=$kVideoFps,scale=\'2*floor(iw*$fit/2)\':\'2*floor(ih*$fit/2)\'';
}

/// True when the video already fits inside the conversion target:
/// short side at most [kVideoShortSide] and frame rate at most [kVideoFps].
bool videoCompliant({
  required int width,
  required int height,
  required double fps,
}) {
  final short = width < height ? width : height;
  return short <= kVideoShortSide && fps <= kVideoFps;
}

/// True when the audio already fits inside the conversion target:
/// MP3, mono, and bitrate at most [kAudioMaxBitrate].
bool audioCompliant({
  required String codec,
  required int channels,
  required int bitrate,
}) {
  return codec == 'mp3' &&
      channels == 1 &&
      bitrate > 0 &&
      bitrate <= kAudioMaxBitrate;
}

/// True when the image already fits inside the conversion target:
/// WebP with a short side at most [shortSide] (default [kImageShortSide]).
bool imageCompliant({
  required String mime,
  required int width,
  required int height,
  int shortSide = kImageShortSide,
}) {
  final short = width < height ? width : height;
  return mime.toLowerCase() == 'image/webp' && short <= shortSide;
}

/// Parses ffprobe's "30/1" and "30000/1001" frame-rate strings.
double frameRate(String value) {
  final parts = value.split('/');
  if (parts.length != 2) return 0;
  final numerator = double.tryParse(parts[0]) ?? 0;
  final denominator = double.tryParse(parts[1]) ?? 0;
  if (numerator == 0 || denominator == 0) return 0;
  return numerator / denominator;
}
