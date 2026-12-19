@Timeout(Duration(minutes: 3))
@TestOn('vm')
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:docker_commander/docker_commander_vm.dart';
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

      // An attached runner: released, the container keeps running.
      expect(await second.stop(), isTrue);
      await second.waitExit();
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

      await expectLater(c.createDatabase('db-a'), throwsArgumentError);
      await expectLater(
          c.createDatabase('db_c', template: 'x"y'), throwsArgumentError);
      await expectLater(
          c.runSQL('SELECT 1', database: r'x;rm -rf /'), throwsArgumentError);
      await expectLater(
          c.runSQLScript('SELECT 1', database: 'a b'), throwsArgumentError);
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

      await expectLater(c.createDatabase('db-a'), throwsArgumentError);
      await expectLater(
          c.runSQL('SELECT 1', database: r'x;rm -rf /'), throwsArgumentError);
    });
  }, skip: !dockerRunning);
}
