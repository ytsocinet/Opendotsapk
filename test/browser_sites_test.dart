/// Tests for the stored browser allowlist (build #139, Piece D, plan §5).
///
/// Pure: parse the stored JSON string list (garbage or empty means the
/// defaults — the list is never empty), normalise what Aaron types
/// into the exact host that gets added, and round-trip add/remove
/// through the JSON setting string the way the screen stores it.
import 'dart:convert';

import 'package:clawzilla/data/services/browser_sites.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('browserAllowedSitesDefaults', () {
    test('Artistly, VideoExpress, and Brave Search — and nothing else',
        () {
      expect(
        browserAllowedSitesDefaults,
        {'app.artistly.ai', 'app.videoexpress.ai', 'search.brave.com'},
      );
    });
  });

  group('parseBrowserAllowedSites', () {
    test('parses the stored JSON string list', () {
      expect(
        parseBrowserAllowedSites(
          '["app.artistly.ai", "example.com"]',
        ),
        {'app.artistly.ai', 'example.com'},
      );
    });

    test('accepts a List outright', () {
      expect(
        parseBrowserAllowedSites(['example.com', 'shop.example.com']),
        {'example.com', 'shop.example.com'},
      );
    });

    test('folds case, trims, and drops empties and duplicates', () {
      expect(
        parseBrowserAllowedSites(
          '["Example.COM", " example.com ", "", "example.com"]',
        ),
        {'example.com'},
      );
    });

    test('garbage returns the defaults, never an empty list', () {
      for (final raw in [
        'not json at all',
        '{"not": "a list"}',
        '[]',
        '["", "   "]',
        '[1, 2, 3]',
        null,
        42,
      ]) {
        expect(
          parseBrowserAllowedSites(raw),
          browserAllowedSitesDefaults,
          reason: '$raw',
        );
      }
    });

    test('non-string entries are skipped, not fatal', () {
      expect(
        parseBrowserAllowedSites('["example.com", 7, null]'),
        {'example.com'},
      );
    });
  });

  group('normalizeBrowserSiteHost', () {
    test('strips scheme, path, query, and fragment', () {
      expect(
        normalizeBrowserSiteHost(
          'https://Example.COM/shop?x=1#top',
        ),
        'example.com',
      );
      expect(
        normalizeBrowserSiteHost('http://app.artistly.ai/'),
        'app.artistly.ai',
      );
    });

    test('trims, folds case, and strips a trailing dot', () {
      expect(
        normalizeBrowserSiteHost('  WWW.Example.com.  '),
        'www.example.com',
      );
    });

    test('a bare host passes through unchanged', () {
      expect(normalizeBrowserSiteHost('example.com'), 'example.com');
      // No wildcards in v1: www stays www, it never silently becomes
      // the bare domain.
      expect(
        normalizeBrowserSiteHost('www.example.com'),
        'www.example.com',
      );
    });

    test('wildcards, ports, userinfo, and spaces are rejected', () {
      for (final input in [
        '*.example.com',
        'example.*',
        'example.com:8080',
        'user@example.com',
        'exa mple.com',
        'https://user:pass@example.com/',
      ]) {
        expect(normalizeBrowserSiteHost(input), isNull, reason: input);
      }
    });

    test('empty and unparseable input is rejected', () {
      for (final input in [
        '',
        '   ',
        'https://',
        'not a host!!',
        'example..com',
        '-example.com',
        'example.com-',
      ]) {
        expect(normalizeBrowserSiteHost(input), isNull, reason: input);
      }
    });
  });

  group('add/remove round-trip through the JSON setting string', () {
    test('add, store, re-parse, remove, store, re-parse', () {
      var stored = jsonEncode(parseBrowserAllowedSites(null).toList());
      var sites = parseBrowserAllowedSites(stored);
      expect(sites.length, 3);

      final added = normalizeBrowserSiteHost(
        'https://Example.com/deals',
      )!;
      sites = {...sites, added};
      stored = jsonEncode(sites.toList());
      expect(parseBrowserAllowedSites(stored), {
        'app.artistly.ai',
        'app.videoexpress.ai',
        'search.brave.com',
        'example.com',
      });

      sites = parseBrowserAllowedSites(stored)..remove('example.com');
      stored = jsonEncode(sites.toList());
      expect(
        parseBrowserAllowedSites(stored),
        browserAllowedSitesDefaults,
      );
    });
  });
}
