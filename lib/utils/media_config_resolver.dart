import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../core/models/media_binding.dart';
import '../core/services/chat/chat_service.dart';
import '../utils/image_compressor.dart';
import '../utils/media_spec.dart';

/// Per-chat config: ON -> fixed WebP spec, OFF -> disabled (raw verbatim).
/// Legacy ImageUploadQuality is intentionally ignored in both branches.
ImageCompressConfig resolveMediaImageConfig(
  BuildContext context,
  String? conversationId,
) {
  bool enabled = true;
  try {
    if (conversationId != null) {
      final chat = context.read<ChatService?>();
      final extras =
          chat?.getConversation(conversationId)?.extras ??
          const <String, dynamic>{};
      enabled = MediaAutoConvertBinding.fromExtras(extras).autoConvert;
    }
  } catch (_) {
    enabled = true;
  }
  if (!enabled) {
    return const ImageCompressConfig(
      enabled: false,
      quality: 100,
      maxLongEdge: kImageShortSide,
      includeTransparent: true,
    );
  }
  return ImageCompressConfig.autoConvert;
}

bool isMediaAutoConvertEnabled(BuildContext context, String? conversationId) {
  try {
    if (conversationId == null) return true;
    final chat = context.read<ChatService?>();
    final extras =
        chat?.getConversation(conversationId)?.extras ??
        const <String, dynamic>{};
    return MediaAutoConvertBinding.fromExtras(extras).autoConvert;
  } catch (_) {
    return true;
  }
}
