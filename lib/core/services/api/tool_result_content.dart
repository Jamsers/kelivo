import 'request_image_context.dart';
import '../../../utils/mcp_structured_image.dart';
import '../mcp/mcp_image_snapshot.dart';
import '../mcp/mcp_media_snapshot.dart';

import 'chat_api_helpers.dart';

/// Reads typed MCP images, audio, video, documents, and successful media-tool
/// snapshots from metadata. Tool text, including rejected paths in errors,
/// never authorizes file reads.
class ToolResultContent {
  const ToolResultContent(
    this.text, [
    this.imageUrls = const [],
    this.audioUrls = const [],
    this.videoUrls = const [],
    this.documentUrls = const [],
  ]);

  final String text;
  final List<String> imageUrls;
  final List<String> audioUrls;
  final List<String> videoUrls;
  final List<String> documentUrls;

  static Future<ToolResultContent> read(
    String name,
    String content, {
    Map<String, dynamic>? metadata,
    bool canImageInput = true,
    bool canAudioInput = true,
    bool canVideoInput = true,
    bool canPdfInput = true,
    String? toolCallId,
  }) async {
    final imageContext = RequestImageContext.current;
    final workspace = metadata?['workspace'];
    if (workspace != null &&
        (workspace is! Map ||
            workspace['tool'] != name ||
            workspace['status'] != 'ok')) {
      return ToolResultContent(content);
    }
    final typed = readMcpResultMetadata(metadata);
    final imageUris = mcpResultImageUris(typed);
    final audioUris = mcpResultAudioUris(typed);
    final videoUris = mcpResultVideoUris(typed);
    final documentUris = mcpResultDocumentUris(typed);
    if (imageUris.isEmpty &&
        audioUris.isEmpty &&
        videoUris.isEmpty &&
        documentUris.isEmpty) {
      return ToolResultContent(content);
    }
    if (RequestImageContext.isReadImageResult(name, metadata) &&
        (imageContext == null || !imageUris.every(imageContext.ownsUri))) {
      return const ToolResultContent(
        'Image is unavailable in the current conversation context.',
      );
    }
    var text = content;
    for (final uri in imageUris) {
      text = text.replaceAll('![](${encodeMarkdownImageDestination(uri)})', '');
    }
    for (final uri in audioUris) {
      text = text.replaceAll(
        '[audio](${encodeMarkdownImageDestination(uri)})',
        '',
      );
    }
    for (final uri in videoUris) {
      text = text.replaceAll(
        '[video](${encodeMarkdownImageDestination(uri)})',
        '',
      );
    }
    for (final uri in documentUris) {
      text = text.replaceAll(
        '[pdf](${encodeMarkdownImageDestination(uri)})',
        '',
      );
    }
    text = text.trim();
    final notes = <String>[];

    // Images keep the context-aware reference delivery.
    List<String> images;
    String imageText = text;
    if (imageUris.isNotEmpty) {
      if (imageContext != null) {
        final refs = imageContext.toolReferences(
          name,
          imageUris,
          metadata,
          toolCallId,
        );
        if (canImageInput) {
          images = refs;
        } else {
          images = const [];
          for (final ref in refs) {
            final handle = RequestImageContext.referenceHandle(ref)!;
            imageText = [
              if (imageText.isNotEmpty) imageText,
              imageContext.omittedText(handle),
            ].join('\n');
          }
          if (refs.isEmpty) {
            imageText = [
              if (imageText.isNotEmpty) imageText,
              '(Image omitted: this model does not support image input.)',
            ].join('\n');
          }
        }
      } else if (!canImageInput) {
        images = const [];
        imageText = [
          if (imageText.isNotEmpty) imageText,
          '(Image omitted: this model does not support image input.)',
        ].join('\n');
      } else {
        images = <String>[];
        for (final uri in imageUris) {
          final url = workspace == null
              ? await McpImageSnapshot.readDataUrl(
                  uri,
                  autoConvert: imageContext?.autoConvert ?? false,
                )
              : await tryEncodeBase64DataUrl(uri);
          if (url != null) images.add(url);
        }
        if (images.isEmpty) {
          imageText = [
            if (imageText.isNotEmpty) imageText,
            '(Image snapshot is unavailable.)',
          ].join('\n');
        }
      }
    } else {
      images = const [];
    }

    Future<List<String>> encodeMedia(
      List<String> uris, {
      required bool allowed,
      required String kind,
    }) async {
      if (uris.isEmpty) return const [];
      if (!allowed) {
        notes.add('($kind omitted: this model does not support $kind input.)');
        return const [];
      }
      final urls = <String>[];
      for (final uri in uris) {
        final url = workspace == null
            ? await McpMediaSnapshot.readDataUrl(
                uri,
                autoConvert: imageContext?.autoConvert ?? false,
              )
            : await tryEncodeBase64DataUrl(uri);
        if (url != null) urls.add(url);
      }
      if (urls.isEmpty) notes.add('($kind snapshot is unavailable.)');
      return urls;
    }

    final audios = await encodeMedia(
      audioUris,
      allowed: canAudioInput,
      kind: 'Audio',
    );
    final videos = await encodeMedia(
      videoUris,
      allowed: canVideoInput,
      kind: 'Video',
    );
    final documents = await encodeMedia(
      documentUris,
      allowed: canPdfInput,
      kind: 'PDF',
    );
    final finalText = [
      if (imageText.isNotEmpty) imageText,
      ...notes,
    ].join('\n');
    return ToolResultContent(finalText, images, audios, videos, documents);
  }

  bool get _hasNonTextMedia =>
      imageUrls.isNotEmpty ||
      audioUrls.isNotEmpty ||
      videoUrls.isNotEmpty ||
      documentUrls.isNotEmpty;

  /// Responses API carries images and PDFs; audio/video fall back to text
  /// because the API has no such input parts.
  Object get responsesOutput {
    if (!_hasNonTextMedia) return text;
    return [
      if (text.isNotEmpty) {'type': 'input_text', 'text': text},
      for (final url in imageUrls)
        {'type': 'input_image', 'image_url': url, 'detail': 'high'},
      for (final url in documentUrls) {'type': 'input_file', 'file_data': url},
      if (audioUrls.isNotEmpty)
        {
          'type': 'input_text',
          'text':
              '(Audio omitted: Responses API does not support audio input.)',
        },
      if (videoUrls.isNotEmpty)
        {
          'type': 'input_text',
          'text':
              '(Video omitted: Responses API does not support video input.)',
        },
    ];
  }

  /// Claude Messages carries images and PDF documents; audio/video fall back
  /// to text because the API has no such input parts.
  Object get claudeContent {
    if (!_hasNonTextMedia) {
      return text.trim().isEmpty ? '(no output)' : text;
    }
    return [
      if (text.isNotEmpty) {'type': 'text', 'text': text},
      for (final url in imageUrls)
        {
          'type': 'image',
          'source': {
            'type': 'base64',
            'media_type': mimeFromDataUrl(url),
            'data': url.substring(url.indexOf(',') + 1),
          },
        },
      for (final url in documentUrls)
        {
          'type': 'document',
          'source': {
            'type': 'base64',
            'media_type': 'application/pdf',
            'data': url.substring(url.indexOf(',') + 1),
          },
        },
      if (audioUrls.isNotEmpty)
        {
          'type': 'text',
          'text': '(Audio omitted: Claude API does not support audio input.)',
        },
      if (videoUrls.isNotEmpty)
        {
          'type': 'text',
          'text': '(Video omitted: Claude API does not support video input.)',
        },
    ];
  }

  /// Gemini inline parts for every native modality. Callers spread this after
  /// the `functionResponse` part (see `google_common.dart`).
  List<Map<String, dynamic>> get googleMediaParts => [
    for (final url in imageUrls)
      {
        'inlineData': {
          'mimeType': mimeFromDataUrl(url),
          'data': url.substring(url.indexOf(',') + 1),
        },
      },
    for (final url in audioUrls)
      {
        'inlineData': {
          'mimeType': _geminiMime(mimeFromDataUrl(url)),
          'data': url.substring(url.indexOf(',') + 1),
        },
      },
    for (final url in videoUrls)
      {
        'inlineData': {
          'mimeType': _geminiMime(mimeFromDataUrl(url)),
          'data': url.substring(url.indexOf(',') + 1),
        },
      },
    for (final url in documentUrls)
      {
        'inlineData': {
          'mimeType': 'application/pdf',
          'data': url.substring(url.indexOf(',') + 1),
        },
      },
  ];

  List<Map<String, dynamic>> get googleImageParts => [
    for (final url in imageUrls)
      {
        'inlineData': {
          'mimeType': mimeFromDataUrl(url),
          'data': url.substring(url.indexOf(',') + 1),
        },
      },
  ];
}

/// Mirrors `NativeInputAttachments._geminiMime` for tool-result payloads.
/// Kept local so tool delivery does not depend on the attachment builder.
String _geminiMime(String mime) => switch (mime.toLowerCase()) {
  'audio/mp4' || 'audio/x-m4a' => 'audio/m4a',
  'audio/x-wav' || 'audio/wave' => 'audio/wav',
  'audio/x-flac' => 'audio/flac',
  'audio/x-aiff' => 'audio/aiff',
  'video/quicktime' => 'video/mov',
  'video/x-msvideo' => 'video/avi',
  'video/x-ms-wmv' => 'video/wmv',
  _ => mime,
};
