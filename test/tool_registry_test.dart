/// Tests for the tool layer.
///
/// These exist because of a specific failure: seven tools returned
/// `{"status":"success"}` without doing anything, so the model told the user
/// their SMS had been sent when no message existed. Every test below is an
/// attempt to make that impossible to reintroduce.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';
import 'package:clawzilla/core/utils/json_extract.dart';
import 'package:clawzilla/data/services/browser_driver.dart';
import 'package:clawzilla/data/services/connected_apps_store.dart';
import 'package:clawzilla/data/tools/tool_permission_store.dart';
import 'package:clawzilla/data/tools/tool_registry.dart';
import 'package:clawzilla/domain/models/tool_result.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final registry = ToolRegistry()..registerTools();

  group('ToolDefinition.schema', () {
    test('every registered tool produces parseable JSON', () {
      expect(registry.tools, isNotEmpty);
      for (final def in registry.tools.values) {
        // The old implementation built this string by interpolation, so any
        // description containing a quote produced invalid JSON. Decoding is
        // the only way to know it is well formed.
        final decoded = jsonDecode(def.schema);
        expect(
          decoded,
          isA<Map<String, dynamic>>(),
          reason: '${def.name} schema did not decode to an object',
        );
      }
    });

    test('schema carries the expected shape', () {
      for (final def in registry.tools.values) {
        final decoded = jsonDecode(def.schema) as Map<String, dynamic>;
        expect(decoded['name'], def.name);
        expect(decoded['description'], isA<String>());

        final params = decoded['parameters'] as Map<String, dynamic>;
        expect(params['type'], 'object');
        expect(params['properties'], isA<Map<String, dynamic>>());
        expect(params['required'], isA<List<dynamic>>());
      }
    });

    test('required matches the declared list and never throws', () {
      final sms = registry.tools['send_sms']!;
      final decoded = jsonDecode(sms.schema) as Map<String, dynamic>;
      final params = decoded['parameters'] as Map<String, dynamic>;
      final required = (params['required'] as List).cast<String>();

      expect(required, containsAll(<String>['recipient', 'message']));
    });

    test('a description containing quotes still yields valid JSON', () {
      // Regression: the previous builder interpolated description text
      // directly, so a quote broke the whole payload.
      final def = ToolDefinition(
        name: 'quote_test',
        description: 'Says "hello" and \\ backslash',
        parameters: {
          'q': {'type': 'string', 'description': 'has a "quote" inside'},
        },
        required: const ['q'],
        implemented: false,
      );

      final decoded = jsonDecode(def.schema) as Map<String, dynamic>;
      expect(decoded['description'], 'Says "hello" and \\ backslash');
      final props =
          (decoded['parameters'] as Map<String, dynamic>)['properties']
              as Map<String, dynamic>;
      expect(props['q']['description'], 'has a "quote" inside');
    });

    test('the never-set "optional" key is gone', () {
      // The old code derived `required` from `!parameters[k]['optional']`, and
      // no tool ever set `optional`, so this was a null-check on null and threw.
      for (final def in registry.tools.values) {
        for (final entry in def.parameters.entries) {
          expect(
            (entry.value as Map).containsKey('optional'),
            isFalse,
            reason: '${def.name}.${entry.key} still carries "optional"',
          );
        }
      }
    });
  });

  group('ToolRegistry', () {
    test('registerTools populates the registry', () {
      // It was never called before, so the registry was permanently empty.
      expect(registry.tools.length, greaterThan(5));
    });

    test('unimplemented tools are hidden from the model', () {
      final offered = registry.toolsForModel.map((t) => t.name).toSet();

      // These have real implementations and must be offered.
      expect(offered, contains('analyze_image'));
      expect(offered, contains('web_search'));

      // Connected apps left the v1 gate (Nov 7, 2026): open_app is
      // implemented through the native channel and gated per-app at
      // execution time, and share_to_app is its share/send half.
      expect(offered, contains('open_app'));
      expect(offered, contains('share_to_app'));

      // Live location left the v1 gate (Nov 11, 2026): Aaron approved it
      // so the model can know where he is and the temperature.
      expect(offered, contains('get_location'));

      // Project files left the gate (Nov 12, 2026, build #86): Aaron
      // said Cypher can edit code too, so the model may read and write
      // inside the Projects folder — and nowhere else.
      expect(offered, contains('read_project_file'));
      expect(offered, contains('write_project_file'));

      // Tasks and Goals left manual-only (Nov 14, 2026, build #95):
      // Aaron said the tabs are for the agent to do, not him, so the
      // model may manage tasks and goals in the same tables the tabs
      // read. These are plain database writes, no Android permission.
      for (final tool in [
        'create_task',
        'list_tasks',
        'update_task',
        'complete_task',
        'delete_task',
        'create_goal',
        'list_goals',
        'update_goal',
        'complete_goal',
        'delete_goal',
      ]) {
        expect(offered, contains(tool));
      }

      // The four silent tools (build #110): implemented, ungated, and
      // offered — the model must see them to use them.
      for (final tool in [
        'send_sms',
        'create_calendar_event',
        'add_contact',
        'set_alarm',
      ]) {
        expect(offered, contains(tool));
      }

      // v1 gate: implemented tools blocked for v1 are also not offered.
      final expectedOffered = registry.tools.values
          .where((t) =>
              t.implemented && !ToolPermissionStore.isV1Gated(t.name))
          .length;
      expect(offered.length, expectedOffered);
    });

    test('no unimplemented tool can ever report success', () async {
      // Every registered tool is now implemented — build #110 finished
      // the last four stubs. The loop below stays as the guard: if a
      // stub is ever added again, it must fail with `unsupported` and
      // never claim success.
      final unimplemented = registry.tools.values
          .where((t) => !t.implemented)
          .toList();
      expect(unimplemented, isEmpty);

      for (final def in unimplemented) {
        final result = await registry.executeTool(
          toolName: def.name,
          params: const {},
        );
        expect(
          result.status,
          ToolStatus.unsupported,
          reason: '${def.name} must not claim success',
        );
        expect(result.isSuccess, isFalse);
        expect(
          result.message,
          isNotEmpty,
          reason: '${def.name} must explain why it cannot run',
        );
      }
    });

    test('an unconnected app is refused, never opened or shared to', () async {
      // The per-app gate: a package Aaron never connected must be refused
      // at execution time, before Android is ever asked. The store is
      // empty in a unit test, so nothing is connected here — and the gate
      // must fail closed rather than throw on the unreadable store.
      for (final tool in ['open_app', 'share_to_app']) {
        final result = await registry.executeTool(
          toolName: tool,
          params: {
            'package_name': 'com.example.notconnected',
            'text': 'hello',
          },
        );
        expect(
          result.status,
          ToolStatus.unsupported,
          reason: '$tool must refuse an unconnected package',
        );
        expect(result.isSuccess, isFalse);
      }
    });
  });

  group('open_app connected gate (build #115)', () {
    const appsChannel = MethodChannel('clawzilla/apps');

    setUp(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(appsChannel, (call) async {
        if (call.method == 'launchApp') return true;
        if (call.method == 'shareToApp') return true;
        return null;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(appsChannel, null);
      ConnectedAppsStore.entriesOverride = null;
    });

    test('a connected, enabled app opens', () async {
      // The positive case the #115 cloud turn needs: YouTube connected
      // and switched on must actually launch. The store override stands
      // in for the database, which sqflite cannot open in a unit test.
      ConnectedAppsStore.entriesOverride = [
        const ConnectedAppEntry(
          packageName: 'com.google.android.youtube',
          label: 'YouTube',
          enabled: true,
        ),
      ];
      final result = await registry.executeTool(
        toolName: 'open_app',
        params: {'package_name': 'com.google.android.youtube'},
      );
      expect(result.status, ToolStatus.success);
      expect(result.isSuccess, isTrue);
    });

    test('a connected but disabled app is refused', () async {
      ConnectedAppsStore.entriesOverride = [
        const ConnectedAppEntry(
          packageName: 'com.google.android.youtube',
          label: 'YouTube',
          enabled: false,
        ),
      ];
      final result = await registry.executeTool(
        toolName: 'open_app',
        params: {'package_name': 'com.google.android.youtube'},
      );
      expect(result.status, ToolStatus.unsupported);
      expect(result.isSuccess, isFalse);
    });

    test('a connected, enabled app shares — user confirms in the app',
        () async {
      ConnectedAppsStore.entriesOverride = [
        const ConnectedAppEntry(
          packageName: 'com.google.android.youtube',
          label: 'YouTube',
          enabled: true,
        ),
      ];
      final result = await registry.executeTool(
        toolName: 'share_to_app',
        params: {
          'package_name': 'com.google.android.youtube',
          'text': 'hello',
        },
      );
      expect(result.status, ToolStatus.requiresUserAction);
      expect(result.isSuccess, isFalse);
    });

    test('an unknown tool fails rather than silently succeeding', () async {
      final result = await registry.executeTool(
        toolName: 'does_not_exist',
        params: const {},
      );
      expect(result.status, ToolStatus.failed);
      expect(result.isSuccess, isFalse);
    });

    test('isImplemented agrees with the registry', () {
      expect(registry.isImplemented('get_location'), isTrue);
      expect(registry.isImplemented('open_app'), isTrue);
      expect(registry.isImplemented('share_to_app'), isTrue);
      expect(registry.isImplemented('create_task'), isTrue);
      expect(registry.isImplemented('list_goals'), isTrue);
      // The four silent tools are implemented (build #110) — they send
      // directly, no Intent stub left.
      expect(registry.isImplemented('send_sms'), isTrue);
      expect(registry.isImplemented('create_calendar_event'), isTrue);
      expect(registry.isImplemented('add_contact'), isTrue);
      expect(registry.isImplemented('set_alarm'), isTrue);
      expect(registry.isImplemented('nope'), isFalse);
    });

    test('task and goal tools refuse bad input before touching the database',
        () async {
      // These fail in validation, before any DatabaseHelper call — so
      // they are safe to run in a unit test, where sqflite has no
      // platform channel. A success here would mean a tool claimed to
      // act while doing nothing, the exact failure this file guards.
      for (final tool in [
        'create_task',
        'create_goal',
        'update_task',
        'update_goal',
        'complete_task',
        'complete_goal',
        'delete_task',
        'delete_goal',
      ]) {
        final result = await registry.executeTool(
          toolName: tool,
          params: const {},
        );
        expect(
          result.status,
          ToolStatus.failed,
          reason: '$tool with no params must fail, not succeed',
        );
        expect(result.isSuccess, isFalse);
      }
    });
  });

  group('parseToolCall', () {
    test('parses a fenced json block', () {
      final call = parseToolCall(
        '```json\n{"tool": "open_app", "params": {"package_name": "com.google.android.youtube"}}\n```',
      );
      expect(call, isNotNull);
      expect(call!.tool, 'open_app');
      expect(call.params['package_name'], 'com.google.android.youtube');
    });

    test('parses a bare object and defaults missing params', () {
      final call = parseToolCall('{"tool": "web_search"}');
      expect(call, isNotNull);
      expect(call!.tool, 'web_search');
      expect(call.params, isEmpty);
    });

    test('returns null when there is no tool call', () {
      expect(parseToolCall('Just answer this.'), isNull);
      expect(parseToolCall('{"answer": 42}'), isNull);
      expect(parseToolCall('```json\n{ broken\n```'), isNull);
      expect(parseToolCall(''), isNull);
    });
  });

  group('ToolRegistry.promptSection', () {
    test('lists offered tools, never gated ones', () async {
      final section = await registry.promptSection();
      expect(section, contains('open_app'));
      expect(section, contains('web_search'));
      expect(section, contains('get_location'));
      expect(section, contains('create_task'));
      expect(section, contains('list_tasks'));
      expect(section, contains('create_goal'));
      // The four silent tools are offered now (build #110): the model
      // must see them in the prompt to use them.
      expect(section, contains('send_sms'));
      expect(section, contains('create_calendar_event'));
      expect(section, contains('add_contact'));
      expect(section, contains('set_alarm'));
    });

    test('tells the model to save code it writes', () async {
      // Build #100: code Cypher writes must land in the Projects folder,
      // or there is no file to pick it back up from.
      final section = await registry.promptSection();

      expect(section, contains('write_project_file'));
      expect(section, contains('save it with write_project_file'));
      expect(section, contains('Projects folder'));
      expect(section, contains('distinct name'));
      expect(section, contains('Only save code the turn actually produced'));
    });
  });

  group('ToolRegistry.distinctPath', () {
    test('returns the candidate when it is free', () {
      expect(
        ToolRegistry.distinctPath('/p/main.dart', (_) => false),
        '/p/main.dart',
      );
    });

    test('suffixed names before the extension, counting up', () {
      final taken = {'/p/main.dart', '/p/main-2.dart'};
      expect(
        ToolRegistry.distinctPath('/p/main.dart', taken.contains),
        '/p/main-3.dart',
      );
    });

    test('appends the suffix when there is no extension', () {
      final taken = {'/p/README'};
      expect(
        ToolRegistry.distinctPath('/p/README', taken.contains),
        '/p/README-2',
      );
    });

    test('returns null when no distinct name is free', () {
      expect(ToolRegistry.distinctPath('/p/x.dart', (_) => true), isNull);
    });
  });

  group('ToolResult', () {
    test('wire statuses are stable', () {
      expect(ToolResult.success('x').status.wire, 'success');
      expect(ToolResult.failed('x').status.wire, 'failed');
      expect(ToolResult.unsupported('x').status.wire, 'unsupported');
      expect(
        ToolResult.requiresPermission('x').status.wire,
        'requires_permission',
      );
      expect(
        ToolResult.awaitingConfirmation('x').status.wire,
        'awaiting_confirmation',
      );
      expect(
        ToolResult.requiresUserAction('x').status.wire,
        'requires_user_action',
      );
    });

    test('only success counts as a completed action', () {
      expect(ToolResult.success('ok').isCompletedAction, isTrue);

      // Opening the SMS composer is not the same as sending a message.
      expect(
        ToolResult.requiresUserAction('composer opened').isCompletedAction,
        isFalse,
      );
      expect(ToolResult.unsupported('nope').isCompletedAction, isFalse);
      expect(ToolResult.failed('boom').isCompletedAction, isFalse);
      expect(
        ToolResult.requiresPermission('need it').isCompletedAction,
        isFalse,
      );
      expect(
        ToolResult.awaitingConfirmation('ask me').isCompletedAction,
        isFalse,
      );
    });

    test('never reports success for a non-success status', () {
      final notSuccess = <ToolResult>[
        ToolResult.failed('a'),
        ToolResult.unsupported('b'),
        ToolResult.requiresPermission('c'),
        ToolResult.awaitingConfirmation('d'),
        ToolResult.requiresUserAction('e'),
      ];
      for (final r in notSuccess) {
        expect(r.isSuccess, isFalse);
      }
    });

    test('serialises to JSON the model can read', () {
      final decoded = jsonDecode(
        ToolResult.success('done', data: {'answer': 42}).toJson(),
      ) as Map<String, dynamic>;
      expect(decoded['status'], 'success');
      expect(decoded['message'], 'done');
      expect(decoded['answer'], 42);
    });
  });

  group('extractJsonObject', () {
    test('parses a bare object', () {
      final r = extractJsonObject('{"plan": []}');
      expect(r, isNotNull);
      expect(r!['plan'], isEmpty);
    });

    test('unwraps a fenced block', () {
      final r = extractJsonObject('```json\n{"plan": [1]}\n```');
      expect(r, isNotNull);
      expect(r!['plan'], [1]);
    });

    test('unwraps a fence with leading prose', () {
      final r = extractJsonObject(
        'Sure! Here is the plan:\n```json\n{"plan": ["a"]}\n```\nHope that helps.',
      );
      expect(r, isNotNull);
      expect(r!['plan'], ['a']);
    });

    test('finds an object inside surrounding prose', () {
      final r = extractJsonObject('The answer is {"plan": []} as requested');
      expect(r, isNotNull);
      expect(r!['plan'], isEmpty);
    });

    test('returns null for unparseable input rather than throwing', () {
      // Returning null is what lets the orchestrator fall back to answering the
      // question directly. Throwing here is what used to strand the agent.
      expect(extractJsonObject(''), isNull);
      expect(extractJsonObject('I cannot help with that.'), isNull);
      expect(extractJsonObject('{ not json at all '), isNull);
      expect(extractJsonObject('```json\n{ broken\n```'), isNull);
    });

    test('ignores a JSON array at the top level', () {
      expect(extractJsonObject('[1,2,3]'), isNull);
    });
  });

  group('ToolRegistry.cloudToolsSection (build #115)', () {
    test('offers the file tools and the phone tools, with the save rule',
        () async {
      final section = await registry.cloudToolsSection();
      for (final tool in [
        'read_project_file',
        'write_project_file',
        'open_app',
        'share_to_app',
        'send_sms',
        'create_calendar_event',
        'add_contact',
        'set_alarm',
        'web_search',
        'get_location',
        'create_note',
        'read_notes',
        'create_task',
        'list_tasks',
        'create_goal',
        'list_goals',
        // Build #116: Artistly generation runs on cloud turns too.
        'generate_on_site',
      ]) {
        // The '- name:' list line, not a bare substring: the JSON
        // example at the top of the section names open_app too.
        expect(section, contains('- $tool:'), reason: 'cloud turns see $tool');
      }
      expect(section, contains('save it with write_project_file'));
      expect(section, contains('Only save code the turn actually produced'));
    });

    test('never offers analyze_image to a cloud turn', () async {
      // analyze_image needs a loaded local vision model, which a cloud
      // turn never has. generate_on_site joined the cloud set in #116.
      final section = await registry.cloudToolsSection();
      expect(section, isNot(contains('analyze_image')));
    });

    test('with no connected apps, no apps list is shown', () async {
      final section = await registry.cloudToolsSection();
      // The list header line specifically: tool descriptions mention
      // "Connected apps" in prose, so a bare substring would false-trip.
      expect(section, isNot(contains('Connected apps you may open')));
    });

    test('a Blocked tool is hidden from the cloud section', () async {
      final section =
          await registry.cloudToolsSection(blockedTools: {'open_app'});
      expect(section, isNot(contains('- open_app:')));
      expect(section, contains('- web_search:'));
    });
  });

  group('ToolRegistry.isCloudTool (build #115)', () {
    test('every cloud tool runs on cloud turns', () {
      for (final tool in ToolRegistry.cloudTools) {
        expect(
          ToolRegistry.isCloudTool(tool),
          isTrue,
          reason: '$tool must run on a cloud turn',
        );
      }
      expect(ToolRegistry.cloudTools.length, 29);
    });

    test('analyze_image and unknown names do not', () {
      for (final tool in [
        'analyze_image',
        'does_not_exist',
      ]) {
        expect(
          ToolRegistry.isCloudTool(tool),
          isFalse,
          reason: '$tool must never run on a cloud turn',
        );
      }
    });
  });

  group('ToolRegistry.isCloudFileTool (build #107, kept by #115)', () {
    test('only the file tools are file tools', () {
      expect(ToolRegistry.isCloudFileTool('read_project_file'), isTrue);
      expect(ToolRegistry.isCloudFileTool('write_project_file'), isTrue);
      for (final tool in [
        'open_app',
        'send_sms',
        'web_search',
        'generate_on_site',
      ]) {
        expect(
          ToolRegistry.isCloudFileTool(tool),
          isFalse,
          reason: '$tool is a cloud tool, not a file tool',
        );
      }
    });
  });

  group('ToolRegistry.decideCloudCall (build #115)', () {
    test('file tools run with no permission question', () {
      for (final permission in ToolPermission.values) {
        expect(
          ToolRegistry.decideCloudCall('write_project_file', permission),
          CloudToolDecision.run,
        );
      }
    });

    test('Allow runs a phone tool', () {
      expect(
        ToolRegistry.decideCloudCall('open_app', ToolPermission.allow),
        CloudToolDecision.run,
      );
      expect(
        ToolRegistry.decideCloudCall('send_sms', ToolPermission.allow),
        CloudToolDecision.run,
      );
      // Build #116: a cloud generation runs when allowed, same as any
      // other phone tool.
      expect(
        ToolRegistry.decideCloudCall(
          'generate_on_site',
          ToolPermission.allow,
        ),
        CloudToolDecision.run,
      );
    });

    test('Block refuses without running', () {
      expect(
        ToolRegistry.decideCloudCall('open_app', ToolPermission.block),
        CloudToolDecision.refuseBlocked,
      );
      expect(
        ToolRegistry.decideCloudCall('send_sms', ToolPermission.block),
        CloudToolDecision.refuseBlocked,
      );
      expect(
        ToolRegistry.decideCloudCall('delete_task', ToolPermission.block),
        CloudToolDecision.refuseBlocked,
      );
      expect(
        ToolRegistry.decideCloudCall(
          'generate_on_site',
          ToolPermission.block,
        ),
        CloudToolDecision.refuseBlocked,
      );
    });

    test('Ask means ask first', () {
      expect(
        ToolRegistry.decideCloudCall('open_app', ToolPermission.ask),
        CloudToolDecision.ask,
      );
      expect(
        ToolRegistry.decideCloudCall('web_search', ToolPermission.ask),
        CloudToolDecision.ask,
      );
      expect(
        ToolRegistry.decideCloudCall('generate_on_site', ToolPermission.ask),
        CloudToolDecision.ask,
      );
    });

    test('tools outside the cloud set are never executed', () {
      for (final permission in ToolPermission.values) {
        expect(
          ToolRegistry.decideCloudCall('analyze_image', permission),
          CloudToolDecision.notAllowed,
        );
        expect(
          ToolRegistry.decideCloudCall('does_not_exist', permission),
          CloudToolDecision.notAllowed,
        );
      }
    });
  });

  group('ToolRegistry.projectsFolderProblem (build #107)', () {
    test('no folder set asks for a pick', () {
      for (final root in [null, '', '   ']) {
        final message = ToolRegistry.projectsFolderProblem(
          root: root,
          folderExists: false,
          accessGranted: true,
        );
        expect(message, isNotNull);
        expect(message, contains('No Projects folder is picked yet'));
      }
    });

    test('folder set but access off blames the grant, never a re-pick',
        () {
      // Without All-files access a shared-storage folder still "exists"
      // but cannot be listed or written. Either way the model must send
      // Aaron to the grant, not back to the picker.
      for (final folderExists in [true, false]) {
        final message = ToolRegistry.projectsFolderProblem(
          root: '/storage/emulated/0/Projects',
          folderExists: folderExists,
          accessGranted: false,
        );
        expect(message, isNotNull);
        expect(message, contains('All files access is off'));
        expect(message, contains('already set'));
        expect(message, isNot(contains('no longer exists')));
        expect(message, isNot(contains('pick another')));
      }
    });

    test('folder genuinely gone asks for another pick', () {
      final message = ToolRegistry.projectsFolderProblem(
        root: '/storage/emulated/0/Projects',
        folderExists: false,
        accessGranted: true,
      );
      expect(message, isNotNull);
      expect(message, contains('no longer exists'));
    });

    test('folder set, present, and accessible is fine', () {
      expect(
        ToolRegistry.projectsFolderProblem(
          root: '/storage/emulated/0/Projects',
          folderExists: true,
          accessGranted: true,
        ),
        isNull,
      );
    });
  });

  group('silent tools (build #110)', () {
    test('the v1 gate is empty and the four tools default to allow', () {
      expect(ToolPermissionStore.v1GatedTools, isEmpty);
      for (final tool in [
        'send_sms',
        'create_calendar_event',
        'add_contact',
        'set_alarm',
      ]) {
        expect(ToolPermissionStore.isV1Gated(tool), isFalse);
        expect(
          ToolPermissionStore.defaultFor(tool),
          ToolPermission.allow,
          reason: '$tool must run without an ask prompt',
        );
        expect(registry.isImplemented(tool), isTrue);
      }
    });

    test('send_sms refuses bad input before touching the channel', () async {
      // No recipient / no message: validation fails first, so the
      // SmsManager channel is never called — safe in a unit test, where
      // the channel has no native side.
      for (final params in [
        <String, dynamic>{},
        {'recipient': 'LaKisha'},
        {'message': 'hello'},
        {'recipient': '', 'message': 'hello'},
        {'recipient': 'LaKisha', 'message': ''},
      ]) {
        final result = await registry.executeTool(
          toolName: 'send_sms',
          params: params,
        );
        expect(result.status, ToolStatus.failed);
        expect(result.isSuccess, isFalse);
      }
    });

    test('create_calendar_event refuses bad input before touching the channel',
        () async {
      // Every case here fails in validation — a start time that parses
      // would reach the permission check, and the channel has no native
      // side in a unit test.
      for (final params in [
        <String, dynamic>{},
        {'title': 'Dentist'},
        {'title': 'Dentist', 'start': 'not a time'},
        {'title': '', 'start': '2026-11-17T09:00:00'},
        {
          'title': 'Dentist',
          'start': '2026-11-17T09:00:00',
          'end': '2026-11-17T08:00:00',
        },
      ]) {
        final result = await registry.executeTool(
          toolName: 'create_calendar_event',
          params: params,
        );
        expect(result.status, ToolStatus.failed);
        expect(result.isSuccess, isFalse);
      }
    });

    test('add_contact refuses bad input before touching the channel',
        () async {
      for (final params in [
        <String, dynamic>{},
        {'name': ''},
      ]) {
        final result = await registry.executeTool(
          toolName: 'add_contact',
          params: params,
        );
        expect(result.status, ToolStatus.failed);
        expect(result.isSuccess, isFalse);
      }
    });

    test('set_alarm refuses bad input before touching the channel', () async {
      for (final params in [
        <String, dynamic>{},
        {'time': 'not a time'},
        {'time': '25:00'},
        {'time': '7:5'},
        {'time': ''},
      ]) {
        final result = await registry.executeTool(
          toolName: 'set_alarm',
          params: params,
        );
        expect(result.status, ToolStatus.failed);
        expect(result.isSuccess, isFalse);
      }
    });
  });

  group('send_sms contacts permission (build #117)', () {
    const appsChannel = MethodChannel('clawzilla/apps');
    const permissionsChannel =
        MethodChannel('flutter.baseflow.com/permissions/methods');

    // The permission_handler channel protocol, read from the package
    // source (permission_handler_platform_interface 4.4.1):
    // `checkPermissionStatus` takes a permission value and returns a
    // status code; `requestPermissions` takes a list of values and
    // returns a map of value to status code. Status codes are the
    // PermissionStatus enum order: denied 0, granted 1, permanentlyDenied
    // 4. Permission values come from the enum, not magic numbers.
    final checkStatuses = <int, int>{};
    final requestStatuses = <int, int>{};
    final requested = <int>[];
    final sentTo = <String>[];

    setUp(() {
      checkStatuses.clear();
      requestStatuses.clear();
      requested.clear();
      sentTo.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(permissionsChannel, (call) async {
        if (call.method == 'checkPermissionStatus') {
          return checkStatuses[call.arguments as int] ?? 0;
        }
        if (call.method == 'requestPermissions') {
          final values = (call.arguments as List).cast<int>();
          requested.addAll(values);
          return {
            for (final value in values) value: requestStatuses[value] ?? 1,
          };
        }
        return null;
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(appsChannel, (call) async {
        if (call.method == 'sendSms') {
          final args = call.arguments as Map;
          sentTo.add(args['recipient'] as String);
          return 'ok';
        }
        return null;
      });
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(permissionsChannel, null);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(appsChannel, null);
    });

    test('a name recipient requests contacts permission, then sends',
        () async {
      // The #117 failure: texting "Shannon" never asked for contacts
      // permission, so the native lookup failed with no_number before
      // anything was sent — even though she was in his contacts.
      final result = await registry.executeTool(
        toolName: 'send_sms',
        params: {
          'recipient': 'Shannon',
          'message': 'Good morning, testing my AI',
        },
      );
      expect(result.isSuccess, isTrue);
      expect(result.message, contains('Sent the SMS to Shannon.'));
      expect(
        requested,
        [Permission.contacts.value, Permission.sms.value],
        reason: 'contacts first (the lookup runs first natively), then SMS',
      );
      expect(sentTo, ['Shannon']);
    });

    test('a bare number never asks for contacts permission', () async {
      final result = await registry.executeTool(
        toolName: 'send_sms',
        params: {'recipient': '5551234567', 'message': 'hi'},
      );
      expect(result.isSuccess, isTrue);
      expect(requested, [Permission.sms.value]);
      expect(sentTo, ['5551234567']);
    });

    test('phone punctuation still counts as a number', () async {
      final result = await registry.executeTool(
        toolName: 'send_sms',
        params: {'recipient': '+1 (555) 123-4567', 'message': 'hi'},
      );
      expect(result.isSuccess, isTrue);
      expect(requested, [Permission.sms.value]);
      expect(sentTo, ['+1 (555) 123-4567']);
    });

    test('a denied contacts permission fails naming Contacts, unsent',
        () async {
      requestStatuses[Permission.contacts.value] = 0;
      final result = await registry.executeTool(
        toolName: 'send_sms',
        params: {'recipient': 'Shannon', 'message': 'hi'},
      );
      expect(result.status, ToolStatus.requiresPermission);
      expect(result.message, contains('Contacts'));
      expect(result.isSuccess, isFalse);
      expect(sentTo, isEmpty);
      expect(
        requested,
        [Permission.contacts.value],
        reason: 'the SMS permission is never consulted once contacts fails',
      );
    });

    test('a permanently denied contacts permission names Settings',
        () async {
      requestStatuses[Permission.contacts.value] = 4;
      final result = await registry.executeTool(
        toolName: 'send_sms',
        params: {'recipient': 'Shannon', 'message': 'hi'},
      );
      expect(result.status, ToolStatus.requiresPermission);
      expect(
        result.message,
        contains('Settings → Apps → Clawzilla → Permissions'),
      );
      expect(sentTo, isEmpty);
    });

    test('a denied SMS permission fails naming SMS', () async {
      requestStatuses[Permission.sms.value] = 0;
      final result = await registry.executeTool(
        toolName: 'send_sms',
        params: {'recipient': '5551234567', 'message': 'hi'},
      );
      expect(result.status, ToolStatus.requiresPermission);
      expect(result.message, contains('SMS'));
      expect(sentTo, isEmpty);
    });
  });

  group('generate_on_site (build #114)', () {
    test('the tool is registered, implemented, and offered to the model',
        () {
      final def = registry.tools['generate_on_site']!;
      expect(def.implemented, isTrue);
      expect(def.required, containsAll(['site', 'kind', 'prompt']));
      expect(
        registry.toolsForModel.map((t) => t.name),
        contains('generate_on_site'),
      );
    });

    test('defaults to Ask and is never silent', () {
      expect(
        ToolPermissionStore.defaultFor('generate_on_site'),
        ToolPermission.ask,
      );
      expect(ToolPermissionStore.isSilent('generate_on_site'), isFalse);
    });

    test('is a cloud tool, not a file tool (build #116)', () {
      // It runs on a cloud turn through the Ask gate — but it is not a
      // file tool, so it never runs with no Ask dialog.
      expect(ToolRegistry.isCloudTool('generate_on_site'), isTrue);
      expect(ToolRegistry.isCloudFileTool('generate_on_site'), isFalse);
    });

    test('a non-allowlisted site is refused before anything loads',
        () async {
      final result = await registry.executeTool(
        toolName: 'generate_on_site',
        params: {'site': 'youtube', 'kind': 'image', 'prompt': 'a cat'},
      );
      expect(result.status, ToolStatus.failed);
      expect(result.message, contains('refused'));
      expect(result.isSuccess, isFalse);
    });

    test('VideoExpress is refused as unimplemented, not attempted',
        () async {
      final result = await registry.executeTool(
        toolName: 'generate_on_site',
        params: {
          'site': 'videoexpress',
          'kind': 'video',
          'prompt': 'a clip',
        },
      );
      expect(result.status, ToolStatus.unsupported);
      expect(result.isSuccess, isFalse);
    });

    test('a non-image kind is refused', () async {
      final result = await registry.executeTool(
        toolName: 'generate_on_site',
        params: {'site': 'artistly', 'kind': 'video', 'prompt': 'a clip'},
      );
      expect(result.status, ToolStatus.failed);
      expect(result.isSuccess, isFalse);
    });

    test('missing or empty prompt is refused before touching the browser',
        () async {
      for (final params in [
        <String, dynamic>{'site': 'artistly', 'kind': 'image'},
        {'site': 'artistly', 'kind': 'image', 'prompt': ''},
        {'site': 'artistly', 'kind': 'image', 'prompt': '   '},
      ]) {
        final result = await registry.executeTool(
          toolName: 'generate_on_site',
          params: params,
        );
        expect(result.status, ToolStatus.failed);
        expect(result.isSuccess, isFalse);
      }
    });

    test('with no browser controller registered it fails honestly',
        () async {
      BrowserDriver.instance.resetForTest();
      final result = await registry.executeTool(
        toolName: 'generate_on_site',
        params: {'site': 'artistly', 'kind': 'image', 'prompt': 'a cat'},
      );
      expect(result.status, ToolStatus.failed);
      expect(result.message, contains('not ready'));
      expect(result.isSuccess, isFalse);
    });

    test('a Blocked tool is hidden from the model prompt', () async {
      final section = await registry.promptSection(
        blockedTools: {'generate_on_site'},
      );
      expect(section, isNot(contains('generate_on_site')));
      // And unblocked it is offered.
      final open = await registry.promptSection();
      expect(open, contains('generate_on_site'));
    });

    group('prompt fallback (build #124)', () {
      const imageRequest = 'generate a snow-globe city at dusk';

      test('a non-empty model prompt wins, unchanged', () {
        expect(
          ToolRegistry.resolveGeneratePrompt(
            modelPrompt: 'a cat',
            triggeringMessage: imageRequest,
            priorUserMessages: const [],
          ),
          'a cat',
        );
        // And the call-site wrapper leaves it alone too.
        final filled = ToolRegistry.resolveGenerateCallParams(
          tool: 'generate_on_site',
          params: {'site': 'artistly', 'kind': 'image', 'prompt': 'a cat'},
          triggeringMessage: imageRequest,
          priorUserMessages: const [],
        );
        expect(filled.promptWasFilled, isFalse);
        expect(filled.params['prompt'], 'a cat');
      });

      test('an empty prompt falls back to the triggering message', () {
        for (final modelPrompt in [null, '', '   ']) {
          expect(
            ToolRegistry.resolveGeneratePrompt(
              modelPrompt: modelPrompt,
              triggeringMessage: imageRequest,
              priorUserMessages: const [],
            ),
            imageRequest,
          );
        }
      });

      test('"yes" walks back to the earlier request, newest first', () {
        expect(
          ToolRegistry.resolveGeneratePrompt(
            modelPrompt: '',
            triggeringMessage: 'yes',
            priorUserMessages: const ['hello', imageRequest],
          ),
          imageRequest,
        );
        // Newest match wins, not the first one ever.
        expect(
          ToolRegistry.resolveGeneratePrompt(
            modelPrompt: null,
            triggeringMessage: 'yes',
            priorUserMessages: const [
              'generate a cat',
              'draw a dog',
            ],
          ),
          'draw a dog',
        );
      });

      test('no image-like message anywhere returns null', () {
        expect(
          ToolRegistry.resolveGeneratePrompt(
            modelPrompt: '',
            triggeringMessage: 'yes',
            priorUserMessages: const ['ok', 'hello'],
          ),
          isNull,
        );
        // And the wrapper then runs the original params, so the guard
        // still refuses the call instead of inventing a prompt.
        final filled = ToolRegistry.resolveGenerateCallParams(
          tool: 'generate_on_site',
          params: {'site': 'artistly', 'kind': 'image', 'prompt': ''},
          triggeringMessage: 'yes',
          priorUserMessages: const ['ok'],
        );
        expect(filled.promptWasFilled, isFalse);
        expect(filled.params['prompt'], '');
      });

      test('the fallback is verbatim, trimmed only', () {
        expect(
          ToolRegistry.resolveGeneratePrompt(
            modelPrompt: null,
            triggeringMessage:
                '  Generate an image of a snow-globe city  ',
            priorUserMessages: const [],
          ),
          // The "Generate an image of" prefix is kept: trimming
          // instruction words is cosmetic and risks mangling the
          // description. Only surrounding whitespace goes.
          'Generate an image of a snow-globe city',
        );
      });

      test('cue matching is case-insensitive', () {
        expect(
          ToolRegistry.resolveGeneratePrompt(
            modelPrompt: '',
            triggeringMessage: 'GENERATE a sunset over the lake',
            priorUserMessages: const [],
          ),
          'GENERATE a sunset over the lake',
        );
        expect(
          ToolRegistry.resolveGeneratePrompt(
            modelPrompt: '',
            triggeringMessage: 'yes',
            priorUserMessages: const ['Please DRAW a red barn'],
          ),
          'Please DRAW a red barn',
        );
      });

      test('a non-generate tool is untouched', () {
        // The fallback only ever runs for generate_on_site — another
        // tool's params pass through byte-identical, even when they
        // look like they could use a prompt.
        final params = {
          'to': 'Shannon',
          'body': 'generate a picture for me',
        };
        final filled = ToolRegistry.resolveGenerateCallParams(
          tool: 'send_sms',
          params: params,
          triggeringMessage: imageRequest,
          priorUserMessages: const [],
        );
        expect(filled.promptWasFilled, isFalse);
        expect(identical(filled.params, params), isTrue);
      });

      test('the wrapper fills the prompt and keeps the other params',
          () {
        final filled = ToolRegistry.resolveGenerateCallParams(
          tool: 'generate_on_site',
          params: {'site': 'artistly', 'kind': 'image', 'prompt': ''},
          triggeringMessage: 'yes',
          priorUserMessages: const [imageRequest],
        );
        expect(filled.promptWasFilled, isTrue);
        expect(filled.params['prompt'], imageRequest);
        expect(filled.params['site'], 'artistly');
        expect(filled.params['kind'], 'image');
      });

      test('the description tells the model the prompt is required', () {
        final description =
            registry.tools['generate_on_site']!.description;
        expect(
          description,
          contains('The "prompt" argument is required'),
        );
        expect(
          description,
          contains('their message IS the prompt'),
        );
      });
    });
  });

  group('browser agent tools (build #135, Piece B)', () {
    const browserTools = [
      'browser_navigate',
      'browser_snapshot',
      'browser_click',
      'browser_fill',
      'browser_scroll',
      'browser_read_text',
    ];

    test('all six are defined with the right params', () {
      for (final name in browserTools) {
        final def = registry.tools[name]!;
        expect(def.implemented, isTrue);
        expect(
          registry.toolsForModel.map((t) => t.name),
          contains(name),
        );
      }
      expect(registry.tools['browser_navigate']!.required, ['url']);
      expect(registry.tools['browser_snapshot']!.required, isEmpty);
      expect(registry.tools['browser_click']!.required, ['ref']);
      expect(
        registry.tools['browser_fill']!.required,
        containsAll(['ref', 'text']),
      );
      expect(registry.tools['browser_scroll']!.required, ['direction']);
      expect(registry.tools['browser_read_text']!.required, isEmpty);
    });

    test('all six default to Ask and are never silent', () {
      for (final name in browserTools) {
        expect(
          ToolPermissionStore.defaultFor(name),
          ToolPermission.ask,
        );
        expect(ToolPermissionStore.isSilent(name), isFalse);
      }
    });

    test('all six are cloud tools, not file tools', () {
      for (final name in browserTools) {
        expect(ToolRegistry.isCloudTool(name), isTrue);
        expect(ToolRegistry.isCloudFileTool(name), isFalse);
      }
    });

    test('all six are offered to the cloud model', () async {
      final section = await registry.cloudToolsSection();
      for (final name in browserTools) {
        expect(section, contains(name));
      }
    });

    test('a Blocked browser tool is hidden from the model prompt',
        () async {
      final section = await registry.promptSection(
        blockedTools: {'browser_navigate'},
      );
      expect(section, isNot(contains('browser_navigate')));
      final open = await registry.promptSection();
      expect(open, contains('browser_navigate'));
    });

    group('parameter validation (no browser needed)', () {
      test('navigate requires a non-empty url', () async {
        for (final params in [
          <String, dynamic>{},
          {'url': ''},
          {'url': '   '},
        ]) {
          final result = await registry.executeTool(
            toolName: 'browser_navigate',
            params: params,
          );
          expect(result.status, ToolStatus.failed);
          expect(result.message, contains('requires a "url"'));
          expect(result.isSuccess, isFalse);
        }
      });

      test('click requires a numeric ref', () async {
        for (final params in [
          <String, dynamic>{},
          {'ref': 'abc'},
          {'ref': null},
        ]) {
          final result = await registry.executeTool(
            toolName: 'browser_click',
            params: params,
          );
          expect(result.status, ToolStatus.failed);
          expect(result.message, contains('requires a "ref"'));
          expect(result.isSuccess, isFalse);
        }
      });

      test('fill requires a ref and non-empty text', () async {
        for (final params in [
          <String, dynamic>{'text': 'hello'},
          {'ref': 2},
          {'ref': 2, 'text': ''},
          {'ref': 2, 'text': '   '},
        ]) {
          final result = await registry.executeTool(
            toolName: 'browser_fill',
            params: params,
          );
          expect(result.status, ToolStatus.failed);
          expect(result.isSuccess, isFalse);
        }
      });

      test('scroll requires a valid direction', () async {
        for (final params in [
          <String, dynamic>{},
          {'direction': 'sideways'},
          {'direction': 'down', 'amount': 0},
          {'direction': 'down', 'amount': -100},
        ]) {
          final result = await registry.executeTool(
            toolName: 'browser_scroll',
            params: params,
          );
          expect(result.status, ToolStatus.failed);
          expect(result.isSuccess, isFalse);
        }
      });

      test('read_text requires a positive max_chars', () async {
        for (final maxChars in [0, -50]) {
          final result = await registry.executeTool(
            toolName: 'browser_read_text',
            params: {'max_chars': maxChars},
          );
          expect(result.status, ToolStatus.failed);
          expect(result.message, contains('more than 0'));
          expect(result.isSuccess, isFalse);
        }
      });

      test('with no browser controller the tools fail honestly',
          () async {
        BrowserDriver.instance.resetForTest();
        for (final call in [
          (
            tool: 'browser_navigate',
            params: <String, dynamic>{'url': 'https://app.artistly.ai/'},
          ),
          (tool: 'browser_snapshot', params: <String, dynamic>{}),
          (tool: 'browser_click', params: <String, dynamic>{'ref': 4}),
          (
            tool: 'browser_fill',
            params: <String, dynamic>{'ref': 2, 'text': 'hello'},
          ),
          (
            tool: 'browser_scroll',
            params: <String, dynamic>{'direction': 'down'},
          ),
          (tool: 'browser_read_text', params: <String, dynamic>{}),
        ]) {
          final result = await registry.executeTool(
            toolName: call.tool,
            params: call.params,
          );
          expect(result.status, ToolStatus.failed);
          expect(result.message, contains('not ready'));
          expect(result.isSuccess, isFalse);
        }
      });
    });

    group('wiring (scripted browser)', () {
      late ScriptedPieceBWebViewPlatform platform;
      late ScriptedPieceBPage page;

      setUp(() {
        BrowserDriver.instance.resetForTest();
        platform = ScriptedPieceBWebViewPlatform();
        WebViewPlatform.instance = platform;
        page = ScriptedPieceBPage();
        final controller = WebViewController();
        platform.lastController.jsHandler = page.answer;
        BrowserDriver.instance.registerController(controller);
      });

      tearDown(() {
        BrowserDriver.instance.resetForTest();
      });

      test('navigate refuses an off-allowlist host before loading',
          () async {
        final result = await registry.executeTool(
          toolName: 'browser_navigate',
          params: {'url': 'https://youtube.com/'},
        );
        expect(result.status, ToolStatus.failed);
        expect(result.message, contains('youtube.com'));
        expect(platform.lastController.loadedUrls, isEmpty);
      });

      test('navigate opens an allowed site and returns its snapshot',
          () async {
        final result = await registry.executeTool(
          toolName: 'browser_navigate',
          params: {'url': 'https://app.artistly.ai/'},
        );
        expect(result.status, ToolStatus.success);
        expect(result.message, contains('Fake Store'));
        expect(result.message, contains('[4] button "Sign in"'));
        expect(
          platform.lastController.loadedUrls,
          [Uri.parse('https://app.artistly.ai/')],
        );
      });

      test('snapshot returns the numbered page', () async {
        final result = await registry.executeTool(
          toolName: 'browser_snapshot',
          params: {},
        );
        expect(result.status, ToolStatus.success);
        expect(result.message, contains('[2] input "Email address"'));
        expect(result.message, contains('[6] link "About us"'));
      });

      test('click clicks a button ref from the snapshot', () async {
        await registry.executeTool(
          toolName: 'browser_snapshot',
          params: {},
        );
        final result = await registry.executeTool(
          toolName: 'browser_click',
          params: {'ref': 4},
        );
        expect(result.status, ToolStatus.success);
        expect(result.message, contains('Sign in'));
        expect(page.clickedRef, 4);
      });

      test('click reports a mutating button in its data', () async {
        await registry.executeTool(
          toolName: 'browser_snapshot',
          params: {},
        );
        final result = await registry.executeTool(
          toolName: 'browser_click',
          params: {'ref': 5},
        );
        expect(result.status, ToolStatus.success);
        expect(result.data?['mutating'], isTrue);
      });

      test('click on a ref that is not in the snapshot fails honestly',
          () async {
        await registry.executeTool(
          toolName: 'browser_snapshot',
          params: {},
        );
        final result = await registry.executeTool(
          toolName: 'browser_click',
          params: {'ref': 99},
        );
        expect(result.status, ToolStatus.failed);
        expect(result.message, contains('No element [99]'));
        expect(page.clickedRef, isNull);
      });

      test('click on a heading is refused, not clicked', () async {
        await registry.executeTool(
          toolName: 'browser_snapshot',
          params: {},
        );
        final result = await registry.executeTool(
          toolName: 'browser_click',
          params: {'ref': 1},
        );
        expect(result.status, ToolStatus.failed);
        expect(page.clickedRef, isNull);
      });

      test('fill fills an input and verifies the value stuck', () async {
        await registry.executeTool(
          toolName: 'browser_snapshot',
          params: {},
        );
        final result = await registry.executeTool(
          toolName: 'browser_fill',
          params: {'ref': 2, 'text': 'aaron@example.com'},
        );
        expect(result.status, ToolStatus.success);
        expect(result.data?['value'], 'aaron@example.com');
        expect(page.filledRef, 2);
      });

      test('fill on a password field is refused', () async {
        await registry.executeTool(
          toolName: 'browser_snapshot',
          params: {},
        );
        final result = await registry.executeTool(
          toolName: 'browser_fill',
          params: {'ref': 3, 'text': 'hunter2'},
        );
        expect(result.status, ToolStatus.failed);
        expect(result.message, contains('password'));
        expect(page.filledRef, isNull);
      });

      test('fill on a missing ref fails honestly', () async {
        await registry.executeTool(
          toolName: 'browser_snapshot',
          params: {},
        );
        final result = await registry.executeTool(
          toolName: 'browser_fill',
          params: {'ref': 99, 'text': 'hello'},
        );
        expect(result.status, ToolStatus.failed);
        expect(result.message, contains('No element [99]'));
      });

      test('scroll moves down and reports the position', () async {
        final result = await registry.executeTool(
          toolName: 'browser_scroll',
          params: {'direction': 'down'},
        );
        expect(result.status, ToolStatus.success);
        expect(result.message, contains('Scrolled down'));
        expect(result.data?['scrollY'], 800);
        expect(result.data?['maxScrollY'], 1600);
      });

      test('read_text returns the page text', () async {
        final result = await registry.executeTool(
          toolName: 'browser_read_text',
          params: {},
        );
        expect(result.status, ToolStatus.success);
        expect(result.message, contains('Fake Store'));
        expect(result.message, isNot(contains('cut off')));
      });

      test('read_text honours max_chars', () async {
        final result = await registry.executeTool(
          toolName: 'browser_read_text',
          params: {'max_chars': 20},
        );
        expect(result.status, ToolStatus.success);
        expect(result.message, contains('Text cut off after 20 characters'));
        // The cut text itself is the first 20 chars of the page text
        // (which spans lines, so it is checked as a prefix, not a line).
        expect(
          result.message,
          startsWith(page.pageText.substring(0, 20)),
        );
      });
    });
  });
}

/// A minimal scripted WebView platform for the Piece B wiring tests.
///
/// The driver tests (browser_driver_test.dart) already pin the
/// primitives themselves against a full page model. This fake only
/// proves the wiring — registry → driver → page → result — so it
/// answers each driver script with canned JSON routed on the `kind:`
/// markers, and records loads so the allowlist test can prove nothing
/// was opened.
class ScriptedPieceBWebViewController extends PlatformWebViewController {
  ScriptedPieceBWebViewController(
    PlatformWebViewControllerCreationParams params,
    this.loadedUrls,
  ) : super.implementation(params);

  final List<Uri> loadedUrls;
  final List<String> scripts = [];

  /// Answers `runJavaScriptReturningResult`. Set by each test.
  Object? Function(String script)? jsHandler;

  /// What `currentUrl()` reports.
  String currentUrlValue = 'https://app.artistly.ai/';

  @override
  Future<void> loadRequest(LoadRequestParams params) async {
    loadedUrls.add(params.uri);
    // Simulate the screen's onPageFinished callback.
    unawaited(
      Future.microtask(
        () => BrowserDriver.instance.notifyPageFinished(
          params.uri.toString(),
        ),
      ),
    );
  }

  @override
  Future<void> setJavaScriptMode(JavaScriptMode mode) async {}

  @override
  Future<void> setPlatformNavigationDelegate(
    PlatformNavigationDelegate delegate,
  ) async {}

  @override
  Future<void> addJavaScriptChannel(
    JavaScriptChannelParams params,
  ) async {}

  @override
  Future<String?> getTitle() async => 'Fake page';

  @override
  Future<bool> canGoBack() async => false;

  @override
  Future<bool> canGoForward() async => false;

  @override
  Future<void> reload() async {}

  @override
  Future<String?> currentUrl() async => currentUrlValue;

  @override
  Future<void> runJavaScript(String javaScript) async {
    scripts.add(javaScript);
  }

  @override
  Future<Object> runJavaScriptReturningResult(String javaScript) async {
    scripts.add(javaScript);
    final handler = jsHandler;
    if (handler == null) {
      throw StateError('No jsHandler set for script: $javaScript');
    }
    final result = handler(javaScript);
    return result ?? '';
  }
}

class ScriptedPieceBNavigationDelegate extends PlatformNavigationDelegate {
  ScriptedPieceBNavigationDelegate(
    PlatformNavigationDelegateCreationParams params,
  ) : super.implementation(params);

  @override
  Future<void> setOnNavigationRequest(
    NavigationRequestCallback callback,
  ) async {}

  @override
  Future<void> setOnPageFinished(PageEventCallback callback) async {}

  @override
  Future<void> setOnProgress(ProgressCallback callback) async {}

  @override
  Future<void> setOnWebResourceError(
    WebResourceErrorCallback callback,
  ) async {}
}

class ScriptedPieceBWebViewWidget extends PlatformWebViewWidget {
  ScriptedPieceBWebViewWidget(
    PlatformWebViewWidgetCreationParams params,
  ) : super.implementation(params);

  @override
  Widget build(BuildContext context) => const SizedBox();
}

class ScriptedPieceBWebViewPlatform extends WebViewPlatform {
  late ScriptedPieceBWebViewController lastController;

  @override
  PlatformWebViewController createPlatformWebViewController(
    PlatformWebViewControllerCreationParams params,
  ) {
    lastController = ScriptedPieceBWebViewController(params, []);
    return lastController;
  }

  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(
    PlatformNavigationDelegateCreationParams params,
  ) {
    return ScriptedPieceBNavigationDelegate(params);
  }

  @override
  PlatformWebViewWidget createPlatformWebViewWidget(
    PlatformWebViewWidgetCreationParams params,
  ) {
    return ScriptedPieceBWebViewWidget(params);
  }
}

/// The canned page the Piece B wiring tests drive: six elements, the
/// same kinds the driver tests use, so refs mean the same thing here
/// as there. [answer] routes on the `kind:` markers in the driver
/// scripts; anything else throws, so a wiring mistake that sends a
/// script this page never saw fails loudly instead of silently.
class ScriptedPieceBPage {
  String pageText =
      'Fake Store\nThe best fake goods.\nFree shipping over \$25.';

  int? clickedRef;
  int? filledRef;

  static const _elements = [
    (kind: 'heading', label: 'Fake Store'),
    (kind: 'input', label: 'Email address'),
    (kind: 'password', label: 'Password'),
    (kind: 'button', label: 'Sign in'),
    (kind: 'button', label: 'Buy now — \$9.99'),
    (kind: 'link', label: 'About us'),
  ];

  String answer(String script) {
    if (script.contains("kind: 'snapshot'")) {
      return jsonEncode({
        'kind': 'snapshot',
        'title': 'Fake Store',
        'url': 'https://app.artistly.ai/shop',
        'elements': [
          for (var i = 0; i < _elements.length; i++)
            {
              'ref': i + 1,
              'kind': _elements[i].kind,
              'label': _elements[i].label,
            },
        ],
        'dropped': 0,
      });
    }
    if (script.contains("kind: 'click'")) {
      final match = RegExp(r'\}\)\((\d+)\)\s*$').firstMatch(script.trim());
      final ref = int.parse(match!.group(1)!);
      if (ref < 1 || ref > _elements.length) {
        return jsonEncode({
          'kind': 'click',
          'clicked': false,
          'reason': 'not found',
        });
      }
      final kind = _elements[ref - 1].kind;
      if (kind != 'button' && kind != 'link') {
        return jsonEncode({
          'kind': 'click',
          'clicked': false,
          'reason': 'not clickable',
        });
      }
      clickedRef = ref;
      return jsonEncode({
        'kind': 'click',
        'clicked': true,
        'text': _elements[ref - 1].label,
      });
    }
    if (script.contains("kind: 'fill'")) {
      final match = RegExp(
        r'\}\)\(\s*(\d+)\s*,\s*("(?:[^"\\]|\\.)*")\s*\)\s*$',
      ).firstMatch(script.trim());
      final ref = int.parse(match!.group(1)!);
      final text = jsonDecode(match.group(2)!) as String;
      if (ref < 1 || ref > _elements.length) {
        return jsonEncode({'kind': 'fill', 'found': false});
      }
      final kind = _elements[ref - 1].kind;
      if (kind == 'password') {
        return jsonEncode({
          'kind': 'fill',
          'found': true,
          'refused': 'password',
        });
      }
      if (kind != 'input' && kind != 'select') {
        return jsonEncode({
          'kind': 'fill',
          'found': true,
          'refused': 'not a field',
        });
      }
      filledRef = ref;
      return jsonEncode({
        'kind': 'fill',
        'found': true,
        'value': text,
      });
    }
    if (script.contains("kind: 'scroll'")) {
      return jsonEncode({
        'kind': 'scroll',
        'scrolled': true,
        'scrollY': 800,
        'maxScrollY': 1600,
      });
    }
    if (script.contains("kind: 'read-text'")) {
      final match = RegExp(r'\}\)\((\d+)\)\s*$').firstMatch(script.trim());
      final maxChars = int.parse(match!.group(1)!);
      final truncated = pageText.length > maxChars;
      final text = truncated ? pageText.substring(0, maxChars) : pageText;
      return jsonEncode({
        'kind': 'read-text',
        'text': text,
        'truncated': truncated,
      });
    }
    throw StateError('ScriptedPieceBPage: unhandled script: $script');
  }
}
