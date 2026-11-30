// Auto media conversion spec (port of media-spec constants, minus
// versioning/inline-cap which are opencode-specific).
//
// Only the transform targets are kept here. Per-chat default is ON.

const int kImageShortSide = 1080;
const int kImageQuality = 80;

const String kAudioBitrate = '64k';
const int kAudioSampleRate = 44100;

const int kVideoShortSide = 540;
const int kVideoFps = 4;
const int kVideoCrf = 32;
const String kVideoPreset = 'slow';
const String kVideoAudioBitrate = '48k';
const int kVideoAudioSampleRate = 48000;

/// ffmpeg video filter: fps + even-dimension scale to short-side 540.
String videoFilter() {
  const fit = 'min(1,540/min(iw,ih))';
  return "fps=4,scale='2*floor(iw*$fit/2)':'2*floor(ih*$fit/2)'";
}
