// Per-chat auto media conversion binding.
class MediaAutoConvertBinding {
  static const String extrasKey = 'media.autoConvert';

  final bool autoConvert;

  const MediaAutoConvertBinding({required this.autoConvert});

  factory MediaAutoConvertBinding.fromExtras(Map<String, dynamic> extras) {
    return MediaAutoConvertBinding(
      autoConvert: (extras[extrasKey] as bool?) ?? true,
    );
  }

  Map<String, dynamic> applyTo(Map<String, dynamic> extras) {
    final next = Map<String, dynamic>.from(extras);
    next[extrasKey] = autoConvert;
    return next;
  }
}
