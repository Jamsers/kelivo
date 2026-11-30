import '../../models/model_spec.dart';

/// How one attachment reaches the model in this turn. Descriptive only:
/// the manifest states what exists, never how the model should act on it.
enum AttachmentDelivery {
  native,
  extractedText,
  workspaceFile,
  sandboxFile,
  ocrText,
  unsupported,
}

/// Factual statement of the model's direct-input support for this request.
/// Returns null for text-only models to avoid noise.
String? buildInputCapabilityFragment(List<Modality> input) {
  final modalities = input.toSet().toList()
    ..sort((a, b) => a.index.compareTo(b.index));
  if (modalities.length <= 1 && modalities.contains(Modality.text)) return null;
  if (modalities.isEmpty) return null;
  final names = [
    for (final modality in modalities) modality.name.toLowerCase(),
  ];
  return '<multimodal_input>\n'
      'Direct input accepted in this conversation: ${names.join(', ')}.\n'
      'When a user turn contains those, they arrive as inline content parts in the same turn.\n'
      '</multimodal_input>';
}

class AttachmentManifestEntry {
  const AttachmentManifestEntry({
    required this.kind,
    required this.name,
    required this.mime,
    required this.delivery,
    this.sizeBytes,
  });

  final String kind;
  final String name;
  final String mime;
  final AttachmentDelivery delivery;
  final int? sizeBytes;
}

/// Inventory of the files attached to one user turn, in attachment order.
/// Returns null when the turn has no attachments.
String? buildAttachmentManifest(List<AttachmentManifestEntry> entries) {
  if (entries.isEmpty) return null;
  final buffer = StringBuffer()..writeln('<attachments>');
  for (final entry in entries) {
    final name = _sanitizeName(entry.name);
    final mime = entry.mime.trim();
    final size = entry.sizeBytes == null
        ? ''
        : ', ${_formatBytes(entry.sizeBytes!)}';
    buffer.writeln(
      '- ${entry.kind} `$name` ($mime$size) — ${_deliveryText(entry.kind, entry.delivery)}',
    );
  }
  buffer.writeln('</attachments>');
  return buffer.toString().trimRight();
}

String _deliveryText(
  String kind,
  AttachmentDelivery delivery,
) => switch (delivery) {
  AttachmentDelivery.native => 'attached as native $kind input in this turn.',
  AttachmentDelivery.extractedText => 'extracted text follows below.',
  AttachmentDelivery.workspaceFile =>
    'available as a workspace file; extracted text is not included below.',
  AttachmentDelivery.sandboxFile =>
    'handed to the provider sandbox as a file; extracted text is not included below.',
  AttachmentDelivery.ocrText =>
    'OCR text is included at the start of the message.',
  AttachmentDelivery.unsupported => 'this model has no native $kind input.',
};

String _sanitizeName(String name) {
  final cleaned = name.trim().replaceAll(RegExp(r'[\r\n]+'), ' ');
  final withoutTicks = cleaned.replaceAll('`', "'");
  if (withoutTicks.isEmpty) return 'attachment';
  return withoutTicks.length > 120
      ? withoutTicks.substring(0, 120)
      : withoutTicks;
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
}
