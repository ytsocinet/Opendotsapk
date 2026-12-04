/// Browser sites screen (build #139, Piece D, plan §5).
///
/// The stored allowlist for the general browser agent: the hosts Cypher
/// may drive in the in-app browser. Aaron adds a site, removes a site,
/// and sees the list. Defaults are Artistly, VideoExpress, and Brave
/// Search; the add field normalises what he types and shows the exact
/// host that was added — no wildcards in v1, so `example.com` does not
/// cover `www.example.com`.
///
/// The list is stored as a JSON string under `browser_allowed_sites`
/// (mirroring `connected_apps` — a List value would be memory-only).
/// After every add/remove the screen also syncs the driver
/// (`BrowserDriver.instance.setAllowedHosts`), so the enforced list
/// matches the stored one without a restart.
library;

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../data/services/browser_driver.dart';
import '../../data/services/browser_sites.dart';
import '../providers/providers.dart';

class BrowserSitesScreen extends ConsumerStatefulWidget {
  const BrowserSitesScreen({super.key});

  @override
  ConsumerState<BrowserSitesScreen> createState() =>
      _BrowserSitesScreenState();
}

class _BrowserSitesScreenState extends ConsumerState<BrowserSitesScreen> {
  late final TextEditingController _siteController;

  @override
  void initState() {
    super.initState();
    _siteController = TextEditingController();
  }

  @override
  void dispose() {
    _siteController.dispose();
    super.dispose();
  }

  /// The stored list, parsed — garbage or empty means the defaults.
  Set<String> _sites() {
    return parseBrowserAllowedSites(
      ref.watch(settingsProvider)[browserAllowedSitesSettingKey],
    );
  }

  /// Persists [sites] and syncs the driver to the same list.
  Future<void> _saveSites(Set<String> sites) async {
    final ordered = sites.toList()..sort();
    await ref
        .read(settingsProvider.notifier)
        .updateSetting(
          browserAllowedSitesSettingKey,
          jsonEncode(ordered),
        );
    BrowserDriver.instance.setAllowedHosts(sites);
  }

  Future<void> _addSite() async {
    final host = normalizeBrowserSiteHost(_siteController.text);
    if (host == null) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text(
            'That does not look like a site address — try something '
            'like example.com (no wildcards, no port).',
          ),
        ),
      );
      return;
    }
    final sites = _sites();
    if (sites.contains(host)) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('"$host" is already on the list.')),
      );
      return;
    }
    await _saveSites({...sites, host});
    _siteController.clear();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Added "$host".')),
    );
  }

  Future<void> _removeSite(String host) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Remove site?'),
        content: Text(
          'Cypher will no longer be able to drive "$host".',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final sites = _sites()..remove(host);
    await _saveSites(sites);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('Removed "$host".')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final sites = _sites().toList()..sort();
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: const Text('Browser sites'),
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    'Cypher can only drive these sites in the in-app '
                    'browser. A site not on this list is refused before '
                    'anything loads — and if a page tries to send the '
                    'browser somewhere else mid-task, the run stops and '
                    'tells you where it tried to go.',
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _siteController,
                    decoration: const InputDecoration(
                      labelText: 'Add a site',
                      helperText:
                          'A plain address like example.com — no '
                          'wildcards, so example.com does not cover '
                          'www.example.com.',
                      border: OutlineInputBorder(),
                    ),
                    keyboardType: TextInputType.url,
                    textInputAction: TextInputAction.done,
                    onSubmitted: (_) => _addSite(),
                  ),
                  const SizedBox(height: 12),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.icon(
                      onPressed: _addSite,
                      icon: const Icon(Icons.add),
                      label: const Text('Add site'),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Allowed sites (${sites.length})',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const SizedBox(height: 8),
                  if (sites.isEmpty)
                    const Text(
                      'No sites — Cypher cannot drive the browser until '
                      'you add one.',
                    )
                  else
                    for (final host in sites)
                      ListTile(
                        contentPadding: EdgeInsets.zero,
                        leading: Icon(
                          Icons.language,
                          color: scheme.onSurfaceVariant,
                        ),
                        title: Text(host),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete_outline),
                          tooltip: 'Remove $host',
                          onPressed: () => _removeSite(host),
                        ),
                      ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
