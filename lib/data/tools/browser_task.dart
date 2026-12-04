/// Pure helpers for the Piece C browser-task loop (build #138, plan §4).
///
/// The loop itself lives in `_sendViaCloud` / `_runBrowserTask`
/// (`lib/presentation/screens/chat_screen.dart`) and cannot be unit-tested
/// without the full widget — a cloud stream, an Ask dialog, and a live
/// WebView. Everything in this file is the part that can be pinned down
/// without them: the step cap, which tools belong to the loop, stuck
/// detection, the one-line-per-step trail, the loop's own follow-up
/// message (the snapshot passes through whole, never ellipsized), and
/// the plain-language closing the run ends with.
///
/// Build #139 (Piece D, plan §5) adds the guardrail rules the loop
/// enforces: the task-level Ask (one approval per task, skipped when
/// the first tool is Allow), the mutating-click gate (a fresh Ask
/// before a click on a snapshot-marked mutating element), and the
/// hard-stop end reasons (declined task, login wall, CAPTCHA, paywall).
///
/// Kept dependency-free apart from [ToolResult] and [TextUtils] so the
/// tests stay fast and do not need a database, a model, or a browser.
/// ([BrowserSnapshot] is the driver's plain data class — importing it
/// pulls no WebView into the tests.)
library;

import '../../core/utils/text_utils.dart';
import '../../data/services/browser_driver.dart';
import '../../domain/models/tool_result.dart';
import 'tool_permission_store.dart';

/// Maximum browser-task steps in one run (plan §4, §6).
///
/// A 10-step task is already a long one; past that the model is usually
/// looping, not progressing — and each step is a full cloud turn, so the
/// cap is also the rate-limit budget. The snapshot header renders it
/// (`BrowserSnapshot.totalSteps` defaults to the same number).
const int browserTaskMaxSteps = 10;

/// The six general browser tools (plan §2, Piece B). A cloud reply that
/// parses to one of these enters the loop; anything else ends it.
/// `generate_on_site` is deliberately NOT here — the specialised Artistly
/// recipe stays a one-shot tool, never a loop step.
const Set<String> browserTaskTools = {
  'browser_navigate',
  'browser_snapshot',
  'browser_click',
  'browser_fill',
  'browser_scroll',
  'browser_read_text',
};

/// Whether [tool] is a browser-task tool that keeps the loop going.
bool isBrowserTaskTool(String tool) => browserTaskTools.contains(tool);

/// Whether the task-level Ask is needed for this task (build #139,
/// Piece D, plan §4).
///
/// One approval per task, shown when the loop starts — unless the
/// first tool's stored permission is Allow, in which case the Ask is
/// skipped entirely (Allow skips it, Ask keeps it, Block refuses as
/// today — the loop's runner still refuses a Blocked tool per step).
bool needsBrowserTaskAsk(ToolPermission firstToolPermission) =>
    firstToolPermission != ToolPermission.allow;

/// Whether this step is a mutating click that needs a FRESH Ask before
/// it runs (build #139, Piece D, plan §4/§5).
///
/// Only `browser_click` can be mutating, and only when the ref points
/// at an element the latest snapshot marked mutating (its label matches
/// `mutatingLabelPatterns` — submit / buy / pay / post / send /
/// checkout, e.g. "Buy now — \$24.99"). The snapshot is the one the
/// model just saw, so the gate judges the same label the model did.
/// An unknown ref (no snapshot yet, or the element is gone) is NOT
/// mutating here: it runs under the task-level approval, and the loop
/// notes that limitation in the trail instead of guessing.
bool isMutatingBrowserClick({
  required String tool,
  required Map<String, dynamic> params,
  required BrowserSnapshot? snapshot,
}) {
  if (tool != 'browser_click') return false;
  if (snapshot == null) return false;
  final ref = params['ref'];
  if (ref is! num) return false;
  final element = snapshot.elementByRef(ref.toInt());
  return element?.mutating ?? false;
}

/// Why a browser-task run ended without the model answering in plain text.
enum BrowserTaskEndReason {
  /// Hit [browserTaskMaxSteps] steps.
  stepCap,

  /// The same action twice in a row with no page change.
  stuckRepeat,

  /// A step failed twice in a row.
  stuckFailure,

  /// Aaron tapped Stop (or the screen went away mid-run).
  stopped,

  /// A cloud stream errored mid-loop (60 s inactivity timeout, rate limit).
  streamError,

  /// The model called a tool outside the six browser tools.
  nonBrowserTool,

  /// The next step may not run on a cloud turn at all.
  notAllowed,

  /// Aaron declined the task-level Ask — nothing was opened.
  taskDeclined,

  /// The page asked for a sign-in (a password field is showing).
  loginWall,

  /// The page showed a CAPTCHA / "verify you are human" challenge.
  captcha,

  /// The page hit a paywall.
  paywall,
}

/// The identity of one loop action, for stuck detection.
///
/// Two clicks on the same ref are the same action; two clicks on
/// different refs are not. A fill is keyed by ref and text — filling
/// the same field with the same text twice is a repeat, new text is a
/// new try.
String browserActionKey(String tool, Map<String, dynamic> params) {
  switch (tool) {
    case 'browser_navigate':
      return 'browser_navigate:${params['url'] ?? ''}';
    case 'browser_click':
      return 'browser_click:${params['ref'] ?? ''}';
    case 'browser_fill':
      return 'browser_fill:${params['ref'] ?? ''}:${params['text'] ?? ''}';
    case 'browser_scroll':
      return 'browser_scroll:${params['direction'] ?? ''}:'
          '${params['amount'] ?? ''}';
    case 'browser_read_text':
      return 'browser_read_text:${params['max_chars'] ?? ''}';
    case 'browser_snapshot':
      return 'browser_snapshot';
    default:
      return tool;
  }
}

/// Whether the loop is stuck in a repeat (plan §4): the same action
/// twice in a row with no page change, comparing URL + snapshot
/// fingerprint. A missing fingerprint on either side means the page
/// could not be read — that is not evidence of a repeat, so it never
/// ends the run on its own.
bool isRepeatWithNoChange({
  required String? prevActionKey,
  required String actionKey,
  required String? prevFingerprint,
  required String? fingerprint,
}) {
  if (prevActionKey == null ||
      prevFingerprint == null ||
      fingerprint == null) {
    return false;
  }
  return prevActionKey == actionKey && prevFingerprint == fingerprint;
}

/// Whether the run is stuck on failures (plan §4): a step failing twice
/// in a row. One failure is information — the model sees it and can
/// correct; two in a row means the loop is not progressing.
bool isStuckOnFailures(int consecutiveFailures) =>
    consecutiveFailures >= 2;

/// One line of the progress trail, in plain words: what was done and
/// where it landed. This is what Aaron watches in the bubble while the
/// run is going, and what the final answer is built from.
String describeBrowserAction(
  String tool,
  Map<String, dynamic> params,
  ToolResult result,
) {
  switch (tool) {
    case 'browser_navigate':
      final url = params['url']?.toString() ??
          result.data?['url']?.toString() ??
          '';
      return 'opened ${TextUtils.ellipsize(url, 80)}';
    case 'browser_snapshot':
      return 'took a snapshot';
    case 'browser_click':
      final ref = params['ref']?.toString() ?? '?';
      final label = result.data?['label']?.toString();
      if (label == null || label.isEmpty) return 'clicked [$ref]';
      return 'clicked [$ref] "$label"';
    case 'browser_fill':
      final ref = params['ref']?.toString() ?? '?';
      final value = result.data?['value']?.toString() ?? '';
      if (value.isEmpty) return 'filled [$ref]';
      return 'filled [$ref] with "${TextUtils.ellipsize(value, 40)}"';
    case 'browser_scroll':
      final direction = params['direction']?.toString() ?? '';
      return 'scrolled $direction'.trimRight();
    case 'browser_read_text':
      return 'read the page text';
    default:
      return 'ran $tool';
  }
}

/// Where a step landed, for the trail line: the page it ended on, or
/// the failure reason when it did not land anywhere.
String browserStepOutcome({
  required ToolResult result,
  String? snapshotTitle,
  String? snapshotUrl,
}) {
  if (!result.isSuccess) {
    final firstLine = result.message.split('\n').first.trim();
    return 'failed: ${TextUtils.ellipsize(firstLine, 80)}';
  }
  if (snapshotUrl == null || snapshotUrl.isEmpty) return 'done';
  final host = Uri.tryParse(snapshotUrl)?.host ?? snapshotUrl;
  final title = snapshotTitle == null || snapshotTitle.isEmpty
      ? '(no title)'
      : snapshotTitle;
  return '$title — $host';
}

/// One trail line: `Step 3/10: clicked [12] "Sign in" → Login — example.com`.
String browserTrailLine({
  required int step,
  required int totalSteps,
  required String action,
  required String outcome,
}) {
  return 'Step $step/$totalSteps: $action → $outcome';
}

/// The trail as it appears in the bubble: one line per step.
String formatBrowserTrail(List<String> trail) => trail.join('\n');

/// The loop's own follow-up message (plan §3/§4).
///
/// The existing follow-up builders ellipsize the tool result to 2,000
/// characters, which would cut a snapshot in half — this one passes the
/// result and the fresh snapshot through WHOLE. Only the latest snapshot
/// is carried; older snapshots drop out, and the trail is the working
/// memory, so the budget stays flat across steps. [snapshotText] is null
/// when the tool result already contains a snapshot (`browser_navigate`,
/// `browser_snapshot`) — appending a second copy would waste the
/// budget it just saved.
///
/// [resultText] is the tool result as JSON (`ToolResult.toJson()`), the
/// same shape the single-round follow-ups use, untruncated.
String buildBrowserLoopFollowUp({
  required String originalRequest,
  required int step,
  required int totalSteps,
  required String tool,
  required String resultText,
  required String? snapshotText,
  required List<String> trail,
}) {
  final buffer = StringBuffer();
  buffer.writeln(
    'You are doing a browser task for the user. '
    'Their request was: "$originalRequest"',
  );
  buffer.writeln();
  buffer.writeln(
    'Step $step of $totalSteps is done. The tool "$tool" returned:',
  );
  buffer.writeln(resultText);
  if (snapshotText != null && snapshotText.trim().isNotEmpty) {
    buffer.writeln();
    buffer.writeln('Current page:');
    buffer.writeln(snapshotText);
  }
  buffer.writeln();
  buffer.writeln('What you have done so far:');
  for (final line in trail) {
    buffer.writeln(line);
  }
  buffer.writeln();
  buffer.write(
    'Call the next browser tool to keep going, or answer in plain text '
    'when the job is done — or when you cannot do it, say so plainly. '
    'If the job produced something worth keeping (a price, an address, '
    'a link), offer to save it as a note — do not save it unasked.',
  );
  return buffer.toString();
}

/// The plain-language closing a run ends with when the model did not
/// answer (plan §4): what happened and where it got to, built from the
/// step trail. Short on purpose — this is the final answer, and it is
/// the only thing spoken.
String composeBrowserTaskClosing({
  required BrowserTaskEndReason reason,
  required List<String> trail,
  String? detail,
}) {
  final lastStep = trail.isEmpty ? null : trail.last;
  final where = lastStep == null ? '' : ' Last step: $lastStep.';
  switch (reason) {
    case BrowserTaskEndReason.stepCap:
      return 'I stopped after $browserTaskMaxSteps steps — that is the '
          'limit for one browser task.$where Ask me to pick it up from '
          'there if you want me to keep going.';
    case BrowserTaskEndReason.stuckRepeat:
      return 'I stopped — I tried the same step twice and the page did '
          'not change, so I was going in circles.$where';
    case BrowserTaskEndReason.stuckFailure:
      return 'I stopped — the same step failed twice.$where';
    case BrowserTaskEndReason.stopped:
      return 'Stopped.$where';
    case BrowserTaskEndReason.streamError:
      final what = detail == null || detail.isEmpty
          ? 'the connection dropped mid-task'
          : detail;
      return 'I had to stop — $what.$where Try asking again in a moment.';
    case BrowserTaskEndReason.nonBrowserTool:
      return 'I stopped the browser task here.$where';
    case BrowserTaskEndReason.notAllowed:
      return 'I stopped — the next step is not allowed on a cloud '
          'turn.$where';
    case BrowserTaskEndReason.taskDeclined:
      return 'You said no — nothing was opened.';
    case BrowserTaskEndReason.loginWall:
      final what = detail == null || detail.isEmpty ? '' : ' $detail';
      return 'I stopped — the page asked for a sign-in, and I never '
          'type passwords or sign in for you.$what Sign in yourself in '
          'the Browser tab first, then ask again.$where';
    case BrowserTaskEndReason.captcha:
      final what = detail == null || detail.isEmpty ? '' : ' $detail';
      return 'I stopped — the page showed a "verify you are human" '
          'check, which I don\'t solve.$what You\'ll need to get past '
          'it yourself in the Browser tab, then ask again.$where';
    case BrowserTaskEndReason.paywall:
      final what = detail == null || detail.isEmpty ? '' : ' $detail';
      return 'I stopped — the page hit a paywall.$what Here\'s what the '
          'page showed, and what you\'d need to do yourself: subscribe '
          'or sign in on the site in the Browser tab, then ask '
          'again.$where';
  }
}
