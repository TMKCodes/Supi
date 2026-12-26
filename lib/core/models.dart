import 'media.dart';

class Contact {
  const Contact(this.id, this.name, {this.verified = false});

  final String id;
  final String name;
  final bool verified;
}

class Group {
  const Group({
    required this.id,
    required this.name,
    required this.admin,
    required this.rev,
    required this.members,
    required this.active,
  });

  final String id;
  final String name;
  final String admin;
  final int rev;

  /// Identity to display name, including this device's user.
  final Map<String, String> members;

  /// False after leaving or being removed.
  final bool active;
}

enum Delivery { waiting, sent, delivered, read }

class Message {
  const Message({
    required this.id,
    required this.chat,
    required this.sender,
    required this.kind,
    required this.body,
    required this.at,
    required this.status,
    this.replyTo,
    this.expires,
    this.reactions = const {},
    this.media,
  });

  final String id;
  final String chat;
  final String sender;

  /// `text`, `media`, `note` (something that happened) or `deleted`.
  final String kind;
  final String body;
  final DateTime at;
  final Delivery status;
  final String? replyTo;
  final DateTime? expires;

  /// Identity to emoji.
  final Map<String, String> reactions;

  /// Set when [kind] is `media`. [body] is then the caption, which can be empty.
  final Media? media;

  /// Written by a person and not deleted.
  bool get isLive => kind == 'text' || kind == 'media';

  /// One line for the chat list and for quotes.
  String get summary {
    final what = switch (media?.kind) {
      null => '',
      MediaKind.photo => 'Photo',
      MediaKind.voice => 'Voice message',
      MediaKind.file => media!.name,
      MediaKind.video => 'Video',
    };
    final text = body.replaceAll('\n', ' ');
    return what.isEmpty
        ? text
        : text.isEmpty
        ? what
        : '$what: $text';
  }
}

class Chat {
  const Chat({
    required this.id,
    required this.title,
    required this.timer,
    required this.unread,
    this.last,
    this.contact,
    this.group,
  });

  final String id;
  final String title;

  /// Disappearing message timer in seconds. Zero is off.
  final int timer;
  final int unread;
  final Message? last;
  final Contact? contact;
  final Group? group;
}
