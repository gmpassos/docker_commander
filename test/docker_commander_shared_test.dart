@Timeout(Duration(minutes: 3))
@TestOn('vm')
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:docker_commander/docker_commander_vm.dart';
import 'package:docker_commander/src/docker_commander_local_shared.dart';
import 'package:logging/logging.dart';
import 'package:test/test.dart';

import 'logger_config.dart';

final _log = Logger('docker_commander/test/shared');

/// A label on every container of these tests, with a value per test, so a
/// test only sees (and removes) its own containers, and its reusable
/// containers don't match any other run's.
const testLabel = 'docker_commander.test';

Future<void> main() async {
  configureLogger();

  var dockerRunning = await DockerHost.isDaemonRunning(DockerHostLocal());

  group('Shared containers', () {
    late String key;
    final commanders = <DockerCommander>[];

    Future<DockerCommander> newCommander() async {
      var dockerCommander = DockerCommander(DockerHostLocal());
      await dockerCommander.initialize();
      commanders.add(dockerCommander);
      return dockerCommander;
    }

    setUp(() {
      key = 'shared-${DateTime.now().microsecondsSinceEpoch}';
    });

    tearDown(() async {
      var dockerCommander = await newCommander();
      var removed =
          await dockerCommander.removeContainersByLabel({testLabel: key});
      _log.info('tearDown> removed: $removed');

      for (var c in commanders) {
        await c.close();
      }
      commanders.clear();
    });

    PostgreSQLContainerConfig postgresConfig() => PostgreSQLContainerConfig(
          hostPort: 0,
          ephemeral: true,
          options: DockerRunOptions(reuse: true, labels: {testLabel: key}),
        );

    test('concurrent runs start exactly one container', () async {
      // Separate hosts (sessions), as separate processes would be:
      var hosts = [for (var i = 0; i < 8; ++i) await newCommander()];

      var containers = await Future.wait(hosts.map(postgresConfig().run));

      for (var c in containers) {
        _log.info('Concurrent run: $c');
      }

      expect(containers.map((c) => c.name).toSet(), hasLength(1));
      expect(containers.map((c) => c.id).toSet(), hasLength(1));
      expect(containers.map((c) => c.hostPortFor(5432)).toSet(), hasLength(1));
      expect(containers.where((c) => !c.isReused), hasLength(1));
      expect(containers.every((c) => c.isShared), isTrue);

      expect(await hosts.first.listContainersByLabel({testLabel: key}),
          equals([containers.first.name]));

      // All of them are ready for connections:
      for (var c in containers) {
        expect(await c.runSQL('SELECT 1 AS one'), contains('one'));
      }
    });

    test('stop releases a shared runner; stop(force: true) stops it', () async {
      var dc1 = await newCommander();
      var dc2 = await newCommander();

      var first = await postgresConfig().run(dc1);
      var second = await postgresConfig().run(dc2);
      expect(first.isReused, isFalse);
      expect(second.isReused, isTrue);
      var name = first.name;

      // An attached runner: released, the container keeps running. A
      // released runner reports no container exit:
      expect(await second.stop(), isTrue);
      expect(await second.waitExit(), isNull);
      expect(second.runner.exitCode, isNull);
      expect(second.isRunning, isFalse);
      expect(await dc1.isContainerRunning(name), isTrue);
      expect(await first.runSQL('SELECT 1 AS one'), contains('one'));

      // The runner that started it: released too.
      expect(await first.release(), isTrue);
      expect(await dc1.isContainerRunning(name), isTrue);

      var third = await postgresConfig().run(dc2);
      expect(third.isReused, isTrue);
      expect(third.name, equals(name));
      expect(await third.runSQL('SELECT 1 AS one'), contains('one'));

      // Stopped for all:
      expect(
          await third.stop(force: true, timeout: Duration(seconds: 5)), isTrue);
      expect(await dc1.isContainerRunning(name), isFalse);
    });

    test('a non-shared container: stop stops it, release does nothing',
        () async {
      var dc = await newCommander();
      var container = await PostgreSQLContainerConfig(
        hostPort: 0,
        ephemeral: true,
        options: DockerRunOptions(labels: {testLabel: key}),
      ).run(dc);

      expect(container.isShared, isFalse);
      expect(await container.release(), isFalse);
      expect(await dc.isContainerRunning(container.name), isTrue);

      expect(await container.stop(timeout: Duration(seconds: 5)), isTrue);
      await container.waitExit();
      expect(await dc.isContainerRunning(container.name), isFalse);
    });

    /// Runs `docker` (from the `PATH`) with [args]; returns its STDOUT,
    /// trimmed (STDERR appended if it fails).
    Future<String> docker(List<String> args) async {
      var result = await Process.run('docker', args);
      var out = '${result.stdout}'.trim();
      return result.exitCode == 0 ? out : '$out ${result.stderr}'.trim();
    }

    /// A shared (`reuse`) `alpine` container running [script], labeled for
    /// this test.
    Future<DockerContainer> runAlpineShared(DockerCommander dc,
        {String script = 'echo started; sleep 600',
        List<String>? ports,
        OutputReadyFunction? ready}) async {
      var container = await dc.run(
        'alpine',
        imageArgs: ['sh', '-c', script],
        ports: ports,
        options: DockerRunOptions(reuse: true, labels: {testLabel: key}),
        stdoutReadyFunction: ready ?? (output, data) => true,
      );
      return container!;
    }

    test('a failed start (port in use) reports Docker\'s error at once',
        () async {
      var dc = await newCommander();

      // A free port, then taken by another container (Docker Desktop
      // doesn't always refuse a port held by a host process):
      var probe = await ServerSocket.bind(InternetAddress.anyIPv4, 0);
      var port = probe.port;
      await probe.close();

      var occupier = 'docker_commander-test-port-$key';
      await docker([
        'run',
        '-d',
        '--rm',
        '--name',
        occupier,
        '-p',
        '$port:80',
        'alpine',
        'sleep',
        '600',
      ]);

      try {
        var sw = Stopwatch()..start();

        // `docker run` creates the container, then fails to start it
        // (exit code 125, "port is already allocated"):
        await expectLater(
            runAlpineShared(dc, ports: ['$port:80']),
            throwsA(isA<StateError>().having(
                (e) => e.message,
                'message',
                allOf(contains('Error running shared container'),
                    contains('$port')))));

        _log.info('Failed in ${sw.elapsedMilliseconds}ms');
        // Not the 3 minutes of waiting for a container that never runs:
        expect(sw.elapsed, lessThan(Duration(seconds: 30)));
      } finally {
        await docker(['rm', '-f', occupier]);
      }

      // The container it created (not started) is removed, so it doesn't
      // block later runs:
      expect(await dc.listContainersByLabel({testLabel: key}), isEmpty);

      // With the port free, the same run now works:
      var container = await runAlpineShared(dc, ports: ['$port:80']);
      expect(container.isReused, isFalse);
    });

    /// Starts a shared `alpine` container, then removes it and returns its
    /// name and config-hash label, to create a leftover with the same
    /// identity.
    Future<(String, String)> sharedIdentity(DockerCommander dc) async {
      var container = await runAlpineShared(dc);
      var name = container.name;
      var hash = await docker([
        'container',
        'inspect',
        '--format',
        '{{index .Config.Labels "${DockerRunOptions.labelConfigHash}"}}',
        name,
      ]);
      expect(await container.stop(force: true, timeout: Duration(seconds: 1)),
          isTrue);
      await docker(['rm', '-f', name]);
      return (name, hash);
    }

    test('a stale `created` container is removed, not waited on', () async {
      var dc = await newCommander();
      var (name, hash) = await sharedIdentity(dc);

      // As left by a run killed between creating and starting it:
      await docker([
        'create',
        '--name',
        name,
        '--label',
        '${DockerRunOptions.labelConfigHash}=$hash',
        '--label',
        '$testLabel=$key',
        'alpine',
        'sleep',
        '600',
      ]);
      expect(
          await docker(
              ['container', 'inspect', '-f', '{{.State.Status}}', name]),
          equals('created'));

      var gracePeriod = DockerHostLocal.sharedContainerCreatedGracePeriod;
      DockerHostLocal.sharedContainerCreatedGracePeriod = Duration(seconds: 2);
      try {
        var sw = Stopwatch()..start();
        var container = await runAlpineShared(dc);
        _log.info('Started in ${sw.elapsedMilliseconds}ms');

        expect(container.isReused, isFalse);
        expect(container.name, equals(name));
        expect(sw.elapsed, lessThan(Duration(seconds: 30)));
      } finally {
        DockerHostLocal.sharedContainerCreatedGracePeriod = gracePeriod;
      }
    });

    test('a `created` container younger than the grace period is never removed',
        () async {
      var dc = await newCommander();
      var (name, hash) = await sharedIdentity(dc);

      // As if another run's `docker run` were still starting it:
      await docker([
        'create',
        '--name',
        name,
        '--label',
        '${DockerRunOptions.labelConfigHash}=$hash',
        '--label',
        '$testLabel=$key',
        'alpine',
        'sleep',
        '600',
      ]);
      var id = await docker(['container', 'inspect', '-f', '{{.Id}}', name]);

      var gracePeriod = DockerHostLocal.sharedContainerCreatedGracePeriod;
      var waitTimeout = DockerHostLocal.sharedContainerWaitTimeout;
      DockerHostLocal.sharedContainerCreatedGracePeriod = Duration(minutes: 1);
      DockerHostLocal.sharedContainerWaitTimeout = Duration(seconds: 4);
      try {
        // Waits for it (here, until the wait timeout), never removes it:
        await expectLater(
            runAlpineShared(dc), throwsA(isA<TimeoutException>()));
        expect(
            await docker([
              'container',
              'inspect',
              '-f',
              '{{.Id}} {{.State.Status}}',
              name
            ]),
            equals('$id created'));
      } finally {
        DockerHostLocal.sharedContainerCreatedGracePeriod = gracePeriod;
        DockerHostLocal.sharedContainerWaitTimeout = waitTimeout;
      }
    });

    test('a stopped container is removed once and started again', () async {
      var dc = await newCommander();
      var (name, hash) = await sharedIdentity(dc);

      // A stopped container with the same identity (no `--rm`):
      await docker([
        'run',
        '--name',
        name,
        '--label',
        '${DockerRunOptions.labelConfigHash}=$hash',
        '--label',
        '$testLabel=$key',
        'alpine',
        'true',
      ]);
      expect(
          await docker(
              ['container', 'inspect', '-f', '{{.State.Status}}', name]),
          equals('exited'));

      var container = await runAlpineShared(dc);
      expect(container.isReused, isFalse);
      expect(container.name, equals(name));
      expect(await dc.isContainerRunning(name), isTrue);
    });

    test('an attached runner follows the logs from attach time only', () async {
      var dc1 = await newCommander();
      var dc2 = await newCommander();

      const script = 'echo first-marker; '
          'while true; do echo tick; sleep 0.2; done';

      var first = await runAlpineShared(dc1,
          script: script,
          ready: (output, data) => '$data'.contains('first-marker'));
      expect(first.isReused, isFalse);
      // The run that started it follows the logs from the start:
      expect(first.stdout!.asString, contains('first-marker'));

      // Its ready function is checked against a snapshot of the logs (the
      // marker is there), which isn't kept: ready at once.
      var second = await runAlpineShared(dc2,
          script: script,
          ready: (output, data) => '$data'.contains('first-marker'));
      expect(second.isReused, isTrue);

      await Future.delayed(Duration(seconds: 1));

      var output = second.stdout!.asString;
      expect(output, contains('tick'), reason: 'follows new output');
      expect(output, isNot(contains('first-marker')),
          reason: "doesn't replay the old output");
    });

    test('an attached runner waits for its ready output if not there yet',
        () async {
      var dc1 = await newCommander();
      var dc2 = await newCommander();

      // Ready only after 4 seconds:
      const script = 'echo starting; sleep 4; echo ready-marker; sleep 600';
      bool ready(OutputStream output, dynamic data) =>
          '$data'.contains('ready-marker');

      var sw = Stopwatch()..start();
      var firstFuture = runAlpineShared(dc1, script: script, ready: ready);

      // Attaches while the container runs, but before the ready output
      // (the first run is still waiting for it):
      String? name;
      while (name == null && sw.elapsed < Duration(seconds: 20)) {
        var names = await dc2.listContainersByLabel({testLabel: key});
        if (names != null && names.isNotEmpty) {
          name = names.first;
        } else {
          await Future.delayed(Duration(milliseconds: 100));
        }
      }
      expect(name, isNotNull);
      while (await docker(
              ['container', 'inspect', '-f', '{{.State.Status}}', name!]) !=
          'running') {
        await Future.delayed(Duration(milliseconds: 100));
      }
      expect(sw.elapsed, lessThan(Duration(seconds: 3)));

      var second = await runAlpineShared(dc2, script: script, ready: ready);
      _log.info('Attached runner ready after ${sw.elapsedMilliseconds}ms');

      expect(second.isReused, isTrue);
      expect(second.runner.isReady, isTrue);
      // Not ready at once: it waited for the ready output.
      expect(sw.elapsed, greaterThanOrEqualTo(Duration(seconds: 4)));
      expect(second.stdout!.asString, contains('ready-marker'));

      var first = await firstFuture;
      expect(first.isReused, isFalse);
    });

    test('an attached runner sees a ready line printed at once', () async {
      var dc1 = await newCommander();
      var dc2 = await newCommander();

      // The ready line is the very first output, printed as the container
      // starts: it can be timestamped before Docker's `State.StartedAt`.
      const script = 'echo started; sleep 600';
      var first = await runAlpineShared(dc1, script: script);
      expect(first.isReused, isFalse);

      var second = await runAlpineShared(dc2,
              script: script,
              ready: (output, data) => '$data'.contains('started'))
          .timeout(Duration(seconds: 30));
      expect(second.isReused, isTrue);
      expect(second.runner.isReady, isTrue);
    });

    test(
        'an attached runner passes each startup line once to its ready '
        'functions', () async {
      var dc1 = await newCommander();
      var dc2 = await newCommander();

      const script = 'echo tick-1; sleep 3; echo tick-2; sleep 600';

      // Ready at its first output (`tick-1`): returns before `tick-2`.
      var first = await runAlpineShared(dc1, script: script);
      expect(first.isReused, isFalse);

      // A stateful ready function: it records every line it's given.
      var seen = <String>[];
      bool ready(OutputStream output, dynamic data) {
        var lines = data is List ? data : [data];
        for (var l in lines) {
          var line = '$l'.trim();
          if (line.startsWith('tick-')) seen.add(line);
        }
        return seen.contains('tick-2');
      }

      // Attaches before `tick-2`: not ready in the logs so far, so it
      // follows the lines after them.
      var second = await runAlpineShared(dc2, script: script, ready: ready)
          .timeout(Duration(seconds: 30));
      expect(second.isReused, isTrue);
      expect(second.runner.isReady, isTrue);
      expect(seen, equals(['tick-1', 'tick-2']), reason: 'no line twice');
      // The output read before following is kept:
      expect(second.stdout!.asString, contains('tick-1'));
    });

    test(
        'a shared container that crashes at once (`--rm`) reports its exit '
        'code and output', () async {
      var dc = await newCommander();

      for (var i = 0; i < 3; ++i) {
        var container = await dc.run(
          'alpine',
          imageArgs: ['sh', '-c', 'echo boom-$i >&2; exit 7'],
          options: DockerRunOptions(reuse: true, labels: {testLabel: key}),
          stdoutReadyFunction: (output, data) => true,
        );
        expect(await container!.waitExit(), equals(7), reason: 'run $i');
        expect(container.stderr!.asString, contains('boom-$i'),
            reason: 'run $i');
      }
    });

    test('a shared container whose command can\'t run reports Docker\'s error',
        () async {
      var dc = await newCommander();

      // Created, then never started (exit code 127, state `created`):
      await expectLater(
          dc.run(
            'alpine',
            imageArgs: ['docker-commander-no-such-command'],
            options: DockerRunOptions(
                reuse: true, cleanContainer: false, labels: {testLabel: key}),
          ),
          throwsA(isA<StateError>().having((e) => e.message, 'message',
              contains('docker-commander-no-such-command'))));

      // The container it created is removed:
      expect(await dc.listContainersByLabel({testLabel: key}), isEmpty);
    });

    test('an attached runner without ready functions is ready at once',
        () async {
      var dc1 = await newCommander();
      var dc2 = await newCommander();

      var first = await runAlpineShared(dc1, script: 'echo a; sleep 600');

      var second = await dc2.run(
        'alpine',
        imageArgs: ['sh', '-c', 'echo a; sleep 600'],
        options: DockerRunOptions(reuse: true, labels: {testLabel: key}),
      );
      expect(second!.isReused, isTrue);
      expect(second.name, equals(first.name));
      expect(second.runner.isReady, isTrue);
      expect(second.stdout!.asString, isEmpty, reason: 'no replay');
    });

    test(
        "an attached runner whose logs can't be read (`--log-driver none`) "
        'fails instead of hanging', () async {
      var dc1 = await newCommander();
      var dc2 = await newCommander();

      Future<DockerContainer?> runShared(DockerCommander dc) => dc.run(
            'alpine',
            imageArgs: ['sh', '-c', 'echo started; sleep 600'],
            options: DockerRunOptions(
                reuse: true,
                labels: {testLabel: key},
                extraArgs: ['--log-driver', 'none']),
            stdoutReadyFunction: (output, data) => '$data'.contains('started'),
          );

      // The run that starts it follows its `docker run`, attached to its
      // output (not through the logging driver): ready.
      var first = await runShared(dc1).timeout(Duration(seconds: 30));
      expect(first!.isReused, isFalse);
      expect(first.runner.isReady, isTrue);

      // An attached run reads `docker logs`, which fails at once with this
      // driver, while the container keeps running: a clear error, within a
      // bound, never waiting forever for its ready output or `docker wait`.
      var sw = Stopwatch()..start();
      await expectLater(
          runShared(dc2).timeout(Duration(seconds: 30)),
          throwsA(isA<StateError>().having(
              (e) => e.message, 'message', contains('--log-driver none'))));
      _log.info('Attached run failed after ${sw.elapsedMilliseconds}ms');

      // The container keeps running for its other runner:
      expect(await dc2.isContainerRunning(first.name), isTrue);
      expect(first.runner.isRunning, isTrue);
    });

    test('stop(force: true) after a release stops the container', () async {
      var dc = await newCommander();
      var container = await runAlpineShared(dc);
      var name = container.name;

      expect(await container.stop(), isTrue, reason: 'released');
      expect(await dc.isContainerRunning(name), isTrue);

      expect(await container.stop(force: true, timeout: Duration(seconds: 1)),
          isTrue);
      expect(await dc.isContainerRunning(name), isFalse);
    });

    test('stopRunners releases shared runners, stops the others', () async {
      var dc = await newCommander();

      var shared = await runAlpineShared(dc);
      var own = await dc.run(
        'alpine',
        imageArgs: ['sh', '-c', 'echo started; sleep 600'],
        options: DockerRunOptions(labels: {testLabel: key}),
      );

      await dc.dockerHost.stopRunners();

      expect(await dc.isContainerRunning(shared.name), isTrue,
          reason: 'shared: only released');
      expect(shared.isRunning, isFalse);
      expect(await shared.waitExit(), isNull);

      expect(await own!.waitExit(), isNotNull);
      expect(await dc.isContainerRunning(own.name), isFalse);
    });

    test("exit code of a shared runner is the container's", () async {
      var dc = await newCommander();

      // Removed on exit (`--rm`, the default): the code comes from
      // `docker wait`, not from the removed container.
      var container =
          await runAlpineShared(dc, script: 'echo started; sleep 1; exit 3');
      expect(await container.waitExit(), equals(3));
      expect(container.runner.exitCode, equals(3));

      // A container still running isn't reported as exited when the logs
      // process ends for another reason (here, a release):
      var other = await runAlpineShared(dc, script: 'echo other; sleep 600');
      expect(await other.release(), isTrue);
      expect(
          await other.runner.waitExit(timeout: Duration(seconds: 5)), isNull);
      expect(other.runner.exitCode, isNull);
      expect(await dc.isContainerRunning(other.name), isTrue);
    });

    test('exit code of a shared container that exits at once (`--rm`)',
        () async {
      var dc = await newCommander();

      // Exits (and is removed) right after it starts: its exit code must
      // still be reported, not lost to a lookup by name that finds
      // nothing.
      for (var i = 0; i < 3; ++i) {
        var container =
            await runAlpineShared(dc, script: 'echo started-$i; exit 5');
        expect(await container.waitExit(), equals(5), reason: 'run $i');
      }
    });

    test('a stopped container with an explicit name and no `--rm` is kept',
        () async {
      var dc = await newCommander();
      var name = 'docker_commander-test-kept-$key';

      Future<DockerContainer> runKept() async => (await dc.run(
            'alpine',
            containerName: name,
            imageArgs: ['sh', '-c', 'echo started; sleep 600'],
            options: DockerRunOptions(
                reuse: true, cleanContainer: false, labels: {testLabel: key}),
            stdoutReadyFunction: (output, data) => '$data'.contains('started'),
          ))!;

      var first = await runKept();
      expect(first.isReused, isFalse);
      var id = first.id;
      // Data kept in the container (as in an anonymous volume):
      expect(await docker(['exec', name, 'touch', '/kept-data']), isEmpty);

      expect(
          await first.stop(force: true, timeout: Duration(seconds: 1)), isTrue);
      expect(
          await docker(
              ['container', 'inspect', '-f', '{{.State.Status}}', name]),
          equals('exited'));

      // Started again, not removed: same container, same data.
      var second = await runKept();
      // This run started it again: its starter (not reused), still shared.
      expect(second.isReused, isFalse);
      expect(second.isShared, isTrue);
      expect(second.id, equals(id));
      // Follows the output since this start only: the previous run's ready
      // line isn't replayed (it would make the runner ready too early).
      expect('started'.allMatches(second.stdout!.asString), hasLength(1));
      expect(await dc.isContainerRunning(name), isTrue);
      expect(await docker(['exec', name, 'ls', '/kept-data']),
          equals('/kept-data'));
    });

    group('initialization failure', () {
      /// An `alpine` config whose [initializeContainer] throws if [fail]:
      /// [fail] isn't a Docker argument, so both kinds share a container.
      DockerContainerConfig failingConfig({required bool fail}) =>
          _InitFailingConfig(
            fail: fail,
            options: DockerRunOptions(reuse: true, labels: {testLabel: key}),
          );

      test('a non-shared container is stopped', () async {
        var dc = await newCommander();
        await expectLater(
            _InitFailingConfig(
              fail: true,
              options: DockerRunOptions(labels: {testLabel: key}),
            ).run(dc),
            throwsStateError);

        // Stopped, and removed (`--rm`): its port isn't held.
        var deadline = DateTime.now().add(Duration(seconds: 20));
        var names = await dc.listContainersByLabel({testLabel: key});
        while (names!.isNotEmpty && DateTime.now().isBefore(deadline)) {
          await Future.delayed(Duration(milliseconds: 200));
          names = await dc.listContainersByLabel({testLabel: key});
        }
        expect(names, isEmpty);
      });

      test('a shared container this run started is only released', () async {
        var dc1 = await newCommander();
        var dc2 = await newCommander();

        // Another run attaches while the first one is still initializing
        // it (no healthcheck: `running` as soon as it starts):
        var starting = _InitFailingConfig(
          fail: true,
          initializeDelay: Duration(seconds: 3),
          options: DockerRunOptions(reuse: true, labels: {testLabel: key}),
        ).run(dc1);

        String? name;
        var deadline = DateTime.now().add(Duration(seconds: 20));
        while (name == null && DateTime.now().isBefore(deadline)) {
          var names = await dc2.listContainersByLabel({testLabel: key});
          if (names != null && names.isNotEmpty) {
            name = names.first;
          } else {
            await Future.delayed(Duration(milliseconds: 100));
          }
        }
        expect(name, isNotNull);

        var attached = await failingConfig(fail: false).run(dc2);
        expect(attached.isReused, isTrue);

        // The starter's initialization fails: it doesn't stop the container
        // the attached run is using.
        await expectLater(starting, throwsStateError);
        expect(await dc2.isContainerRunning(attached.name), isTrue);
        expect(attached.isRunning, isTrue);
      });

      test('a shared container attached to is only released', () async {
        var dc1 = await newCommander();
        var dc2 = await newCommander();

        var first = await failingConfig(fail: false).run(dc1);
        expect(first.isReused, isFalse);

        await expectLater(failingConfig(fail: true).run(dc2), throwsStateError);

        // Still running for the run that started it:
        expect(await dc1.isContainerRunning(first.name), isTrue);
        expect(first.isRunning, isTrue);
      });
    });

    test('stopWhenProcessExits never removes a newer same-named container',
        () async {
      var dc = await newCommander();
      var name = 'docker_commander-test-$key';

      // A process to watch, exiting soon:
      var watched = await Process.start('sleep', ['8']);

      var old = await dc.run(
        'alpine',
        containerName: name,
        // Prints something: a run is ready on its first output.
        imageArgs: ['sh', '-c', 'echo started; sleep 600'],
        options: DockerRunOptions(
            stopWhenProcessExits: watched.pid, labels: {testLabel: key}),
      );
      expect(old, isNotNull);

      // The container is gone (stopped by hand) and its name is taken by
      // another one before the watched process exits:
      await docker(['rm', '-f', name]);
      await old!.waitExit();

      var newer = await dc.run(
        'alpine',
        containerName: name,
        imageArgs: ['sh', '-c', 'echo started; sleep 600'],
        options: DockerRunOptions(labels: {testLabel: key}),
      );
      expect(newer, isNotNull);

      await watched.exitCode;
      // The watcher checks every second:
      await Future.delayed(Duration(seconds: 4));

      expect(await dc.isContainerRunning(name), isTrue);
      expect(await docker(['container', 'inspect', '-f', '{{.Id}}', name]),
          equals(newer!.id));
    }, testOn: '!windows');

    /// Runs a shared `alpine` container named [name], removed when the
    /// process [watchedPid] exits.
    Future<DockerContainer?> runNamedWatched(
            DockerCommander dc, String name, int watchedPid) =>
        dc.run(
          'alpine',
          containerName: name,
          imageArgs: ['sh', '-c', 'echo started; sleep 600'],
          options: DockerRunOptions(
              reuse: true,
              stopWhenProcessExits: watchedPid,
              labels: {testLabel: key}),
        );

    test(
        'explicit name, another process (running): attaches instead of '
        'refusing it', () async {
      var dc1 = await newCommander();
      var dc2 = await newCommander();
      var name = 'docker_commander-test-$key';

      // Two processes, as two consecutive `dart test` runs would be:
      var owner = await Process.start('sleep', ['60']);
      var other = await Process.start('sleep', ['60']);

      try {
        var first = await runNamedWatched(dc1, name, owner.pid);
        expect(first!.isReused, isFalse);

        // The `pid` isn't part of the configuration with an explicit name:
        var second = await runNamedWatched(dc2, name, other.pid);
        expect(second!.isReused, isTrue);
        expect(second.id, equals(first.id));
        expect(await dc2.isContainerRunning(name), isTrue);
      } finally {
        owner.kill();
        other.kill();
        await owner.exitCode;
        await other.exitCode;
      }
    }, testOn: '!windows');

    test(
        'explicit name, another process (gone): removes its container and '
        'starts a new one', () async {
      var dc1 = await newCommander();
      var dc2 = await newCommander();
      var name = 'docker_commander-test-$key';

      var owner = await Process.start('sleep', ['60']);
      var other = await Process.start('sleep', ['60']);

      try {
        var first = await runNamedWatched(dc1, name, owner.pid);
        expect(first!.isReused, isFalse);

        // The previous process exits: its container is still there (its
        // watcher checks every second), about to be removed. Not attached
        // to (it would be removed under this run): replaced.
        owner.kill();
        await owner.exitCode;

        var second = await runNamedWatched(dc2, name, other.pid);
        expect(second!.isReused, isFalse);
        expect(second.id, isNot(equals(first.id)));

        // The previous process's watcher doesn't remove the new one:
        await Future.delayed(Duration(seconds: 3));
        expect(await dc2.isContainerRunning(name), isTrue);
        expect(await docker(['container', 'inspect', '-f', '{{.Id}}', name]),
            equals(second.id));
      } finally {
        owner.kill();
        other.kill();
        await owner.exitCode;
        await other.exitCode;
      }
    }, testOn: '!windows');

    /// Starts `docker_commander_reaper_child.dart`, which starts a container
    /// with `stopWhenProcessExits` set to its own `pid`. Returns the
    /// child process, the container name and the child `pid`.
    Future<(Process, String, int)> startChild(
        {required bool shared, required bool waitKill}) async {
      var process = await Process.start(Platform.resolvedExecutable, [
        'test/docker_commander_reaper_child.dart',
        key,
        shared ? 'shared' : 'foreground',
        waitKill ? 'wait' : 'exit',
      ]);

      process.stderr
          .transform(utf8.decoder)
          .listen((s) => _log.info('[child stderr] $s'));

      String? containerName;
      int? childPid;

      await for (var line in process.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())) {
        _log.info('[child] $line');
        if (line.startsWith('CONTAINER:')) {
          containerName = line.substring('CONTAINER:'.length);
        } else if (line.startsWith('PID:')) {
          childPid = int.parse(line.substring('PID:'.length));
          break;
        }
      }

      expect(containerName, isNotNull);
      expect(childPid, isNotNull);
      return (process, containerName!, childPid!);
    }

    /// Waits until no container of this test exists (running or not).
    Future<bool> waitContainersGone(DockerCommander dc,
        {Duration timeout = const Duration(seconds: 20)}) async {
      var deadline = DateTime.now().add(timeout);
      while (DateTime.now().isBefore(deadline)) {
        var names = await dc.listContainersByLabel({testLabel: key});
        if (names != null && names.isEmpty) return true;
        await Future.delayed(Duration(milliseconds: 250));
      }
      return false;
    }

    test('stopWhenProcessExits: the process exits (shared container)',
        () async {
      var dc = await newCommander();

      var (process, name, _) = await startChild(shared: true, waitKill: false);
      expect(name, startsWith('docker_commander-shared-'));

      expect(await process.exitCode, equals(0));

      var t0 = DateTime.now();
      expect(await waitContainersGone(dc), isTrue);
      _log.info('Removed ${DateTime.now().difference(t0).inMilliseconds}ms '
          'after the process exit');
    });

    test('stopWhenProcessExits: the process is killed (kill -9)', () async {
      var dc = await newCommander();

      var (process, name, childPid) =
          await startChild(shared: false, waitKill: true);

      // Still there while the process lives:
      await Future.delayed(Duration(seconds: 2));
      expect(await dc.isContainerRunning(name), isTrue);

      expect(Process.killPid(childPid, ProcessSignal.sigkill), isTrue);
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;

      var t0 = DateTime.now();
      expect(await waitContainersGone(dc), isTrue);
      _log.info('Removed ${DateTime.now().difference(t0).inMilliseconds}ms '
          'after kill -9');
    }, testOn: '!windows');
  }, skip: !dockerRunning);

  group('Readiness with server settings', () {
    late DockerCommander dockerCommander;

    setUp(() async {
      dockerCommander = DockerCommander(DockerHostLocal());
      await dockerCommander.initialize();
    });

    tearDown(() async {
      await dockerCommander.cleanupSession();
      await dockerCommander.close();
    });

    test('PostgreSQL: port and listen_addresses from settings', () async {
      var config = PostgreSQLContainerConfig(
        ephemeral: true,
        // Another port, and no TCP at all: only the Unix socket.
        settings: {'port': '6543', 'listen_addresses': ''},
      );
      expect(config.serverPort, equals(6543));

      var c = await config.run(dockerCommander);
      expect(await c.waitReadyForConnections(timeout: Duration(seconds: 5)),
          isTrue);
      expect(await c.runSQL('SELECT 1 AS one'), contains('one'));
      expect(await c.listDatabases(), contains('postgres'));
    });

    /// Runs [body] and returns the messages logged meanwhile (any logger,
    /// any level).
    Future<List<String>> captureLogs(Future<void> Function() body) async {
      var messages = <String>[];
      var subscription =
          Logger.root.onRecord.listen((r) => messages.add(r.message));
      try {
        await body();
      } finally {
        await subscription.cancel();
      }
      return messages;
    }

    test('PostgreSQL: socket moved by settings; no password in logs', () async {
      const password = 'pg-S3cret-7f1d';

      var logs = await captureLogs(() async {
        var c = await PostgreSQLContainerConfig(
          ephemeral: true,
          pgPassword: password,
          // The first socket in another directory, and no TCP. The image's
          // entrypoint only knows the default directory: kept second.
          settings: {
            'unix_socket_directories': '/tmp,/var/run/postgresql',
            'listen_addresses': '',
          },
        ).run(dockerCommander);

        // Without the default socket, a command that doesn't follow the
        // settings (no `-h /tmp`) fails:
        expect(
            await c.execAndWaitExit(
                'sh', ['-c', 'rm /var/run/postgresql/.s.PGSQL.5432']),
            equals(0));

        expect(await c.runSQL('SELECT 1 AS one'), contains('one'));
        expect(await c.psqlCMD('SELECT 2 AS two'), contains('two'));
        expect(await c.createDatabase('db_s'), isTrue);
        expect(await c.listDatabases(), contains('db_s'));
        expect(
            await c.runSQLScript('CREATE TABLE t (id int);', database: 'db_s'),
            isNotNull);
        expect(await c.dropDatabase('db_s'), isTrue);
      });

      expect(logs, isNotEmpty);
      expect(logs.where((m) => m.contains(password)), isEmpty);
    });

    test('MySQL: socket moved by settings; no password in logs', () async {
      const password = 'my-S3cret-9c2e';

      var logs = await captureLogs(() async {
        var c = await MySQLContainerConfig(
          ephemeral: true,
          dbPassword: password,
          settings: {'socket': '/tmp/mysqld-test.sock'},
        ).run(dockerCommander);

        expect(await c.listDatabases(), contains('mydb'));
        expect(await c.createDatabase('db_s'), isTrue);
        expect(await c.runSQL('SELECT 7 AS seven', database: 'db_s'),
            contains('7'));
        expect(await c.dropDatabase('db_s'), isTrue);
      });

      expect(logs, isNotEmpty);
      expect(logs.where((m) => m.contains(password)), isEmpty);
    });

    // With an init process, PID 1 is `/sbin/docker-init --
    // docker-entrypoint.sh ...` for the container's whole life: readiness
    // must not take it for the entrypoint still running.
    test('PostgreSQL: with an init process (`--init`)', () async {
      var sw = Stopwatch()..start();
      var c = await PostgreSQLContainerConfig(
        ephemeral: true,
        options: DockerRunOptions(init: true),
      ).run(dockerCommander);

      expect(
          await c.execAndWaitExit(
              'sh', ['-c', 'grep -q docker-init /proc/1/cmdline']),
          equals(0),
          reason: 'PID 1 is the init process');
      expect(sw.elapsed, lessThan(defaultReadyForConnectionsTimeout));
      expect(await c.runSQL('SELECT 1 AS one'), contains('one'));
    });

    test('MySQL: with an init process (`--init`)', () async {
      var sw = Stopwatch()..start();
      var c = await MySQLContainerConfig(
        ephemeral: true,
        options: DockerRunOptions(init: true),
      ).run(dockerCommander);

      expect(sw.elapsed, lessThan(defaultReadyForConnectionsTimeout));
      expect(await c.listDatabases(), contains('mydb'));
    });

    test('MySQL: port from settings', () async {
      var c = await MySQLContainerConfig(
        ephemeral: true,
        settings: {'port': '3307'},
      ).run(dockerCommander);

      expect(await c.waitReadyForConnections(timeout: Duration(seconds: 5)),
          isTrue);
      expect(await c.listDatabases(), contains('mydb'));
    });
  }, skip: !dockerRunning);

  group('Multiple databases', () {
    late DockerCommander dockerCommander;

    setUp(() async {
      dockerCommander = DockerCommander(DockerHostLocal());
      await dockerCommander.initialize();
    });

    tearDown(() async {
      await dockerCommander.cleanupSession();
      await dockerCommander.close();
    });

    test('PostgreSQL', () async {
      var c = await PostgreSQLContainerConfig(hostPort: 0, ephemeral: true)
          .run(dockerCommander);

      expect(await c.createDatabase('db_a'), isTrue);
      expect(await c.createDatabase('db_a'), isFalse, reason: 'exists');
      expect(await c.databaseExists('db_a'), isTrue);
      expect(await c.databaseExists('db_none'), isFalse);
      expect(await c.listDatabases(), containsAll(['postgres', 'db_a']));

      expect(
          await c.runSQLScript(
              'CREATE TABLE t (id int);\nINSERT INTO t VALUES (7);',
              database: 'db_a'),
          isNotNull);
      expect(
          await c.runSQL('SELECT id FROM t', database: 'db_a'), contains('7'));
      // Not in the config's database:
      expect(await c.runSQL('SELECT id FROM t'), isNull);

      // A copy of `db_a`, schema and data:
      expect(await c.createDatabase('db_b', template: 'db_a'), isTrue);
      expect(
          await c.runSQL('SELECT id FROM t', database: 'db_b'), contains('7'));

      // An open connection to `db_b`. Not awaited: `exec` completes on the
      // first output (or the exit), and `pg_sleep` prints nothing.
      var sleeper = c.exec('env', [
        'PGPASSWORD=postgres',
        'psql',
        '-U',
        'postgres',
        '-d',
        'db_b',
        '-c',
        'SELECT pg_sleep(60)',
      ]);

      var connected = false;
      for (var i = 0; i < 50 && !connected; ++i) {
        var count =
            await c.runSQL("SELECT 'n=' || count(*) FROM pg_stat_activity "
                "WHERE datname = 'db_b'");
        connected = count != null && !count.contains('n=0');
        if (!connected) await Future.delayed(Duration(milliseconds: 100));
      }
      expect(connected, isTrue);

      expect(await c.dropDatabase('db_b'), isFalse, reason: 'in use');
      expect(await c.dropDatabase('db_b', force: true), isTrue);
      expect(await c.databaseExists('db_b'), isFalse);
      // Its connection was closed:
      expect(await (await sleeper)!.waitExit(), isNot(equals(0)));

      expect(await c.dropDatabase('db_a'), isTrue);
      expect(await c.dropDatabase('db_a'), isTrue, reason: 'IF EXISTS');
      expect(await c.listDatabases(), isNot(contains('db_a')));

      // A copy of the config's database (`postgres`): the commands then
      // connect to another database (`template1`), not to the template.
      expect(
          await c.runSQL('CREATE TABLE t0 (id int); INSERT INTO t0 VALUES (9)'),
          isNotNull);
      expect(await c.createDatabase('db_copy', template: c.config.pgDatabase),
          isTrue);
      expect(await c.runSQL('SELECT id FROM t0', database: 'db_copy'),
          contains('9'));
      expect(await c.dropDatabase('db_copy'), isTrue);
      expect(await c.databaseExists('db_copy'), isFalse);

      // The command is passed as is, never through a shell:
      expect(
          await c.psqlCMD(r"SELECT 'a$HOME`b`' AS v"), contains(r'a$HOME`b`'));

      await expectLater(c.createDatabase('db-a'), throwsArgumentError);
      await expectLater(
          c.createDatabase('db_c', template: 'x"y'), throwsArgumentError);
      await expectLater(
          c.runSQL('SELECT 1', database: r'x;rm -rf /'), throwsArgumentError);
      await expectLater(
          c.runSQLScript('SELECT 1', database: 'a b'), throwsArgumentError);
    });

    test('PostgreSQL: a config database named `my-app`', () async {
      var c = await PostgreSQLContainerConfig(
              hostPort: 0, ephemeral: true, pgDatabase: 'my-app')
          .run(dockerCommander);

      // Its own database, as any database parameter (quoted identifier):
      expect(await c.databaseExists('my-app'), isTrue);
      expect(
          await c.runSQLScript(
              'CREATE TABLE t (id int);\nINSERT INTO t VALUES (5);',
              database: 'my-app'),
          isNotNull);
      expect(await c.runSQL('SELECT id FROM t', database: 'my-app'),
          contains('5'));

      // A template: a copy of it, schema and data.
      expect(await c.createDatabase('test_a', template: 'my-app'), isTrue);
      expect(await c.runSQL('SELECT id FROM t', database: 'test_a'),
          contains('5'));

      expect(await c.dropDatabase('test_a'), isTrue);
      expect(await c.databaseExists('test_a'), isFalse);

      // A new database still takes the strict names; unsafe names are
      // still refused where an existing one is expected:
      await expectLater(c.createDatabase('my-copy'), throwsArgumentError);
      await expectLater(
          c.createDatabase('test_b', template: 'my"app'), throwsArgumentError);
      await expectLater(c.databaseExists("my-app'--"), throwsArgumentError);
      await expectLater(c.dropDatabase('-x'), throwsArgumentError);
    });

    test('MySQL', () async {
      var c = await MySQLContainerConfig(hostPort: 0, ephemeral: true)
          .run(dockerCommander);

      expect(await c.createDatabase('db_a'), isTrue);
      expect(await c.createDatabase('db_a'), isFalse, reason: 'exists');
      expect(await c.databaseExists('db_a'), isTrue);
      expect(await c.databaseExists('db_none'), isFalse);

      var databases = await c.listDatabases();
      expect(databases, containsAll(['mydb', 'db_a']));
      expect(databases, isNot(contains('mysql')));

      expect(
          await c.runSQL('CREATE TABLE t (id int); INSERT INTO t VALUES (7);',
              database: 'db_a'),
          isNotNull);
      expect(
          await c.runSQL('SELECT id FROM t', database: 'db_a'), contains('7'));
      // Not in the config's database:
      expect(await c.runSQL('SELECT id FROM t'), isNull);

      await expectLater(
          c.createDatabase('db_b', template: 'db_a'), throwsUnsupportedError);

      // An open connection to `db_a`, holding a lock on `t`. Not awaited:
      // `exec` completes on the first output (or the exit), and `mysql`
      // prints when done.
      var sleeper = c.exec('env', [
        'MYSQL_PWD=mypass',
        'mysql',
        '-uroot',
        '-D',
        'db_a',
        '-e',
        'BEGIN; SELECT * FROM t FOR UPDATE; SELECT SLEEP(60);',
      ]);

      var connected = false;
      for (var i = 0; i < 50 && !connected; ++i) {
        var count = await c.runSQL(
            "SELECT CONCAT('n=', COUNT(*)) FROM information_schema.processlist "
            "WHERE db = 'db_a' AND info LIKE 'SELECT SLEEP%'");
        connected = count != null && !count.contains('n=0');
        if (!connected) await Future.delayed(Duration(milliseconds: 100));
      }
      expect(connected, isTrue);

      expect(await c.dropDatabase('db_a', force: true), isTrue);
      expect(await c.databaseExists('db_a'), isFalse);
      // Its connection was killed:
      expect(await (await sleeper)!.waitExit(), isNot(equals(0)));

      // The command is passed as is, never through a shell:
      expect(
          await c.mysqlCMD(r"SELECT 'a$HOME`b`' AS v"), contains(r'a$HOME`b`'));

      await expectLater(c.createDatabase('db-a'), throwsArgumentError);
      await expectLater(
          c.runSQL('SELECT 1', database: r'x;rm -rf /'), throwsArgumentError);

      // An existing database named like a config's (`my-app`): referred to
      // as a quoted identifier (backticks) and in literals.
      expect(await c.runSQL('CREATE DATABASE `my-app`'), isNotNull);
      expect(await c.databaseExists('my-app'), isTrue);
      expect(
          await c.runSQL('CREATE TABLE t (id int); INSERT INTO t VALUES (3);',
              database: 'my-app'),
          isNotNull);
      expect(await c.runSQL('SELECT id FROM t', database: 'my-app'),
          contains('3'));
      expect(await c.dropDatabase('my-app', force: true), isTrue);
      expect(await c.databaseExists('my-app'), isFalse);
    });
  }, skip: !dockerRunning);

  test('A stopped shared container: what a run does with it', () {
    StoppedSharedContainerAction action(String status,
            {required bool hasExplicitName, required bool autoRemove}) =>
        stoppedSharedContainerAction(status,
            hasExplicitName: hasExplicitName, autoRemove: autoRemove);

    // Kept on purpose (explicit name, no `--rm`): started again if
    // `exited`; a `dead` one is refused, never removed (its data is kept).
    expect(action('exited', hasExplicitName: true, autoRemove: false),
        StoppedSharedContainerAction.start);
    expect(action('dead', hasExplicitName: true, autoRemove: false),
        StoppedSharedContainerAction.refuseDead);

    // With `--rm`: Docker removes it.
    for (var status in ['exited', 'dead']) {
      for (var explicit in [true, false]) {
        expect(action(status, hasExplicitName: explicit, autoRemove: true),
            StoppedSharedContainerAction.waitRemoval,
            reason: '$status, explicit name: $explicit');
      }
    }

    // A generated name and no `--rm`: a leftover, removed.
    expect(action('exited', hasExplicitName: false, autoRemove: false),
        StoppedSharedContainerAction.remove);
    expect(action('dead', hasExplicitName: false, autoRemove: false),
        StoppedSharedContainerAction.remove);

    expect(() => action('running', hasExplicitName: true, autoRemove: false),
        throwsArgumentError);
  });

  test('Database container configs reject unsafe names', () {
    const unsafe = ['x;touch /tmp/p', r'a$(id)', "a'b", 'a b', '', '-x'];
    for (var name in unsafe) {
      expect(() => PostgreSQLContainerConfig(pgDatabase: name),
          throwsArgumentError,
          reason: 'pgDatabase: $name');
      expect(() => PostgreSQLContainerConfig(pgUser: name), throwsArgumentError,
          reason: 'pgUser: $name');
      expect(() => MySQLContainerConfig(dbName: name), throwsArgumentError,
          reason: 'dbName: $name');
      expect(() => MySQLContainerConfig(dbUser: name), throwsArgumentError,
          reason: 'dbUser: $name');
    }

    // Laxer than the names of `createDatabase`:
    expect(PostgreSQLContainerConfig(pgDatabase: 'my-app.db', pgUser: 'app-1'),
        isNotNull);
    expect(
        MySQLContainerConfig(dbName: 'my-app', dbUser: 'app.user'), isNotNull);
  });
}

/// An `alpine` container config whose [initializeContainer] throws when
/// [fail] is `true`, as a database config does when its server never
/// accepts connections. Used by the "initialization failure" tests.
class _InitFailingConfig extends DockerContainerConfig<DockerContainer> {
  final bool fail;

  /// How long [initializeContainer] takes before failing (or succeeding):
  /// lets another run attach to the container meanwhile.
  final Duration? initializeDelay;

  _InitFailingConfig({required this.fail, this.initializeDelay, super.options})
      : super('alpine',
            imageArgs: ['sh', '-c', 'echo started; sleep 600'],
            stdoutReadyFunction: (output, data) => true);

  @override
  Future<bool> initializeContainer(DockerContainer dockerContainer) async {
    if (initializeDelay != null) await Future.delayed(initializeDelay!);
    if (fail) throw StateError('Initialization failed (test)');
    return true;
  }
}
