@Timeout(Duration(minutes: 2))
@TestOn('vm')
import 'dart:async';
import 'dart:io';

import 'package:docker_commander/docker_commander_vm.dart';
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
    /// --follow <name>`), and their `docker wait <id>`.
    Future<List<String>> serverRunnerProcesses(String name, String id) async {
      var result = await Process.run('ps', ['-ax', '-o', 'command']);
      return '${result.stdout}'
          .split('\n')
          .where((l) =>
              (l.contains('logs --follow') && l.contains(name)) ||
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
  }, skip: !dockerRunning);
}
