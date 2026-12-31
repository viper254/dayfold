/// A journal entry after its private fields have been decrypted locally.
final class JournalEntry {
  const JournalEntry({
    required this.id,
    required this.title,
    required this.body,
    required this.createdAt,
    required this.updatedAt,
    required this.revision,
    this.isDraft = false,
  });

  final String id;
  final String title;
  final String body;
  final DateTime createdAt;
  final DateTime updatedAt;
  final int revision;

  /// Drafts are already encrypted and durable, but have not been explicitly
  /// marked complete by the user.
  final bool isDraft;
}
