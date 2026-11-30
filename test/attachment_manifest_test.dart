import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:Kelivo/core/models/assistant.dart';
import 'package:Kelivo/core/models/chat_message.dart';
import 'package:Kelivo/core/models/message_part.dart';
import 'package:Kelivo/core/models/model_spec.dart';
import 'package:Kelivo/core/providers/settings_provider.dart';
import 'package:Kelivo/core/services/chat/attachment_manifest.dart';
import 'package:Kelivo/core/services/chat/chat_service.dart';
import 'package:Kelivo/features/home/services/message_builder_service.dart';

import 'support/business_test_harness.dart';

class _FakeBuildContext implements BuildContext {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeChatService extends ChatService {
  _FakeChatService(this._toolEventsByMessageId);

  final Map<String, List<Map<String, dynamic>>> _toolEventsByMessageId;

  @override
  List<Map<String, dynamic>> getToolEvents(String assistantMessageId) {
    return List<Map<String, dynamic>>.of(
      _toolEventsByMessageId[assistantMessageId] ?? const [],
    );
  }
}

void main() {
  group('buildInputCapabilityFragment', () {
    test('text-only models get no fragment', () {
      expect(buildInputCapabilityFragment(const [Modality.text]), isNull);
    });

    test('lists accepted modalities without tool guidance', () {
      final fragment = buildInputCapabilityFragment(const [
        Modality.text,
        Modality.image,
        Modality.audio,
        Modality.video,
        Modality.pdf,
      ]);
      expect(fragment, contains('text, image, audio, video, pdf'));
      expect(fragment, contains('inline content parts'));
      expect(fragment!.toLowerCase(), isNot(contains('ffmpeg')));
      expect(fragment.toLowerCase(), isNot(contains('tool')));
      expect(fragment.toLowerCase(), isNot(contains('should')));
      expect(fragment.toLowerCase(), isNot(contains('avoid')));
    });
  });

  group('buildAttachmentManifest', () {
    test('empty turns get no manifest', () {
      expect(buildAttachmentManifest(const []), isNull);
    });

    test('states native delivery factually', () {
      final manifest = buildAttachmentManifest([
        const AttachmentManifestEntry(
          kind: 'audio',
          name: 'clip.m4a',
          mime: 'audio/mp4',
          delivery: AttachmentDelivery.native,
          sizeBytes: 1024,
        ),
        const AttachmentManifestEntry(
          kind: 'video',
          name: 'capture.mp4',
          mime: 'video/mp4',
          delivery: AttachmentDelivery.native,
        ),
        const AttachmentManifestEntry(
          kind: 'pdf',
          name: 'report.pdf',
          mime: 'application/pdf',
          delivery: AttachmentDelivery.native,
        ),
      ]);
      expect(manifest, contains('audio `clip.m4a` (audio/mp4, 1.0 KB)'));
      expect(manifest, contains('attached as native audio input'));
      expect(manifest, contains('attached as native video input'));
      expect(manifest, contains('attached as native pdf input'));
      expect(manifest!.startsWith('<attachments>'), isTrue);
      expect(manifest.endsWith('</attachments>'), isTrue);
      expect(manifest.toLowerCase(), isNot(contains('ffmpeg')));
    });

    test('states unsupported, extracted, and workspace facts', () {
      final manifest = buildAttachmentManifest([
        const AttachmentManifestEntry(
          kind: 'audio',
          name: 'voice.mp3',
          mime: 'audio/mpeg',
          delivery: AttachmentDelivery.unsupported,
        ),
        const AttachmentManifestEntry(
          kind: 'file',
          name: 'notes.txt',
          mime: 'text/plain',
          delivery: AttachmentDelivery.extractedText,
        ),
        const AttachmentManifestEntry(
          kind: 'file',
          name: 'spec.pdf',
          mime: 'application/pdf',
          delivery: AttachmentDelivery.workspaceFile,
        ),
      ]);
      expect(manifest, contains('this model has no native audio input'));
      expect(manifest, contains('extracted text follows below'));
      expect(manifest, contains('available as a workspace file'));
    });

    test('sanitizes filenames so mirrors cannot break the block', () {
      final manifest = buildAttachmentManifest([
        const AttachmentManifestEntry(
          kind: 'file',
          name: 'a\nb`c',
          mime: 'text/plain',
          delivery: AttachmentDelivery.extractedText,
        ),
      ]);
      expect(manifest, contains('- file `a b\'c`'));
      expect(manifest, isNot(contains('\na b`c\n')));
    });
  });

  group('message assembly', () {
    test('capability fragment appends facts to the system message', () {
      final service = MessageBuilderService(
        chatService: _FakeChatService(const {}),
        contextProvider: _FakeBuildContext(),
      );
      final messages = <Map<String, dynamic>>[
        {'role': 'system', 'content': 'persona'},
        {'role': 'user', 'content': 'hi'},
      ];
      service.injectInputCapabilitiesPrompt(
        messages,
        ModelSpec(
          id: 'omni',
          displayName: 'omni',
          input: const [Modality.text, Modality.audio, Modality.video],
        ),
      );
      expect(messages.first['content'], contains('<multimodal_input>'));
      expect(messages.first['content'], contains('audio, video'));

      final before = (messages.first['content'] as String).length;
      service.injectInputCapabilitiesPrompt(
        messages,
        ModelSpec(id: 'text', displayName: 'text'),
      );
      expect((messages.first['content'] as String).length, before);
    });

    test('audio and video get a turn manifest without tool guidance', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = SettingsProvider(createBusinessTestPreferences());
      await settings.loaded;
      addTearDown(settings.dispose);

      final service = MessageBuilderService(
        chatService: _FakeChatService(const {}),
        contextProvider: _FakeBuildContext(),
      );
      final user = ChatMessage(
        id: 'u-av',
        role: 'user',
        conversationId: 'c1',
        parts: const [
          TextPart('what do you hear and see?'),
          FilePart(
            uri: '/tmp/meeting.m4a',
            name: 'meeting.m4a',
            mime: 'audio/mp4',
          ),
          FilePart(
            uri: '/tmp/capture.mp4',
            name: 'capture.mp4',
            mime: 'video/mp4',
          ),
        ],
      );
      final apiMessages = service.buildApiMessages(
        messages: [user],
        versionSelections: const {},
        currentConversation: null,
      );
      await service.processUserMessagesForApi(
        apiMessages,
        settings,
        const Assistant(id: 'a1', name: 'test'),
        sourceMessages: [user],
        nativeAudioInput: true,
        nativeVideoInput: true,
      );
      final content = apiMessages.single['content'] as String;
      expect(content, contains('what do you hear and see?'));
      expect(content, contains('<attachments>'));
      expect(content, contains('audio `meeting.m4a`'));
      expect(content, contains('attached as native audio input'));
      expect(content, contains('attached as native video input'));
      expect(content.toLowerCase(), isNot(contains('ffmpeg')));
    });

    test('unsupported audio is stated instead of silently dropped', () async {
      SharedPreferences.setMockInitialValues({});
      final settings = SettingsProvider(createBusinessTestPreferences());
      await settings.loaded;
      addTearDown(settings.dispose);

      final service = MessageBuilderService(
        chatService: _FakeChatService(const {}),
        contextProvider: _FakeBuildContext(),
      );
      final user = ChatMessage(
        id: 'u-unsupported',
        role: 'user',
        conversationId: 'c1',
        parts: const [
          TextPart('listen'),
          FilePart(
            uri: '/tmp/voice.mp3',
            name: 'voice.mp3',
            mime: 'audio/mpeg',
          ),
        ],
      );
      final apiMessages = service.buildApiMessages(
        messages: [user],
        versionSelections: const {},
        currentConversation: null,
      );
      await service.processUserMessagesForApi(
        apiMessages,
        settings,
        const Assistant(id: 'a1', name: 'test'),
        sourceMessages: [user],
      );
      expect(
        apiMessages.single['content'] as String,
        contains('this model has no native audio input'),
      );
      expect(File('/tmp/voice.mp3').existsSync(), isFalse);
    });
  });
}
