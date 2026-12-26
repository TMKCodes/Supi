import 'dart:convert';

import 'package:flutter/material.dart';

import '../core/engine.dart';
import '../core/store.dart';
import 'emoji_data.dart';
import 'theme.dart';

/// The people who read this in every font size get the same grid.
const _cell = 48.0;

const _icons = <IconData>[
  Icons.schedule,
  Icons.emoji_emotions_outlined,
  Icons.waving_hand_outlined,
  Icons.pets_outlined,
  Icons.restaurant_outlined,
  Icons.directions_car_outlined,
  Icons.sports_soccer_outlined,
  Icons.lightbulb_outline,
  Icons.favorite_outline,
  Icons.flag_outlined,
];

final _groups = [
  for (final g in emojiGroups.values)
    [
      for (final e in g.split(' '))
        e.endsWith('*') && e.length > 1
            ? (e.substring(0, e.length - 1), true)
            : (e, false),
    ],
];

List<String> _recent(Engine engine) =>
    (jsonDecode(engine.db.get('emoji') ?? '[]') as List).cast<String>();

void _remember(Engine engine, String emoji) {
  final list = [emoji, ..._recent(engine).where((e) => e != emoji)];
  engine.db.put('emoji', jsonEncode(list.take(40).toList()));
}

/// [emoji] with a skin tone from 0 to 4.
String withTone(String emoji, int tone) {
  final r = emoji.runes.toList();
  return String.fromCharCodes([
    r.first,
    0x1f3fb + tone,
    // The tone takes the place of the mark that asks for a colour picture.
    ...r.skip(r.length > 1 && r[1] == 0xfe0f ? 2 : 1),
  ]);
}

/// Puts [emoji] where the cursor is, over anything selected.
void insertAtCursor(TextEditingController c, String emoji) {
  final v = c.value;
  final at = v.selection.isValid
      ? v.selection
      : TextSelection.collapsed(offset: v.text.length);
  c.value = TextEditingValue(
    text: v.text.replaceRange(at.start, at.end, emoji),
    selection: TextSelection.collapsed(offset: at.start + emoji.length),
  );
}

/// Deletes what is selected, or one whole character or emoji before the cursor.
void deleteAtCursor(TextEditingController c) {
  final v = c.value;
  final at = v.selection.isValid
      ? v.selection
      : TextSelection.collapsed(offset: v.text.length);
  final before = at.textBefore(v.text);
  final kept = at.isCollapsed
      ? before.characters.skipLast(1).toString()
      : before;
  c.value = TextEditingValue(
    text: kept + at.textAfter(v.text),
    selection: TextSelection.collapsed(offset: kept.length),
  );
}

/// Every emoji by kind, for keyboards that have none. What was used lately is
/// kept in the encrypted database.
class EmojiPanel extends StatefulWidget {
  const EmojiPanel({
    super.key,
    required this.engine,
    required this.onPick,
    this.onDelete,
  });

  final Engine engine;
  final ValueChanged<String> onPick;
  final VoidCallback? onDelete;

  @override
  State<EmojiPanel> createState() => _EmojiPanelState();
}

class _EmojiPanelState extends State<EmojiPanel> {
  // Not reordered while open, or emoji would move under the finger.
  late final recent = _recent(widget.engine);
  late int group = recent.isEmpty ? 1 : 0;

  void _pick(String e) {
    _remember(widget.engine, e);
    widget.onPick(e);
  }

  Future<void> _tones(BuildContext cell, String e) async {
    final box = cell.findRenderObject()! as RenderBox;
    final over = Overlay.of(context).context.findRenderObject()! as RenderBox;
    final at = box.localToGlobal(Offset.zero, ancestor: over);
    final picked = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(
        at.dx,
        at.dy - _cell,
        over.size.width - at.dx,
        0,
      ),
      constraints: const BoxConstraints(),
      items: [
        PopupMenuItem(
          enabled: false,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final t in [e, for (var i = 0; i < 5; i++) withTone(e, i)])
                _Emoji(t, onTap: () => Navigator.pop(context, t)),
            ],
          ),
        ),
      ],
    );
    if (picked != null) _pick(picked);
  }

  @override
  Widget build(BuildContext context) {
    final shown = group == 0
        ? [for (final e in recent) (e, false)]
        : _groups[group - 1];
    return Column(
      children: [
        Row(
          children: [
            for (var i = 0; i < _icons.length; i++)
              Expanded(
                child: IconButton(
                  tooltip: i == 0
                      ? 'Recently used'
                      : emojiGroups.keys.elementAt(i - 1),
                  isSelected: group == i,
                  padding: EdgeInsets.zero,
                  iconSize: 22,
                  color: group == i
                      ? context.colors.primary
                      : context.hues.quiet,
                  onPressed: () => setState(() => group = i),
                  icon: Icon(_icons[i]),
                ),
              ),
            if (widget.onDelete != null)
              Expanded(
                child: IconButton(
                  tooltip: 'Delete',
                  padding: EdgeInsets.zero,
                  iconSize: 22,
                  onPressed: widget.onDelete,
                  icon: const Icon(Icons.backspace_outlined),
                ),
              ),
          ],
        ),
        Expanded(
          child: shown.isEmpty
              ? Center(
                  child: Text(
                    'Emoji you use will show up here',
                    style: context.type.bodySmall,
                  ),
                )
              : GridView.builder(
                  key: ValueKey(group),
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                  gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                    maxCrossAxisExtent: _cell,
                  ),
                  itemCount: shown.length,
                  itemBuilder: (_, i) {
                    final (e, toned) = shown[i];
                    return Builder(
                      builder: (cell) => _Emoji(
                        e,
                        onTap: () => _pick(e),
                        onHold: toned ? () => _tones(cell, e) : null,
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }
}

class _Emoji extends StatelessWidget {
  const _Emoji(this.emoji, {required this.onTap, this.onHold});

  final String emoji;
  final VoidCallback onTap;
  final VoidCallback? onHold;

  @override
  Widget build(BuildContext context) => InkResponse(
    onTap: onTap,
    onLongPress: onHold,
    onSecondaryTap: onHold,
    radius: _cell / 2,
    child: SizedBox.square(
      dimension: 44,
      child: Center(
        child: Text(
          emoji,
          textScaler: TextScaler.noScaling,
          // Its own colour, since a menu would fade it.
          style: TextStyle(
            fontSize: 27,
            height: 1.1,
            color: context.colors.onSurface,
          ),
        ),
      ),
    ),
  );
}

/// Picks one emoji, for a reaction.
Future<String?> pickEmoji(BuildContext context, Engine engine) =>
    showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: SizedBox(
          height: 360,
          child: EmojiPanel(
            engine: engine,
            // The other phone refuses anything longer as a reaction.
            onPick: (e) => e.length <= 16 ? Navigator.pop(c, e) : null,
          ),
        ),
      ),
    );
