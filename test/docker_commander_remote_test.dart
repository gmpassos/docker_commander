@Timeout(Duration(minutes: 2))
@TestOn('vm')
import 'dart:async';
import 'dart:convert';
import 'dart:io' hide HttpClient;

import 'package:docker_commander/docker_commander_vm.dart';
import 'package:logging/logging.dart';
import 'package:mercury_client/mercury_client.dart';
import 'package:test/test.dart';

import 'docker_commander_test_basics.dart';
import 'logger_config.dart';

Future<void> main() async {
  configureLogger();

  var dockerRunning = await DockerHost.isDaemonRunning(DockerHostLocal());

  var usedPorts = <int>{};

  Future<int> preSetup() async {
    // A server per test (closed by the test), so one port per test:
    for (var listenPort = 8090; listenPort <= 8129; ++listenPort) {
      if (usedPorts.contains(listenPort)) continue;

      try {
        var authenticationTable = AuthenticationTable({'admin': '123'});

        var hostServer = DockerHostServer(
            (user, pass) async => authenticationTable.checkPassword(user, pass),
            listenPort);

        await hostServer.startAndWait();

        usedPorts.add(listenPort);

        await Future.delayed(Duration(seconds: 1));

        return listenPort;
      } catch (e) {
        usedPorts.add(listenPort);
        print(e);
      }
    }

    return 0;
  }

  DockerHost remoteHost(int listenPort) =>
      DockerHostRemote('localhost', listenPort,
          username: 'admin', password: '123');

  doBasicTests(dockerRunning, remoteHost, preSetup);

  doRunOptionsTests(dockerRunning, remoteHost, preSetup);

  group('Remote shared runners', () {
    /// The processes (command lines) on this machine following the
    /// container [name] (or [id]): the server's runners (`docker logs
    /// --follow <id>`, or, for the one that started it, its `docker run
    /// --sig-proxy=false ... --name <name>`), and their `docker wait <id>`.
    Future<List<String>> serverRunnerProcesses(String name, String id) async {
      var result = await Process.run('ps', ['-ax', '-o', 'command']);
      return '${result.stdout}'
          .split('\n')
          .where((l) =>
              (l.contains('logs --follow') &&
                  (l.contains(id) || l.contains(name))) ||
              (l.contains('run --sig-proxy=false') && l.contains(name)) ||
              (l.contains(' wait ') && l.contains(id)))
          .toList();
    }

    test('release reaches the server', () async {
      var listenPort = await preSetup();
      var dockerCommander = DockerCommander(remoteHost(listenPort));
      await dockerCommander.initialize();

      var container = await dockerCommander.run(
        'alpine',
        imageArgs: ['sh', '-c', 'echo started; sleep 600'],
        options: DockerRunOptions(reuse: true, labels: {
          'docker_commander.test': 'remote-release-${dockerCommander.session}'
        }),
      );
      expect(container, isNotNull);
      var name = container!.name;
      var id = container.id!;

      try {
        // The server follows it (logs and `docker wait`):
        expect(await serverRunnerProcesses(name, id), hasLength(2));

        expect(await container.release(), isTrue);
        expect(await dockerCommander.isContainerRunning(name), isTrue);

        // The server no longer follows it:
        var deadline = DateTime.now().add(Duration(seconds: 10));
        var processes = await serverRunnerProcesses(name, id);
        while (processes.isNotEmpty && DateTime.now().isBefore(deadline)) {
          await Future.delayed(Duration(milliseconds: 200));
          processes = await serverRunnerProcesses(name, id);
        }
        expect(processes, isEmpty);
      } finally {
        expect(await container.stop(force: true, timeout: Duration(seconds: 1)),
            isTrue);
        await dockerCommander.close();
      }
    }, testOn: '!windows');

    test('an attached remote runner waits for its ready output', () async {
      var listenPort = await preSetup();
      var dc1 = DockerCommander(remoteHost(listenPort));
      await dc1.initialize();
      var dc2 = DockerCommander(remoteHost(listenPort));
      await dc2.initialize();

      var label = 'remote-ready-${dc1.session}';

      // Ready only after 4 seconds:
      Future<DockerContainer?> runShared(DockerCommander dc) => dc.run(
            'alpine',
            imageArgs: [
              'sh',
              '-c',
              'echo starting; sleep 4; echo ready-marker; sleep 600'
            ],
            options: DockerRunOptions(
                reuse: true, labels: {'docker_commander.test': label}),
            stdoutReadyFunction: (output, data) =>
                '$data'.contains('ready-marker'),
          );

      Future<String> docker(List<String> args) async =>
          '${(await Process.run('docker', args)).stdout}'.trim();

      DockerContainer? first;
      DockerContainer? second;
      try {
        var sw = Stopwatch()..start();
        var firstFuture = runShared(dc1);

        // Attaches while the container runs, but before its ready output:
        var name = '';
        while (sw.elapsed < Duration(seconds: 20)) {
          name = await docker([
            'ps',
            '--filter',
            'label=docker_commander.test=$label',
            '--filter',
            'status=running',
            '--format',
            '{{.Names}}'
          ]);
          if (name.isNotEmpty) break;
          await Future.delayed(Duration(milliseconds: 100));
        }
        expect(name, isNotEmpty);
        expect(sw.elapsed, lessThan(Duration(seconds: 3)));

        second = await runShared(dc2);
        expect(second!.isReused, isTrue);
        // Not ready at once: its ready function waited for the output.
        expect(sw.elapsed, greaterThanOrEqualTo(Duration(seconds: 4)));
        expect(second.stdout!.asString, contains('ready-marker'));

        first = await firstFuture;
        expect(first!.isReused, isFalse);
      } finally {
        await (first ?? second)
            ?.stop(force: true, timeout: Duration(seconds: 1));
        await dc2.close();
        await dc1.close();
      }
    });

    test('an attached remote runner sees the ready line of a long log',
        () async {
      var listenPort = await preSetup();
      var dc1 = DockerCommander(remoteHost(listenPort));
      await dc1.initialize();
      var dc2 = DockerCommander(remoteHost(listenPort));
      await dc2.initialize();

      var label = 'remote-long-log-${dc1.session}';
      const outputLimit = 20;

      // The ready line, then 3 times `outputLimit` lines: replaying the
      // whole log would push the ready line out of the server runner's
      // buffer (`outputLimit` entries) before the client's first sync.
      Future<DockerContainer?> runShared(DockerCommander dc,
              {OutputReadyFunction? stdoutReadyFunction}) =>
          dc.run(
            'alpine',
            imageArgs: [
              'sh',
              '-c',
              'echo ready-marker; '
                  'for i in \$(seq 1 ${outputLimit * 3}); do echo line-\$i; done; '
                  'sleep 600'
            ],
            options: DockerRunOptions(
                reuse: true, labels: {'docker_commander.test': label}),
            outputLimit: outputLimit,
            stdoutReadyFunction: stdoutReadyFunction,
          );

      DockerContainer? first;
      DockerContainer? second;
      try {
        // Without a ready function: the run that starts the container
        // follows its `docker run`, whose whole output also overflows the
        // server's buffer (not what this test is about).
        first = await runShared(dc1);
        expect(first!.isReused, isFalse);

        // The whole log written before the second client attaches:
        var deadline = DateTime.now().add(Duration(seconds: 10));
        while (DateTime.now().isBefore(deadline)) {
          var logs = await Process.run('docker', ['logs', first.id!]);
          if ('${logs.stdout}'.contains('line-${outputLimit * 3}\n')) break;
          await Future.delayed(Duration(milliseconds: 100));
        }

        // Without its ready line it would wait forever:
        second = await runShared(dc2,
                stdoutReadyFunction: (output, data) =>
                    '$data'.contains('ready-marker'))
            .timeout(Duration(seconds: 30));
        expect(second!.isReused, isTrue);
        var output = second.stdout!.asString;
        expect(output, contains('ready-marker'));
        // Only the head of the log is replayed (half the limit):
        expect(output, isNot(contains('line-${outputLimit * 3}\n')));
      } finally {
        await (first ?? second)
            ?.stop(force: true, timeout: Duration(seconds: 1));
        await dc2.close();
        await dc1.close();
      }
    });

    test(
        'an attached remote runner sees a STDOUT ready line after a noisy '
        'STDERR', () async {
      var listenPort = await preSetup();
      var dc1 = DockerCommander(remoteHost(listenPort));
      await dc1.initialize();
      var dc2 = DockerCommander(remoteHost(listenPort));
      await dc2.initialize();

      var label = 'remote-noisy-stderr-${dc1.session}';
      const outputLimit = 20;

      // 3 times `outputLimit` lines on STDERR, then the ready line on
      // STDOUT: STDERR's head (half the limit) fills first, and must not
      // stop the reading of STDOUT's.
      Future<DockerContainer?> runShared(DockerCommander dc,
              {OutputReadyFunction? stdoutReadyFunction}) =>
          dc.run(
            'alpine',
            imageArgs: [
              'sh',
              '-c',
              'for i in \$(seq 1 ${outputLimit * 3}); do echo err-\$i >&2; '
                  'done; echo ready-marker; sleep 600'
            ],
            options: DockerRunOptions(
                reuse: true, labels: {'docker_commander.test': label}),
            outputLimit: outputLimit,
            stdoutReadyFunction: stdoutReadyFunction,
          );

      DockerContainer? first;
      DockerContainer? second;
      try {
        first = await runShared(dc1);
        expect(first!.isReused, isFalse);

        // The whole log written before the second client attaches:
        var deadline = DateTime.now().add(Duration(seconds: 10));
        while (DateTime.now().isBefore(deadline)) {
          var logs = await Process.run('docker', ['logs', first.id!]);
          if ('${logs.stdout}'.contains('ready-marker')) break;
          await Future.delayed(Duration(milliseconds: 100));
        }

        // Without its ready line it would wait forever:
        second = await runShared(dc2,
                stdoutReadyFunction: (output, data) =>
                    '$data'.contains('ready-marker'))
            .timeout(Duration(seconds: 30));
        expect(second!.isReused, isTrue);
        expect(second.stdout!.asString, contains('ready-marker'));
      } finally {
        await (first ?? second)
            ?.stop(force: true, timeout: Duration(seconds: 1));
        await dc2.close();
        await dc1.close();
      }
    });

    test(
        'an attached remote runner: a quiet STDOUT bounds the read of a '
        'large STDERR log', () async {
      var listenPort = await preSetup();
      var dc1 = DockerCommander(remoteHost(listenPort));
      await dc1.initialize();
      var dc2 = DockerCommander(remoteHost(listenPort));
      await dc2.initialize();

      var label = 'remote-large-stderr-${dc1.session}';

      // As PostgreSQL logs: the ready line on STDOUT, then a large log on
      // STDERR (~2 MiB, past the 1 MiB bound), then one more STDOUT line.
      // STDOUT's head never fills: without a bound, the whole log would be
      // read on every attach.
      Future<DockerContainer?> runShared(DockerCommander dc,
              {OutputReadyFunction? stdoutReadyFunction}) =>
          dc.run(
            'alpine',
            imageArgs: [
              'sh',
              '-c',
              'echo ready-marker; '
                  'seq 1 200000 | sed "s/^/err-line-/" >&2; '
                  'echo late-marker; sleep 600'
            ],
            options: DockerRunOptions(
                reuse: true, labels: {'docker_commander.test': label}),
            stdoutReadyFunction: stdoutReadyFunction,
          );

      DockerContainer? first;
      DockerContainer? second;
      try {
        first = await runShared(dc1);
        expect(first!.isReused, isFalse);

        // The whole log written before the second client attaches:
        var deadline = DateTime.now().add(Duration(seconds: 30));
        while (DateTime.now().isBefore(deadline)) {
          var logs = await Process.run('docker', ['logs', first.id!]);
          if ('${logs.stdout}'.contains('late-marker')) break;
          await Future.delayed(Duration(milliseconds: 200));
        }

        second = await runShared(dc2,
                stdoutReadyFunction: (output, data) =>
                    '$data'.contains('ready-marker'))
            .timeout(Duration(seconds: 30));
        expect(second!.isReused, isTrue);
        var output = second.stdout!.asString;
        expect(output, contains('ready-marker'));
        // The read stopped at the bound (STDERR's head full, then 1 MiB),
        // before the end of the log: the last STDOUT line isn't replayed
        // (nor followed: it was written before the attach).
        expect(output, isNot(contains('late-marker')));
      } finally {
        await (first ?? second)
            ?.stop(force: true, timeout: Duration(seconds: 1));
        await dc2.close();
        await dc1.close();
      }
    });

    test('the server ignores a client\'s stopWhenProcessExits', () async {
      var listenPort = await preSetup();
      // Initializes the server's local host:
      var dockerCommander = DockerCommander(remoteHost(listenPort));
      await dockerCommander.initialize();

      // A process that no longer exists: a watcher for it would remove the
      // container about a second after its start.
      var gone = await Process.start('true', []);
      await gone.exitCode;

      // A client that doesn't refuse it (`DockerHostRemote` does), sending
      // the `run` request as `DockerHostRemote` does:
      var baseURL = 'http://localhost:$listenPort/';
      var auth = await HttpClient(baseURL)
          .getJSON('/auth', authorization: BasicCredential('admin', '123'));
      var client = HttpClient(baseURL)
        ..authorization =
            Authorization.fromCredential(BearerCredential.fromJSONToken(auth)!);

      var label = 'remote-stop-when-${dockerCommander.session}';
      var response = await client.getJSON('run', parameters: {
        'image': 'alpine',
        'imageArgs': jsonEncode(['sh', '-c', 'echo started; sleep 600']),
        'cleanContainer': 'true',
        'options': jsonEncode({
          'stopWhenProcessExits': gone.pid,
          'labels': {'docker_commander.test': label},
        }),
        'outputAsLines': 'true',
      }) as Map?;
      expect(response, isNotNull);
      var id = response!['id'] as String;

      try {
        // The watcher checks every second:
        await Future.delayed(Duration(seconds: 4));
        var state = await Process.run(
            'docker', ['container', 'inspect', '-f', '{{.State.Running}}', id]);
        expect('${state.stdout}'.trim(), equals('true'));
      } finally {
        await Process.run('docker', ['rm', '-f', id]);
        await dockerCommander.close();
      }
    }, testOn: '!windows');

    test('a failed request logs no secrets', () async {
      const secret = 'remote-S3cret-41ab';

      var listenPort = await preSetup();
      var dockerCommander = DockerCommander(remoteHost(listenPort));
      await dockerCommander.initialize();

      // The name taken by a container of another configuration: the
      // server's `run` throws, and logs the failed request.
      var name = 'docker_commander-test-conflict-${dockerCommander.session}';
      var occupier = await Process.run('docker',
          ['run', '-d', '--rm', '--name', name, 'alpine', 'sleep', '600']);
      expect(occupier.exitCode, equals(0));

      var messages = <String>[];
      var subscription = Logger.root.onRecord
          .listen((r) => messages.add('${r.message} ${r.error ?? ''}'));

      try {
        try {
          await dockerCommander.run(
            'alpine',
            containerName: name,
            imageArgs: ['sh', '-c', 'echo started; sleep 600'],
            environment: {'DB_PASSWORD': secret},
            options: DockerRunOptions(reuse: true),
          );
        } catch (_) {
          // The request fails; only its logs matter here.
        }

        expect(messages.where((m) => m.contains('Error processing request')),
            isNotEmpty);
        expect(messages.where((m) => m.contains(secret)), isEmpty);
      } finally {
        await subscription.cancel();
        await Process.run('docker', ['rm', '-f', name]);
        await dockerCommander.close();
      }
    });
  }, skip: !dockerRunning);
}
