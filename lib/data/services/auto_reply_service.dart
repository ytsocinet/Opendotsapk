/// Auto-reply (build #123 Piece A, build #136 Piece B): template or
/// model-composed replies to opted-in contacts, sent from the
/// WorkManager background task.
///
/// The flow is: `SmsReceiver` (Kotlin) parses the SMS broadcast and
/// enqueues a one-off WorkManager task; `callbackDispatcher` in
/// `lib/main.dart` hands it to [AutoReplyService.handleIncoming]; this
/// file decides and sends.
///
/// What Piece A deliberately does NOT do (plan §5): the incoming body
/// is never written to `user_memories`, never added to a chat prompt,
/// and never shown in a chat bubble — it arrives as a parameter, is
/// ignored (the template does not need it), and is dropped. The activity
/// log records that a reply was sent, to whom, and under which rule —
/// never the incoming body. There is no inbox anywhere in the app.
///
/// Piece B (model mode) is the one exception to "the body never leaves
/// the phone": a rule set to "Let Cypher write it" sends the incoming
/// text to Aaron's active cloud provider to compose the reply (plan §5
/// privacy cost, stated here, not buried). Template mode still sends
/// nothing anywhere except the SMS itself. When the cloud call fails or
/// times out, the rule's template goes out instead — a failed generation
/// never sends a half-answer.
///
/// Guards, in order (plan §3, task order): master toggle off → no rule
/// for the sender → short code (fewer than 7 digits) → quiet hours →
/// cooldown (one reply per sender per window) → own number → in a call
/// → SMS permission missing. Group MMS never arrives: the receiver does
/// not register for `WAP_PUSH_RECEIVED`, so group texts never trigger this
/// path at all.
///
/// The guard logic is pure ([normalizePhoneNumber], [evaluateAutoReply])
/// so it is unit-testable with no database and no platform channels.
/// The runner ([AutoReplyService]) takes its store, sender, in-call
/// check, permission check, and logger as constructor arguments, so
/// tests inject fakes; the production defaults are the real ones.
///
/// Sending: the background isolate has no `clawzilla/apps` channel —
/// that channel is registered by MainActivity, which never runs for a
/// WorkManager engine — so the send goes through the local
/// `clawzilla_auto_reply` plugin ([AutoReplySms.sendSms]), whose
/// SmsManager call has the same semantics as the chat path's
/// `send_sms` (multipart, `"ok"` only when the system accepted it).
/// `send_sms` itself and `tool_registry.dart` are untouched.
library;

import 'package:clawzilla_auto_reply/clawzilla_auto_reply.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/utils/log.dart';
import '../../domain/models/auto_reply_rule.dart';
import '../../domain/models/tool_result.dart';
import '../database/database_helper.dart';
import '../tools/tool_registry.dart';
import 'cloud_service.dart';
import 'router_service.dart';

/// Why a message got no reply. Null (in [AutoReplyEvaluation]) means
/// "reply" — every other outcome names the guard that stopped it, so the
/// activity log and the tests can tell a principled skip from a failure.
enum AutoReplySkipReason {
  /// The master toggle is off.
  masterOff,

  /// No rule matches the sender (or the matching rule is disabled).
  noRule,

  /// The sender has fewer than 7 digits — a short code, never replied to
  /// even if it somehow matches a rule.
  shortCode,

  /// The rule already replied inside the cooldown window.
  cooldown,

  /// Quiet hours are active — nothing is sent at all, in either mode.
  quietHours,

  /// The sender is Aaron's own number.
  ownNumber,

  /// The phone is in a call.
  inCall,

  /// SEND_SMS is not granted (revoked after the master was turned on).
  smsPermission,

  /// The send itself failed (SmsManager refused, channel missing).
  sendFailed,

  /// This exact message (sender + timestamp) was already handled.
  duplicate,
}

/// The outcome of the pure guard evaluation: the rule to reply under,
/// or the reason not to.
class AutoReplyEvaluation {
  const AutoReplyEvaluation({required this.rule, required this.skipReason});

  /// Null when [skipReason] is set.
  final AutoReplyRule? rule;

  /// Null when this message should be replied to.
  final AutoReplySkipReason? skipReason;

  bool get shouldReply => skipReason == null && rule != null;
}

/// Strip a phone number down to digits: "+1 (555) 123-4567" becomes
/// "15551234567", "+44 20 7946 0958" becomes "442079460958". Matching is
/// on the digits only, so a contact stored one way still matches a
/// sender delivered another way.
String normalizePhoneNumber(String raw) =>
    raw.replaceAll(RegExp(r'\D'), '');

/// The prompt a model-composed reply is built from (Piece B, plan §4).
/// [contactName] is the rule's display name; [message] is the incoming
/// text. Kept as a pure function so tests pin the exact words the model
/// is asked with.
String buildAutoReplyPrompt({
  required String contactName,
  required String message,
}) =>
    "You are Cypher replying on Aaron's behalf to $contactName. "
    'Their message: $message. '
    "Reply in under 2 sentences, plain and friendly, as Aaron's assistant. "
    "Do not promise anything Aaron didn't approve.";

/// Maximum length of a model-composed reply, in characters. A
/// 2-sentence reply is roughly 40–60 tokens; 300 characters leaves
/// headroom without letting a ramble go out as a text.
const int maxComposedReplyChars = 300;

/// Clean up a model-composed reply: trim it, strip a code fence the
/// model wrapped it in, and cap it at [maxComposedReplyChars] — cutting
/// at the last sentence end inside the cap when there is one, else at
/// the last space, else a hard cut. Returns null when the text is empty
/// or looks like a tool call — the caller sends the template instead.
/// Never throws.
String? sanitizeComposedReply(String raw) {
  var text = raw.trim();
  if (text.startsWith('```')) {
    final lines = text.split('\n');
    if (lines.first.trim().startsWith('```')) lines.removeAt(0);
    if (lines.isNotEmpty && lines.last.trim() == '```') {
      lines.removeLast();
    }
    text = lines.join('\n').trim();
  }
  if (text.isEmpty) return null;
  // A model that answers with a tool call instead of a reply must never
  // have that JSON sent as a text.
  if (text.startsWith('{') || text.contains('"tool"')) return null;
  if (text.length <= maxComposedReplyChars) return text;
  final head = text.substring(0, maxComposedReplyChars);
  // Cut at the LAST sentence end inside the cap, so the reply still
  // reads as whole sentences; a short reply with no sentence end yet
  // falls through to the space cut below instead of being chopped.
  var sentenceEnd = -1;
  for (final mark in ['.', '!', '?']) {
    final at = head.lastIndexOf(mark);
    if (at > sentenceEnd) sentenceEnd = at;
  }
  if (sentenceEnd > 40) return head.substring(0, sentenceEnd + 1).trim();
  final space = head.lastIndexOf(' ');
  if (space > 40) return head.substring(0, space).trim();
  return head.trim();
}

/// Parse a quiet-hours setting ("HH:MM", 24-hour) to minutes since
/// midnight, or null when it is blank or malformed — a bad value means
/// "off", never a crash and never an accidental all-day window.
int? parseQuietTime(String? raw) {
  final text = (raw ?? '').trim();
  if (text.isEmpty) return null;
  final parts = text.split(':');
  if (parts.length != 2) return null;
  final hour = int.tryParse(parts[0]);
  final minute = int.tryParse(parts[1]);
  if (hour == null || minute == null) return null;
  if (hour < 0 || hour > 23 || minute < 0 || minute > 59) return null;
  return hour * 60 + minute;
}

/// True when [nowMillis] falls inside the quiet-hours window.
///
/// Either end blank (or malformed) means quiet hours are off. A window
/// where start == end is zero-length, so it is off too. A window that
/// crosses midnight (start after end, e.g. 22:00–07:00) covers from the
/// start to midnight and from midnight to the end. The start minute is
/// inside the window; the end minute is outside it.
bool isInQuietHours({
  required int nowMillis,
  String? start,
  String? end,
}) {
  final startMin = parseQuietTime(start);
  final endMin = parseQuietTime(end);
  if (startMin == null || endMin == null || startMin == endMin) {
    return false;
  }
  final now = DateTime.fromMillisecondsSinceEpoch(nowMillis);
  final nowMin = now.hour * 60 + now.minute;
  if (startMin < endMin) {
    return nowMin >= startMin && nowMin < endMin;
  }
  return nowMin >= startMin || nowMin < endMin;
}

/// The pure guard evaluation: master, rule match, short code, quiet
/// hours, cooldown, own number — in that order. The in-call check is
/// async (a platform channel), so it runs in [AutoReplyService.handleIncoming] after this
/// returns [AutoReplyEvaluation.shouldReply].
///
/// [nowMillis] is injected (rather than read here) so cooldown and
/// quiet-hours tests can pin the clock.
AutoReplyEvaluation evaluateAutoReply({
  required bool masterEnabled,
  required List<AutoReplyRule> rules,
  required String sender,
  required String myNumber,
  required int cooldownMinutes,
  required int nowMillis,
  String? quietStart,
  String? quietEnd,
}) {
  if (!masterEnabled) {
    return const AutoReplyEvaluation(
      rule: null,
      skipReason: AutoReplySkipReason.masterOff,
    );
  }

  final senderDigits = normalizePhoneNumber(sender);
  AutoReplyRule? rule;
  for (final candidate in rules) {
    if (!candidate.enabled) continue;
    if (normalizePhoneNumber(candidate.phoneNumber) == senderDigits &&
        senderDigits.isNotEmpty) {
      rule = candidate;
      break;
    }
  }
  if (rule == null) {
    return const AutoReplyEvaluation(
      rule: null,
      skipReason: AutoReplySkipReason.noRule,
    );
  }

  // Short codes never reply, even if one somehow matches a rule.
  if (senderDigits.length < 7) {
    return const AutoReplyEvaluation(
      rule: null,
      skipReason: AutoReplySkipReason.shortCode,
    );
  }

  // Quiet hours send nothing at all, in either reply mode — not even
  // the template. Checked after the rule match so a stranger's text
  // still reports noRule, not quiet hours.
  if (isInQuietHours(
    nowMillis: nowMillis,
    start: quietStart,
    end: quietEnd,
  )) {
    return const AutoReplyEvaluation(
      rule: null,
      skipReason: AutoReplySkipReason.quietHours,
    );
  }

  final windowMs = (cooldownMinutes <= 0 ? 30 : cooldownMinutes) * 60000;
  final lastReplied = rule.lastRepliedAt?.millisecondsSinceEpoch;
  if (lastReplied != null && nowMillis - lastReplied < windowMs) {
    return const AutoReplyEvaluation(
      rule: null,
      skipReason: AutoReplySkipReason.cooldown,
    );
  }

  final myDigits = normalizePhoneNumber(myNumber);
  if (myDigits.isNotEmpty && senderDigits == myDigits) {
    return const AutoReplyEvaluation(
      rule: null,
      skipReason: AutoReplySkipReason.ownNumber,
    );
  }

  return AutoReplyEvaluation(rule: rule, skipReason: null);
}

/// The outcome of [AutoReplyService.handleIncoming]: whether a reply
/// went out, and why not when it did not. [handled] is true whenever
/// the task reached a decision (reply or principled skip) — the
/// WorkManager dispatcher returns it, so a skip is a successful task,
/// not a retry.
class AutoReplyResult {
  const AutoReplyResult({
    required this.handled,
    required this.replied,
    required this.skipReason,
  });

  final bool handled;
  final bool replied;
  final AutoReplySkipReason? skipReason;
}

/// Runs one incoming message through the guards and, when they all
/// pass, sends the reply: the rule's template, or — when the rule's
/// mode is `'model'` — a short cloud-composed reply, with the template
/// as the fallback when composing fails or times out.
///
/// The incoming body is used only to compose a model reply; it is never
/// stored, never logged, and never shown anywhere. In template mode it
/// is ignored entirely, as in Piece A.
class AutoReplyService {
  AutoReplyService({
    required AutoReplyStore store,
    Future<bool> Function({
      required String recipient,
      required String message,
    })? sendSms,
    Future<bool> Function()? isInCall,
    Future<bool> Function()? smsPermissionGranted,
    Future<void> Function({
      required String toolName,
      required Map<String, dynamic> params,
      required ToolResult result,
      required String permissionLevel,
    })? logToolCall,
    Future<String?> Function({
      required String contactName,
      required String message,
    })? composeReply,
  })  : _store = store,
        _sendSms = sendSms ?? AutoReplySms.sendSms,
        _isInCall = isInCall ?? AutoReplySms.isInCall,
        _smsPermissionGranted =
            smsPermissionGranted ?? _defaultSmsPermissionGranted,
        _logToolCall = logToolCall ?? ToolRegistry.logToolCall,
        _composeReply = composeReply ?? _defaultComposeReply;

  final AutoReplyStore _store;
  final Future<bool> Function({
    required String recipient,
    required String message,
  }) _sendSms;
  final Future<bool> Function() _isInCall;
  final Future<bool> Function() _smsPermissionGranted;
  final Future<void> Function({
    required String toolName,
    required Map<String, dynamic> params,
    required ToolResult result,
    required String permissionLevel,
  }) _logToolCall;

  /// Composes a model reply for [contactName] from [message], or null
  /// when composing is unavailable — the caller sends the template
  /// instead. Tests inject a fake; production uses
  /// [_defaultComposeReply].
  final Future<String?> Function({
    required String contactName,
    required String message,
  }) _composeReply;

  /// The production reply composer (Piece B): the same provider/model a
  /// chat cloud turn would use — the router's preferred candidate after
  /// a refresh from the keystore — one short completion, capped at 60
  /// seconds. Returns null on any failure (no key, no provider
  /// configured, timeout, empty or unusable reply) so the caller falls
  /// back to the template. Never throws.
  ///
  /// Runs in the WorkManager background isolate: `http` is pure Dart
  /// and the keystore is a package plugin, like the permission check
  /// Piece A already relies on in this isolate. The cloud call from a
  /// background isolate has no local test — the on-phone check is the
  /// proof (flip a rule to "Let Cypher write it" and text it).
  static Future<String?> _defaultComposeReply({
    required String contactName,
    required String message,
  }) async {
    try {
      final router = RouterService.instance;
      await router.refreshCandidates();
      final preferredId = await DatabaseHelper.instance.getPreference(
        'active_cloud_provider',
      );
      final candidate = router.preferredCandidate(preferredId);
      if (candidate == null) {
        Log.d('auto-reply: no cloud provider configured, using template');
        return null;
      }
      final text = await CloudService.instance
          .complete(
            provider: candidate.provider,
            turn: CloudTurn(
              modelId: candidate.modelId,
              messages: [
                {
                  'role': 'user',
                  'content': buildAutoReplyPrompt(
                    contactName: contactName,
                    message: message,
                  ),
                },
              ],
              maxTokens: 120,
              temperature: 0.7,
            ),
          )
          .timeout(const Duration(seconds: 60));
      return sanitizeComposedReply(text);
    } catch (e) {
      Log.w(
        'auto-reply: cloud compose failed, falling back to template: $e',
      );
      return null;
    }
  }

  /// Keys of messages already handled by this instance (sender digits +
  /// message timestamp). One reply per incoming message, once: a
  /// redelivered broadcast that reaches this isolate twice sends once.
  /// Cross-process redelivery is deduped earlier, at enqueue time — the
  /// receiver enqueues unique WorkManager work keyed on the same
  /// sender+timestamp with KEEP — and the cooldown bounds any exchange
  /// to one reply per window regardless.
  final Set<String> _handledKeys = {};

  static const String defaultCooldownMinutes = '30';

  /// The production SMS-permission check: status only, never a request.
  /// A background isolate has no Activity to show a permission dialog
  /// in, so requesting here could not succeed; the master toggle asks
  /// for the permission in the foreground when it is turned on, and a
  /// later revoke is caught here as a skip.
  static Future<bool> _defaultSmsPermissionGranted() async {
    try {
      return await Permission.sms.status.isGranted;
    } catch (e) {
      Log.w('auto-reply: SMS permission check failed: $e');
      return false;
    }
  }

  Future<AutoReplyResult> handleIncoming({
    required String sender,
    required String body,
    required int timestamp,
  }) async {
    // `body` is used only to compose a model reply (Piece B), and only
    // when the matched rule's mode is 'model'. It is never stored or
    // logged — see the class comment. In template mode it is ignored
    // entirely, as in Piece A.

    final nowMillis = DateTime.now().millisecondsSinceEpoch;
    final handledKey = '${normalizePhoneNumber(sender)}@$timestamp';
    if (_handledKeys.contains(handledKey)) {
      Log.d('auto-reply: duplicate delivery for $handledKey, skipping');
      return const AutoReplyResult(
        handled: true,
        replied: false,
        skipReason: AutoReplySkipReason.duplicate,
      );
    }

    final masterEnabled =
        (await _store.getPreference('auto_reply_enabled')) == 'true';
    final cooldownMinutes =
        int.tryParse(
          await _store.getPreference('auto_reply_cooldown_minutes') ??
              defaultCooldownMinutes,
        ) ??
        30;
    final myNumber =
        await _store.getPreference('my_phone_number') ?? '';
    final quietStart = await _store.getPreference('auto_reply_quiet_start');
    final quietEnd = await _store.getPreference('auto_reply_quiet_end');
    final rules = (await _store.getAutoReplyRules())
        .map(AutoReplyRule.fromMap)
        .toList();

    final evaluation = evaluateAutoReply(
      masterEnabled: masterEnabled,
      rules: rules,
      sender: sender,
      myNumber: myNumber,
      cooldownMinutes: cooldownMinutes,
      nowMillis: nowMillis,
      quietStart: quietStart,
      quietEnd: quietEnd,
    );
    if (!evaluation.shouldReply) {
      Log.d(
        'auto-reply: skipping reply to $sender: '
        '${evaluation.skipReason?.name}',
      );
      return AutoReplyResult(
        handled: true,
        replied: false,
        skipReason: evaluation.skipReason,
      );
    }
    final rule = evaluation.rule!;

    // The in-call guard runs here, at send time, not when the message
    // arrived: WorkManager may run minutes later, after a call ends,
    // and a message that arrived mid-call should not be dropped for a
    // call that is already over — nor sent while one is still going.
    if (await _isInCall()) {
      Log.d('auto-reply: skipping reply to $sender: in a call');
      return const AutoReplyResult(
        handled: true,
        replied: false,
        skipReason: AutoReplySkipReason.inCall,
      );
    }

    if (!await _smsPermissionGranted()) {
      Log.w('auto-reply: skipping reply to $sender: SMS not granted');
      return const AutoReplyResult(
        handled: true,
        replied: false,
        skipReason: AutoReplySkipReason.smsPermission,
      );
    }

    // The reply itself. A rule in 'model' mode gets a cloud-composed
    // reply; anything else — including a compose failure, a timeout, or
    // an unusable reply — sends the template Aaron wrote. A failed
    // generation never sends a half-answer.
    var messageToSend = rule.templateText;
    var usedFallback = false;
    var usedModel = false;
    if (rule.mode == 'model') {
      // A composer that throws is the same as one that returns null:
      // fall back to the template. Letting the throw escape would fail
      // the WorkManager task and retry it instead of sending anything.
      String? composed;
      try {
        composed = await _composeReply(
          contactName: rule.contactName,
          message: body,
        );
      } catch (e) {
        Log.w('auto-reply: compose threw, falling back to template: $e');
        composed = null;
      }
      if (composed != null && composed.isNotEmpty) {
        messageToSend = composed;
        usedModel = true;
      } else {
        usedFallback = true;
      }
    }

    _handledKeys.add(handledKey);
    final sent = await _sendSms(
      recipient: rule.phoneNumber,
      message: messageToSend,
    );
    if (!sent) {
      // Do not update last_replied_at: nothing went out, so a later
      // message (or a WorkManager retry) may still reply.
      _handledKeys.remove(handledKey);
      await _logToolCall(
        toolName: 'auto_reply',
        params: {
          'recipient': rule.phoneNumber,
          'rule_id': rule.id,
          'contact_name': rule.contactName,
          'mode': rule.mode,
        },
        result: ToolResult.failed(
          'Auto-reply to ${rule.contactName} (${rule.phoneNumber}) '
          'could not be sent.',
        ),
        permissionLevel: 'allow',
      );
      return const AutoReplyResult(
        handled: false,
        replied: false,
        skipReason: AutoReplySkipReason.sendFailed,
      );
    }

    // The reply went out: stamp the cooldown and log what was sent —
    // to whom, under which rule, and in which mode — never the incoming
    // body and never the reply text itself.
    await _store.updateAutoReplyRule(
      rule.copyWith(lastRepliedAt: DateTime.fromMillisecondsSinceEpoch(nowMillis)),
    );
    await _logToolCall(
      toolName: 'auto_reply',
      params: {
        'recipient': rule.phoneNumber,
        'rule_id': rule.id,
        'contact_name': rule.contactName,
        'mode': usedModel ? 'model' : 'template',
      },
      result: ToolResult.success(
        usedModel
            ? 'Sent model-composed auto-reply to ${rule.contactName} '
                '(${rule.phoneNumber}).'
            : usedFallback
            ? 'Sent auto-reply to ${rule.contactName} '
                '(${rule.phoneNumber}) — template fallback, the cloud '
                'reply failed.'
            : 'Sent auto-reply to ${rule.contactName} (${rule.phoneNumber}).',
      ),
      permissionLevel: 'allow',
    );
    return const AutoReplyResult(
      handled: true,
      replied: true,
      skipReason: null,
    );
  }
}
