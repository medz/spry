import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:coal/args.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../bin/src/serve.dart';
import 'support/client_fixture.dart';

void main() {
  group('runServe', () {
    test('MCP reports pending, failed and recovered build generations', () async {
      final root = await _copyFixture('no_hooks');
      addTearDown(() => root.delete(recursive: true));
      await writeLocalSpryOverride(p.join(root.path, '.spry', 'client'));
      final port = await _freePort();
      await _writeMcpConfig(
        root,
        port: port,
        target: 'cloudflare',
        outputs: true,
      );
      await _writeFakeBun(p.join(root.path, '.spry', 'tools', 'bun', 'bin'));
      final process = _FakeProcess.pending();
      final events = StreamController<String>();
      final out = StringBuffer();
      final err = StringBuffer();
      Completer<ProcessResult>? compilation;
      var compiling = false;
      var starts = 0;
      final serving = runServe(
        root.path,
        Args.parse(const []),
        out,
        err,
        watchEvents: events.stream,
        processRunner:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              runInShell = false,
              stdoutEncoding,
              stderrEncoding,
            }) async {
              if (arguments.contains('compile') && compilation != null) {
                compiling = true;
                return compilation.future;
              }
              return ProcessResult(0, 0, '', '');
            },
        processStarter:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
              mode = ProcessStartMode.normal,
            }) async {
              starts++;
              return process;
            },
      );
      addTearDown(() async {
        if (compilation case final pending?) {
          if (!pending.isCompleted) {
            pending.complete(ProcessResult(0, 0, '', ''));
          }
        }
        process.complete(0);
        await serving;
        await events.close();
      });
      await _waitUntil(() => out.toString().contains('MCP:'));
      final pubspec = File(
        p.join(root.path, '.spry', 'client', 'pubspec.yaml'),
      );
      expect(await pubspec.readAsString(), contains('spry:'));
      final initial =
          (await _callMcp(port, 'spry.get_project_info'))['build'] as Map;
      final first = initial['last_successful_generation'] as Map;
      expect(first['generation'], 1);
      expect(first['generated_openapi_file_count'], 1);
      expect(first['generated_client_file_count'], greaterThan(0));
      expect(
        (first['artifacts'] as List)
            .where((artifact) => artifact['type'] == 'compiledRuntime')
            .toList(),
        [
          {
            'type': 'compiledRuntime',
            'path': p.join('.spry', 'cloudflare', 'main.js'),
          },
        ],
      );
      expect(
        first['generated_file_count'],
        (first['artifacts'] as List).length,
      );
      for (final artifact in first['artifacts'] as List) {
        expect(p.isAbsolute(artifact['path'] as String), isFalse);
        expect((artifact as Map).keys, unorderedEquals(['type', 'path']));
      }

      out.clear();
      compilation = Completer<ProcessResult>();
      events.add('routes/index.dart');
      await _waitUntil(() => compiling);
      final building =
          (await _callMcp(port, 'spry.get_project_info'))['build'] as Map;
      expect(building['latest_attempt'], {
        'generation': 2,
        'status': 'building',
      });
      expect(building['last_successful_generation'], first);
      expect(building['disk_state'], 'unknown');
      compilation.complete(
        ProcessResult(0, 1, '', 'private build error marker'),
      );
      await _waitUntil(
        () => err.toString().contains('private build error marker'),
      );
      final failed =
          (await _callMcp(port, 'spry.get_openapi_status'))['build'] as Map;
      expect(failed['latest_attempt'], {'generation': 2, 'status': 'failed'});
      expect(failed['last_successful_generation'], first);
      expect(failed['disk_state'], 'unknown');
      expect(jsonEncode(failed), isNot(contains('private build error marker')));

      out.clear();
      compilation = null;
      await _writeMcpConfig(root, port: port, target: 'cloudflare');
      events.add('spry.config.dart');
      await _waitUntil(() => out.toString().contains('rebuilt in'));
      final recovered = await _callMcp(port, 'spry.get_client_status');
      expect(recovered['enabled'], isFalse);
      final recoveredBuild = recovered['build'] as Map;
      expect(recoveredBuild['latest_attempt'], {
        'generation': 3,
        'status': 'succeeded',
      });
      final third = recoveredBuild['last_successful_generation'] as Map;
      expect(third['generation'], 3);
      expect(third['generated_openapi_file_count'], 0);
      expect(third['generated_client_file_count'], 0);

      out.clear();
      await File(
        p.join(root.path, 'spry.config.dart'),
      ).writeAsString('invalid config');
      events.add('spry.config.dart');
      await _waitUntil(() => err.toString().contains('config error'));
      final invalidConfig =
          (await _callMcp(port, 'spry.get_project_info'))['build'] as Map;
      expect(invalidConfig['latest_attempt'], {
        'generation': 4,
        'status': 'failed',
      });
      expect(invalidConfig['last_successful_generation'], third);
      await _writeMcpConfig(root, port: port, target: 'cloudflare');

      // Queued edits remain separate attempts; the final snapshot is the newest.
      out.clear();
      events.add('routes/index.dart');
      events.add('routes/index.dart');
      await _waitUntil(
        () => 'rebuilt in'.allMatches(out.toString()).length == 2,
      );
      final latest =
          (await _callMcp(port, 'spry.get_project_info'))['build'] as Map;
      expect(latest['latest_attempt'], {
        'generation': 6,
        'status': 'succeeded',
      });
      expect((latest['last_successful_generation'] as Map)['generation'], 6);
      expect(starts, 1);
      process.complete(0);
      expect(await serving, 0);
    });

    test('MCP startup failure closes the spawned runner', () async {
      final root = await _copyFixture('no_hooks');
      addTearDown(() => root.delete(recursive: true));
      final occupied = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => occupied.close(force: true));
      await _writeMcpConfig(root, port: occupied.port);
      final process = _FakeProcess.pending();
      addTearDown(() => process.complete(0));
      final err = StringBuffer();
      final code = await runServe(
        root.path,
        Args.parse(const []),
        StringBuffer(),
        err,
        watchEvents: const Stream.empty(),
        processStarter:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
              mode = ProcessStartMode.normal,
            }) async => process,
      );
      expect(code, 1, reason: err.toString());
      expect(process.killed, isTrue, reason: err.toString());
    });

    test(
      'restart survives MCP bind failure and recovers on the next edit',
      () async {
        final root = await _copyFixture('no_hooks');
        addTearDown(() => root.delete(recursive: true));
        final port = await _freePort();
        await _writeMcpConfig(root, port: port, reload: 'restart');
        final occupied = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => occupied.close(force: true));
        final processes = <_FakeProcess>[];
        final events = StreamController<String>();
        final out = StringBuffer();
        final err = StringBuffer();
        final serving = runServe(
          root.path,
          Args.parse(const []),
          out,
          err,
          watchEvents: events.stream,
          processStarter:
              (
                executable,
                arguments, {
                workingDirectory,
                environment,
                includeParentEnvironment = true,
                runInShell = false,
                mode = ProcessStartMode.normal,
              }) async {
                final process = _FakeProcess.pending();
                processes.add(process);
                return process;
              },
        );
        addTearDown(() async {
          for (final process in processes) {
            process.complete(0);
          }
          await serving;
          await events.close();
        });
        await _waitUntil(() => out.toString().contains('MCP:'));
        await _writeMcpConfig(root, port: occupied.port, reload: 'restart');
        events.add('spry.config.dart');
        await _waitUntil(() => processes.length == 2 && err.isNotEmpty);
        expect(processes.first.killed, isTrue);
        expect(processes[1].killed, isFalse, reason: err.toString());
        expect(err.toString(), contains('MCP start failed'));
        expect(events.hasListener, isTrue);
        await expectLater(
          _callMcp(port, 'spry.get_config'),
          throwsA(isA<SocketException>()),
        );
        await _writeMcpConfig(root, port: port, reload: 'restart');
        out.clear();
        events.add('spry.config.dart');
        await _waitUntil(
          () => processes.length == 3 && out.toString().contains('MCP:'),
        );
        expect(
          (await _callMcp(port, 'spry.get_project_info'))['route_count'],
          1,
        );
        expect(processes[1].killed, isTrue);
        expect(processes[2].killed, isFalse);
        processes.last.complete(0);
        expect(await serving, 0);
      },
    );

    test(
      'MCP advertises its bound ephemeral port and validates its Origin',
      () async {
        final root = await _copyFixture('no_hooks');
        addTearDown(() => root.delete(recursive: true));
        await _writeMcpConfig(root, port: 0);
        final process = _FakeProcess.pending();
        final events = StreamController<String>();
        final out = StringBuffer();
        final err = StringBuffer();
        final serving = runServe(
          root.path,
          Args.parse(const []),
          out,
          err,
          watchEvents: events.stream,
          processStarter:
              (
                executable,
                arguments, {
                workingDirectory,
                environment,
                includeParentEnvironment = true,
                runInShell = false,
                mode = ProcessStartMode.normal,
              }) async => process,
        );
        addTearDown(() async {
          process.complete(0);
          await serving;
          await events.close();
        });
        await _waitUntil(() => out.toString().contains('MCP:'));
        final match = RegExp(
          r'MCP:.*http://127\.0\.0\.1:(\d+)/',
        ).firstMatch(out.toString())!;
        final port = int.parse(match.group(1)!);
        expect(port, greaterThan(0), reason: out.toString());
        final allowed = await _mcpHttp(port, {
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'ping',
        }, origin: 'http://localhost:$port');
        final rejected = await _mcpHttp(port, {
          'jsonrpc': '2.0',
          'id': 2,
          'method': 'ping',
        }, origin: 'http://localhost:0');
        expect(allowed.status, 200);
        expect(rejected.status, 403);
        final mcp = (await _callMcp(port, 'spry.get_config'))['mcp'] as Map;
        expect(mcp['port'], 0);
        expect(mcp['effective_port'], port);
        process.complete(0);
        expect(await serving, 0);
      },
    );

    test(
      'MCP uses loopback for a remote app host and closes on runner exit',
      () async {
        final root = await _copyFixture('no_hooks');
        addTearDown(() => root.delete(recursive: true));
        final port = await _freePort();
        await _writeMcpConfig(root, port: port, host: '192.0.2.1');
        final process = _FakeProcess.pending();
        final out = StringBuffer();
        final err = StringBuffer();
        final events = StreamController<String>();
        addTearDown(events.close);
        addTearDown(() => process.complete(0));
        final serving = runServe(
          root.path,
          Args.parse(const []),
          out,
          err,
          watchEvents: events.stream,
          processStarter:
              (
                executable,
                arguments, {
                workingDirectory,
                environment,
                includeParentEnvironment = true,
                runInShell = false,
                mode = ProcessStartMode.normal,
              }) async => process,
        );
        await _waitUntil(() => out.toString().contains('MCP:')).catchError((
          Object error,
        ) {
          throw StateError('$error\n$out\n$err');
        });
        expect(
          (await _callMcp(port, 'spry.get_config', id: null))['port'],
          3000,
        );
        final init = await _mcpHttp(port, {
          'jsonrpc': '2.0',
          'id': 10,
          'method': 'initialize',
          'params': {
            'protocolVersion': '2025-06-18',
            'capabilities': {},
            'clientInfo': {'name': 'spry-test', 'version': '1'},
          },
        }, protocolVersion: null);
        final notification = await _mcpHttp(port, {
          'jsonrpc': '2.0',
          'method': 'notifications/initialized',
        });
        final get = await _mcpHttp(port, null, method: 'GET');
        final denied = await _mcpHttp(port, {
          'jsonrpc': '2.0',
          'id': 11,
          'method': 'ping',
        }, origin: 'https://attacker.invalid');
        final unsupported = await _mcpHttp(port, {
          'jsonrpc': '2.0',
          'id': 12,
          'method': 'ping',
        }, protocolVersion: '1900-01-01');
        final invalid = await _mcpHttp(port, []);
        final allowed = await _mcpHttp(port, {
          'jsonrpc': '2.0',
          'id': 13,
          'method': 'ping',
        }, origin: 'http://localhost:$port');
        expect(
          {
            'protocol': init.body?['result']['protocolVersion'],
            'notification_status': notification.status,
            'notification_body': notification.body,
            'get_status': get.status,
            'get_allow': get.allow,
            'denied_status': denied.status,
            'unsupported_status': unsupported.status,
            'invalid_status': invalid.status,
            'allowed_status': allowed.status,
          },
          {
            'protocol': '2025-06-18',
            'notification_status': 202,
            'notification_body': null,
            'get_status': 405,
            'get_allow': 'POST',
            'denied_status': 403,
            'unsupported_status': 400,
            'invalid_status': 400,
            'allowed_status': 200,
          },
        );
        process.complete(0);
        expect(await serving, 0);
        await expectLater(
          _callMcp(port, 'spry.get_config'),
          throwsA(isA<SocketException>()),
        );
        expect(events.hasListener, isFalse);
      },
    );

    test(
      'hotswap refreshes MCP routes and config without restarting runner',
      () async {
        final root = await _copyFixture('no_hooks');
        addTearDown(() => root.delete(recursive: true));
        final port = await _freePort();
        await _writeMcpConfig(root, port: port, target: 'cloudflare');
        await _writeFakeBun(p.join(root.path, '.spry', 'tools', 'bun', 'bin'));
        final events = StreamController<String>();
        addTearDown(events.close);
        final process = _FakeProcess.pending();
        addTearDown(() => process.complete(0));
        final out = StringBuffer();
        final err = StringBuffer();
        var starts = 0;
        final serving = runServe(
          root.path,
          Args.parse(const []),
          out,
          err,
          watchEvents: events.stream,
          processRunner:
              (
                executable,
                arguments, {
                workingDirectory,
                environment,
                runInShell = false,
                stdoutEncoding,
                stderrEncoding,
              }) async => ProcessResult(0, 0, '', ''),
          processStarter:
              (
                executable,
                arguments, {
                workingDirectory,
                environment,
                includeParentEnvironment = true,
                runInShell = false,
                mode = ProcessStartMode.normal,
              }) async {
                starts++;
                return process;
              },
        );
        await _waitUntil(() => out.toString().contains('MCP:')).catchError((
          Object error,
        ) {
          throw StateError('$error\n$out\n$err');
        });
        final before = await _callMcp(port, 'spry.get_project_info');
        final initialBuild = before['build'] as Map;
        expect(initialBuild['source'], 'serve');
        expect(initialBuild['latest_attempt'], {
          'generation': 1,
          'status': 'succeeded',
        });
        final initialGeneration =
            initialBuild['last_successful_generation'] as Map;
        expect(initialGeneration['generation'], 1);
        expect(initialGeneration['target'], 'cloudflare');
        expect(initialGeneration['generated_file_count'], greaterThan(0));
        expect(initialBuild['disk_state'], 'unknown');
        await File(p.join(root.path, 'routes', 'added.get.dart')).writeAsString(
          "import 'package:spry/spry.dart';\nResponse handler(Event event) => Response('added');\n",
        );
        await _writeMcpConfig(
          root,
          port: port,
          target: 'cloudflare',
          caseSensitive: false,
        );
        events.add('routes/added.get.dart');
        await _waitUntil(
          () => out.toString().contains('rebuilt in'),
        ).catchError((Object error) {
          throw StateError('$error\n$out\n$err');
        });
        final after = await _callMcp(port, 'spry.get_project_info');
        final rebuilt = after['build'] as Map;
        expect(rebuilt['latest_attempt'], {
          'generation': 2,
          'status': 'succeeded',
        });
        expect((rebuilt['last_successful_generation'] as Map)['generation'], 2);
        expect(after['route_count'], (before['route_count'] as int) + 1);
        expect(
          (await _callMcp(port, 'spry.get_config'))['case_sensitive'],
          isFalse,
        );
        expect(starts, 1);
        expect(process.killed, isFalse);

        // Configuration changes must also rebind and disable the MCP endpoint.
        final nextPort = await _freePort();
        await _writeMcpConfig(root, port: nextPort, target: 'cloudflare');
        out.clear();
        events.add('spry.config.dart');
        await _waitUntil(() => out.toString().contains('rebuilt in'));
        expect(
          (await _callMcp(nextPort, 'spry.get_project_info'))['route_count'],
          2,
        );
        await expectLater(
          _callMcp(port, 'spry.get_config'),
          throwsA(isA<SocketException>()),
        );

        await _writeMcpConfig(
          root,
          port: nextPort,
          target: 'cloudflare',
          enable: false,
        );
        out.clear();
        events.add('spry.config.dart');
        await _waitUntil(() => out.toString().contains('rebuilt in'));
        await expectLater(
          _callMcp(nextPort, 'spry.get_config'),
          throwsA(isA<SocketException>()),
        );

        await _writeMcpConfig(root, port: nextPort, target: 'cloudflare');
        out.clear();
        events.add('spry.config.dart');
        await _waitUntil(() => out.toString().contains('rebuilt in'));
        expect(
          (await _callMcp(nextPort, 'spry.get_project_info'))['route_count'],
          2,
        );
        expect(starts, 1);
        expect(process.killed, isFalse);

        final occupied = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => occupied.close(force: true));
        await _writeMcpConfig(root, port: occupied.port, target: 'cloudflare');
        out.clear();
        events.add('spry.config.dart');
        await _waitUntil(() => out.toString().contains('rebuilt in'));
        expect(err.toString(), contains('MCP start failed'));
        expect(process.killed, isFalse);
        expect(events.hasListener, isTrue);

        await _writeMcpConfig(root, port: nextPort, target: 'cloudflare');
        out.clear();
        events.add('spry.config.dart');
        await _waitUntil(() => out.toString().contains('rebuilt in'));
        expect(
          (await _callMcp(nextPort, 'spry.get_project_info'))['route_count'],
          2,
        );
        expect(starts, 1);
        process.complete(0);
        expect(await serving, 0);
      },
    );

    test('starts dart target with generated main.dart', () async {
      final root = await _copyFixture('no_hooks');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final starts = <_StartedProcess>[];
      final code = await runServe(
        root.path,
        Args.parse(const []),
        StringBuffer(),
        StringBuffer(),
        processStarter:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
              mode = ProcessStartMode.normal,
            }) async {
              starts.add(
                _StartedProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                  mode: mode,
                ),
              );
              return _FakeProcess(0);
            },
      );

      expect(code, 0);
      expect(starts, hasLength(1));
      expect(starts.single.executable, Platform.resolvedExecutable);
      expect(starts.single.arguments, [
        'run',
        p.join('.spry', 'src', 'main.dart'),
      ]);
      expect(starts.single.workingDirectory, root.path);
      expect(starts.single.mode, ProcessStartMode.inheritStdio);
    });

    test('compiles js and runs node target with bun', () async {
      final root = await _copyFixture('no_hooks');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final configDir = Directory(p.join(root.path, 'configs'));
      await configDir.create(recursive: true);
      await File(p.join(configDir.path, 'serve.dart')).writeAsString('''
import 'dart:convert';

void main() {
  print(jsonEncode({'target': 'node'}));
}
''');

      await _writeFakeBun(p.join(root.path, '.spry', 'tools', 'bun', 'bin'));
      final runs = <_RunProcess>[];
      final starts = <_StartedProcess>[];
      final code = await runServe(
        root.path,
        Args.parse(['--config', 'configs/serve.dart'], string: ['config']),
        StringBuffer(),
        StringBuffer(),
        processRunner:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              runInShell = false,
              stdoutEncoding,
              stderrEncoding,
            }) async {
              runs.add(
                _RunProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                ),
              );
              return ProcessResult(0, 0, '', '');
            },
        processStarter:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
              mode = ProcessStartMode.normal,
            }) async {
              starts.add(
                _StartedProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                  mode: mode,
                ),
              );
              return _FakeProcess(0);
            },
      );

      expect(code, 0);
      expect(
        runs.any(
          (it) =>
              it.executable == Platform.resolvedExecutable &&
              _sameArgs(it.arguments, [
                'compile',
                'js',
                p.join('.spry', 'src', 'main.dart'),
                '-o',
                p.join('.spry', 'node', 'runtime', 'main.js'),
              ]),
        ),
        isTrue,
      );
      expect(
        runs.any(
          (it) =>
              it.executable.endsWith(_bunFileName) &&
              _sameArgs(it.arguments, ['--version']),
        ),
        isTrue,
      );
      expect(starts, hasLength(1));
      expect(starts.single.executable.endsWith(_bunFileName), isTrue);
      expect(starts.single.arguments, [p.join('.spry', 'node', 'index.cjs')]);
      expect(starts.single.workingDirectory, root.path);
    });

    test('compiles js and runs deno target with allow-net', () async {
      final root = await _copyFixture('no_hooks');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final configDir = Directory(p.join(root.path, 'configs'));
      await configDir.create(recursive: true);
      await File(p.join(configDir.path, 'serve.dart')).writeAsString('''
import 'dart:convert';

void main() {
  print(jsonEncode({'target': 'deno'}));
}
''');

      final runs = <_RunProcess>[];
      final starts = <_StartedProcess>[];
      final code = await runServe(
        root.path,
        Args.parse(['--config', 'configs/serve.dart'], string: ['config']),
        StringBuffer(),
        StringBuffer(),
        processRunner:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              runInShell = false,
              stdoutEncoding,
              stderrEncoding,
            }) async {
              runs.add(
                _RunProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                ),
              );
              return ProcessResult(0, 0, '', '');
            },
        processStarter:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
              mode = ProcessStartMode.normal,
            }) async {
              starts.add(
                _StartedProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                  mode: mode,
                ),
              );
              return _FakeProcess(0);
            },
      );

      expect(code, 0);
      expect(
        runs.any(
          (it) =>
              it.executable == Platform.resolvedExecutable &&
              _sameArgs(it.arguments, [
                'compile',
                'js',
                p.join('.spry', 'src', 'main.dart'),
                '-o',
                p.join('.spry', 'deno', 'index.js'),
              ]),
        ),
        isTrue,
      );
      expect(starts, hasLength(1));
      expect(starts.single.executable, 'deno');
      expect(starts.single.arguments, [
        'run',
        '--allow-net',
        p.join('.spry', 'deno', 'index.js'),
      ]);
      expect(starts.single.workingDirectory, root.path);
    });

    test('resolves project root from root override', () async {
      final workspace = await _createRepoTempDir('spry_serve_root_test_');
      final root = Directory(p.join(workspace.path, 'example'));
      await root.create(recursive: true);
      await _copyDirectory(
        Directory(
          p.normalize(p.absolute('test', 'fixtures', 'generator', 'no_hooks')),
        ),
        root,
      );
      addTearDown(() async {
        if (await workspace.exists()) {
          await workspace.delete(recursive: true);
        }
      });

      final starts = <_StartedProcess>[];
      final code = await runServe(
        workspace.path,
        Args.parse(['--root', 'example'], string: ['root']),
        StringBuffer(),
        StringBuffer(),
        processStarter:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
              mode = ProcessStartMode.normal,
            }) async {
              starts.add(
                _StartedProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                  mode: mode,
                ),
              );
              return _FakeProcess(0);
            },
      );

      expect(code, 0);
      expect(starts, hasLength(1));
      expect(starts.single.workingDirectory, root.path);
    });

    test('starts cloudflare target with wrangler dev', () async {
      final root = await _copyFixture('no_hooks');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final configDir = Directory(p.join(root.path, 'configs'));
      await configDir.create(recursive: true);
      await File(p.join(configDir.path, 'serve.dart')).writeAsString('''
import 'dart:convert';

void main() {
  print(jsonEncode({
    'target': 'cloudflare',
    'host': '127.0.0.1',
    'port': 8787,
  }));
}
''');
      await File(p.join(root.path, 'wrangler.toml')).writeAsString('''
name = "spry-example"
main = ".spry/cloudflare/index.js"
''');

      await _writeFakeBun(p.join(root.path, '.spry', 'tools', 'bun', 'bin'));
      final starts = <_StartedProcess>[];
      final code = await runServe(
        root.path,
        Args.parse(['--config', 'configs/serve.dart'], string: ['config']),
        StringBuffer(),
        StringBuffer(),
        processRunner:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              runInShell = false,
              stdoutEncoding,
              stderrEncoding,
            }) async {
              return ProcessResult(0, 0, '', '');
            },
        processStarter:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
              mode = ProcessStartMode.normal,
            }) async {
              starts.add(
                _StartedProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                  mode: mode,
                ),
              );
              return _FakeProcess(0);
            },
      );

      expect(code, 0);
      expect(starts, hasLength(1));
      expect(starts.single.executable.endsWith(_bunFileName), isTrue);
      expect(starts.single.arguments, [
        'x',
        'wrangler',
        'dev',
        '--config',
        'wrangler.toml',
        '--ip',
        '127.0.0.1',
        '--port',
        '8787',
      ]);
      expect(starts.single.workingDirectory, root.path);
    });

    test('starts vercel target with local listen mode', () async {
      final root = await _copyFixture('no_hooks');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final configDir = Directory(p.join(root.path, 'configs'));
      await configDir.create(recursive: true);
      await File(p.join(configDir.path, 'serve.dart')).writeAsString('''
import 'dart:convert';

void main() {
  print(jsonEncode({
    'target': 'vercel',
    'host': '127.0.0.1',
    'port': 3000,
  }));
}
''');

      await _writeFakeBun(p.join(root.path, '.spry', 'tools', 'bun', 'bin'));
      final runs = <_RunProcess>[];
      final starts = <_StartedProcess>[];
      final code = await runServe(
        root.path,
        Args.parse(['--config', 'configs/serve.dart'], string: ['config']),
        StringBuffer(),
        StringBuffer(),
        processRunner:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              runInShell = false,
              stdoutEncoding,
              stderrEncoding,
            }) async {
              runs.add(
                _RunProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                ),
              );
              return ProcessResult(0, 0, '', '');
            },
        processStarter:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
              mode = ProcessStartMode.normal,
            }) async {
              starts.add(
                _StartedProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                  mode: mode,
                ),
              );
              return _FakeProcess(0);
            },
      );

      expect(code, 0);
      expect(
        runs.any(
          (it) =>
              it.executable == Platform.resolvedExecutable &&
              _sameArgs(it.arguments, [
                'compile',
                'js',
                p.join('.spry', 'src', 'main.dart'),
                '-o',
                p.join('.spry', 'vercel', 'runtime', 'main.js'),
              ]),
        ),
        isTrue,
      );
      expect(
        runs.any(
          (it) =>
              it.executable.endsWith(_bunFileName) &&
              _sameArgs(it.arguments, ['install']) &&
              it.workingDirectory == p.join(root.path, '.spry', 'vercel'),
        ),
        isTrue,
      );
      expect(starts, hasLength(1));
      expect(starts.single.executable.endsWith(_bunFileName), isTrue);
      expect(starts.single.arguments, [
        'x',
        'vercel',
        'dev',
        '--local',
        '--yes',
        '--listen',
        '127.0.0.1:3000',
      ]);
      expect(
        starts.single.workingDirectory,
        p.join(root.path, '.spry', 'vercel'),
      );
    });

    test('starts netlify target from generated workspace', () async {
      final root = await _copyFixture('no_hooks');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final configDir = Directory(p.join(root.path, 'configs'));
      await configDir.create(recursive: true);
      await File(p.join(configDir.path, 'serve.dart')).writeAsString('''
import 'dart:convert';

void main() {
  print(jsonEncode({
    'target': 'netlify',
    'host': '127.0.0.1',
    'port': 3000,
  }));
}
''');

      await _writeFakeBun(p.join(root.path, '.spry', 'tools', 'bun', 'bin'));
      final runs = <_RunProcess>[];
      final starts = <_StartedProcess>[];
      final code = await runServe(
        root.path,
        Args.parse(['--config', 'configs/serve.dart'], string: ['config']),
        StringBuffer(),
        StringBuffer(),
        processRunner:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              runInShell = false,
              stdoutEncoding,
              stderrEncoding,
            }) async {
              runs.add(
                _RunProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                ),
              );
              return ProcessResult(0, 0, '', '');
            },
        processStarter:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
              mode = ProcessStartMode.normal,
            }) async {
              starts.add(
                _StartedProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                  mode: mode,
                ),
              );
              return _FakeProcess(0);
            },
      );

      expect(code, 0);
      expect(
        runs.any(
          (it) =>
              it.executable == Platform.resolvedExecutable &&
              _sameArgs(it.arguments, [
                'compile',
                'js',
                p.join('.spry', 'src', 'main.dart'),
                '-o',
                p.join('.spry', 'netlify', 'runtime', 'main.js'),
              ]),
        ),
        isTrue,
      );
      expect(starts, hasLength(1));
      expect(starts.single.executable.endsWith(_bunFileName), isTrue);
      expect(starts.single.arguments, [
        'x',
        'netlify',
        'dev',
        '--port',
        '3000',
      ]);
      expect(
        starts.single.workingDirectory,
        p.join(root.path, '.spry', 'netlify'),
      );
    });

    test('restarts dart target when files change', () async {
      final root = await _copyFixture('no_hooks');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final events = StreamController<String>();
      final first = _FakeProcess.pending();
      final second = _FakeProcess(0);
      final starts = <_StartedProcess>[];
      final serve = runServe(
        root.path,
        Args.parse(const []),
        StringBuffer(),
        StringBuffer(),
        watchEvents: events.stream,
        processStarter:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
              mode = ProcessStartMode.normal,
            }) async {
              starts.add(
                _StartedProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                  mode: mode,
                ),
              );
              return starts.length == 1 ? first : second;
            },
      );

      await _waitUntil(() => starts.length == 1);
      events.add('routes/index.dart');
      await serve;

      expect(starts, hasLength(2));
      expect(first.killed, isTrue);
    });

    test('hotswap keeps cloudflare runner alive', () async {
      final root = await _copyFixture('no_hooks');
      addTearDown(() async {
        if (await root.exists()) {
          await root.delete(recursive: true);
        }
      });

      final configDir = Directory(p.join(root.path, 'configs'));
      await configDir.create(recursive: true);
      await File(p.join(configDir.path, 'serve.dart')).writeAsString('''
import 'dart:convert';

void main() {
  print(jsonEncode({
    'target': 'cloudflare',
    'reload': 'hotswap',
  }));
}
''');

      await _writeFakeBun(p.join(root.path, '.spry', 'tools', 'bun', 'bin'));
      final events = StreamController<String>();
      final process = _FakeProcess.pending();
      final runs = <_RunProcess>[];
      final starts = <_StartedProcess>[];
      final serve = runServe(
        root.path,
        Args.parse(['--config', 'configs/serve.dart'], string: ['config']),
        StringBuffer(),
        StringBuffer(),
        watchEvents: events.stream,
        processRunner:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              runInShell = false,
              stdoutEncoding,
              stderrEncoding,
            }) async {
              runs.add(
                _RunProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                ),
              );
              return ProcessResult(0, 0, '', '');
            },
        processStarter:
            (
              executable,
              arguments, {
              workingDirectory,
              environment,
              includeParentEnvironment = true,
              runInShell = false,
              mode = ProcessStartMode.normal,
            }) async {
              starts.add(
                _StartedProcess(
                  executable: executable,
                  arguments: arguments,
                  workingDirectory: workingDirectory,
                  mode: mode,
                ),
              );
              return process;
            },
      );

      await _waitUntil(() => starts.length == 1 && runs.length >= 2);
      events.add('routes/index.dart');
      await _waitUntil(() => runs.length >= 4);
      process.complete(0);
      await serve;

      expect(starts, hasLength(1));
      expect(process.killed, isFalse);
    });
  });
}

Future<Directory> _copyFixture(String name) async {
  final source = Directory(
    p.normalize(p.absolute('test', 'fixtures', 'generator', name)),
  );
  final target = await _createRepoTempDir('spry_serve_test_');
  await _copyDirectory(source, target);
  return target;
}

Future<Directory> _createRepoTempDir(String prefix) async {
  final base = Directory(p.normalize(p.absolute('.dart_tool', 'test_tmp')));
  await base.create(recursive: true);
  return base.createTemp(prefix);
}

Future<void> _copyDirectory(Directory source, Directory target) async {
  await for (final entity in source.list(recursive: false)) {
    final name = p.basename(entity.path);
    if (entity is Directory) {
      final child = Directory(p.join(target.path, name));
      await child.create(recursive: true);
      await _copyDirectory(entity, child);
      continue;
    }

    if (entity is File) {
      await entity.copy(p.join(target.path, name));
    }
  }
}

Future<String> _writeFakeBun(
  String directory, {
  String version = '1.0.0',
}) async {
  final file = File(p.join(directory, _bunFileName));
  await file.parent.create(recursive: true);

  if (Platform.isWindows) {
    await file.writeAsString('@echo off\r\necho $version\r\n');
  } else {
    await file.writeAsString('#!/bin/sh\necho "$version"\n');
    await Process.run('chmod', ['+x', file.path]);
  }

  return file.path;
}

String get _bunFileName => Platform.isWindows ? 'bun.exe' : 'bun';

bool _sameArgs(List<String> actual, List<String> expected) {
  if (actual.length != expected.length) {
    return false;
  }

  for (var i = 0; i < actual.length; i++) {
    if (actual[i] != expected[i]) {
      return false;
    }
  }

  return true;
}

Future<void> _waitUntil(
  bool Function() test, {
  Duration timeout = const Duration(seconds: 15),
  Duration interval = const Duration(milliseconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (test()) {
      return;
    }
    await Future<void>.delayed(interval);
  }
  throw StateError('Condition was not reached within $timeout.');
}

final class _RunProcess {
  const _RunProcess({
    required this.executable,
    required this.arguments,
    required this.workingDirectory,
  });

  final String executable;
  final List<String> arguments;
  final String? workingDirectory;
}

final class _StartedProcess {
  const _StartedProcess({
    required this.executable,
    required this.arguments,
    required this.workingDirectory,
    required this.mode,
  });

  final String executable;
  final List<String> arguments;
  final String? workingDirectory;
  final ProcessStartMode mode;
}

final class _FakeProcess implements Process {
  _FakeProcess(int exitCode)
    : _exitCode = Future<int>.value(exitCode),
      _completer = null;

  _FakeProcess.pending() : _exitCode = null, _completer = Completer<int>();

  final Future<int>? _exitCode;
  final Completer<int>? _completer;
  final _stdout = StreamController<List<int>>.broadcast();
  final _stderr = StreamController<List<int>>.broadcast();
  final _stdin = _FakeIOSink();
  var killed = false;

  @override
  Future<int> get exitCode => _exitCode ?? _completer!.future;

  @override
  int get pid => 1;

  @override
  IOSink get stdin => _stdin;

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  Stream<List<int>> get stderr => _stderr.stream;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    killed = true;
    complete(0);
    return true;
  }

  void complete(int code) {
    if (_completer case final completer?) {
      if (!completer.isCompleted) {
        completer.complete(code);
      }
    }
  }
}

final class _FakeIOSink implements IOSink {
  @override
  Encoding encoding = utf8;

  @override
  void add(List<int> data) {}

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future addStream(Stream<List<int>> stream) => Future.value();

  @override
  Future close() => Future.value();

  @override
  Future get done => Future.value();

  @override
  Future flush() => Future.value();

  @override
  void write(Object? object) {}

  @override
  void writeAll(Iterable objects, [String separator = '']) {}

  @override
  void writeCharCode(int charCode) {}

  @override
  void writeln([Object? object = '']) {}
}

Future<int> _freePort() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final port = server.port;
  await server.close(force: true);
  return port;
}

Future<void> _writeMcpConfig(
  Directory root, {
  required int port,
  String target = 'vm',
  String reload = 'hotswap',
  String host = '127.0.0.1',
  bool caseSensitive = true,
  bool enable = true,
  bool outputs = false,
}) => File(p.join(root.path, 'spry.config.dart')).writeAsString(
  "import 'dart:convert';\nvoid main() { print(jsonEncode(${jsonEncode({
    'host': host,
    'target': target,
    'reload': reload,
    'caseSensitive': caseSensitive,
    'mcp': {'enable': enable, 'port': port},
    if (outputs) 'openapi': {
        'document': {
          'info': {'title': 'Fixture API', 'version': '1'},
        },
      },
    if (outputs) 'client': {},
  })})); }\n",
);

Future<Map<String, dynamic>> _callMcp(
  int port,
  String tool, {
  Object? id = 1,
}) async {
  final client = HttpClient();
  try {
    final request = await client.postUrl(Uri.parse('http://127.0.0.1:$port/'));
    request.headers.contentType = ContentType.json;
    request.write(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': 'tools/call',
        'params': {'name': tool},
      }),
    );
    final response = await request.close();
    final body =
        jsonDecode(await response.transform(utf8.decoder).join()) as Map;
    return jsonDecode(body['result']['content'][0]['text'] as String)
        as Map<String, dynamic>;
  } finally {
    client.close(force: true);
  }
}

Future<({int status, Map? body, String? allow})> _mcpHttp(
  int port,
  Object? body, {
  String method = 'POST',
  String? origin,
  String? protocolVersion = '2025-06-18',
}) async {
  final client = HttpClient();
  try {
    final request = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:$port/'),
    );
    request.headers.set('accept', 'application/json, text/event-stream');
    if (origin != null) {
      request.headers.set('origin', origin);
    }
    if (protocolVersion != null) {
      request.headers.set('mcp-protocol-version', protocolVersion);
    }
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close();
    final text = await response.transform(utf8.decoder).join();
    return (
      status: response.statusCode,
      body: text.isEmpty ? null : jsonDecode(text) as Map,
      allow: response.headers.value('allow'),
    );
  } finally {
    client.close(force: true);
  }
}
