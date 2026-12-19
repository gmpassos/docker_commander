import 'dart:async';
import 'dart:io';

import 'package:collection/collection.dart' show IterableExtension;
import 'package:logging/logging.dart';
import 'package:swiss_knife/swiss_knife.dart';

import 'docker_commander_base.dart';
import 'docker_commander_commands.dart';
import 'docker_commander_formulas.dart';
import 'docker_commander_host.dart';
import 'docker_commander_run_options.dart';

final _log = Logger('docker_commander/io');

class ContainerInfosLocal extends ContainerInfos {
  final File? idFile;

  ContainerInfosLocal(
      String containerName,
      String? image,
      this.idFile,
      List<String>? ports,
      String? containerNetwork,
      String? containerHostname,
      List<String>? args)
      : super(containerName, null, image, ports, containerNetwork,
            containerHostname, args);
}

/// [DockerHost] Implementation for Local Docker machine host.
class DockerHostLocal extends DockerHost {
  String? _dockerBinaryPath;

  DockerHostLocal({String? dockerBinaryPath})
      : _dockerBinaryPath = isNotEmptyString(dockerBinaryPath, trim: true)
            ? dockerBinaryPath
            : null;

  DockerCommander? _dockerCommander;

  @override
  DockerCommander get dockerCommander => _dockerCommander!;

  @override
  bool get isInitialized => _initialized != null;

  @override
  bool get isSuccessfullyInitialized => _initialized ?? false;

  bool? _initialized;
  Future<bool>? _initializing;

  @override
  Future<bool> initialize(DockerCommander dockerCommander) async {
    var initialized = _initialized;
    if (initialized != null) return initialized;

    _dockerCommander = dockerCommander;

    return _initializing ??=
        DockerHostLocal.resolveDockerBinaryPath().then((path) {
      var ok = path.isNotEmpty;

      if (ok) {
        _dockerBinaryPath = path;
      }

      _initialized = ok;
      _initializing = null;
      return ok;
    });
  }

  /// The Docker binary path.
  String? get dockerBinaryPath {
    if (_dockerBinaryPath == null) throw StateError('Null _dockerBinaryPath');
    return _dockerBinaryPath;
  }

  /// Resolves the full path of the Docker binary.
  /// If fails to resolve, returns `docker`.
  static Future<String> resolveDockerBinaryPath() async {
    late final String findCmd;
    if (Platform.isWindows) {
      findCmd = 'where';
    } else {
      findCmd = 'which';
    }

    var processResult = await Process.run(findCmd, <String>['docker'],
        stdoutEncoding: systemEncoding);

    if (processResult.exitCode == 0) {
      var output = processResult.stdout as String?;
      output ??= '';
      output = output.trim();

      if (output.isNotEmpty) {
        if (Platform.isWindows) {
          output = output
              .split('\n')
              .where((element) => element.endsWith('exe'))
              .first
              .replaceAll(RegExp(r'/'), r'\'); // replace file separator
        }
        return output;
      }
    }

    return 'docker';
  }

  @override
  Future<bool> checkDaemon() async {
    _log.info('Check Docker Daemon: $dockerBinaryPath info');

    var process = Process.run(dockerBinaryPath!, <String>['info']);
    var result = await process;

    var ok = result.exitCode == 0;

    if (!ok) {
      _log.warning('Error checking Docker Daemon:');
      _log.warning(result.stdout);
    }

    return ok;
  }

  @override
  ContainerInfosLocal buildContainerArgsWithOptions(
    String cmd,
    String imageName,
    String? version,
    String containerName,
    DockerRunOptions options, {
    bool addCIDFile = false,
  }) {
    var containerInfos = super.buildContainerArgsWithOptions(
      cmd,
      imageName,
      version,
      containerName,
      options,
    );

    var args = containerInfos.args!;
    // Last parameter is the image.
    // Remove to append more parameters, then add it in the end:
    args.removeLast();

    if (containerInfos.containerNetwork != null) {
      var networkHostsIPs =
          getNetworkRunnersHostnamesAndIPs(containerInfos.containerNetwork);

      for (var networkContainerName in networkHostsIPs.keys) {
        if (networkContainerName == containerName) continue;

        var hostMaps = networkHostsIPs[networkContainerName]!;

        for (var host in hostMaps.keys) {
          var ip = hostMaps[host];
          args.add('--add-host');
          args.add('$host:$ip');
        }
      }
    }

    File? idFile;
    if (addCIDFile) {
      idFile = _createTemporaryFile('cidfile');
      args.add('--cidfile');
      args.add(idFile.path);
    }

    args.add(containerInfos.image!);

    return ContainerInfosLocal(
      containerInfos.containerName,
      containerInfos.image,
      idFile,
      containerInfos.ports,
      containerInfos.containerNetwork,
      containerInfos.containerHostname,
      containerInfos.args,
    );
  }

  @override
  Future<ContainerInfos?> createContainer(
    String containerName,
    String imageName, {
    String? version,
    List<String>? ports,
    String? network,
    String? hostname,
    Map<String, String>? environment,
    Map<String, String>? volumes,
    bool cleanContainer = false,
    String? healthCmd,
    Duration? healthInterval,
    int? healthRetries,
    Duration? healthStartPeriod,
    Duration? healthTimeout,
    String? restart,
    DockerRunOptions? options,
  }) async {
    if (isEmptyString(containerName, trim: true)) {
      return null;
    }

    var runOptions = defaultRunOptions.merge(DockerHost.resolveRunOptions(
      ports: ports,
      network: network,
      hostname: hostname,
      environment: environment,
      volumes: volumes,
      cleanContainer: cleanContainer,
      healthCmd: healthCmd,
      healthInterval: healthInterval,
      healthRetries: healthRetries,
      healthStartPeriod: healthStartPeriod,
      healthTimeout: healthTimeout,
      restart: restart,
      options: options,
    ));

    var containerInfos = buildContainerArgsWithOptions(
      'create',
      imageName,
      version,
      containerName,
      runOptions,
      addCIDFile: true,
    );

    var cmdArgs = containerInfos.args!;

    _log.info('create[CMD]>\t$dockerBinaryPath ${cmdArgs.join(' ')}');

    var process = await Process.start(dockerBinaryPath!, cmdArgs);
    var exitCode = await process.exitCode;

    if (exitCode != 0) return null;

    containerInfos.id = await _readContainerID(
        containerInfos.containerName, containerInfos.idFile, process);

    return exitCode == 0 ? containerInfos : null;
  }

  Future<String?> _readContainerID(String containerName,
      [File? idFile, Process? process]) async {
    if (idFile != null) {
      var id = await _getContainerID(containerName, idFile);
      if (id != null && id.isNotEmpty) {
        return id;
      }
    }

    if (process != null) {
      var output =
          await process.stdout.transform(systemEncoding.decoder).join();
      var id = output.trim();
      if (id.isNotEmpty) {
        return id;
      }
    } else if (idFile == null) {
      var id = await _getContainerID(containerName);
      return id != null && id.isNotEmpty ? id : null;
    }

    return null;
  }

  Future<String?> _getContainerID(String containerName, [File? idFile]) async {
    if (idFile != null) {
      var fileExists = await _waitFile(idFile);
      if (!fileExists) {
        _log.warning("ID file doesn't exists: $idFile");
      }
      try {
        var id = idFile.readAsStringSync().trim();
        if (id.isNotEmpty) {
          return id;
        }
      } catch (e, s) {
        if (fileExists) {
          _log.warning("Can't read ID File: $idFile", e, s);
        }
      }
    }

    var id = await getContainerIDByName(containerName);
    return id != null && id.isNotEmpty ? id : null;
  }

  Future<bool> _waitFile(File file, {Duration? timeout}) async {
    if (file.existsSync() && file.lengthSync() > 1) return true;

    timeout ??= Duration(minutes: 1);
    var init = DateTime.now().millisecondsSinceEpoch;

    var retry = 0;
    while (true) {
      var exists = file.existsSync() && file.lengthSync() > 1;
      if (exists) return true;

      var now = DateTime.now().millisecondsSinceEpoch;
      var elapsed = now - init;
      var remainingTime = timeout.inMilliseconds - elapsed;
      if (remainingTime < 0) return false;

      ++retry;
      var sleep = Math.min(1000, 10 * retry);

      await Future.delayed(Duration(milliseconds: sleep));
    }
  }

  @override
  Future<DockerRunner> run(
    String image, {
    String? version,
    List<String>? imageArgs,
    String? containerName,
    List<String>? ports,
    String? network,
    String? hostname,
    Map<String, String>? environment,
    Map<String, String>? volumes,
    bool cleanContainer = true,
    String? healthCmd,
    Duration? healthInterval,
    int? healthRetries,
    Duration? healthStartPeriod,
    Duration? healthTimeout,
    String? restart,
    DockerRunOptions? options,
    bool? outputAsLines = true,
    int? outputLimit,
    OutputReadyFunction? stdoutReadyFunction,
    OutputReadyFunction? stderrReadyFunction,
    OutputReadyType? outputReadyType,
  }) async {
    outputAsLines ??= true;

    outputReadyType ??= DockerHost.resolveOutputReadyType(
        stdoutReadyFunction, stderrReadyFunction);

    stdoutReadyFunction ??= (outputStream, data) => true;
    stderrReadyFunction ??= (outputStream, data) => true;

    var instanceID = DockerProcess.incrementInstanceID();

    var runOptions = DockerHost.resolveRunOptions(
      ports: ports,
      network: network,
      hostname: hostname,
      environment: environment,
      volumes: volumes,
      cleanContainer: cleanContainer,
      healthCmd: healthCmd,
      healthInterval: healthInterval,
      healthRetries: healthRetries,
      healthStartPeriod: healthStartPeriod,
      healthTimeout: healthTimeout,
      restart: restart,
      options: options,
    );

    if (runOptions.reuse ?? false) {
      return _runShared(
          instanceID,
          image,
          version,
          imageArgs,
          containerName,
          runOptions,
          outputAsLines,
          outputLimit,
          stdoutReadyFunction,
          stderrReadyFunction,
          outputReadyType);
    }

    runOptions = defaultRunOptions.merge(runOptions);

    if (isEmptyString(containerName, trim: true)) {
      containerName = 'docker_commander-$session-$instanceID';
    }

    var containerInfos = buildContainerArgsWithOptions(
      'run',
      image,
      version,
      containerName!,
      runOptions,
      addCIDFile: true,
    );

    var cmdArgs = containerInfos.args!;

    if (imageArgs != null) {
      cmdArgs.addAll(imageArgs);
    }

    _log.info('run[CMD]>\t$dockerBinaryPath ${cmdArgs.join(' ')}');

    var process = await Process.start(dockerBinaryPath!, cmdArgs);

    var stopWhenProcessExits = runOptions.stopWhenProcessExits;
    if (stopWhenProcessExits != null) {
      await spawnContainerReaper(dockerBinaryPath!, stopWhenProcessExits,
          containerInfos.containerName);
    }

    var containerNetwork = containerInfos.containerNetwork;

    var runner = DockerRunnerLocal(
        this,
        instanceID,
        containerInfos.containerName,
        containerInfos.image,
        process,
        containerInfos.idFile,
        containerInfos.ports,
        containerNetwork,
        containerInfos.containerHostname,
        outputAsLines,
        outputLimit,
        stdoutReadyFunction,
        stderrReadyFunction,
        outputReadyType);

    _runners[instanceID] = runner;
    _processes[instanceID] = runner;

    var ok = await _initializeAndWaitReady(runner, () async {
      if (containerNetwork != null) {
        await _configureContainerNetwork(containerNetwork, runner);
      }
    });

    if (ok) {
      if (runOptions.hasEphemeralPorts) {
        await runner.resolvePorts();
      }
      _log.info('Runner[$ok]: $runner');
    }

    return runner;
  }

  /// The longest a run with [DockerRunOptions.reuse] waits for the
  /// container with its name to be running: started by another run at the
  /// same moment, or an old one with that name being removed.
  static Duration sharedContainerWaitTimeout = Duration(minutes: 3);

  /// The name of a container run with [DockerRunOptions.reuse] and no
  /// explicit name: derived from its [configHash] (see [computeConfigHash]),
  /// so every run with the same image and options competes for the same
  /// name, which `docker run --name` grants to only one of them.
  static String sharedContainerName(String configHash) =>
      'docker_commander-shared-$configHash';

  /// Runs a container with [DockerRunOptions.reuse] (see its
  /// documentation): starts it detached under a name that acts as a lock,
  /// or, if a run already took the name, waits until that container is
  /// running and attaches to it. Called by [run].
  Future<DockerRunner> _runShared(
      int instanceID,
      String image,
      String? version,
      List<String>? imageArgs,
      String? containerName,
      DockerRunOptions runOptions,
      bool outputAsLines,
      int? outputLimit,
      OutputReadyFunction stdoutReadyFunction,
      OutputReadyFunction stderrReadyFunction,
      OutputReadyType outputReadyType) async {
    // Computed before the session label, so other sessions match it:
    var configHash =
        computeConfigHash(image, version, containerName, imageArgs, runOptions);

    var name = isNotEmptyString(containerName, trim: true)
        ? containerName!.trim()
        : sharedContainerName(configHash);

    runOptions = defaultRunOptions.merge(runOptions).merge(DockerRunOptions(
        labels: {DockerRunOptions.labelConfigHash: configHash}));

    var imageResolved = DockerHost.resolveImage(image, version);

    Future<DockerRunner> attach({required bool isReused}) => _attachRunner(
        instanceID,
        name,
        imageResolved,
        runOptions,
        outputAsLines,
        outputLimit,
        stdoutReadyFunction,
        stderrReadyFunction,
        outputReadyType,
        isReused: isReused);

    var deadline = DateTime.now().add(sharedContainerWaitTimeout);
    var retry = 0;

    while (true) {
      var state = await _inspectSharedContainer(name);

      if (state == null) {
        var started = await _startSharedContainer(
            image, version, imageArgs, name, runOptions);

        if (started) {
          var stopWhenProcessExits = runOptions.stopWhenProcessExits;
          if (stopWhenProcessExits != null) {
            await spawnContainerReaper(
                dockerBinaryPath!, stopWhenProcessExits, name);
          }
          return attach(isReused: false);
        }
        // Another run took the name first: inspect it again below.
      } else {
        var (status, hash) = state;

        // A container with that name, but another configuration (only
        // possible with an explicit name): never attach to it or remove it.
        if (hash != configHash) {
          throw StateError('Container name `$name` is in use by a container '
              'with another configuration (config hash: `$hash`, '
              'expected: `$configHash`)');
        }

        if (status == 'running') {
          return attach(isReused: true);
        } else if (status == 'exited' || status == 'dead') {
          // Stopped but not removed (no `--rm`, or not yet): remove it to
          // free the name. Several runs may try it; only one succeeds.
          await DockerCMD.removeContainer(this, name);
        }
        // `created` (another run is starting it), `restarting`, `removing`
        // or `paused`: wait.
      }

      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException(
            'Shared container `$name` not running after waiting '
            '${sharedContainerWaitTimeout.inSeconds}s (state: ${state?.$1})',
            sharedContainerWaitTimeout);
      }

      ++retry;
      await Future.delayed(Duration(milliseconds: Math.min(1000, 50 * retry)));
    }
  }

  /// Returns the status (`running`, `created`, `exited`...) and the
  /// [DockerRunOptions.labelConfigHash] label of the container [name],
  /// or `null` if there's no container with that name.
  /// Used by [_runShared].
  Future<(String, String)?> _inspectSharedContainer(String name) async {
    var result = await Process.run(dockerBinaryPath!, [
      'container',
      'inspect',
      '--format',
      '{{.State.Status}} '
          '{{index .Config.Labels "${DockerRunOptions.labelConfigHash}"}}',
      name,
    ]);
    if (result.exitCode != 0) return null;

    var parts = '${result.stdout}'.trim().split(' ');
    return (parts.first, parts.length > 1 ? parts[1] : '');
  }

  /// Starts the shared container [name] detached (`docker run -d`).
  /// Returns `false` if the name is already in use (another run took it
  /// first). Throws a [StateError] for any other failure.
  /// Used by [_runShared].
  Future<bool> _startSharedContainer(String image, String? version,
      List<String>? imageArgs, String name, DockerRunOptions runOptions) async {
    var containerInfos =
        buildContainerArgsWithOptions('run', image, version, name, runOptions);

    var cmdArgs = containerInfos.args!;
    // Detached: the container doesn't depend on a `docker run` process
    // of the run that started it (whose signals Docker would forward to
    // the container). Every runner follows its logs instead.
    cmdArgs.insert(1, '-d');

    if (imageArgs != null) {
      cmdArgs.addAll(imageArgs);
    }

    _log.info('run[CMD]>\t$dockerBinaryPath ${cmdArgs.join(' ')}');

    var result = await Process.run(dockerBinaryPath!, cmdArgs);
    if (result.exitCode == 0) return true;

    // Lost the race for the name. Docker reserves the name before the
    // container can be inspected, so the error is the reliable sign:
    // `Conflict. The container name "/x" is already in use by container...`
    var stderr = '${result.stderr}';
    if (stderr.contains('is already in use') ||
        await _inspectSharedContainer(name) != null) {
      return false;
    }

    throw StateError('Error running shared container `$name` '
        '(exit code: ${result.exitCode}): ${stderr.trim()}');
  }

  /// Spawns a detached process that waits until the process [pid] (on
  /// this machine) no longer exists, then removes the container
  /// [containerName] (`docker rm -f`). See
  /// [DockerRunOptions.stopWhenProcessExits].
  ///
  /// The watcher runs in its own session (`ProcessStartMode.detached`), so
  /// it outlives the calling process, even when that one is killed. It
  /// checks every second; the operating system could give a new process
  /// the same [pid] within that second, which isn't a practical concern.
  ///
  /// Returns `false` (and logs a warning) if the watcher can't be started.
  static Future<bool> spawnContainerReaper(
      String dockerBinaryPath, int pid, String containerName) async {
    late final String executable;
    late final List<String> args;

    if (Platform.isWindows) {
      // Single-quoted PowerShell strings: a `'` is escaped as `''`.
      String quote(String s) => "'${s.replaceAll("'", "''")}'";

      executable = 'powershell';
      args = [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        '\$p = $pid; '
            'while (Get-Process -Id \$p -ErrorAction SilentlyContinue) '
            '{ Start-Sleep -Seconds 1 }; '
            '& ${quote(dockerBinaryPath)} rm -f ${quote(containerName)} '
            '*> \$null',
      ];
    } else {
      // The values are passed as positional parameters (`$1`...), so they
      // need no quoting inside the script. `kill -0` only checks that the
      // process exists.
      executable = '/bin/sh';
      args = [
        '-c',
        r'while kill -0 "$1" 2>/dev/null; do sleep 1; done; '
            r'"$2" rm -f "$3" >/dev/null 2>&1',
        'docker_commander-reaper',
        '$pid',
        dockerBinaryPath,
        containerName,
      ];
    }

    try {
      await Process.start(executable, args, mode: ProcessStartMode.detached);
      _log.info('Container `$containerName` will be removed when process '
          '$pid exits');
      return true;
    } catch (e, s) {
      _log.warning(
          "Can't start the watcher that removes container `$containerName` "
          'when process $pid exits',
          e,
          s);
      return false;
    }
  }

  /// Attaches a runner to the running container [containerName]
  /// (see [DockerRunOptions.reuse]), following its logs.
  /// - [isReused]: `false` for the run that started the container.
  Future<DockerRunner> _attachRunner(
      int instanceID,
      String containerName,
      String image,
      DockerRunOptions runOptions,
      bool outputAsLines,
      int? outputLimit,
      OutputReadyFunction stdoutReadyFunction,
      OutputReadyFunction stderrReadyFunction,
      OutputReadyType outputReadyType,
      {required bool isReused}) async {
    // The logs replay from the start, so the ready functions see the
    // container's startup output again:
    var cmdArgs = ['logs', '--follow', containerName];
    _log.info('attach[CMD]>\t$dockerBinaryPath ${cmdArgs.join(' ')}');

    var process = await Process.start(dockerBinaryPath!, cmdArgs);

    var containerNetwork = runOptions.networkName;

    var runner = DockerRunnerLocal(
        this,
        instanceID,
        containerName,
        image,
        process,
        null,
        runOptions.normalizedPorts,
        containerNetwork,
        runOptions.hostName,
        outputAsLines,
        outputLimit,
        stdoutReadyFunction,
        stderrReadyFunction,
        outputReadyType,
        isReused: isReused,
        isShared: true);

    _runners[instanceID] = runner;
    _processes[instanceID] = runner;

    var ok = await _initializeAndWaitReady(runner, () async {
      // Only the run that started it configures the network, as [run] does:
      if (!isReused && containerNetwork != null) {
        await _configureContainerNetwork(containerNetwork, runner);
      }
    });

    if (ok) {
      await runner.resolvePorts();
      _log.info('Runner[${isReused ? 'reused' : 'shared'}]: $runner');
    }

    return runner;
  }

  /// Releases the shared [runner] (see [DockerRunner.release]): stops
  /// following its logs, and forgets it, so [getRunnerByName] and [exec]
  /// use another runner of the same container, or the Docker daemon.
  /// A runner that isn't shared isn't released: its process is the
  /// `docker run` of the container, and killing it would stop the
  /// container (Docker forwards the signal).
  Future<bool> _releaseRunner(DockerRunnerLocal runner) async {
    if (!runner.isShared) return false;

    _runners.remove(runner.instanceID);
    runner.process.kill();

    _log.info('Runner released: $runner');
    return true;
  }

  /// A hash of what defines a reusable container: [image], [version],
  /// [containerName], [imageArgs] and [options] (including
  /// [DockerRunOptions.stopWhenProcessExits], which isn't a Docker
  /// argument), except the [DockerRunOptions.labelSession] label, so any
  /// session (including remote clients) finds the same container.
  /// See [DockerRunOptions.reuse].
  static String computeConfigHash(
      String image,
      String? version,
      String? containerName,
      List<String>? imageArgs,
      DockerRunOptions options) {
    var labels = options.labels;
    if (labels != null && labels.containsKey(DockerRunOptions.labelSession)) {
      options = DockerRunOptions.fromJson({
        ...options.toJson(),
        'labels': {...labels}..remove(DockerRunOptions.labelSession),
      });
    }

    var key = [
      DockerHost.resolveImage(image, version),
      containerName ?? '',
      ...?imageArgs,
      '--',
      ...options.toArgs(),
      // Not a Docker argument, but a container removed when another
      // process exits is another container:
      if (options.stopWhenProcessExits != null)
        'stopWhenProcessExits=${options.stopWhenProcessExits}',
    ].join('\u0000');

    // Two FNV-1a 32-bit hashes with different seeds: 64 bits.
    String fnv1a(int hash) {
      for (var c in key.codeUnits) {
        hash = ((hash ^ c) * 0x01000193) & 0xFFFFFFFF;
      }
      return hash.toRadixString(16).padLeft(8, '0');
    }

    return fnv1a(0x811c9dc5) + fnv1a(0x050c5d1f);
  }

  Future<void> _configureContainerNetwork(
      String network, DockerRunnerLocal runner) async {
    if (isEmptyString(network)) return;
    var runnersHostsAndIPs = getNetworkRunnersHostnamesAndIPs(network);

    var oks =
        await DockerCMD.addContainersHostMapping(this, runnersHostsAndIPs);

    var someFail = oks.values.contains(false);

    if (someFail) {
      _log.warning(
          'Error configuring containers host mapping> $runnersHostsAndIPs');
    }
  }

  @override
  Future<DockerProcess?> exec(
    String containerName,
    String command,
    List<String> args, {
    bool? outputAsLines = true,
    int? outputLimit,
    OutputReadyFunction? stdoutReadyFunction,
    OutputReadyFunction? stderrReadyFunction,
    OutputReadyType? outputReadyType,
  }) async {
    if (isContainerARunner(containerName)) {
      if (!isContainerRunnerRunning(containerName)) return null;
    } else {
      var running = await isContainerRunning(containerName);
      if (!running) return null;
    }

    var instanceID = DockerProcess.incrementInstanceID();

    outputReadyType ??= DockerHost.resolveOutputReadyType(
        stdoutReadyFunction, stderrReadyFunction);

    stdoutReadyFunction ??= (outputStream, data) => true;
    stderrReadyFunction ??= (outputStream, data) => true;

    var cmdArgs = ['exec', containerName, command, ...args];
    _log.info('docker exec [CMD]>\t$dockerBinaryPath ${cmdArgs.join(' ')}');

    var process = await Process.start(dockerBinaryPath!, cmdArgs);

    var dockerProcess = DockerProcessLocal(
        this,
        instanceID,
        containerName,
        process,
        outputAsLines,
        outputLimit,
        stdoutReadyFunction,
        stderrReadyFunction,
        outputReadyType);

    _processes[instanceID] = dockerProcess;

    var ok = await _initializeAndWaitReady(dockerProcess);
    if (ok) {
      _log.info('Exec[$ok]: $dockerProcess');
    }

    return dockerProcess;
  }

  Future<bool> _initializeAndWaitReady(DockerProcessLocal dockerProcess,
      [Function()? onInitialize]) async {
    var ok = await dockerProcess.initialize();

    if (!ok) {
      _log.warning('Initialization issue for $dockerProcess');
      return false;
    }

    if (onInitialize != null) {
      var ret = onInitialize();
      if (ret is Future) {
        await ret;
      }
    }

    var ready = await dockerProcess.waitReady();
    if (!ready) {
      _log.warning('Ready issue for $dockerProcess');
      return false;
    }

    return ok;
  }

  @override
  Future<DockerProcess> command(
    String command,
    List<String> args, {
    bool outputAsLines = true,
    int? outputLimit,
    OutputReadyFunction? stdoutReadyFunction,
    OutputReadyFunction? stderrReadyFunction,
    OutputReadyType? outputReadyType,
  }) async {
    var instanceID = DockerProcess.incrementInstanceID();

    outputReadyType ??= DockerHost.resolveOutputReadyType(
        stdoutReadyFunction, stderrReadyFunction);

    stdoutReadyFunction ??= (outputStream, data) => true;
    stderrReadyFunction ??= (outputStream, data) => true;

    var cmdArgs = [command, ...args];
    _log.info('docker command [CMD]>\t$dockerBinaryPath ${cmdArgs.join(' ')}');

    var process = await Process.start(dockerBinaryPath!, cmdArgs);

    var dockerProcess = DockerProcessLocal(
        this,
        instanceID,
        '',
        process,
        outputAsLines,
        outputLimit,
        stdoutReadyFunction,
        stderrReadyFunction,
        outputReadyType);

    _processes[instanceID] = dockerProcess;

    var ok = await _initializeAndWaitReady(dockerProcess);
    if (ok) {
      _log.info('Command[$ok]: $dockerProcess');
    }

    return dockerProcess;
  }

  @override
  Future<bool> stopByName(String name, {Duration? timeout}) async {
    if (isEmptyString(name)) return false;

    var time = timeout != null ? timeout.inSeconds : 15;
    if (time < 1) time = 1;

    var process = Process.run(
        dockerBinaryPath!, <String>['stop', '--time', '$time', name]);
    var result = await process;
    return result.exitCode == 0;
  }

  static final Duration exitedProcessExpireTime =
      Duration(minutes: 1, seconds: 15);

  final Map<int, DockerProcessLocal> _processes = {};

  void _notifyProcessExited(DockerProcessLocal dockerProcess) {
    _cleanupExitedProcesses();
  }

  void _cleanupExitedProcesses() {
    DockerHost.cleanupExitedProcessesImpl(exitedProcessExpireTime, _processes);
  }

  final Map<int, DockerRunnerLocal> _runners = {};

  @override
  bool isContainerARunner(String containerName) =>
      getRunnerByName(containerName) != null;

  @override
  bool isContainerRunnerRunning(String containerName) =>
      getRunnerByName(containerName)?.isRunning ?? false;

  List<String> getRunnersIPs() =>
      _runners.values.map((e) => e.ip).whereType<String>().toList();

  List<String> getNetworkRunnersIPs(String network) => _runners.values
      .where((e) => e.network == network)
      .map((e) => e.ip)
      .whereType<String>()
      .toList();

  List<String> getNetworkRunnersHostnames(String network) => _runners.values
      .where((e) => e.network == network)
      .map((e) => e.hostname)
      .whereType<String>()
      .toList();

  List<String> getNetworkRunnersNames(String network) => _runners.values
      .where((e) => e.network == network)
      .map((e) => e.containerName)
      .toList();

  Map<String?, String?> getNetworkRunnersIPsAndHostnames(String network) =>
      Map.fromEntries(_runners.values
          .where((e) => e.network == network)
          .map((e) => MapEntry(e.ip, e.hostname)));

  Map<String, Map<String, String>> getNetworkRunnersHostnamesAndIPs(
          String? network) =>
      Map.fromEntries(_runners.values
          .where(
              (r) => r.network == network && r.hostname != null && r.ip != null)
          .map((r) => MapEntry(r.containerName, {r.hostname!: r.ip!})));

  @override
  List<int> getRunnersInstanceIDs() => _runners.keys.toList();

  @override
  List<String> getRunnersNames() => _runners.values
      .map((r) => r.containerName)
      .where((n) => n.isNotEmpty)
      .toList();

  @override
  DockerRunnerLocal? getRunnerByInstanceID(int? instanceID) =>
      _runners[instanceID!];

  /// Several runners can follow the same shared container
  /// (see [DockerRunOptions.reuse]): prefers one still running.
  @override
  DockerRunner? getRunnerByName(String name) =>
      _runners.values
          .firstWhereOrNull((r) => r.containerName == name && r.isRunning) ??
      _runners.values.firstWhereOrNull((r) => r.containerName == name);

  @override
  DockerProcessLocal? getProcessByInstanceID(int? instanceID) =>
      _processes[instanceID!];

  DockerCommanderFormulaRepository? _formulaRepository;

  DockerCommanderFormulaRepository get formulaRepository {
    _formulaRepository ??= DockerCommanderFormulaRepositoryStandard();
    return _formulaRepository!;
  }

  set formulaRepository(DockerCommanderFormulaRepository value) {
    _formulaRepository = value;
  }

  @override
  Future<List<String>> listFormulasNames() async {
    var list = await formulaRepository.listFormulasNames();
    return list;
  }

  final Map<String, DockerCommanderFormula> _formulasInstances =
      <String, DockerCommanderFormula>{};

  Future<DockerCommanderFormula?> _getFormula(String formulaName) async {
    var formula = _formulasInstances[formulaName];
    if (formula != null) return formula;

    var formulaSource = await formulaRepository.getFormulaSource(formulaName);
    if (formulaSource == null) {
      return null;
    }

    formula = formulaSource.toFormula();
    formula.setup(dockerCommander: dockerCommander);

    _formulasInstances[formulaName] = formula;
    return formula;
  }

  @override
  Future<String?> getFormulaClassName(String formulaName) async {
    var formula = await _getFormula(formulaName);
    if (formula == null) {
      return null;
    }
    return formula.getFormulaClassName();
  }

  @override
  Future<Map<String, Object>> getFormulaFields(String formulaName) async {
    var formula = await _getFormula(formulaName);
    if (formula == null) {
      return <String, Object>{};
    }
    var fields = formula.getFields();
    return fields;
  }

  @override
  Future<List<String>> listFormulasFunctions(String formulaName) async {
    var formula = await _getFormula(formulaName);
    if (formula == null) {
      return <String>[];
    }
    return formula.getFunctions();
  }

  @override
  Future<dynamic> formulaExec(String formulaName, String functionName,
      [List? arguments, Map<String, dynamic>? fields]) async {
    var formula = await _getFormula(formulaName);
    if (formula == null) {
      return false;
    }

    var result = await formula.exec(functionName, arguments, fields);
    return result;
  }

  Directory? _temporaryDirectory;

  /// Returns the temporary directory for this instance.
  Directory? get temporaryDirectory {
    _temporaryDirectory ??= _createTemporaryDirectory();
    return _temporaryDirectory;
  }

  Directory _createTemporaryDirectory() {
    var systemTemp = Directory.systemTemp;
    return systemTemp.createTempSync('docker_commander_temp-$session');
  }

  void _clearTemporaryDirectory() {
    if (_temporaryDirectory == null) return;

    var files =
        _temporaryDirectory!.listSync(recursive: true, followLinks: false);

    for (var file in files) {
      try {
        file.deleteSync(recursive: true);
      }
      // ignore: empty_catches
      catch (ignore) {}
    }
  }

  int _tempFileCount = 0;

  File _createTemporaryFile([String? prefix]) {
    if (isEmptyString(prefix, trim: true)) {
      prefix = 'temp-';
    }

    var time = DateTime.now().millisecondsSinceEpoch;
    var id = ++_tempFileCount;

    var file = File('${temporaryDirectory!.path}/$prefix-$time-$id.tmp');
    return file;
  }

  /// Closes this instances.
  /// Clears the [temporaryDirectory] directory if necessary.
  @override
  Future<void> close() async {
    _clearTemporaryDirectory();
    await _deleteTempFiles();
  }

  @override
  String toString() {
    return 'DockerHostLocal{dockerBinaryPath: $_dockerBinaryPath}';
  }

  final Set<String> _tempFiles = {};

  Future<void> _deleteTempFiles() async {
    var waitAll = Future.wait(
        _tempFiles.map((path) => File(path)).map((f) => f.delete()));
    await waitAll;
  }

  @override
  Future<String> createTempFile(String content) async {
    var file = _createTemporaryFile('temp');

    if (content.isNotEmpty) {
      await file.writeAsString(content, flush: true);
    }

    _tempFiles.add(file.path);
    return file.path;
  }

  @override
  Future<bool> deleteTempFile(String filePath) async {
    if (_tempFiles.contains(filePath)) {
      _tempFiles.remove(filePath);
      await File(filePath).delete();
      return true;
    }
    return false;
  }
}

class DockerRunnerLocal extends DockerProcessLocal implements DockerRunner {
  @override
  final String? image;

  /// An optional [File] that contains the container ID.
  final File? idFile;

  List<String>? _ports;

  final String? network;
  final String? hostname;

  @override
  final bool isReused;

  @override
  final bool isShared;

  DockerRunnerLocal(
      DockerHostLocal dockerHost,
      int instanceID,
      String containerName,
      this.image,
      Process process,
      this.idFile,
      this._ports,
      this.network,
      this.hostname,
      bool outputAsLines,
      int? outputLimit,
      OutputReadyFunction stdoutReadyFunction,
      OutputReadyFunction stderrReadyFunction,
      OutputReadyType outputReadyType,
      {this.isReused = false,
      this.isShared = false})
      : super(
            dockerHost,
            instanceID,
            containerName,
            process,
            outputAsLines,
            outputLimit,
            stdoutReadyFunction,
            stderrReadyFunction,
            outputReadyType);

  String? _id;

  @override
  String? get id => _id;

  String? _ip;

  String? get ip => _ip;

  @override
  Future<bool> initialize() async {
    var ok = await super.initialize();

    _id = await dockerHost._getContainerID(containerName, idFile);

    _ip = await DockerCMD.getContainerIP(dockerHost, id);

    return ok;
  }

  @override
  List<String> get ports => List.unmodifiable(_ports ?? []);

  /// Resolves the host ports chosen by Docker (host port `0`) from the
  /// running container. A reused container takes all its published ports.
  Future<void> resolvePorts() async {
    var mappings =
        await DockerCMD.getContainerPortMappings(dockerHost, containerName);
    if (mappings == null || mappings.isEmpty) return;

    _ports =
        DockerRunOptions.applyPortMappings(isReused ? null : _ports, mappings);
  }

  @override
  Future<bool> stop({Duration? timeout, bool force = false}) {
    if (isShared && !force) return release();
    return dockerHost.stopByInstanceID(instanceID, timeout: timeout);
  }

  @override
  Future<bool> release() => dockerHost._releaseRunner(this);

  @override
  String toString() {
    return 'DockerRunnerLocal{id: $id, image: $image, containerName: $containerName, ports: $ports${isReused ? ', reused' : ''}${isShared ? ', shared' : ''}}';
  }
}

class DockerProcessLocal extends DockerProcess {
  final Process process;

  final bool? outputAsLines;
  final int? _outputLimit;

  final OutputReadyFunction _stdoutReadyFunction;
  final OutputReadyFunction _stderrReadyFunction;
  final OutputReadyType _outputReadyType;

  DockerProcessLocal(
      DockerHostLocal dockerHost,
      int instanceID,
      String containerName,
      this.process,
      this.outputAsLines,
      this._outputLimit,
      this._stdoutReadyFunction,
      this._stderrReadyFunction,
      this._outputReadyType)
      : super(dockerHost, instanceID, containerName);

  @override
  DockerHostLocal get dockerHost => super.dockerHost as DockerHostLocal;

  final Completer<int?> _exitCompleter = Completer();

  /// Completed when STDOUT and STDERR are fully read.
  final List<Completer<void>> _outputsDone = [];

  Future<bool> initialize() async {
    // `exitCode` can complete before the output is fully read: record the
    // exit only after the output (or 5s, if a stream never closes).
    // ignore: unawaited_futures
    process.exitCode.then((exitCode) async {
      await Future.wait(_outputsDone.map((c) => c.future))
          .timeout(Duration(seconds: 5), onTimeout: () => []);
      _setExitCode(exitCode);
    });

    var anyOutputReadyCompleter = Completer<bool>();

    setupStdout(_buildOutputStream(OutputStreamType.stdout, process.stdout,
        _stdoutReadyFunction, anyOutputReadyCompleter));
    setupStderr(_buildOutputStream(OutputStreamType.stderr, process.stderr,
        _stderrReadyFunction, anyOutputReadyCompleter));
    setupOutputReadyType(_outputReadyType);

    return true;
  }

  void _setExitCode(int exitCode) {
    if (_exitCode != null) return;
    _log.info('EXIT_CODE[instanceID: $instanceID]: $exitCode');

    _exitCode = exitCode;
    _exitTime = DateTime.now();

    _exitCompleter.complete(exitCode);

    this.stdout?.getOutputStream().markReady();
    this.stderr?.getOutputStream().markReady();

    // Schedule dispose:
    Future.delayed(Duration(seconds: 30), () => dispose());

    dockerHost._notifyProcessExited(this);
  }

  OutputStream _buildOutputStream(
      OutputStreamType outputStreamType,
      Stream<List<int>> output,
      OutputReadyFunction outputReadyFunction,
      Completer<bool> anyOutputReadyCompleter) {
    var done = Completer<void>();
    _outputsDone.add(done);
    void onDone() {
      if (!done.isCompleted) done.complete();
    }

    if (outputAsLines!) {
      var outputStream = OutputStream<String>(
        outputStreamType,
        systemEncoding,
        true,
        _outputLimit ?? 1000,
        outputReadyFunction,
        anyOutputReadyCompleter,
      );

      var listenSubscription = output
          .transform(systemEncoding.decoder)
          .listen((s) => outputStream.addLines(s), onDone: onDone);

      outputStream.onDispose.listen((_) {
        try {
          listenSubscription.cancel();
        }
        // ignore: empty_catches
        catch (ignore) {}
      });

      return outputStream;
    } else {
      var outputStream = OutputStream<int>(
        outputStreamType,
        systemEncoding,
        false,
        _outputLimit ?? 1024 * 128,
        outputReadyFunction,
        anyOutputReadyCompleter,
      );

      var listenSubscription =
          output.listen((b) => outputStream.addAll(b), onDone: onDone);

      outputStream.onDispose.listen((_) {
        try {
          listenSubscription.cancel();
        }
        // ignore: empty_catches
        catch (ignore) {}
      });

      return outputStream;
    }
  }

  @override
  Future<bool> waitReady() async {
    if (isReady) return true;

    switch (outputReadyType) {
      case OutputReadyType.stdout:
        return this.stdout!.waitReady();
      case OutputReadyType.stderr:
        return this.stderr!.waitReady();
      case OutputReadyType.any:
        return this.stdout!.waitAnyOutputReady();
      case OutputReadyType.startsReady:
        return true;
      default:
        return this.stdout!.waitReady();
    }
  }

  @override
  bool get isReady {
    switch (outputReadyType) {
      case OutputReadyType.stdout:
        return this.stdout!.isReady;
      case OutputReadyType.stderr:
        return this.stderr!.isReady;
      case OutputReadyType.any:
        return this.stdout!.isReady || this.stderr!.isReady;
      case OutputReadyType.startsReady:
        return true;
      default:
        return this.stdout!.isReady;
    }
  }

  @override
  bool get isRunning => _exitCode == null;

  int? _exitCode;
  DateTime? _exitTime;

  @override
  int? get exitCode => _exitCode;

  @override
  DateTime? get exitTime => _exitTime;

  @override
  Future<int?> waitExit({int? desiredExitCode, Duration? timeout}) async {
    var exitCode = await _waitExitImpl(timeout);
    if (desiredExitCode != null && exitCode != desiredExitCode) return null;
    return exitCode;
  }

  Future<int?> _waitExitImpl(Duration? timeout) async {
    if (_exitCode != null) return _exitCode;

    int? code;
    if (timeout != null) {
      code =
          await _exitCompleter.future.timeout(timeout, onTimeout: () => null);
    } else {
      code = await _exitCompleter.future;
    }

    assert(code == null || code == _exitCode);

    return _exitCode;
  }
}

/// Returns a [ServerSocket] port free to listen.
///
/// - [ports] is a [List] of ports to test.
/// - [startPort] and [endPort] defines a range of ports to check.
/// - If [shufflePorts] is `true` the ports order will be random.
Future<int?> getFreeListenPort(
    {Iterable<int>? ports,
    Iterable<int>? skipPort,
    int? startPort,
    int? endPort,
    bool shufflePorts = false,
    Duration? testTimeout}) async {
  var checkPortsSet = <int>{};
  if (ports != null) {
    checkPortsSet.addAll(ports);
  }

  if (startPort != null && endPort != null) {
    if (startPort <= endPort) {
      for (var p = startPort; p <= endPort; ++p) {
        checkPortsSet.add(p);
      }
    } else {
      for (var p = endPort; p <= startPort; ++p) {
        checkPortsSet.add(p);
      }
    }
  }

  var checkPorts = checkPortsSet.toList();

  if (skipPort != null) {
    checkPorts.removeWhere((p) => skipPort.contains(p));
  }

  if (shufflePorts) {
    checkPorts.shuffle();
  }

  for (var port in checkPorts) {
    if (await isFreeListenPort(port, testTimeout: testTimeout)) {
      return port;
    }
  }

  return null;
}

/// Returns `true` if [port] is free to listen.
Future<bool> isFreeListenPort(int port, {Duration? testTimeout}) async {
  testTimeout ??= Duration(seconds: 1);

  try {
    var socket = await Socket.connect('localhost', port, timeout: testTimeout);
    try {
      socket.close();
    } catch (_) {}
    return false;
  } catch (_) {
    return true;
  }
}
