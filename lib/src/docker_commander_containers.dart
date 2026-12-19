import 'dart:math' show Random;

import 'package:logging/logging.dart';
import 'package:swiss_knife/swiss_knife.dart';
import 'package:version/version.dart';

import 'docker_commander_base.dart';
import 'docker_commander_commands.dart';
import 'docker_commander_host.dart';
import 'docker_commander_run_options.dart';

final _log = Logger('docker_commander/containers');

/// Base class for pre-configured containers.
class DockerContainerConfig<D extends DockerContainer> {
  final String image;
  final String? version;
  final List<String>? imageArgs;
  final String? name;
  final String? network;
  final String? hostname;
  final List<String>? ports;
  final List<int>? hostPorts;
  final List<int>? containerPorts;
  final Map<String, String>? environment;
  final Map<String, String>? volumes;
  final bool? cleanContainer;
  final int? outputLimit;
  final bool outputAsLines;
  final OutputReadyFunction? stdoutReadyFunction;
  final OutputReadyFunction? stderrReadyFunction;

  /// Further run options (tmpfs, labels, health check, resources...),
  /// merged over the other fields.
  final DockerRunOptions? options;

  DockerContainerConfig(
    this.image, {
    this.version,
    this.imageArgs,
    this.name,
    this.network,
    this.hostname,
    this.ports,
    this.hostPorts,
    this.containerPorts,
    this.environment,
    this.volumes,
    this.cleanContainer,
    this.outputLimit,
    this.outputAsLines = true,
    this.stdoutReadyFunction,
    this.stderrReadyFunction,
    this.options,
  });

  DockerContainerConfig copy({
    String? image,
    String? version,
    List<String>? imageArgs,
    String? name,
    String? network,
    String? hostname,
    List<String>? ports,
    List<int>? hostPorts,
    List<int>? containerPorts,
    Map<String, String>? environment,
    Map<String, String>? volumes,
    bool? cleanContainer,
    int? outputLimit,
    bool? outputAsLines,
    OutputReadyFunction? stdoutReadyFunction,
    OutputReadyFunction? stderrReadyFunction,
    DockerRunOptions? options,
  }) {
    return DockerContainerConfig<D>(
      image ?? this.image,
      version: version ?? this.version,
      imageArgs: imageArgs ?? this.imageArgs,
      name: name ?? this.name,
      network: network ?? this.network,
      hostname: hostname ?? this.hostname,
      ports: ports ?? this.ports,
      hostPorts: hostPorts ?? this.hostPorts,
      containerPorts: containerPorts ?? this.containerPorts,
      environment: environment ?? this.environment,
      volumes: volumes ?? this.volumes,
      cleanContainer: cleanContainer ?? this.cleanContainer,
      outputLimit: outputLimit ?? this.outputLimit,
      outputAsLines: outputAsLines ?? this.outputAsLines,
      stdoutReadyFunction: stdoutReadyFunction ?? this.stdoutReadyFunction,
      stderrReadyFunction: stderrReadyFunction ?? this.stderrReadyFunction,
      options: options ?? this.options,
    );
  }

  Future<D> run(DockerCommander dockerCommander,
      {String? name,
      String? network,
      String? hostname,
      List<int>? hostPorts,
      bool cleanContainer = true,
      int? outputLimit}) {
    var mappedPorts = ports?.toList();

    hostPorts ??= this.hostPorts;

    if (hostPorts != null &&
        containerPorts != null &&
        hostPorts.isNotEmpty &&
        containerPorts!.isNotEmpty) {
      mappedPorts ??= <String>[];

      var portsLength = Math.min(hostPorts.length, containerPorts!.length);

      for (var i = 0; i < portsLength; ++i) {
        var p1 = hostPorts[i];
        var p2 = containerPorts![i];
        mappedPorts.add('$p1:$p2');
      }

      mappedPorts = mappedPorts.toSet().toList();
    }

    var dockerContainer = dockerCommander.run(
      image,
      version: version,
      imageArgs: imageArgs,
      containerName: name ?? this.name,
      ports: mappedPorts,
      network: network ?? this.network,
      hostname: hostname ?? this.hostname,
      environment: environment,
      volumes: volumes,
      cleanContainer: cleanContainer,
      options: options,
      outputAsLines: outputAsLines,
      outputLimit: outputLimit ?? this.outputLimit,
      stdoutReadyFunction: stdoutReadyFunction,
      stderrReadyFunction: stderrReadyFunction,
      dockerContainerInstantiator: instantiateDockerContainer,
    );

    return dockerContainer.then((value) async {
      var d = value as D;
      try {
        await initializeContainer(d);
      } catch (_) {
        await _stopAfterFailedInitialize(d);
        rethrow;
      }
      return d;
    });
  }

  /// Called by [run] when [initializeContainer] throws (e.g. a database
  /// not accepting connections in time): the caller gets no container to
  /// stop, so a container left running would hold its ports (and, with
  /// `--rm`, never be removed).
  /// - Not shared: stopped.
  /// - Shared ([DockerContainer.isShared]), whether this run started it or
  ///   attached to it: only released, never stopped here. Other runs (in
  ///   this or other processes) may already be attached to it: a container
  ///   without a Docker healthcheck is `running`, and attachable, right
  ///   after `docker run -d`, before the run that started it finishes
  ///   initializing it. A shared container left running is removed by its
  ///   [DockerRunOptions.stopWhenProcessExits] watcher, or by an explicit
  ///   `stop(force: true)`.
  /// Errors are logged, not thrown: the initialization error is the one
  /// reported.
  Future<void> _stopAfterFailedInitialize(D dockerContainer) async {
    try {
      if (dockerContainer.isShared) {
        await dockerContainer.release();
      } else {
        await dockerContainer.stop(force: true);
      }
    } catch (e, s) {
      _log.warning(
          "Can't stop container `${dockerContainer.name}` after its "
          'initialization failed',
          e,
          s);
    }
  }

  D? instantiateDockerContainer(DockerRunner runner) => null;

  Future<bool> initializeContainer(D dockerContainer) async => false;
}

/// PostgreSQL pre-configured container.
class PostgreSQLContainerConfig
    extends DockerContainerConfig<PostgreSQLContainer> {
  /// The `tmpfs` mount holding the data directory of an [ephemeral]
  /// container.
  static const String ephemeralDataMount = '/var/lib/postgresql/ephemeral';

  /// The runtime settings of an [ephemeral] container: no waiting on disk
  /// writes.
  static const Map<String, String> ephemeralSettings = {
    'fsync': 'off',
    'synchronous_commit': 'off',
    'full_page_writes': 'off',
  };

  /// Postgres DB username.
  String pgUser;

  /// Postgres DB password.
  String pgPassword;

  /// Postgres DB name.
  String pgDatabase;

  /// Runtime Postgres configuration: `-c port=$postgresPort`
  int? postgresPort;

  /// Runtime Postgres configuration: `-c max_connections=$maxConnections`
  int? maxConnections;

  /// Runtime Postgres configuration: `-c log_statement=$logStatement`
  String? logStatement;

  /// Further runtime settings, each passed as `-c key=value`.
  final Map<String, String>? settings;

  /// Arguments to `initdb`, through `POSTGRES_INITDB_ARGS`.
  final String? initdbArgs;

  /// A throwaway database, for tests: durability off
  /// ([ephemeralSettings]), `initdb --no-sync`, and the data directory in
  /// memory ([ephemeralDataMount]). Its data is lost when the container
  /// stops.
  final bool ephemeral;

  /// - [hostPort]: `0` publishes on a free host port chosen by Docker
  ///   (see [DockerContainer.hostPortFor]).
  /// - [extraEnvironment]: more environment variables, which can override
  ///   the ones set by this config.
  PostgreSQLContainerConfig(
      {super.version = 'latest',
      this.pgUser = 'postgres',
      this.pgPassword = 'postgres',
      this.pgDatabase = 'postgres',
      this.postgresPort,
      this.maxConnections,
      this.logStatement,
      this.settings,
      this.initdbArgs,
      Map<String, String>? extraEnvironment,
      this.ephemeral = false,
      int? hostPort,
      DockerRunOptions? options})
      : super(
          'postgres',
          imageArgs: _buildImageArgs(
              postgresPort, maxConnections, logStatement, settings, ephemeral),
          hostPorts: hostPort != null ? [hostPort] : null,
          containerPorts: [5432],
          environment: {
            'POSTGRES_USER': pgUser,
            'POSTGRES_PASSWORD': pgPassword,
            'POSTGRES_DB': pgDatabase,
            ..._buildInitEnvironment(initdbArgs, ephemeral),
            ...?extraEnvironment,
          },
          options: ephemeral
              ? DockerRunOptions(tmpfs: {ephemeralDataMount: ''}).merge(options)
              : options,
          outputAsLines: true,
          // `pg_ctl` sends the output of the temporary server used by the
          // first-time setup to STDOUT; the real server logs to STDERR.
          stdoutReadyFunction: (output, data) {
            var lines = data is List ? data : [data];

            var readyForConnections = lines.any((l) =>
                l.contains('database system is ready to accept connections'));
            if (!readyForConnections) return false;

            var allLines = output.dataAsListOfStrings;

            var initComplete = allLines.indexWhere(
                (l) => l.contains('PostgreSQL init process complete;'));
            if (initComplete < 0) return false;

            var afterComplete = allLines.sublist(initComplete);

            readyForConnections = afterComplete.any((l) =>
                l.contains('database system is ready to accept connections'));

            return readyForConnections;
          },
          stderrReadyFunction: (output, data) {
            var lines = data is List ? data : [data];

            var readyForConnections = lines.any((l) =>
                l.contains('database system is ready to accept connections'));
            return readyForConnections;
          },
        ) {
    _checkConfigName(pgUser, 'pgUser');
    _checkConfigName(pgDatabase, 'pgDatabase');

    if (pgPassword.isEmpty) {
      throw ArgumentError('Invalid pgPassword: empty');
    }
  }

  static List<String>? _buildImageArgs(int? postgresPort, int? maxConnections,
      String? logStatement, Map<String, String>? settings, bool ephemeral) {
    var allSettings = <String, String>{
      if (ephemeral) ...ephemeralSettings,
      if (postgresPort != null) 'port': '$postgresPort',
      if (maxConnections != null) 'max_connections': '$maxConnections',
      if (logStatement != null) 'log_statement': logStatement,
      ...?settings,
    };

    if (allSettings.isEmpty) return null;

    return [
      for (var e in allSettings.entries) ...['-c', '${e.key}=${e.value}'],
    ];
  }

  static Map<String, String> _buildInitEnvironment(
      String? initdbArgs, bool ephemeral) {
    var args = [
      if (isNotEmptyString(initdbArgs, trim: true)) initdbArgs!.trim(),
      if (ephemeral) '--no-sync',
    ].join(' ');

    return {
      if (args.isNotEmpty) 'POSTGRES_INITDB_ARGS': args,
      // A sub-directory: `initdb` needs an empty directory it can own.
      if (ephemeral) 'PGDATA': '$ephemeralDataMount/pgdata',
    };
  }

  @override
  PostgreSQLContainer? instantiateDockerContainer(DockerRunner runner) =>
      PostgreSQLContainer(this, runner);

  /// The port the server listens on inside the container: the `port` of
  /// [settings] (which overrides [postgresPort] in the server arguments),
  /// else [postgresPort], else `5432`. The Unix socket is named after it
  /// too, so the commands run inside the container (`psql`, `pg_isready`)
  /// need it.
  int get serverPort =>
      int.tryParse(settings?['port']?.trim() ?? '') ?? postgresPort ?? 5432;

  /// Where the commands run inside the container (`pg_isready`, `psql`)
  /// connect (their `-h`): the first directory of `unix_socket_directories`
  /// in [settings], else the image's default (`/var/run/postgresql`);
  /// `127.0.0.1` (TCP) only if [settings] turn the Unix sockets off (an
  /// empty `unix_socket_directories`).
  /// A Unix socket doesn't depend on `listen_addresses`, which may leave
  /// out `127.0.0.1`. Used by [PostgreSQLContainer.waitReadyForConnections]
  /// and every `psql` of [PostgreSQLContainer], so they all reach the
  /// server the same way.
  String get _connectionHost {
    var directories = settings?['unix_socket_directories'];
    if (directories == null) return '/var/run/postgresql';

    var first = directories
        .split(',')
        .map((d) => d.trim().replaceAll("'", '').replaceAll('"', ''))
        .firstWhere((d) => d.isNotEmpty, orElse: () => '');

    return first.isNotEmpty ? first : '127.0.0.1';
  }

  /// Waits until the server accepts connections (see
  /// [PostgreSQLContainer.waitReadyForConnections]), for a container just
  /// started and for one attached to (see [DockerRunOptions.reuse]).
  @override
  Future<bool> initializeContainer(PostgreSQLContainer dockerContainer) async {
    if (!await dockerContainer.waitReadyForConnections()) {
      throw StateError('PostgreSQL not accepting connections: '
          '${dockerContainer.name}');
    }
    return true;
  }
}

/// Random suffixes of temporary script paths (see
/// [PostgreSQLContainer.runSQLScript]).
final Random _random = Random();

/// The longest [PostgreSQLContainer.waitReadyForConnections] and
/// [MySQLContainer.waitReadyForConnections] wait by default.
const Duration defaultReadyForConnectionsTimeout = Duration(seconds: 60);

/// Calls [check] until it returns `true`, [container] stops running, or
/// [timeout] passes. Used by the `waitReadyForConnections` of the database
/// containers.
Future<bool> _waitUntilReady(DockerContainer container,
    Future<bool> Function() check, Duration timeout) async {
  var deadline = DateTime.now().add(timeout);
  var retry = 0;

  while (true) {
    if (await check()) return true;
    if (!container.isRunning || DateTime.now().isAfter(deadline)) return false;

    ++retry;
    await Future.delayed(Duration(milliseconds: Math.min(500, 50 * retry)));
  }
}

/// A shell condition, true once the image's `docker-entrypoint.sh` handed
/// over to the server (`exec`): no process runs it anymore.
///
/// During the first-time setup, the official PostgreSQL and MySQL
/// entrypoints run a temporary server on the same Unix socket as the
/// server that stays (`pg_isready` and `mysqladmin ping` would accept
/// it), then stop it. Images without that entrypoint always pass.
///
/// A process runs the entrypoint if its program (argv[0], when executed
/// directly) or its first argument (argv[1], as `bash
/// /usr/local/bin/docker-entrypoint.sh postgres` after the shebang, or
/// `gosu docker-entrypoint.sh ...` while it switches user) is named
/// `docker-entrypoint*`. Not any command line containing the text: with
/// an init process (`docker run --init`, [DockerRunOptions.init], or
/// tini), PID 1 is `/sbin/docker-init -- docker-entrypoint.sh postgres`
/// for the container's whole life, which would never pass. An init
/// process (`docker-init`, `tini*`) is skipped anyway, also when run
/// without `--` (`tini docker-entrypoint.sh`).
///
/// - In a subshell: `set --` and `exit` don't affect the calling script
///   (whose `$1`... hold `pg_isready` arguments).
/// - `set -f` (no globbing) once the `/proc` list is expanded: the words of
///   a command line could otherwise expand as file patterns.
/// - A process gone while reading `/proc` gives an empty command line.
/// Used by the `waitReadyForConnections` of the database containers.
const String _entrypointDoneCondition = r'''( '''
    r'''for f in /proc/[0-9]*/cmdline; do '''
    r'''set -f; set -- $(tr '\000' ' ' < "$f" 2>/dev/null); '''
    r'''case "${1##*/}" in docker-init|tini|tini-*) continue;; esac; '''
    r'''case "${1##*/}:${2##*/}" in '''
    r'''docker-entrypoint*|*:docker-entrypoint*) exit 1;; esac; '''
    r'''done; exit 0 )''';

/// A database name accepted by the database containers' `createDatabase`
/// for a new database: ASCII letters, digits and `_`, not starting with a
/// digit, at most 63 characters (the PostgreSQL limit; MySQL's is 64).
/// Names are also quoted as identifiers, but this rejects anything that
/// would need care in a shell or a log.
///
/// A name referring to an existing database (`createDatabase`'s
/// `template`, `databaseExists`, `dropDatabase` and the `database`
/// parameters) may also be any [configNamePattern] name, as the config's
/// own database (e.g. `my-app`).
final RegExp databaseNamePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]{0,62}$');

/// Returns [name] if it matches [databaseNamePattern], otherwise throws an
/// [ArgumentError]. Used by the database containers for a database they
/// create.
String _checkDatabaseName(String name, [String parameter = 'name']) {
  if (!databaseNamePattern.hasMatch(name)) {
    throw ArgumentError.value(name, parameter,
        'Invalid database name (expected: ${databaseNamePattern.pattern})');
  }
  return name;
}

/// Returns [name] if it matches [configNamePattern] (which includes every
/// [databaseNamePattern] name), otherwise throws an [ArgumentError]. Used
/// by the database containers for a name referring to an existing
/// database, which may be the config's own (e.g. `my-app`, see
/// [_checkConfigName]).
///
/// Still injection-safe: a [configNamePattern] name has no quote,
/// backtick, space or shell character, and never starts with `-` (not
/// read as an option where it's a command argument, like `psql -d` or
/// `mysql -D`). In SQL it's quoted as an identifier, or in a literal,
/// which it can't close.
String _checkExistingDatabaseName(String name, [String parameter = 'name']) {
  if (!configNamePattern.hasMatch(name)) {
    throw ArgumentError.value(name, parameter,
        'Invalid database name (expected: ${configNamePattern.pattern})');
  }
  return name;
}

/// A user or database name of a database container config
/// (`PostgreSQLContainerConfig.pgUser`, `MySQLContainerConfig.dbName`...):
/// ASCII letters, digits, `_`, `.` and `-`, not starting with `.` or `-`,
/// at most 63 characters. Laxer than [databaseNamePattern] (a config may
/// name its database `my-app`), but with nothing a shell or a SQL literal
/// would interpret: these names also go into SQL (MySQL's `GRANT`).
final RegExp configNamePattern = RegExp(r'^[A-Za-z0-9_][A-Za-z0-9_.-]{0,62}$');

/// Returns [name] if it matches [configNamePattern], otherwise throws an
/// [ArgumentError] naming the config [parameter]. Used by the database
/// container configs, when built and where a name goes into SQL.
String _checkConfigName(String name, String parameter) {
  if (!configNamePattern.hasMatch(name)) {
    throw ArgumentError.value(name, parameter,
        'Invalid name (expected: ${configNamePattern.pattern})');
  }
  return name;
}

class PostgreSQLContainer extends DockerContainer {
  final PostgreSQLContainerConfig config;

  PostgreSQLContainer(this.config, DockerRunner runner) : super(runner);

  /// Waits until the server accepts connections, checked with `pg_isready`
  /// inside the container. Returns `false` after [timeout], or if the
  /// container stops.
  ///
  /// - On the server's port ([PostgreSQLContainerConfig.serverPort], which
  ///   the `port` of the config's settings can set).
  /// - Through the Unix socket, so it doesn't depend on `listen_addresses`
  ///   (see [PostgreSQLContainerConfig._connectionHost]).
  /// - Only once the image's entrypoint handed over to the server (see
  ///   [_entrypointDoneCondition]): the temporary server of the first-time
  ///   setup listens on the same socket, but isn't the server that stays.
  Future<bool> waitReadyForConnections(
          {Duration timeout = defaultReadyForConnectionsTimeout}) =>
      _waitUntilReady(this, () async {
        // The values are positional parameters: no quoting needed.
        var exitCode = await execAndWaitExit('sh', [
          '-c',
          'pg_isready -q -h "\$1" -p "\$2" -U "\$3" -d "\$4" && '
              '$_entrypointDoneCondition',
          'sh',
          config._connectionHost,
          '${config.serverPort}',
          config.pgUser,
          config.pgDatabase,
        ]);
        return exitCode == 0;
      }, timeout);

  /// Creates the database [name] (see [databaseNamePattern]).
  ///
  /// With a [template], the new database is a copy of it (schema and
  /// data): much faster than creating the same schema again. PostgreSQL
  /// refuses to copy a template with other open connections. Any database
  /// can be the template, including the [config] database (whose name may
  /// be any [configNamePattern] name, like `my-app`).
  ///
  /// Returns `true` if created.
  Future<bool> createDatabase(String name, {String? template}) async {
    var sql = 'CREATE DATABASE ${_quoteName(_checkDatabaseName(name))}';
    if (template != null) {
      sql += ' TEMPLATE ${_quoteName(template, 'template')}';
    }
    return await _psqlExec(sql,
            database:
                _maintenanceDatabase([name, if (template != null) template])) !=
        null;
  }

  /// Drops the database [name], if it exists. With [force], first closes
  /// its open connections (`WITH (FORCE)`, PostgreSQL 13+); without it,
  /// PostgreSQL refuses to drop a database with open connections.
  ///
  /// Returns `true` if dropped (or didn't exist).
  Future<bool> dropDatabase(String name, {bool force = false}) async {
    var sql = 'DROP DATABASE IF EXISTS ${_quoteName(name)}';
    if (force) sql += ' WITH (FORCE)';
    return await _psqlExec(sql, database: _maintenanceDatabase([name])) != null;
  }

  /// The database [createDatabase] and [dropDatabase] connect to: the
  /// first of `postgres` and `template1` (both created by `initdb`) that
  /// isn't one of the [involved] databases. PostgreSQL refuses to drop the
  /// database a command is connected to, and to copy a template with any
  /// connection to it, this command's own included: connected to the
  /// [config] database, neither could involve it.
  static String _maintenanceDatabase(List<String> involved) => const [
        'postgres',
        'template1'
      ].firstWhere((db) => !involved.contains(db), orElse: () => 'postgres');

  /// Lists the databases, except templates. Returns `null` on error.
  Future<List<String>?> listDatabases() async {
    var output = await _psqlExec(
        'SELECT datname FROM pg_database WHERE NOT datistemplate '
        'ORDER BY datname');
    return output?.split('\n').where((l) => l.isNotEmpty).toList();
  }

  /// Returns `true` if the database [name] exists (including a template).
  Future<bool> databaseExists(String name) async {
    // Safe in a literal: a valid name has no quotes.
    var output = await _psqlExec('SELECT 1 FROM pg_database '
        "WHERE datname = '${_checkExistingDatabaseName(name)}'");
    return output?.trim() == '1';
  }

  /// Quotes [name] as an identifier, after checking it with
  /// [_checkExistingDatabaseName] (a new database's name is also checked
  /// with [_checkDatabaseName] by [createDatabase]). Quoted, a name with
  /// `-` or `.` (like `my-app`) is a single identifier.
  static String _quoteName(String name, [String parameter = 'name']) =>
      '"${_checkExistingDatabaseName(name, parameter).replaceAll('"', '""')}"';

  /// Runs one [sql] command with `psql -c`, passed as an argument (no
  /// shell), in [database] (default: the [config] database). Returns the
  /// unaligned, tuples-only output (one row per line), or `null` on error.
  /// Used by the database management methods.
  Future<String?> _psqlExec(String sql, {String? database}) async {
    var process = await exec('sh', [
      ..._psqlShellArgs(database != null
          ? _checkExistingDatabaseName(database, 'database')
          : config.pgDatabase),
      '-X',
      '-q',
      '-A',
      '-t',
      '-v',
      'ON_ERROR_STOP=1',
      '-c',
      sql,
    ]);
    if (process == null) return null;

    var stdout = await process.waitStdout(desiredExitCode: 0);
    return stdout?.asString;
  }

  /// The `sh` arguments (after `sh` itself) that run `psql` connected to
  /// [database], followed by the `psql` arguments added by the caller:
  /// - The same host and port as [waitReadyForConnections] (see
  ///   [PostgreSQLContainerConfig._connectionHost]; the socket is named
  ///   after the port), so the settings that move the socket or the port
  ///   move every command too.
  /// - The password read inside the container from its
  ///   `POSTGRES_PASSWORD` (set by the config): it's never in the command
  ///   line, which is logged.
  /// Used by [_psqlExec] and [runSQLScript].
  List<String> _psqlShellArgs(String database) => [
        '-c',
        r'PGPASSWORD="$POSTGRES_PASSWORD" exec psql "$@"',
        'psql',
        '-h',
        config._connectionHost,
        '-p',
        '${config.serverPort}',
        '-U',
        config.pgUser,
        '-d',
        database,
      ];

  /// Runs a SQL. Note that [sqlInline] should be a inline [String], without line-breaks (`\n`).
  ///
  /// Runs in [database] (see [databaseNamePattern]), or the [config]
  /// database by default.
  ///
  /// Calls [psqlCMD].
  Future<String?> runSQL(String sqlInline, {String? database}) =>
      _psqlSQL(sqlInline, database);

  /// Runs a SQL script of any size, with line-breaks and quotes.
  ///
  /// Copies [sql] into the container and runs it with `psql -f`, stopping
  /// at the first error. Returns the `psql` output, or `null` on error.
  ///
  /// Runs in [database] (see [databaseNamePattern]), or the [config]
  /// database by default.
  Future<String?> runSQLScript(String sql, {String? database}) async {
    var db = database != null
        ? _checkExistingDatabaseName(database, 'database')
        : config.pgDatabase;

    // Random too: runs in other processes (sharing this container) can
    // pick the same microsecond.
    var path = '/tmp/docker_commander-${DateTime.now().microsecondsSinceEpoch}'
        '-${_random.nextInt(1 << 30)}.sql';

    if (!await _putScript(path, sql)) return null;

    try {
      var process = await exec('sh', [
        ..._psqlShellArgs(db),
        '-v',
        'ON_ERROR_STOP=1',
        '-f',
        path,
      ]);
      if (process == null) return null;

      var stdout = await process.waitStdout(desiredExitCode: 0);
      return stdout?.asString;
    } finally {
      await execAndWaitExit('rm', ['-f', path]);
    }
  }

  /// The largest piece of a script (in UTF-16 code units) written with one
  /// [putFileContent]: it travels base64-encoded in a single command-line
  /// argument, which Linux limits to 128 KiB. 24 Ki code units are at most
  /// 72 KiB of UTF-8, 96 KiB in base64.
  static const int scriptChunkSize = 24 * 1024;

  /// Writes [content] to [path] inside this container: with `docker cp`
  /// from a host temporary file, or, on a host without temporary files
  /// (like a remote one), in [scriptChunkSize] pieces.
  Future<bool> _putScript(String path, String content) async {
    var copied = await DockerCMD.copyFileContentToContainer(
        runner.dockerHost, name, content, false, path);
    if (copied) return true;

    var offset = 0;
    do {
      var end = Math.min(offset + scriptChunkSize, content.length);
      // Don't split a surrogate pair:
      if (end < content.length &&
          (content.codeUnitAt(end - 1) & 0xFC00) == 0xD800) {
        --end;
      }

      var ok = await putFileContent(path, content.substring(offset, end),
          append: offset > 0);
      if (!ok) return false;

      offset = end;
    } while (offset < content.length);

    return true;
  }

  Future<String?> _psqlSQL(String sql, String? database) {
    sql = _normalizeSQL(sql);
    return psqlCMD(sql, database: database);
  }

  /// Runs a psql command. Note that [cmdInline] should be a inline [String], without line-breaks (`\n`).
  ///
  /// Runs in [database] (see [databaseNamePattern]), or the [config]
  /// database by default.
  ///
  /// Runs `psql -c` inside the container, with [cmdInline] passed as is.
  Future<String?> psqlCMD(String cmdInline, {String? database}) =>
      _psqlCMD(cmdInline, database);

  Future<String?> _psqlCMD(String cmd, String? database) async {
    var db = database != null
        ? _checkExistingDatabaseName(database, 'database')
        : config.pgDatabase;

    // The same connection as [_psqlExec] (see [_psqlShellArgs]). Every
    // value, [cmd] included, is a separate argument, never part of a shell
    // script: nothing in them is interpreted by a shell.
    var process = await exec('sh', [..._psqlShellArgs(db), '-c', cmd]);
    if (process == null) return null;

    var stdout = await process.waitStdout(desiredExitCode: 0);
    if (stdout == null) return null;

    return stdout.asString;
  }

  String _normalizeSQL(String sql) =>
      sql.trim().replaceAll(RegExp(r'(?:[ \t]*\n+[ \t]*)+'), ' ');
}

/// MySQL pre-configured container.
class MySQLContainerConfig extends DockerContainerConfig<MySQLContainer> {
  /// The data directory, on a `tmpfs` mount for an [ephemeral] container.
  static const String dataDirectory = '/var/lib/mysql';

  /// The server settings of an [ephemeral] container: no waiting on disk
  /// writes, and no binary log.
  static const Map<String, String> ephemeralSettings = {
    'innodb-flush-log-at-trx-commit': '0',
    'sync-binlog': '0',
    'innodb-doublewrite': 'OFF',
    'skip-log-bin': '',
  };

  /// MySQL DB username.
  String dbUser;

  /// MySQL DB password.
  String dbPassword;

  /// MySQL DB name.
  String dbName;

  /// Further server settings, each passed as `--key=value`
  /// (or `--key` for an empty value).
  final Map<String, String>? settings;

  /// A throwaway database, for tests: durability off
  /// ([ephemeralSettings]) and the data directory in memory. Its data is
  /// lost when the container stops.
  final bool ephemeral;

  /// - [hostPort]: `0` publishes on a free host port chosen by Docker
  ///   (see [DockerContainer.hostPortFor]).
  /// - [extraEnvironment]: more environment variables, which can override
  ///   the ones set by this config.
  MySQLContainerConfig({
    super.version = 'latest',
    this.dbUser = 'myuser',
    this.dbPassword = 'mypass',
    this.dbName = 'mydb',
    int? hostPort,
    bool forceNativePasswordAuthentication = false,
    List<String>? daemonArguments,
    this.settings,
    Map<String, String>? extraEnvironment,
    this.ephemeral = false,
    DockerRunOptions? options,
  }) : super(
          'mysql',
          hostPorts: hostPort != null ? [hostPort] : null,
          containerPorts: [3306],
          imageArgs: _buildImageArgs(version, forceNativePasswordAuthentication,
              daemonArguments, settings, ephemeral),
          environment: {
            'MYSQL_USER': dbUser,
            'MYSQL_PASSWORD': dbPassword,
            'MYSQL_ROOT_PASSWORD': dbPassword,
            'MYSQL_DATABASE': dbName,
            ...?extraEnvironment,
          },
          options: ephemeral
              ? DockerRunOptions(tmpfs: {dataDirectory: ''}).merge(options)
              : options,
          outputAsLines: true,
          stdoutReadyFunction: (output, line) => false,
          stderrReadyFunction: (output, data) {
            var lines = data is List ? data : [data];
            return lines.any((l) =>
                l.contains('mysqld: ready for connections') &&
                !l.contains('port: 0'));
          },
        ) {
    _checkConfigName(dbUser, 'dbUser');
    _checkConfigName(dbName, 'dbName');

    if (dbPassword.isEmpty) {
      throw ArgumentError('Invalid dbPassword: $dbPassword');
    }
  }

  static List<String>? _buildImageArgs(
      String? version,
      bool forceNativePasswordAuthentication,
      List<String>? daemonArguments,
      Map<String, String>? settings,
      bool ephemeral) {
    var args = <String>[];

    var allSettings = <String, String>{
      if (ephemeral) ...ephemeralSettings,
      ...?settings,
    };

    for (var e in allSettings.entries) {
      args.add(e.value.isEmpty ? '--${e.key}' : '--${e.key}=${e.value}');
    }

    if (forceNativePasswordAuthentication) {
      if (_isVersionGreaterThan_9_0_0(version)) {
        // Not supported: ignore
      } else if (_isVersionGreaterThan_8_4_0(version)) {
        args.add('--mysql-native-password=ON');
      } else {
        args.add('--default-authentication-plugin=mysql_native_password');
      }
    }

    if (daemonArguments != null) {
      args.addAll(daemonArguments);
    }

    return args.isNotEmpty ? args : null;
  }

  static bool _isVersionGreaterThan_9_0_0(String? version) {
    version = version?.trim();

    if (version == null ||
        version.isEmpty ||
        version.toLowerCase() == 'latest') {
      return true;
    }

    try {
      var ver = Version.parse(version);
      return ver >= Version(9, 0, 0);
    } catch (_) {
      return false;
    }
  }

  static bool _isVersionGreaterThan_8_4_0(String? version) {
    version = version?.trim();

    if (version == null ||
        version.isEmpty ||
        version.toLowerCase() == 'latest') {
      return true;
    }

    try {
      var ver = Version.parse(version);
      return ver >= Version(8, 4, 0);
    } catch (_) {
      return false;
    }
  }

  @override
  MySQLContainer? instantiateDockerContainer(DockerRunner runner) =>
      MySQLContainer(this, runner);

  /// The Unix socket the commands run inside the container (`mysqladmin`,
  /// `mysql`) connect to: the `socket` of [settings], or empty for the
  /// client's default (the image's). Without quotes, so it fits in a
  /// single-quoted shell word. Used by every command of [MySQLContainer],
  /// so they all reach the server the same way.
  String get _socket => (settings?['socket'] ?? '')
      .trim()
      .replaceAll("'", '')
      .replaceAll('"', '');

  /// Waits until the server accepts connections (see
  /// [MySQLContainer.waitReadyForConnections]), for a container just
  /// started and for one attached to (see [DockerRunOptions.reuse]), then
  /// grants [dbUser] all privileges (also on databases created later with
  /// [MySQLContainer.createDatabase]).
  @override
  Future<bool> initializeContainer(MySQLContainer dockerContainer) async {
    if (!await dockerContainer.waitReadyForConnections()) {
      throw StateError('MySQL not accepting connections: '
          '${dockerContainer.name}');
    }

    // Checked again (the fields can change after the constructor checked
    // them): they go into SQL.
    var db = _checkConfigName(dbName, 'dbName');
    var user = _checkConfigName(dbUser, 'dbUser');
    var cmd =
        " GRANT ALL PRIVILEGES ON `$db`.* TO '$user'@'%' WITH GRANT OPTION ;"
        " GRANT ALL ON *.* TO '$user'@'%' WITH GRANT OPTION ;"
        " FLUSH PRIVILEGES ;";

    await dockerContainer.mysqlCMD(cmd);

    return true;
  }
}

class MySQLContainer extends DockerContainer {
  final MySQLContainerConfig config;

  MySQLContainer(this.config, DockerRunner runner) : super(runner);

  /// The databases of the server itself, left out by [listDatabases].
  static const Set<String> systemDatabases = {
    'information_schema',
    'mysql',
    'performance_schema',
    'sys',
  };

  /// Waits until the server accepts connections, checked with
  /// `mysqladmin ping` inside the container. Returns `false` after
  /// [timeout], or if the container stops.
  ///
  /// - Through the Unix socket (the `socket` of the config's settings, if
  ///   set), so it depends neither on the `port` nor on the
  ///   `bind-address` of the settings.
  /// - Only once the image's entrypoint handed over to the server (see
  ///   [_entrypointDoneCondition]): the temporary server of the first-time
  ///   setup listens on the same socket, but isn't the server that stays.
  Future<bool> waitReadyForConnections(
          {Duration timeout = defaultReadyForConnectionsTimeout}) =>
      _waitUntilReady(this, () async {
        // The socket is a positional parameter: no quoting needed. The
        // password comes from the container's environment, never from
        // the command line, which is logged.
        var exitCode = await execAndWaitExit('sh', [
          '-c',
          // `${1:+...}`: the socket option only if set.
          'MYSQL_PWD="\$MYSQL_ROOT_PASSWORD" mysqladmin ping --silent -uroot '
              '\${1:+"--socket=\$1"} && $_entrypointDoneCondition',
          'sh',
          config._socket,
        ]);
        return exitCode == 0;
      }, timeout);

  /// Creates the database [name] (see [databaseNamePattern]).
  ///
  /// MySQL has no template databases: a [template] throws an
  /// [UnsupportedError].
  ///
  /// Returns `true` if created.
  Future<bool> createDatabase(String name, {String? template}) async {
    if (template != null) {
      throw UnsupportedError('MySQL has no template databases');
    }
    return await _mysqlExec(
            'CREATE DATABASE ${_quoteName(_checkDatabaseName(name))}') !=
        null;
  }

  /// Drops the database [name], if it exists. With [force], first kills
  /// the connections using it (MySQL would wait for any of them holding a
  /// lock on its tables).
  ///
  /// Returns `true` if dropped (or didn't exist).
  Future<bool> dropDatabase(String name, {bool force = false}) async {
    var quotedName = _quoteName(name);

    if (force) {
      // Safe in a literal: a valid name has no quotes.
      var ids =
          await _mysqlExec('SELECT id FROM information_schema.processlist '
              "WHERE db = '$name' AND id <> CONNECTION_ID()");

      for (var id in ids?.split('\n') ?? const <String>[]) {
        var connectionId = int.tryParse(id.trim());
        // Ignores errors: the connection may have closed meanwhile.
        if (connectionId != null) await _mysqlExec('KILL $connectionId');
      }
    }

    return await _mysqlExec('DROP DATABASE IF EXISTS $quotedName') != null;
  }

  /// Lists the databases, except the [systemDatabases]. Returns `null` on
  /// error.
  Future<List<String>?> listDatabases() async {
    var output = await _mysqlExec('SHOW DATABASES');
    return output
        ?.split('\n')
        .map((l) => l.trim())
        .where((l) => l.isNotEmpty && !systemDatabases.contains(l))
        .toList();
  }

  /// Returns `true` if the database [name] exists.
  Future<bool> databaseExists(String name) async {
    // Safe in a literal: a valid name has no quotes.
    var output = await _mysqlExec('SELECT 1 FROM information_schema.SCHEMATA '
        "WHERE SCHEMA_NAME = '${_checkExistingDatabaseName(name)}'");
    return output?.trim() == '1';
  }

  /// Quotes [name] as an identifier (backticks), after checking it with
  /// [_checkExistingDatabaseName] (a new database's name is also checked
  /// with [_checkDatabaseName] by [createDatabase]). Quoted, a name with
  /// `-` or `.` (like `my-app`) is a single identifier.
  static String _quoteName(String name) =>
      '`${_checkExistingDatabaseName(name).replaceAll('`', '``')}`';

  /// Runs [sql] as `root` with `mysql -e`, passed as an argument (no
  /// shell), in [database] (default: none). Returns the output without
  /// column names, one row per line, or `null` on error.
  /// Used by the database management methods.
  Future<String?> _mysqlExec(String sql, {String? database}) async {
    var socket = config._socket;
    var process = await exec('sh', [
      '-c',
      // The password from the container's environment (set by the config):
      // never in the command line, which is logged (and where `mysql`
      // warns about it).
      r'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql "$@"',
      'mysql',
      '-uroot',
      // The same socket as `waitReadyForConnections`:
      if (socket.isNotEmpty) '--socket=$socket',
      '--batch',
      '--skip-column-names',
      if (database != null) ...[
        '-D',
        _checkExistingDatabaseName(database, 'database')
      ],
      '-e',
      sql,
    ]);
    if (process == null) return null;

    var stdout = await process.waitStdout(desiredExitCode: 0);
    return stdout?.asString;
  }

  /// Runs a SQL. Note that [sqlInline] should be a inline [String], without line-breaks (`\n`).
  ///
  /// Runs in [database] (see [databaseNamePattern]), or the [config]
  /// database by default.
  ///
  /// Calls [mysqlCMD].
  Future<String?> runSQL(String sqlInline, {String? database}) =>
      _mysqlSQL(sqlInline, database);

  Future<String?> _mysqlSQL(String sql, String? database) {
    sql = _normalizeSQL(sql);
    return mysqlCMD(sql, database: database);
  }

  /// Runs a mysql command. Note that [cmdInline] should be a inline [String], without line-breaks (`\n`).
  ///
  /// Runs in [database] (see [databaseNamePattern]), or the [config]
  /// database by default.
  ///
  /// Runs `mysql -e` (as `root`) inside the container, with [cmdInline]
  /// passed as is.
  Future<String?> mysqlCMD(String cmdInline, {String? database}) =>
      _mysqlCMD(cmdInline, database);

  Future<String?> _mysqlCMD(String cmd, String? database) async {
    var db = database != null
        ? _checkExistingDatabaseName(database, 'database')
        : config.dbName;

    // The same connection as [_mysqlExec]: the socket of the settings, and
    // the password from the container's environment (not in the command
    // line). Every value, [cmd] included, is a separate argument, never
    // part of a shell script: nothing in them is interpreted by a shell.
    var socket = config._socket;
    var process = await exec('sh', [
      '-c',
      r'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" exec mysql "$@"',
      'mysql',
      '-uroot',
      if (socket.isNotEmpty) '--socket=$socket',
      '-D',
      db,
      '-e',
      cmd,
    ]);
    if (process == null) return null;

    var stdout = await process.waitStdout(desiredExitCode: 0);
    if (stdout == null) return null;

    return stdout.asString;
  }

  String _normalizeSQL(String sql) =>
      sql.trim().replaceAll(RegExp(r'(?:[ \t]*\n+[ \t]*)+'), ' ');
}

/// Apache HTTPD pre-configured container.
class ApacheHttpdContainerConfig
    extends DockerContainerConfig<DockerContainer> {
  ApacheHttpdContainerConfig({super.version = 'latest', int? hostPort})
      : super(
          'httpd',
          hostPorts: hostPort != null ? [hostPort] : null,
          containerPorts: [80],
          outputAsLines: true,
          stderrReadyFunction: (output, data) {
            var lines = data is List ? data : [data];
            var ready = lines
                .any((l) => l.contains('Apache') && l.contains('configured'));
            return ready;
          },
        );
}
