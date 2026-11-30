import 'package:Kelivo/utils/media_spec.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('videoCompliant mirrors the conversion target', () {
    expect(videoCompliant(width: 960, height: 540, fps: 4), isTrue);
    expect(videoCompliant(width: 540, height: 540, fps: 4), isTrue);
    expect(videoCompliant(width: 1280, height: 720, fps: 4), isFalse);
    expect(videoCompliant(width: 960, height: 540, fps: 30), isFalse);
  });

  test('audioCompliant mirrors the conversion target', () {
    expect(audioCompliant(codec: 'mp3', channels: 1, bitrate: 64000), isTrue);
    expect(audioCompliant(codec: 'mp3', channels: 1, bitrate: 96000), isTrue);
    expect(audioCompliant(codec: 'mp3', channels: 1, bitrate: 128000), isFalse);
    expect(audioCompliant(codec: 'mp3', channels: 2, bitrate: 64000), isFalse);
    expect(audioCompliant(codec: 'aac', channels: 1, bitrate: 48000), isFalse);
  });

  test('imageCompliant mirrors the conversion target', () {
    expect(
      imageCompliant(mime: 'image/webp', width: 1600, height: 1080),
      isTrue,
    );
    expect(
      imageCompliant(mime: 'image/jpeg', width: 1600, height: 1080),
      isFalse,
    );
    expect(
      imageCompliant(mime: 'image/webp', width: 1920, height: 1440),
      isFalse,
    );
    expect(
      imageCompliant(
        mime: 'image/webp',
        width: 1920,
        height: 1440,
        shortSide: 1440,
      ),
      isTrue,
    );
  });

  test('frameRate parses ffprobe ratios', () {
    expect(frameRate('4/1'), 4);
    expect(frameRate('30000/1001'), closeTo(29.97, 0.01));
    expect(frameRate('0/0'), 0);
    expect(frameRate(''), 0);
    expect(frameRate('30'), 0);
  });
}
