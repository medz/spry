import 'package:coal/args.dart';
import 'package:path/path.dart' as p;
import 'package:spry/builder.dart' show BuildConfig, generate, scan;
import 'package:spry/config.dart' show ClientConfig;
import 'package:spry/src/builder/client_generator.dart'
    show
        ensureClientPubspec,
        ensureSpryDependency,
        resolveClientOutputDir,
        resolveClientPkgDir;

import 'ansi.dart';
import 'command_support.dart';
import 'progress.dart';
import 'write.dart';

final class ClientBuildResult {
  const ClientBuildResult({
    required this.pkgDir,
    required this.outputDir,
    required this.generatedFileCount,
  });

  final String pkgDir;
  final String outputDir;
  final int generatedFileCount;
}

Future<int> runBuildClient(
  String cwd,
  Args args,
  StringSink out,
  StringSink err,
) async {
  return runCommand(err, () async {
    final rootDir = resolveCommandRoot(cwd, args);
    final reporter = CliProgressReporter.start(
      out,
      'Searching Spry config in $rootDir',
    );
    final totalSw = Stopwatch()..start();
    try {
      final configFile = displayPath(
        resolveCommandConfigFilePath(cwd, args),
        from: rootDir,
      );
      reporter.update('Loading Spry config from $configFile');
      final config = await loadCommandConfig(cwd, args);
      final result = await buildClientProject(config, reporter: reporter);
      totalSw.stop();
      await reporter.done();
      out.writeln(
        '  ${gray('client')}  ${p.relative(result.pkgDir, from: config.rootDir)}',
      );
      out.writeln('');
      out.writeln(
        '  ${green('✓')}  🎉 Build completed successfully (${formatProgressDuration(totalSw.elapsed)})',
      );
      return 0;
    } catch (_) {
      await reporter.fail('Client build failed');
      rethrow;
    }
  });
}

Future<ClientBuildResult> buildClientProject(
  BuildConfig config, {
  CliProgressReporter? reporter,
}) async {
  final client = config.client ?? ClientConfig();
  final effectiveConfig = config.copyWith(client: client);
  final pkgDir = resolveClientPkgDir(config, client);
  final outputDir = resolveClientOutputDir(pkgDir, client);

  reporter?.update(
    'Preparing client package at ${displayPath(pkgDir, from: config.rootDir)}',
  );
  await ensureClientPubspec(pkgDir);
  reporter?.update('Adding client dependencies');
  await ensureSpryDependency(pkgDir);
  final observed = observeScanEntries(
    scan(effectiveConfig),
    reporter: reporter,
    rootDir: reporter == null ? null : effectiveConfig.rootDir,
  );
  final entries = generate(
    observed,
    effectiveConfig,
    includeRuntime: false,
    includeOpenApi: false,
  );
  final result = await writeGeneratedFiles(
    reporter == null
        ? entries
        : reportGeneratedEntries(
            entries,
            reporter,
            rootDir: effectiveConfig.rootDir,
          ),
    effectiveConfig,
    recreateOutputDir: false,
    syncPublicDir: false,
  );
  return ClientBuildResult(
    pkgDir: pkgDir,
    outputDir: outputDir,
    generatedFileCount: result.generatedClientFileCount,
  );
}
