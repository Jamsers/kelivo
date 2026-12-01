import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../models/chat_message.dart';
import '../../models/message_part.dart';
import '../../../utils/mcp_structured_image.dart';
import '../../utils/multimodal_input_utils.dart';

/// Media-tool descriptors mirroring [ViewImageTool].
///
/// Each tool has two independent inputs: a workspace `path` (file viewer) and
/// a conversation `<modality>_id` (history recall). `withHistory` merges the
/// recall parameters into an existing file-viewer definition, or creates a
/// recall-only tool when no workspace file viewer exists.
abstract final class ListenAudioTool {
  static const name = 'listen_audio';
  static const idParam = 'audio_id';
  static const historyDescription =
      'Audio already included in messages can be inspected directly; do not call this tool for them. '
      'Use audio_id only to retrieve conversation audio that is missing from the current context. '
      'Call with no audio selected to list available conversation audio; pass next_offset as offset to list more. '
      'Omit path when using audio_id.';

  static Map<String, dynamic> withHistory([
    Map<String, dynamic>? fileDefinition,
  ]) {
    final function =
        (fileDefinition?['function'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final parameters =
        (function['parameters'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    return {
      'type': 'function',
      'function': <String, dynamic>{
        ...function,
        'name': name,
        'strict': false,
        'description': [
          if (function['description'] case final String description)
            description,
          historyDescription,
        ].join(' '),
        'parameters': <String, dynamic>{
          ...parameters,
          'type': 'object',
          'properties': <String, dynamic>{
            ...?(parameters['properties'] as Map?)?.cast<String, dynamic>(),
            idParam: {
              'type': 'string',
              'pattern': r'^aud_[0-9a-f]{20}$',
              'description':
                  'Copy the exact aud_ identifier from an omitted-audio placeholder or audio listing. '
                  'Never invent an ID such as aud_1. If the ID is unknown, call with no audio selected to list available audio first.',
            },
            'offset': {
              'type': 'integer',
              'minimum': 0,
              'description':
                  'Offset for listing conversation audio; default 0.',
            },
          },
          'required': <String>[],
          'additionalProperties': false,
        },
      },
    };
  }

  static bool supportsFiles(Map tool) => _hasParameter(tool, 'path');

  static bool supportsHistory(Map tool) => _hasParameter(tool, idParam);

  static bool _hasParameter(Map tool, String parameter) {
    final function = tool['function'] is Map ? tool['function'] as Map : tool;
    final parameters = function['parameters'] ?? function['input_schema'];
    return function['name'] == name &&
        parameters is Map &&
        parameters['properties'] is Map &&
        (parameters['properties'] as Map).containsKey(parameter);
  }

  static Map<String, dynamic>? withoutHistory(Map<String, dynamic> tool) {
    return _withoutHistory(tool, name, idParam, historyDescription);
  }
}

abstract final class WatchVideoTool {
  static const name = 'watch_video';
  static const idParam = 'video_id';
  static const historyDescription =
      'Video already included in messages can be inspected directly; do not call this tool for them. '
      'Use video_id only to retrieve conversation video that is missing from the current context. '
      'Call with no video selected to list available conversation video; pass next_offset as offset to list more. '
      'Omit path when using video_id.';

  static Map<String, dynamic> withHistory([
    Map<String, dynamic>? fileDefinition,
  ]) {
    final function =
        (fileDefinition?['function'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final parameters =
        (function['parameters'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    return {
      'type': 'function',
      'function': <String, dynamic>{
        ...function,
        'name': name,
        'strict': false,
        'description': [
          if (function['description'] case final String description)
            description,
          historyDescription,
        ].join(' '),
        'parameters': <String, dynamic>{
          ...parameters,
          'type': 'object',
          'properties': <String, dynamic>{
            ...?(parameters['properties'] as Map?)?.cast<String, dynamic>(),
            idParam: {
              'type': 'string',
              'pattern': r'^vid_[0-9a-f]{20}$',
              'description':
                  'Copy the exact vid_ identifier from an omitted-video placeholder or video listing. '
                  'Never invent an ID such as vid_1. If the ID is unknown, call with no video selected to list available video first.',
            },
            'offset': {
              'type': 'integer',
              'minimum': 0,
              'description':
                  'Offset for listing conversation video; default 0.',
            },
          },
          'required': <String>[],
          'additionalProperties': false,
        },
      },
    };
  }

  static bool supportsFiles(Map tool) => _hasParameter(tool, 'path');

  static bool supportsHistory(Map tool) => _hasParameter(tool, idParam);

  static bool _hasParameter(Map tool, String parameter) {
    final function = tool['function'] is Map ? tool['function'] as Map : tool;
    final parameters = function['parameters'] ?? function['input_schema'];
    return function['name'] == name &&
        parameters is Map &&
        parameters['properties'] is Map &&
        (parameters['properties'] as Map).containsKey(parameter);
  }

  static Map<String, dynamic>? withoutHistory(Map<String, dynamic> tool) {
    return _withoutHistory(tool, name, idParam, historyDescription);
  }
}

abstract final class ReadPdfTool {
  static const name = 'read_pdf';
  static const idParam = 'document_id';
  static const historyDescription =
      'PDFs already included in messages can be inspected directly; do not call this tool for them. '
      'Use document_id only to retrieve conversation PDF that is missing from the current context. '
      'Call with no PDF selected to list available conversation PDFs; pass next_offset as offset to list more. '
      'Omit path when using document_id.';

  static Map<String, dynamic> withHistory([
    Map<String, dynamic>? fileDefinition,
  ]) {
    final function =
        (fileDefinition?['function'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final parameters =
        (function['parameters'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    return {
      'type': 'function',
      'function': <String, dynamic>{
        ...function,
        'name': name,
        'strict': false,
        'description': [
          if (function['description'] case final String description)
            description,
          historyDescription,
        ].join(' '),
        'parameters': <String, dynamic>{
          ...parameters,
          'type': 'object',
          'properties': <String, dynamic>{
            ...?(parameters['properties'] as Map?)?.cast<String, dynamic>(),
            idParam: {
              'type': 'string',
              'pattern': r'^doc_[0-9a-f]{20}$',
              'description':
                  'Copy the exact doc_ identifier from an omitted-PDF placeholder or PDF listing. '
                  'Never invent an ID such as doc_1. If the ID is unknown, call with no PDF selected to list available PDFs first.',
            },
            'offset': {
              'type': 'integer',
              'minimum': 0,
              'description': 'Offset for listing conversation PDFs; default 0.',
            },
          },
          'required': <String>[],
          'additionalProperties': false,
        },
      },
    };
  }

  static bool supportsFiles(Map tool) => _hasParameter(tool, 'path');

  static bool supportsHistory(Map tool) => _hasParameter(tool, idParam);

  static bool _hasParameter(Map tool, String parameter) {
    final function = tool['function'] is Map ? tool['function'] as Map : tool;
    final parameters = function['parameters'] ?? function['input_schema'];
    return function['name'] == name &&
        parameters is Map &&
        parameters['properties'] is Map &&
        (parameters['properties'] as Map).containsKey(parameter);
  }

  static Map<String, dynamic>? withoutHistory(Map<String, dynamic> tool) {
    return _withoutHistory(tool, name, idParam, historyDescription);
  }
}

Map<String, dynamic>? _withoutHistory(
  Map<String, dynamic> tool,
  String toolName,
  String idParam,
  String historyDescription,
) {
  final wrapped = tool['function'] is Map;
  final function = wrapped ? tool['function'] as Map : tool;
  if (function['name'] != toolName) return tool;
  final schemaKey = function.containsKey('input_schema')
      ? 'input_schema'
      : 'parameters';
  if (!function.containsKey(schemaKey)) return tool;
  final parameters = function[schemaKey] as Map;
  if (parameters['properties'] is! Map) return tool;
  final properties = parameters['properties'] as Map;
  if (!properties.containsKey(idParam)) return tool;
  final fileFunction = <String, dynamic>{
    ...function.cast<String, dynamic>(),
    if (function['description'] case final String description)
      'description': description.replaceAll(historyDescription, '').trim(),
    schemaKey: <String, dynamic>{
      ...parameters.cast<String, dynamic>(),
      'properties': <String, dynamic>{
        for (final entry in properties.entries)
          if (entry.key != idParam && entry.key != 'offset')
            entry.key as String: entry.value,
      },
      'required': ['path'],
    },
  };
  return wrapped ? {...tool, 'function': fileFunction} : fileFunction;
}

/// One recallable conversation media occurrence for audio/video/PDF tools.
typedef MediaRecallItem = ({
  String id,
  String uri,
  String mime,
  String label,
  String source,
  String messageId,
});

String _mediaRecallId(String kind, String key) =>
    '${kind}_'
    '${sha256.convert(utf8.encode(key)).toString().substring(0, 20)}';

bool _matchesKind(String mime, String kind) => switch (kind) {
  'audio' => isAudioMime(mime),
  'video' => isVideoMime(mime),
  'document' => isPdfMime(mime),
  _ => false,
};

/// Collect audio (`audio`), video (`video`), or PDF (`document`) occurrences
/// from user `FilePart`s and persisted tool results, in message order.
///
/// Tool results are read from typed `metadata.mcpResult` only; free text never
/// authorizes a URI. Workspace results must be successful (`status == ok` and
/// tool name matches) before their snapshots qualify.
List<MediaRecallItem> collectMediaRecallItems(
  List<ChatMessage> messages,
  String kind,
) {
  final prefix = switch (kind) {
    'audio' => 'aud',
    'video' => 'vid',
    _ => 'doc',
  };
  final out = <MediaRecallItem>[];
  for (final message in messages) {
    for (var ordinal = 0; ordinal < message.parts.length; ordinal++) {
      final part = message.parts[ordinal];
      if (part is FilePart) {
        if (part.unavailable) continue;
        final mime = (part.mime ?? inferMediaMimeFromSource(part.uri)).trim();
        if (!_matchesKind(mime, kind)) continue;
        final key = '${message.id}|part:$ordinal|0';
        out.add((
          id: _mediaRecallId(prefix, key),
          uri: part.uri,
          mime: mime.isEmpty ? inferMediaMimeFromSource(part.uri) : mime,
          label: part.name.isNotEmpty ? part.name : '$kind ${out.length + 1}',
          source: message.role,
          messageId: message.id,
        ));
      } else if (part is ImagePart) {
        // Image parts are never audio/video/PDF; skip explicitly.
        continue;
      } else if (part is ToolCallPart) {
        try {
          final event = jsonDecode(part.payloadJson);
          if (event is! Map) continue;
          final rawMetadata = event['metadata'];
          final metadata = rawMetadata is Map
              ? rawMetadata.cast<String, dynamic>()
              : null;
          final name = (event['name'] ?? '').toString();
          final workspace = metadata?['workspace'];
          if (workspace != null &&
              (workspace is! Map ||
                  workspace['status'] != 'ok' ||
                  workspace['tool'] != name)) {
            continue;
          }
          final typed = readMcpResultMetadata(metadata);
          final uris = switch (kind) {
            'audio' => mcpResultAudioUris(typed),
            'video' => mcpResultVideoUris(typed),
            _ => mcpResultDocumentUris(typed),
          };
          final call = (event['id'] ?? 'part:$ordinal').toString();
          for (var i = 0; i < uris.length; i++) {
            final key = '${message.id}|tool:$call|$i';
            out.add((
              id: _mediaRecallId(prefix, key),
              uri: uris[i],
              mime: inferMediaMimeFromSource(uris[i]),
              label: '$name · ${i + 1}',
              source: 'tool',
              messageId: message.id,
            ));
          }
        } on FormatException {
          // Malformed persisted tool records never authorize a URI.
        }
      }
    }
  }
  return out;
}
