/// Chat restyle pins (build #137, UI revamp Piece 3).
///
/// The chat screen's new look, pinned so a later build cannot quietly
/// reintroduce a bubble, an avatar, or the old brand-tint fills:
///   - assistant replies are plain full-width text — no bubble
///     container, no avatar circle, no 'Cypher' name label — with
///     markdown still rendered at 16px / 1.6 line height;
///   - the user bubble is a solid surface fill, radius 18 with a 4px
///     bottom-end corner, max 75% of the screen width;
///   - the action row under each assistant reply holds the existing
///     replay/stop voice and copy controls, and nothing invented;
///   - ThinkingBubble is dots + label, with no bubble fill.
///
/// The tiles carry a 400 ms entrance animation, so the harness pumps a
/// fixed 500 ms to settle them instead of `pumpAndSettle`, which would
/// never return while a pulse animation repeats. Same pattern as the
/// TTS and theme-mode tile tests.
library;

import 'package:clawzilla/core/theme/app_theme.dart';
import 'package:clawzilla/domain/models/models.dart';
import 'package:clawzilla/presentation/providers/providers.dart';
import 'package:clawzilla/presentation/screens/chat_screen.dart';
import 'package:clawzilla/presentation/widgets/chat_message_tile.dart';
import 'package:flutter/material.dart';
import 'package:flutter_markdown/flutter_markdown.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  ProviderContainer containerWith() {
    return ProviderContainer(
      overrides: [
        settingsProvider.overrideWith(
          (ref) => SettingsNotifier.test({'time_format': '12h'}),
        ),
        speakingMessageIdProvider.overrideWith((ref) => null),
      ],
    );
  }

  Future<void> pumpTile(
    WidgetTester tester,
    ProviderContainer container,
    ChatMessage message,
  ) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(body: ChatMessageTile(message: message)),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.pump();
  }

  Finder containerWithFill(Color fill) => find.byWidgetPredicate(
    (widget) =>
        widget is Container &&
        widget.decoration is BoxDecoration &&
        (widget.decoration as BoxDecoration).color == fill,
  );

  group('assistant replies are plain text', () {
    testWidgets('no bubble, no avatar, no name label', (tester) async {
      final container = containerWith();
      addTearDown(container.dispose);
      await pumpTile(
        tester,
        container,
        ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: 'Hello there',
          timestamp: 0,
        ),
      );

      expect(find.byType(MarkdownBody), findsOneWidget);
      expect(find.text('Hello there'), findsOneWidget);
      expect(find.text('Cypher'), findsNothing);
      expect(find.byType(Image), findsNothing);
      expect(
        containerWithFill(AppColors.aiBubbleFor(Brightness.dark)),
        findsNothing,
      );
      expect(
        containerWithFill(AppColors.aiBubbleFor(Brightness.light)),
        findsNothing,
      );
    });

    testWidgets('markdown text is 16px at 1.6 line height', (tester) async {
      final container = containerWith();
      addTearDown(container.dispose);
      await pumpTile(
        tester,
        container,
        ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: 'Hello there',
          timestamp: 0,
        ),
      );

      final sheet = tester
          .widget<MarkdownBody>(find.byType(MarkdownBody))
          .styleSheet;
      expect(sheet?.p?.fontSize, 16);
      expect(sheet?.p?.height, 1.6);
    });
  });

  group('user bubble', () {
    testWidgets('radius 18 with a 4px bottom-end corner, 75% max width', (
      tester,
    ) async {
      final container = containerWith();
      addTearDown(container.dispose);
      await pumpTile(
        tester,
        container,
        ChatMessage(
          id: 'u1',
          role: 'user',
          content: 'hello',
          timestamp: 0,
        ),
      );

      final bubble = tester.widget<Container>(
        containerWithFill(AppTheme.dark.colorScheme.surfaceContainerHigh),
      );
      final decoration = bubble.decoration as BoxDecoration;
      expect(
        decoration.borderRadius,
        const BorderRadius.only(
          topLeft: Radius.circular(18),
          topRight: Radius.circular(18),
          bottomLeft: Radius.circular(18),
          bottomRight: Radius.circular(4),
        ),
      );
      expect(decoration.border, isNull);
      expect(decoration.boxShadow, isNull);
      expect(
        bubble.padding,
        const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      );
      final screenWidth =
          tester.view.physicalSize.width / tester.view.devicePixelRatio;
      expect(bubble.constraints?.maxWidth, screenWidth * 0.75);

      final text = tester.widget<SelectableText>(find.byType(SelectableText));
      expect(text.style?.fontSize, 16);
      expect(text.style?.height, 1.6);
    });
  });

  group('assistant action row', () {
    testWidgets('holds replay and copy, left-aligned, small muted icons', (
      tester,
    ) async {
      final container = containerWith();
      addTearDown(container.dispose);
      await pumpTile(
        tester,
        container,
        ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: 'Hello there',
          timestamp: 0,
        ),
      );

      expect(find.byTooltip('Replay answer'), findsOneWidget);
      expect(find.byTooltip('Copy'), findsOneWidget);
      expect(find.byTooltip('Stop voice'), findsNothing);
      expect(find.byIcon(Icons.replay_rounded), findsOneWidget);
      expect(find.byIcon(Icons.copy_rounded), findsOneWidget);
      expect(
        tester.widget<Icon>(find.byIcon(Icons.copy_rounded)).size,
        14,
      );
      expect(
        tester.widget<Icon>(find.byIcon(Icons.replay_rounded)).size,
        14,
      );
      // The row sits in a left-aligned Align, not centred or right.
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Align && widget.alignment == Alignment.centerLeft,
        ),
        findsOneWidget,
      );
    });

    testWidgets('replay stays hidden on the live tile', (tester) async {
      final container = containerWith();
      addTearDown(container.dispose);
      await pumpTile(
        tester,
        container,
        ChatMessage(
          id: 'live-response',
          role: 'assistant',
          content: 'Hello the',
          timestamp: 0,
        ),
      );

      expect(find.byTooltip('Replay answer'), findsNothing);
      expect(find.byTooltip('Copy'), findsOneWidget);
    });

    testWidgets('replay stays hidden on an empty answer', (tester) async {
      final container = containerWith();
      addTearDown(container.dispose);
      await pumpTile(
        tester,
        container,
        ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: '',
          timestamp: 0,
        ),
      );

      expect(find.byTooltip('Replay answer'), findsNothing);
      // Copy still shows: it falls back to the full content.
      expect(find.byTooltip('Copy'), findsOneWidget);
    });
  });

  group('ThinkingBubble', () {
    Future<void> pumpThinking(
      WidgetTester tester, {
      String? label,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.dark,
          home: Scaffold(body: ThinkingBubble(label: label)),
        ),
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
    }

    testWidgets('renders dots + label with no bubble fill', (tester) async {
      await pumpThinking(
        tester,
        label: 'Processing prompt… 3/10 tokens',
      );

      expect(find.text('Processing prompt… 3/10 tokens'), findsOneWidget);
      expect(find.byType(Image), findsNothing);
      expect(
        containerWithFill(AppColors.aiBubbleFor(Brightness.dark)),
        findsNothing,
      );
      expect(
        containerWithFill(AppColors.aiBubbleFor(Brightness.light)),
        findsNothing,
      );
      // The three pulsing dots are the only circle containers left —
      // the avatar circle is gone.
      expect(
        find.byWidgetPredicate(
          (widget) =>
              widget is Container &&
              widget.decoration is BoxDecoration &&
              (widget.decoration as BoxDecoration).shape == BoxShape.circle,
        ),
        findsNWidgets(3),
      );
    });

    testWidgets('defaults to the Thinking label', (tester) async {
      await pumpThinking(tester);

      expect(find.text('Thinking...'), findsOneWidget);
    });
  });
}
