/// Piece C browser-task loop pure helpers (build #138, plan §4).
///
/// The loop itself lives in `_runBrowserTask` on the chat screen and
/// cannot run without a cloud stream, an Ask dialog, and a live WebView,
/// so these tests pin the pure logic it is built from: the step cap,
/// stuck detection, the trail, snapshot pass-through in the follow-up,
/// and the plain-language closings.
import 'package:clawzilla/data/tools/browser_task.dart';
import 'package:clawzilla/domain/models/tool_result.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('browser task tools', () {
    test('the six Piece B tools keep the loop going', () {
      for (final tool in [
        'browser_navigate',
        'browser_snapshot',
        'browser_click',
        'browser_fill',
        'browser_scroll',
        'browser_read_text',
      ]) {
        expect(isBrowserTaskTool(tool), isTrue, reason: tool);
      }
    });

    test('generate_on_site and other tools end the loop', () {
      for (final tool in [
        'generate_on_site',
        'create_note',
        'web_search',
        'analyze_image',
        'open_app',
      ]) {
        expect(isBrowserTaskTool(tool), isFalse, reason: tool);
      }
    });

    test('step cap is 10', () {
      expect(browserTaskMaxSteps, 10);
    });
  });

  group('browserActionKey', () {
    test('same action, same key; different ref, different key', () {
      expect(
        browserActionKey('browser_click', {'ref': 12}),
        browserActionKey('browser_click', {'ref': 12}),
      );
      expect(
        browserActionKey('browser_click', {'ref': 12}),
        isNot(browserActionKey('browser_click', {'ref': 13})),
      );
    });

    test('fill is keyed by ref and text', () {
      expect(
        browserActionKey(
          'browser_fill',
          {'ref': 4, 'text': 'shoes'},
        ),
        isNot(
          browserActionKey(
            'browser_fill',
            {'ref': 4, 'text': 'hats'},
          ),
        ),
      );
    });

    test('navigate is keyed by url', () {
      expect(
        browserActionKey(
          'browser_navigate',
          {'url': 'https://example.com/'},
        ),
        isNot(
          browserActionKey(
            'browser_navigate',
            {'url': 'https://example.com/other'},
          ),
        ),
      );
    });
  });

  group('stuck detection', () {
    test('same action twice with no page change ends the run', () {
      expect(
        isRepeatWithNoChange(
          prevActionKey: 'browser_click:12',
          actionKey: 'browser_click:12',
          prevFingerprint: 'fp-1',
          fingerprint: 'fp-1',
        ),
        isTrue,
      );
    });

    test('same action after a page change is not stuck', () {
      expect(
        isRepeatWithNoChange(
          prevActionKey: 'browser_click:12',
          actionKey: 'browser_click:12',
          prevFingerprint: 'fp-1',
          fingerprint: 'fp-2',
        ),
        isFalse,
      );
    });

    test('a different action on the same page is not stuck', () {
      expect(
        isRepeatWithNoChange(
          prevActionKey: 'browser_click:12',
          actionKey: 'browser_click:13',
          prevFingerprint: 'fp-1',
          fingerprint: 'fp-1',
        ),
        isFalse,
      );
    });

    test('an unreadable page never counts as a repeat', () {
      expect(
        isRepeatWithNoChange(
          prevActionKey: 'browser_click:12',
          actionKey: 'browser_click:12',
          prevFingerprint: 'fp-1',
          fingerprint: null,
        ),
        isFalse,
      );
      expect(
        isRepeatWithNoChange(
          prevActionKey: null,
          actionKey: 'browser_click:12',
          prevFingerprint: null,
          fingerprint: null,
        ),
        isFalse,
      );
    });

    test('two failures in a row ends the run; one does not', () {
      expect(isStuckOnFailures(0), isFalse);
      expect(isStuckOnFailures(1), isFalse);
      expect(isStuckOnFailures(2), isTrue);
      expect(isStuckOnFailures(3), isTrue);
    });
  });

  group('trail', () {
    test('one line per step, step number and cap shown', () {
      final line = browserTrailLine(
        step: 3,
        totalSteps: 10,
        action: 'clicked [12] "Sign in"',
        outcome: 'Login — example.com',
      );
      expect(
        line,
        'Step 3/10: clicked [12] "Sign in" → Login — example.com',
      );
    });

    test('trail joins lines in order', () {
      expect(
        formatBrowserTrail([
          'Step 1/10: opened https://example.com/ → Example — example.com',
          'Step 2/10: clicked [4] "Shop" → Shop — example.com',
        ]),
        'Step 1/10: opened https://example.com/ → Example — example.com\n'
        'Step 2/10: clicked [4] "Shop" → Shop — example.com',
      );
      expect(formatBrowserTrail([]), isEmpty);
    });

    test('action descriptions name the step', () {
      expect(
        describeBrowserAction(
          'browser_navigate',
          {'url': 'https://example.com/'},
          ToolResult.success('Opened.'),
        ),
        'opened https://example.com/',
      );
      expect(
        describeBrowserAction(
          'browser_click',
          {'ref': 12},
          ToolResult.success(
            'Clicked "Sign in".',
            data: {'label': 'Sign in'},
          ),
        ),
        'clicked [12] "Sign in"',
      );
      expect(
        describeBrowserAction(
          'browser_fill',
          {'ref': 4},
          ToolResult.success(
            'Filled.',
            data: {'value': 'cheap flights'},
          ),
        ),
        'filled [4] with "cheap flights"',
      );
      expect(
        describeBrowserAction(
          'browser_scroll',
          {'direction': 'down'},
          ToolResult.success('Scrolled.'),
        ),
        'scrolled down',
      );
      expect(
        describeBrowserAction(
          'browser_snapshot',
          {},
          ToolResult.success('snapshot'),
        ),
        'took a snapshot',
      );
    });

    test('outcome is the page on success, the reason on failure', () {
      expect(
        browserStepOutcome(
          result: ToolResult.success('Clicked "Shop".'),
          snapshotTitle: 'Shop',
          snapshotUrl: 'https://example.com/shop',
        ),
        'Shop — example.com',
      );
      expect(
        browserStepOutcome(
          result: ToolResult.failed(
            'No element [12] in the latest snapshot — take a fresh '
            'snapshot and try again.',
          ),
        ),
        startsWith('failed: No element [12]'),
      );
      expect(
        browserStepOutcome(result: ToolResult.success('Done.')),
        'done',
      );
    });
  });

  group('loop follow-up (snapshot passes through whole)', () {
    // A realistic snapshot is several thousand characters; the old
    // builders would have cut it at 2,000. The loop's builder must
    // carry it whole, or the model clicks blind from step 2 on.
    final longSnapshot = [
      'Page: Shop — https://example.com/shop (step 2 of 10)',
      for (var i = 1; i <= 60; i++)
        '  [$i] link "Product number $i with a long descriptive name"',
    ].join('\n');

    test('snapshot and result reach the model untruncated', () {
      expect(longSnapshot.length, greaterThan(2000));
      final message = buildBrowserLoopFollowUp(
        originalRequest: 'find the cheapest red shoes',
        step: 2,
        totalSteps: 10,
        tool: 'browser_click',
        resultText:
            '{"status":"success","message":"Clicked \\"Shop\\"."}',
        snapshotText: longSnapshot,
        trail: [
          'Step 1/10: opened https://example.com/ → Example — example.com',
          'Step 2/10: clicked [4] "Shop" → Shop — example.com',
        ],
      );
      expect(message, contains(longSnapshot));
      expect(message, isNot(contains('…')));
      expect(message, contains('find the cheapest red shoes'));
      expect(message, contains('Step 2/10: clicked [4] "Shop"'));
      expect(message, contains('Call the next browser tool'));
      expect(message, contains('do not save it unasked'));
    });

    test('a later step carries only its own snapshot', () {
      final first = buildBrowserLoopFollowUp(
        originalRequest: 'find a price',
        step: 2,
        totalSteps: 10,
        tool: 'browser_snapshot',
        resultText: '{"status":"success","message":"first"}',
        snapshotText: 'Page: First — https://first.example/\n'
            '  [1] link "First product"',
        trail: ['Step 1/10: opened https://a.example/ → A — a.example'],
      );
      final second = buildBrowserLoopFollowUp(
        originalRequest: 'find a price',
        step: 3,
        totalSteps: 10,
        tool: 'browser_snapshot',
        resultText: '{"status":"success","message":"second"}',
        snapshotText: 'Page: Second — https://second.example/\n'
            '  [1] link "Second product"',
        trail: [
          'Step 1/10: opened https://a.example/ → A — a.example',
          'Step 2/10: took a snapshot → First — first.example',
        ],
      );
      expect(first, contains('First product'));
      expect(second, contains('Second product'));
      expect(second, isNot(contains('First product')));
    });
  });

  group('closing', () {
    const trail = [
      'Step 6/10: clicked [3] "Checkout" → Checkout — shop.example.com',
    ];

    test('step cap says where it got to', () {
      final closing = composeBrowserTaskClosing(
        reason: BrowserTaskEndReason.stepCap,
        trail: trail,
      );
      expect(closing, contains('stopped after 10 steps'));
      expect(closing, contains('limit for one browser task'));
      expect(closing, contains('Checkout — shop.example.com'));
    });

    test('stuck repeat says it was going in circles', () {
      final closing = composeBrowserTaskClosing(
        reason: BrowserTaskEndReason.stuckRepeat,
        trail: trail,
      );
      expect(closing, contains('same step twice'));
      expect(closing, contains('did not change'));
    });

    test('stuck failure names the repeated failure', () {
      final closing = composeBrowserTaskClosing(
        reason: BrowserTaskEndReason.stuckFailure,
        trail: trail,
      );
      expect(closing, contains('failed twice'));
    });

    test('stream error ends gracefully with a plain message', () {
      final closing = composeBrowserTaskClosing(
        reason: BrowserTaskEndReason.streamError,
        trail: trail,
        detail: 'Cloud stream timed out after 60s of inactivity',
      );
      expect(closing, contains('had to stop'));
      expect(closing, contains('60s of inactivity'));
      expect(closing, contains('Try asking again'));
    });

    test('stop is short', () {
      final closing = composeBrowserTaskClosing(
        reason: BrowserTaskEndReason.stopped,
        trail: trail,
      );
      expect(closing, startsWith('Stopped.'));
    });

    test('empty trail still reads plainly', () {
      final closing = composeBrowserTaskClosing(
        reason: BrowserTaskEndReason.stepCap,
        trail: [],
      );
      expect(closing, contains('stopped after 10 steps'));
      expect(closing, isNot(contains('Last step')));
    });
  });
}
