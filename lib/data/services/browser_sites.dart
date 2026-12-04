/// The stored browser allowlist (build #139, Piece D of the general
/// browser agent, plan §5).
///
/// The driver used to carry a compile-time const of two hosts
/// (`app.artistly.ai`, `app.videoexpress.ai`). Piece D makes it a
/// stored setting Aaron controls in Settings → Browser sites:
/// `browser_allowed_sites`, a JSON string list in settings (the same
/// shape as `connected_apps` — see the settings persistence trap in
/// `SettingsNotifier.updateSetting`: a List value would be
/// memory-only, so the list is stored as a JSON string).
///
/// Everything here is pure, so the rules are pinned by
/// `test/browser_sites_test.dart` without a database or a browser:
/// parse the stored value (garbage or empty means the defaults — the
/// list is never empty), and normalise what Aaron types into the exact
/// host that gets added. No wildcards in v1: `example.com` does not
/// cover `www.example.com`.
library;

import 'dart:convert';

/// Settings key for the stored allowlist.
const String browserAllowedSitesSettingKey = 'browser_allowed_sites';

/// Hosts Cypher may drive before Aaron adds any of his own (plan §10):
/// Artistly, VideoExpress, and Brave Search — Brave is how a task
/// starts when Aaron gives words instead of a URL.
const Set<String> browserAllowedSitesDefaults = {
  'app.artistly.ai',
  'app.videoexpress.ai',
  'search.brave.com',
};

/// The JSON string form of the defaults, for the settings default.
String get browserAllowedSitesDefaultJson =>
    jsonEncode(browserAllowedSitesDefaults.toList());

/// Parses a stored allowlist value into the host set the driver
/// enforces.
///
/// Accepts the stored JSON string list, or a List outright (handy for
/// tests and callers that already hold one). Each entry is lowercased
/// and trimmed; empties and duplicates drop out. Garbage — a
/// non-JSON string, a JSON value that is not a list, a list of
/// non-strings, or a list that ends up empty — returns the defaults.
/// The list is never empty: an empty allowlist would refuse every
/// navigation, including the sites the app itself offers.
Set<String> parseBrowserAllowedSites(Object? raw) {
  List<dynamic>? list;
  if (raw is String) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) list = decoded;
    } catch (_) {
      list = null;
    }
  } else if (raw is List) {
    list = raw;
  }
  if (list == null) return Set.of(browserAllowedSitesDefaults);
  final hosts = <String>{};
  for (final entry in list) {
    if (entry is! String) continue;
    final host = entry.trim().toLowerCase();
    if (host.isNotEmpty) hosts.add(host);
  }
  if (hosts.isEmpty) return Set.of(browserAllowedSitesDefaults);
  return hosts;
}

/// Normalises what Aaron types in the add-site field into the exact
/// host that gets added, or null when it cannot be a host.
///
/// Strips a scheme (`https://`), a path, query, or fragment, and a
/// trailing dot; folds case. Rejects empty input, anything with a
/// space, a wildcard (`*`), a port or userinfo (`:` / `@`), and
/// anything with characters outside letters, digits, dots, and
/// hyphens. The returned host is shown verbatim on the screen, so he
/// sees exactly what was added — `www.example.com` stays
/// `www.example.com`, it never silently becomes `example.com`.
String? normalizeBrowserSiteHost(String input) {
  var text = input.trim();
  if (text.isEmpty) return null;
  // Strip a scheme first, so "https://example.com/x" normalises the
  // same way a bare "example.com/x" does.
  final schemeIndex = text.indexOf('://');
  if (schemeIndex != -1) {
    text = text.substring(schemeIndex + 3);
  }
  // Strip path, query, and fragment — only the host survives.
  for (final cut in ['/', '?', '#']) {
    final at = text.indexOf(cut);
    if (at != -1) text = text.substring(0, at);
  }
  text = text.trim().toLowerCase();
  if (text.isEmpty) return null;
  // A trailing dot is legal DNS but not a host Aaron means.
  while (text.endsWith('.')) {
    text = text.substring(0, text.length - 1);
  }
  if (text.isEmpty) return null;
  if (text.contains(' ') ||
      text.contains('*') ||
      text.contains(':') ||
      text.contains('@')) {
    return null;
  }
  if (!RegExp(r'^[a-z0-9][a-z0-9.-]*$').hasMatch(text)) return null;
  if (text.startsWith('-') ||
      text.startsWith('.') ||
      text.contains('..') ||
      text.endsWith('-')) {
    return null;
  }
  return text;
}
