import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';

import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/providers/assistant_provider.dart';
import 'package:Kelivo/core/providers/mcp_provider.dart';
import 'package:Kelivo/core/services/api/tool_result_content.dart';
import 'package:Kelivo/core/services/mcp/mcp_media_snapshot.dart';
import 'package:Kelivo/core/services/mcp/mcp_tool_service.dart';
import 'package:Kelivo/core/services/tools/media_view_tools.dart';
import 'package:Kelivo/core/services/tool_media.dart';
import 'package:Kelivo/utils/mcp_structured_image.dart';
import 'package:Kelivo/utils/sandbox_path_resolver.dart';
import 'package:mcp_client/mcp_client.dart' as mcp;

import '../../../support/business_test_harness.dart';
import '../../../support/claude_test_api.dart' show FakePathProviderPlatform;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late Directory directory;
  late PathProviderPlatform originalPaths;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('media_tools_');
    await Directory('${directory.path}/images').create();
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = FakePathProviderPlatform(directory.path);
    SandboxPathResolver.debugSetDirs(docsDir: directory.path);
  });

  tearDown(() async {
    PathProviderPlatform.instance = originalPaths;
    SandboxPathResolver.debugSetDirs();
    await directory.delete(recursive: true);
  });

  test('typed media metadata round-trips per modality', () {
    final metadata = mcpResultMetadata(
      const [],
      audioUris: const ['aud.mp3'],
      videoUris: const ['vid.mp4'],
      documentUris: const ['doc.pdf'],
    );
    final typed = readMcpResultMetadata({kMcpResultMetadataKey: metadata});
    expect(mcpResultImageUris(typed), isEmpty);
    expect(mcpResultAudioUris(typed), ['aud.mp3']);
    expect(mcpResultVideoUris(typed), ['vid.mp4']);
    expect(mcpResultDocumentUris(typed), ['doc.pdf']);
  });

  test('ToolMedia validates kinds by extension and PDF magic', () {
    final audio = Uint8List.fromList([0, 1, 2, 3]);
    expect(
      ToolMedia.validate(
        bytes: audio,
        kind: ToolMediaKind.audio,
        source: 'x.mp3',
      ),
      'audio/mpeg',
    );
    expect(
      () => ToolMedia.validate(
        bytes: audio,
        kind: ToolMediaKind.video,
        source: 'x.mp3',
      ),
      throwsA(isA<Exception>()),
    );
    final pdf = Uint8List.fromList('%PDF-1.4 fake'.codeUnits);
    expect(
      ToolMedia.validate(
        bytes: pdf,
        kind: ToolMediaKind.document,
        source: 'x.pdf',
      ),
      'application/pdf',
    );
    expect(
      () => ToolMedia.validate(
        bytes: audio,
        kind: ToolMediaKind.document,
        source: 'x.pdf',
      ),
      throwsA(isA<Exception>()),
    );
    expect(ToolMedia.extensionForMime('video/quicktime'), 'mov');
    expect(ToolMedia.extensionForMime('application/pdf'), 'pdf');
  });

  test('readAndConvertFile returns small files verbatim', () async {
    final file = File('${directory.path}/small.mp4');
    final bytes = Uint8List.fromList([0, 1, 2, 3, 4, 5]);
    await file.writeAsBytes(bytes);
    final read = await ToolMedia.readAndConvertFile(
      hostPath: file.path,
      kind: ToolMediaKind.video,
      autoConvert: false,
      conversationId: 'c',
    );
    expect(read.bytes, bytes);
    expect(read.mime, 'video/mp4');
    expect(
      () => ToolMedia.readAndConvertFile(
        hostPath: file.path,
        kind: ToolMediaKind.audio,
        autoConvert: false,
        conversationId: 'c',
      ),
      throwsA(isA<Exception>()),
    );
  });

  test('maybeConvert is verbatim when disabled or converter fails', () async {
    final bytes = Uint8List.fromList([0xff, 0xfb, 0x90, 0x00]);
    final off = await ToolMedia.maybeConvert(
      bytes: bytes,
      mime: 'audio/mpeg',
      sourceName: 'voice.mp3',
      autoConvert: false,
      conversationId: 'c',
    );
    expect(off.bytes, bytes);
    expect(off.mime, 'audio/mpeg');
    // On test VMs without ffmpeg the converter fails closed to verbatim;
    // PDFs never convert.
    final on = await ToolMedia.maybeConvert(
      bytes: bytes,
      mime: 'audio/mpeg',
      sourceName: 'voice.mp3',
      autoConvert: true,
      conversationId: 'c',
    );
    expect(on.bytes, bytes);
    expect(on.mime, 'audio/mpeg');
    final pdf = await ToolMedia.maybeConvert(
      bytes: bytes,
      mime: 'application/pdf',
      sourceName: 'doc.pdf',
      autoConvert: true,
      conversationId: 'c',
    );
    expect(pdf.bytes, bytes);
    expect(pdf.mime, 'application/pdf');
  });

  test('ToolResultContent delivers audio as a data URL', () async {
    final file = File('${directory.path}/images/mcp_audio_voice.mp3');
    final bytes = Uint8List.fromList([0xff, 0xfb, 0x90, 0x00]);
    await file.writeAsBytes(bytes);
    final markdown =
        'Note\n[audio](${encodeMarkdownImageDestination(file.path)})';
    final result = await ToolResultContent.read(
      'listen_audio',
      markdown,
      metadata: {
        kMcpResultMetadataKey: mcpResultMetadata(
          const [],
          audioUris: [file.path],
        ),
      },
    );
    expect(result.text, 'Note');
    expect(result.audioUrls, ['data:audio/mpeg;base64,${base64Encode(bytes)}']);
    expect(result.googleMediaParts.single['inlineData'], {
      'mimeType': 'audio/mpeg',
      'data': base64Encode(bytes),
    });
    // Responses has no audio part; the getter degrades to text.
    expect(
      jsonEncode(result.responsesOutput),
      contains('does not support audio'),
    );
  });

  test('ToolResultContent omits media for non-supporting models', () async {
    final file = File('${directory.path}/doc.pdf');
    await file.writeAsBytes(Uint8List.fromList('%PDF-1.4 fake'.codeUnits));
    final result = await ToolResultContent.read(
      'read_pdf',
      '[pdf](${encodeMarkdownImageDestination(file.path)})',
      metadata: {
        kMcpResultMetadataKey: mcpResultMetadata(
          const [],
          documentUris: [file.path],
        ),
      },
      canPdfInput: false,
    );
    expect(result.documentUrls, isEmpty);
    expect(result.text, contains('does not support PDF input'));
    expect(result.text, isNot(contains(file.path)));
  });

  test('ToolResultContent emits Claude PDF documents natively', () async {
    final file = File('${directory.path}/doc.pdf');
    await file.writeAsBytes(Uint8List.fromList('%PDF-1.4 fake'.codeUnits));
    final result = await ToolResultContent.read(
      'read_pdf',
      '[pdf](${encodeMarkdownImageDestination(file.path)})',
      metadata: {
        kMcpResultMetadataKey: mcpResultMetadata(
          const [],
          documentUris: [file.path],
        ),
      },
    );
    final content = result.claudeContent;
    expect(content, isA<List>());
    final doc = (content as List).firstWhere((p) => p['type'] == 'document');
    expect(doc['source']['media_type'], 'application/pdf');
    expect(doc['source']['data'], isNotEmpty);
  });

  test('descriptors expose file and history parameters', () {
    final audioFile = {
      'type': 'function',
      'function': {
        'name': 'listen_audio',
        'description': 'Listen.',
        'parameters': {
          'type': 'object',
          'properties': {
            'path': {'type': 'string'},
          },
        },
      },
    };
    final merged = ListenAudioTool.withHistory(audioFile);
    final fn = merged['function'] as Map;
    final props = (fn['parameters'] as Map)['properties'] as Map;
    expect(props.containsKey('path'), isTrue);
    expect(props.containsKey('audio_id'), isTrue);
    expect(ListenAudioTool.supportsFiles(merged), isTrue);
    expect(ListenAudioTool.supportsHistory(merged), isTrue);
    expect(WatchVideoTool.name, 'watch_video');
    expect(ReadPdfTool.idParam, 'document_id');
  });

  test('recall collection reads file parts and typed tool metadata', () {
    final docUri = '${directory.path}/doc.pdf';
    final messages = [
      ChatMessage(
        id: 'm1',
        role: 'user',
        conversationId: 'c',
        parts: [
          FilePart(
            uri: '/tmp/voice.mp3',
            name: 'voice.mp3',
            mime: 'audio/mpeg',
          ),
          FilePart(uri: '/tmp/image.png', name: 'image.png', mime: 'image/png'),
        ],
      ),
      ChatMessage(
        id: 'm2',
        role: 'assistant',
        conversationId: 'c',
        parts: [
          ToolCallPart(
            jsonEncode({
              'id': 'call-1',
              'name': 'view',
              'metadata': {
                kMcpResultMetadataKey: mcpResultMetadata(
                  const [],
                  documentUris: [docUri],
                ),
              },
            }),
          ),
        ],
      ),
    ];
    final audios = collectMediaRecallItems(messages, 'audio');
    expect(audios, hasLength(1));
    expect(audios.single.id, matches(r'^aud_[0-9a-f]{20}$'));
    expect(audios.single.uri, '/tmp/voice.mp3');
    final docs = collectMediaRecallItems(messages, 'document');
    expect(docs, hasLength(1));
    expect(docs.single.uri, docUri);
    expect(collectMediaRecallItems(messages, 'video'), isEmpty);
  });

  test('MCP audio and PDF resource blob reach native delivery', () async {
    final audioBytes = Uint8List.fromList([0xff, 0xfb, 0x90, 0x00]);
    final pdfBytes = Uint8List.fromList('%PDF-1.4 fake'.codeUnits);
    final provider = _MediaMcpProvider([
      mcp.TextContent(text: 'here'),
      mcp.AudioContent(data: base64Encode(audioBytes), mimeType: 'audio/mpeg'),
      mcp.ResourceContent(
        uri: 'res://doc.pdf',
        blob: base64Encode(pdfBytes),
        mimeType: 'application/pdf',
      ),
    ]);
    final assistants = AssistantProvider(
      preferences: createBusinessTestPreferences(),
    );
    final service = McpToolService();
    addTearDown(provider.dispose);
    addTearDown(assistants.dispose);
    addTearDown(service.dispose);
    await assistants.loaded;
    final assistantId = await assistants.addAssistant(name: 'Test');
    await assistants.updateAssistant(
      assistants
          .getById(assistantId)!
          .copyWith(mcpServerIds: const ['server-id']),
    );
    final raw = await service.callToolForAssistant(
      provider,
      assistants,
      assistantId: assistantId,
      toolName: 'media',
    );
    expect(raw.audioUris, hasLength(1));
    expect(
      raw.audioUris.single,
      startsWith('kelivo-file:///images/mcp_audio_'),
    );
    expect(raw.documentUris, hasLength(1));
    expect(
      raw.documentUris.single,
      startsWith('kelivo-file:///images/mcp_pdf_'),
    );
    expect(raw.markdown, contains('here'));
    expect(raw.markdown, contains('[audio]('));
    expect(raw.markdown, contains('[pdf]('));
    final result = ClientToolResult.fromHandler(raw);
    final media = await ToolResultContent.read(
      'media',
      result.content,
      metadata: result.metadata,
    );
    expect(media.text, 'here');
    expect(media.audioUrls, [
      'data:audio/mpeg;base64,${base64Encode(audioBytes)}',
    ]);
    expect(media.documentUrls, [
      'data:application/pdf;base64,${base64Encode(pdfBytes)}',
    ]);
    expect(media.googleMediaParts, hasLength(2));
  });

  test('MCP media URL downloads stream to disk and snapshot', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final bytes = Uint8List.fromList([0xff, 0xfb, 0x90, 0x00]);
    server.listen((request) async {
      request.response.headers.contentType = ContentType('audio', 'mpeg');
      request.response.add(bytes);
      await request.response.close();
    });
    final uri = await McpMediaSnapshot.download(
      'http://127.0.0.1:${server.port}/voice.mp3',
      'audio/mpeg',
    );
    expect(uri, isNotNull);
    expect(uri, contains('mcp_audio_'));
    expect(uri, endsWith('.mp3'));
    final dataUrl = await McpMediaSnapshot.readDataUrl(uri!);
    expect(dataUrl, 'data:audio/mpeg;base64,${base64Encode(bytes)}');
  });
}

class _MediaMcpProvider extends McpProvider {
  _MediaMcpProvider(this.contents)
    : super(preferences: createBusinessTestPreferences());

  final List<mcp.Content> contents;

  @override
  List<McpServerConfig> get servers => [
    McpServerConfig(
      id: 'server-id',
      enabled: true,
      name: 'Remote MCP',
      transport: McpTransportType.http,
      tools: [McpToolConfig(enabled: true, name: 'media')],
    ),
  ];

  @override
  Future<void> connect(String id) async {}

  @override
  Future<mcp.CallToolResult?> callTool(
    String serverId,
    String toolName,
    Map<String, dynamic> args,
  ) async {
    return mcp.CallToolResult(contents);
  }
}
