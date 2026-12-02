/// One row of the chat transcript.
///
/// User messages sit in a soft bubble on the right; assistant replies are
/// plain full-width text with a quiet action row underneath, so a long
/// transcript can be scanned without reading it.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme/motion.dart';
import '../../domain/models/models.dart';
import '../providers/providers.dart';
import '../screens/browser_screen.dart';

/// Split an assistant reply into its reasoning and its answer.
///
/// Reasoning models (MiniCPM5, Qwen3, DeepSeek-R1 style) emit their
/// chain-of-thought inside `<think>...</think>` and the answer after
/// `</think>`. The tile used to render that whole raw output in one bubble,
/// so the thinking and the answer ran together. Returns the thinking text
/// (empty when there is none) and the answer text.
///
/// An unclosed `<think>` — the reply was stopped mid-thought — puts
/// everything after the tag into thinking. Text before `<think>` (a model
/// that chats first, then thinks) is kept as part of the answer.
({String thinking, String answer}) splitThinking(String content) {
  final open = content.indexOf('<think>');
  if (open < 0) {
    // No opener. A lone closer still marks where the reasoning ends:
    // everything before it is thinking, everything after is the answer.
    // This covers replies whose opening tag was stripped before the
    // stripper learned to preserve it, and models that only emit the
    // closer.
    final loneClose = content.indexOf('</think>');
    if (loneClose < 0) return (thinking: '', answer: content);
    return (
      thinking: content.substring(0, loneClose).trim(),
      answer: content.substring(loneClose + 8).trim(),
    );
  }
  final close = content.indexOf('</think>', open + 7);
  final before = content.substring(0, open).trim();
  if (close < 0) {
    return (thinking: content.substring(open + 7).trim(), answer: before);
  }
  final thinking = content.substring(open + 7, close).trim();
  final after = content.substring(close + 8).trim();
  final answer = before.isEmpty ? after : '$before\n\n$after'.trim();
  return (thinking: thinking, answer: answer);
}

/// Renders a single [ChatMessage]: a bubble for the user, plain text
/// for the assistant.
///
/// Text stays inside a [SelectableText] so long-press to copy, and the
/// selectable-region behaviour users already rely on, is unchanged.
///
/// Links in an assistant reply open in the Browser tab (through
/// [browserOpenRequestProvider]) instead of leaving the app. Today nothing
/// else in the app opens links at all — there is no url_launcher — so this
/// is the first tappable link in the app.
class ChatMessageTile extends ConsumerStatefulWidget {
  const ChatMessageTile({super.key, required this.message});

  final ChatMessage message;

  @override
  ConsumerState<ChatMessageTile> createState() => _ChatMessageTileState();
}

class _ChatMessageTileState extends ConsumerState<ChatMessageTile>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 400),
  );

  @override
  void initState() {
    super.initState();
    _controller.forward();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isUser = widget.message.role == 'user';
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final text = theme.textTheme;
    final maxWidth = MediaQuery.of(context).size.width * 0.75;
    // Message timestamps follow the Time format setting (12-hour by
    // default); watching it here re-renders the transcript on change.
    final timeFormat =
        ref.watch(settingsProvider)['time_format'] as String? ?? '12h';
    final twelveHour = timeFormat != '24h';

    return FadeSlideIn(
      duration: const Duration(milliseconds: 400),
      dy: 0.04,
      child: ScaleTransition(
        scale: CurvedAnimation(
          parent: _controller,
          curve: AppMotion.enter,
          reverseCurve: AppMotion.exit,
        ),
        child: _buildMessage(isUser, scheme, text, maxWidth, theme, twelveHour),
      ),
    );
  }

  Widget _buildMessage(
    bool isUser,
    ColorScheme scheme,
    TextTheme text,
    double maxWidth,
    ThemeData theme,
    bool twelveHour,
  ) {
    if (isUser) {
      return Align(
        alignment: Alignment.centerRight,
        child: _buildBubble(isUser, scheme, text, maxWidth, theme, twelveHour),
      );
    }

    // Assistant replies are plain full-width text — no bubble, no avatar,
    // no name label.
    return _buildBubble(isUser, scheme, text, maxWidth, theme, twelveHour);
  }

  Widget _buildBubble(
    bool isUser,
    ColorScheme scheme,
    TextTheme text,
    double maxWidth,
    ThemeData theme,
    bool twelveHour,
  ) {
    // Split the model's reasoning out of the answer, when it is there.
    // The thinking is never rendered: Aaron does not want to see what
    // the model was thinking, so only the answer shows. The thinking
    // stays in the stored message; it is just never displayed. For user
    // messages (and replies with no `<think>` block) this is a no-op:
    // thinking is empty, answer is the whole content.
    final split = splitThinking(widget.message.content);

    // Which message, if any, is being read aloud right now. The action
    // row swaps its replay icon for a stop icon (build #96).
    final speakingId = ref.watch(speakingMessageIdProvider);
    final isSpeaking = speakingId == widget.message.id;

    if (!isUser) {
      // Assistant reply: plain full-width text — no bubble, no avatar,
      // no name label — with the quiet action row underneath.
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (split.answer.isNotEmpty)
            MarkdownBody(
              data: split.answer,
              selectable: true,
              styleSheet: MarkdownStyleSheet.fromTheme(theme).copyWith(
                p: text.bodyLarge?.copyWith(height: 1.6),
              ),
              // A tapped link opens in the Browser tab. Plain words
              // that are not a URL become a Brave Search instead.
              onTapLink: (text, href, title) {
                if (href == null || href.isEmpty) return;
                ref.read(browserOpenRequestProvider.notifier).state =
                    toBrowsableUrl(href);
              },
            ),
          const SizedBox(height: 6),
          _buildActionRow(split, isSpeaking, scheme),
        ],
      );
    }

    // User message: a right-aligned bubble — solid surface fill, radius
    // 18 with a 4px bottom-end corner, max 75% width, no border, no
    // shadow.
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      constraints: BoxConstraints(maxWidth: maxWidth),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHigh,
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(18),
          topRight: Radius.circular(18),
          bottomLeft: Radius.circular(18),
          bottomRight: Radius.circular(4),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          SelectableText(
            widget.message.content,
            style: text.bodyLarge?.copyWith(height: 1.6),
          ),
          if (_hasTime) ...[
            const SizedBox(height: 5),
            Align(
              alignment: Alignment.centerRight,
              child: Text(
                _formatTime(
                  widget.message.timestamp,
                  twelveHour: twelveHour,
                ),
                // The bubble is a surface colour in both modes now, so
                // the muted text colour reads in both.
                style: text.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  /// The quiet action row under an assistant reply: replay/stop voice
  /// plus copy. Small muted icons, left-aligned, no chrome behind them.
  /// There is no retry/regenerate or share function anywhere in the app
  /// to wire (build #137), so the row ships with the existing actions
  /// only — no invented buttons.
  Widget _buildActionRow(
    ({String thinking, String answer}) split,
    bool isSpeaking,
    ColorScheme scheme,
  ) {
    return Align(
      alignment: Alignment.centerLeft,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Replay / stop (build #96): re-read this answer
          // through the same TTS path as the automatic
          // speak-after-reply. Hidden on the live tile — the
          // reply is still streaming, so there is no complete
          // answer to replay yet — and on empty answers.
          // While this tile is the one speaking, the icon
          // becomes a stop button on the same path as the
          // stop-voice button in the chat header.
          if (!_isLive && _speakText.isNotEmpty)
            Tooltip(
              message: isSpeaking ? 'Stop voice' : 'Replay answer',
              child: InkWell(
                borderRadius: BorderRadius.circular(6),
                onTap: isSpeaking ? _stopSpeaking : _replayAnswer,
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    isSpeaking ? Icons.stop_rounded : Icons.replay_rounded,
                    size: 14,
                    color: isSpeaking
                        ? scheme.error
                        : scheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          Tooltip(
            message: 'Copy',
            child: InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: () async {
                // Copy the answer, not the reasoning — that is the
                // part the user wants to keep or share. Falls back to
                // the full content when the answer is empty (a reply
                // stopped mid-thought).
                await Clipboard.setData(
                  ClipboardData(
                    text: split.answer.isNotEmpty
                        ? split.answer
                        : widget.message.content,
                  ),
                );
                if (context.mounted) {
                  ScaffoldMessenger.of(context)
                    ..hideCurrentSnackBar()
                    ..showSnackBar(
                      const SnackBar(
                        content: Text('Copied to clipboard'),
                      ),
                    );
                }
              },
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(
                  Icons.copy_rounded,
                  size: 14,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// A zero timestamp means "not recorded"; there is nothing honest to show.
  bool get _hasTime => widget.message.timestamp > 0;

  /// The live reply is rendered as a tile with this id while it streams
  /// (see chat_screen); replay only makes sense once the answer is
  /// complete and stored, so the live tile gets no voice buttons.
  bool get _isLive => widget.message.id == 'live-response';

  /// The text the replay button reads: the answer, not the reasoning —
  /// the same text the copy button takes. A reply stopped mid-thought is
  /// stored with a trailing `_(stopped)_` marker; it is for the eye, not
  /// the ear, so it is stripped before speaking.
  String get _speakText {
    final split = splitThinking(widget.message.content);
    final raw = split.answer.isNotEmpty
        ? split.answer
        : widget.message.content;
    return raw.replaceAll(RegExp(r'_\(stopped\)\s*$'), '').trim();
  }

  /// Re-read this answer aloud through the same TTS path as the automatic
  /// speak-after-reply — same voice, same pitch. An explicit tap speaks
  /// even when the auto-speak toggle is off. Whatever is playing now is
  /// stopped first, so tapping replay on another bubble does not queue
  /// behind the current one.
  Future<void> _replayAnswer() async {
    final text = _speakText;
    if (text.isEmpty) return;
    final tts = ref.read(textToSpeechProvider.notifier);
    await tts.stop();
    ref.read(speakingMessageIdProvider.notifier).state = widget.message.id;
    await tts.speak(text);
    // Clear only if nobody has since started another message: the
    // auto-speak path and another bubble's replay use the same guard.
    if (ref.read(speakingMessageIdProvider) == widget.message.id) {
      ref.read(speakingMessageIdProvider.notifier).state = null;
    }
  }

  /// Cut off the voice reading this bubble aloud. The speaking id is
  /// cleared synchronously, before the engine call returns, so the bubble
  /// flips back to the replay icon on the tap (build #107). The old code
  /// waited for the cancelled speak() to return, which never happened
  /// when the engine skipped its cancel handler — the stop icon stayed
  /// stuck until the duration-estimate cap (up to 120s). The engine stop
  /// still runs, so a voice that keeps talking is cut off too; the clear
  /// only ever touches this bubble's own id.
  Future<void> _stopSpeaking() async {
    if (ref.read(speakingMessageIdProvider) == widget.message.id) {
      ref.read(speakingMessageIdProvider.notifier).state = null;
    }
    await ref.read(textToSpeechProvider.notifier).stop();
  }

  /// Message time in device-local time: `h:MM AM/PM` for 12-hour,
  /// `HH:MM` for 24-hour.
  ///
  /// Formatted by hand rather than through `intl` so the transcript needs no
  /// additional dependency for the one format it needs.
  static String _formatTime(
    int millisSinceEpoch, {
    bool twelveHour = true,
  }) {
    final at = DateTime.fromMillisecondsSinceEpoch(millisSinceEpoch);
    String two(int value) => value.toString().padLeft(2, '0');
    if (!twelveHour) return '${two(at.hour)}:${two(at.minute)}';
    final hour12 = at.hour % 12 == 0 ? 12 : at.hour % 12;
    final ampm = at.hour < 12 ? 'AM' : 'PM';
    return '$hour12:${two(at.minute)} $ampm';
  }
}
