import 'dart:async';
import 'dart:io';

import 'package:collection/collection.dart' show IterableExtension;
import 'package:logging/logging.dart';
import 'package:swiss_knife/swiss_knife.dart';

import 'docker_commander_base.dart';
import 'docker_commander_commands.dart';
import 'docker_commander_formulas.dart';
import 'docker_commander_host.dart';
import 'docker_commander_local_shared.dart';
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

    _log.info('create[CMD]>\t$dockerBinaryPath ${_logArgs(cmdArgs)}');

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

  /// See [DockerHost.run].
  ///
  /// - [replayStartupOutputOnAttach]: for a caller that checks readiness
  ///   itself from this runner's output, with ready functions this host
  ///   can't call (a remote client, through [DockerHostServer]). A run with
  ///   [DockerRunOptions.reuse] that attaches to an already running
  ///   container then replays the head of its current run's log (the
  ///   startup output, see [_readLogsHead]) and follows it from there, so
  ///   the caller's ready functions see the startup output, and this
  ///   runner is ready at once (it has no ready functions of its own to
  ///   wait on). Ignored otherwise.
  @override
  Future<DockerRunner> run(
    String image, {
    bool replayStartupOutputOnAttach = false,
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

    // Before the defaults below: a run attaching to a shared container
    // only checks the readiness of its output if the caller asked for it
    // (see [_attachRunner]).
    var hasReadyFunction =
        stdoutReadyFunction != null || stderrReadyFunction != null;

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
          outputReadyType,
          hasReadyFunction: hasReadyFunction,
          replayStartupOutputOnAttach: replayStartupOutputOnAttach);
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

    _log.info('run[CMD]>\t$dockerBinaryPath ${_logArgs(cmdArgs)}');

    var process = await Process.start(dockerBinaryPath!, cmdArgs);

    var stopWhenProcessExits = runOptions.stopWhenProcessExits;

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
      // After `initialize`, which resolves the container ID from the
      // cidfile: the watcher removes the container by its ID, never by
      // its name (see [spawnContainerReaper]).
      if (stopWhenProcessExits != null) {
        var containerId = runner.id;
        if (containerId != null && containerId.isNotEmpty) {
          await spawnContainerReaper(
              dockerBinaryPath!, stopWhenProcessExits, containerId);
        } else {
          _log.warning("Can't resolve the ID of container "
              '`${runner.containerName}`: it won\'t be removed when process '
              '$stopWhenProcessExits exits');
        }
      }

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

  /// How old (by its Docker `Created` time) a container with the shared
  /// name must be, while still `created` (created but never started),
  /// before a run that didn't create it removes it.
  ///
  /// `docker run` creates and starts the container in one command, so a
  /// container stays `created` only for a moment, unless the process that
  /// ran it was killed in between. Without this, such a leftover would
  /// block every later run until [sharedContainerWaitTimeout].
  ///
  /// Deliberately long: a `created` container younger than this is never
  /// removed, as the run that created it may still be starting it (a slow
  /// Docker Desktop, a large image being set up), and removing it would
  /// fail that run. Other runs keep waiting for it (bounded by
  /// [sharedContainerWaitTimeout], which should stay longer than this).
  static Duration sharedContainerCreatedGracePeriod = Duration(minutes: 2);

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
      OutputReadyType outputReadyType,
      {required bool hasReadyFunction,
      required bool replayStartupOutputOnAttach}) async {
    var configHash =
        computeConfigHash(image, version, containerName, imageArgs, runOptions);

    var name = isNotEmptyString(containerName, trim: true)
        ? containerName!.trim()
        : sharedContainerName(configHash);

    // Not [defaultRunOptions]: no session label. A shared container may be
    // in use by several sessions (and processes), so it belongs to none:
    // [DockerCommander.cleanupSession] of the session that started it must
    // not remove it under the others. It's removed by its
    // [DockerRunOptions.stopWhenProcessExits] watcher, or an explicit
    // `stop(force: true)`. A session label given by the caller (a remote
    // client sends its own) is dropped too.
    //
    // The `stopWhenProcessExits` label (added after the hash, like the
    // config hash one) lets a later run with the same explicit name see
    // which process this container is removed with (see below).
    var stopWhenProcessExits = runOptions.stopWhenProcessExits;
    runOptions =
        _withoutSessionLabel(runOptions).merge(DockerRunOptions(labels: {
      DockerRunOptions.labelConfigHash: configHash,
      if (stopWhenProcessExits != null)
        DockerRunOptions.labelStopWhenProcessExits: '$stopWhenProcessExits',
    }));

    var imageResolved = DockerHost.resolveImage(image, version);

    Future<DockerRunner> attach(String containerId,
            {required bool isReused,
            bool restarted = false,
            _ContainerFollow? follow}) =>
        _attachRunner(
            instanceID,
            name,
            containerId,
            imageResolved,
            runOptions,
            outputAsLines,
            outputLimit,
            stdoutReadyFunction,
            stderrReadyFunction,
            outputReadyType,
            isReused: isReused,
            restarted: restarted,
            hasReadyFunction: hasReadyFunction,
            replayStartupOutputOnAttach: replayStartupOutputOnAttach,
            follow: follow);

    var deadline = DateTime.now().add(sharedContainerWaitTimeout);
    var retry = 0;

    // This run removes at most one stopped container and one stale
    // `created` container: a container that keeps exiting (a crash loop)
    // or never starts is reported as an error, not hidden by removing and
    // starting it again until the timeout.
    //
    // The ID of the stopped container (no `--rm`) this run removed (or is
    // removing): only an exited container with ANOTHER ID means a new one
    // crashed. The same ID seen again is the one being removed, not a
    // crash. A `--rm` container is never counted (see its case below).
    String? exitedRemovedId;
    var staleCreatedRemoved = false;

    // A stopped container is removed only if it holds nothing worth
    // keeping: the auto-generated name, or run with `--rm`. One with an
    // explicit name and no `--rm` is started again instead (see below).
    var hasExplicitName = isNotEmptyString(containerName, trim: true);

    // The ID of the stopped container this run started again (explicit
    // name, no `--rm`): seen exited again, it fails on start.
    String? exitedStartedId;

    // When this run first saw the current container `created` (see
    // [sharedContainerCreatedGracePeriod]); keyed by its ID, so another
    // container with the name restarts the count.
    String? createdSeenId;
    DateTime? createdSeenAt;

    while (true) {
      var state = await _inspectSharedContainer(name);

      if (state == null) {
        // Throws on any failure other than losing the race for the name:
        var started = await _startSharedContainer(
            image, version, imageArgs, name, runOptions);

        if (started != null) {
          var (containerId, runProcess) = started;

          // The runner follows the `docker run` that started it (see
          // [_startSharedContainer]), plus a `docker wait` for the exit
          // code, as an attached runner does. If the container is already
          // gone (`--rm`), `docker wait` fails, and the exit code is the
          // `docker run`'s, which is the container's.
          var follow = (
            runProcess,
            await DockerRunnerLocal._startContainerWait(this, containerId, name)
          );

          if (stopWhenProcessExits != null) {
            await spawnContainerReaper(
                dockerBinaryPath!, stopWhenProcessExits, containerId);
          }
          return attach(containerId, isReused: false, follow: follow);
        }
        // Another run took the name first: inspect it again below.
      } else {
        // A container with that name, but another configuration (only
        // possible with an explicit name): never attach to it or remove it.
        if (state.configHash != configHash) {
          throw StateError('Container name `$name` is in use by a container '
              'with another configuration (config hash: `${state.configHash}`, '
              'expected: `$configHash`)');
        }

        // With an explicit name, the container may have been started for
        // another process (its `stopWhenProcessExits` isn't part of the
        // config hash then, see [computeConfigHash]). If that process no
        // longer exists, its watcher is about to remove the container (or
        // failed to): attaching to it, or starting it again, would lose it
        // under this run. Removed here instead (by ID, as the watcher
        // would: `stopWhenProcessExits` asked for its removal), then this
        // run waits (as for `removing`, bounded by the deadline below) for
        // the name to be free. Without a name the `pid` is in the hash:
        // never another process's container.
        var ownerPid = state.stopWhenProcessExits;
        var ownerGone = hasExplicitName &&
            ownerPid != null &&
            ownerPid != stopWhenProcessExits &&
            ownerPid != pid &&
            !await isProcessRunning(ownerPid);
        if (ownerGone) {
          _log.info('Removing shared container `$name` (${state.id}): the '
              'process it is removed with ($ownerPid) no longer exists');
          await DockerCMD.removeContainer(this, state.id, force: true);
        }

        // `removing` (no case below): wait.
        switch (ownerGone ? 'removing' : state.status) {
          case 'running':
            // With a Docker healthcheck, waits until it passes: the run that
            // started it may still be initializing it.
            if (state.health != 'starting') {
              if (exitedStartedId == state.id) {
                // This run started it again (`docker start`, see below): it
                // is its starter, as for a container it ran, so not
                // `isReused` (it configures the network host mapping, and
                // reports a started container), and it spawns the
                // [DockerRunOptions.stopWhenProcessExits] watcher (another
                // one may still watch it from its first start: both remove
                // it by ID, harmless). It's still shared (`isShared`):
                // `stop()` and a failed initialization only release it.
                if (stopWhenProcessExits != null) {
                  await spawnContainerReaper(
                      dockerBinaryPath!, stopWhenProcessExits, state.id);
                }
                return attach(state.id, isReused: false, restarted: true);
              }
              return attach(state.id, isReused: true);
            }
          case 'exited' || 'dead':
            // What to do with it: see [stoppedSharedContainerAction].
            switch (stoppedSharedContainerAction(state.status,
                hasExplicitName: hasExplicitName,
                autoRemove: state.autoRemove)) {
              case StoppedSharedContainerAction.start:
                exitedStartedId = await _startStoppedSharedContainer(
                    name, state,
                    exitedStartedId: exitedStartedId);
              case StoppedSharedContainerAction.refuseDead:
                // Kept on purpose (an explicit name and no `--rm`), but
                // Docker failed to stop or remove it: it can't be started,
                // and removing it would lose its data.
                throw StateError('Shared container `$name` (${state.id}) is '
                    '`dead` (Docker failed to stop or remove it). It is kept '
                    '(explicit name, no `--rm`), so it is never removed '
                    'here, which would lose its data: handle it (e.g. '
                    'recover its data, then `docker rm -f $name`) and run '
                    'again.');
              case StoppedSharedContainerAction.waitRemoval:
                // Run with `--rm`: Docker is removing it (e.g. stopped by
                // another process's `stop(force: true)`), which takes a
                // moment. Never a crash loop here: this run didn't start it
                // (a run that starts a container returns at once, and its
                // own runner reports an exit before ready), so it only waits
                // for the name to be free, then starts a new one, bounded by
                // [sharedContainerWaitTimeout]. Removing it too (by ID) only
                // hurries that; failing is fine (already being removed).
                _log.info('Shared container `$name` exited '
                    '(exit code: ${state.exitCode}), waiting for its removal '
                    '(`--rm`)');
                await DockerCMD.removeContainer(this, state.id, force: true);
              case StoppedSharedContainerAction.remove:
                if (exitedRemovedId != null && exitedRemovedId != state.id) {
                  // Another container, started (by this or another run)
                  // since this run removed the stopped one, and stopped
                  // too: it fails on start.
                  throw StateError('Shared container `$name` exited '
                      '(exit code: ${state.exitCode}) after being started '
                      'again: it seems to fail on start.'
                      '${await _containerLogsTail(state.id)}');
                }
                // Stopped but not removed (no `--rm`, or not yet): remove it
                // to free the name. By ID: a run may have replaced it
                // meanwhile. Several runs (and Docker, with `--rm`) may try
                // it; only one succeeds. A failed removal is tried again on
                // the next loop while the same container is there; once
                // gone, the name is free (or taken by a new container).
                _log.info('Removing stopped shared container `$name` '
                    '(exit code: ${state.exitCode})');
                var removed = await DockerCMD.removeContainer(this, state.id,
                    force: true);
                if (!removed) {
                  _log.info('Stopped shared container `$name` (${state.id}) '
                      'not removed by this run (already being removed?): '
                      'checking it again');
                }
                exitedRemovedId = state.id;
            }
          case 'created':
            if (createdSeenId != state.id) {
              createdSeenId = state.id;
              createdSeenAt = DateTime.now();
            }
            // Its age: by its Docker `Created` time, or at least as long as
            // this run has seen it `created` (a lower bound of its real
            // age, which also covers a `Created` time that can't be parsed,
            // or a Docker clock ahead of this one). Never removed younger
            // than the grace period: the run that created it may still be
            // starting it. (A Docker clock behind this one by more than the
            // grace period would make it look older: not a practical
            // concern, the Docker VM's clock is kept in sync.)
            var now = DateTime.now();
            var seenFor = now.difference(createdSeenAt!);
            var createdAt = state.createdAt;
            var createdAge =
                createdAt != null ? now.difference(createdAt) : null;
            var age = createdAge != null && createdAge > seenFor
                ? createdAge
                : seenFor;
            if (age > sharedContainerCreatedGracePeriod) {
              if (staleCreatedRemoved) {
                throw StateError('Shared container `$name` stays `created` '
                    '(never started) for more than '
                    '${sharedContainerCreatedGracePeriod.inSeconds}s, '
                    'after removing a stale one.');
              }
              // Not started by now: left by a run killed between creating
              // and starting it. Removed so this run can start it.
              _log.warning('Removing shared container `$name` still '
                  '`created` (never started) ${age.inSeconds}s after its '
                  'creation (grace period: '
                  '${sharedContainerCreatedGracePeriod.inSeconds}s)');
              await DockerCMD.removeContainer(this, state.id, force: true);
              staleCreatedRemoved = true;
            }
          // `restarting`, `removing` or `paused`: wait.
        }
      }

      if (DateTime.now().isAfter(deadline)) {
        throw TimeoutException(
            'Shared container `$name` not running after waiting '
            '${sharedContainerWaitTimeout.inSeconds}s '
            '(state: ${state?.status})',
            sharedContainerWaitTimeout);
      }

      ++retry;
      await Future.delayed(Duration(milliseconds: Math.min(1000, 50 * retry)));
    }
  }

  /// Starts again (`docker start`) the stopped shared container [name] (in
  /// [state]), kept on purpose: an explicit name and no `--rm`
  /// (`cleanContainer: false`), so its data (e.g. in an anonymous volume)
  /// outlives a stop. Never removed: started again, then attached to (as
  /// running, on [_runShared]'s next loop). Returns its ID, the new
  /// `exitedStartedId` of [_runShared]: the container this run started
  /// again. [exitedStartedId] is the previous one: if it's this container,
  /// it stopped again after this run started it, and fails on start.
  Future<String> _startStoppedSharedContainer(
      String name, _SharedContainerState state,
      {required String? exitedStartedId}) async {
    if (exitedStartedId == state.id) {
      // This run started it, and it stopped again: it fails on
      // start. Not started again until the timeout.
      throw StateError('Shared container `$name` exited '
          '(exit code: ${state.exitCode}) after being started '
          'again: it seems to fail on start.'
          '${await _containerLogsTail(state.id)}');
    }
    _log.info('Starting stopped shared container `$name` '
        '(exit code: ${state.exitCode}; kept: no `--rm`)');
    // By ID: a run may have replaced it meanwhile. Several runs may
    // start it at once: starting a running container succeeds.
    var result = await Process.run(dockerBinaryPath!, ['start', state.id]);
    if (result.exitCode != 0) {
      throw StateError("Can't start stopped shared container `$name` "
          '(exit code: ${result.exitCode}): '
          '${'${result.stderr}'.trim()}');
    }
    return state.id;
  }

  /// Returns the state of the container [name] (see
  /// [_SharedContainerState]), or `null` if there's no container with that
  /// name. Used by [_runShared].
  Future<_SharedContainerState?> _inspectSharedContainer(String name) async {
    var result = await Process.run(dockerBinaryPath!, [
      'container',
      'inspect',
      '--format',
      // `|`-separated: the label may be missing (`<no value>`) or empty.
      '{{.Id}}|{{.State.Status}}|{{.State.ExitCode}}|'
          // `index`: `.State.Health` fails (missing map key) on a container
          // without a healthcheck; `index` gives an empty value instead.
          '{{with index .State "Health"}}{{.Status}}{{end}}|'
          '{{index .Config.Labels "${DockerRunOptions.labelConfigHash}"}}|'
          '{{.HostConfig.AutoRemove}}|{{.Created}}|'
          '{{index .Config.Labels "${DockerRunOptions.labelStopWhenProcessExits}"}}',
      name,
    ]);
    if (result.exitCode != 0) {
      var stderr = '${result.stderr}'.trim();
      if (stderr.contains('No such')) return null;
      // Any other failure (a bad template, the daemon unreachable) must not
      // read as "no container": [_runShared] would try to start it, lose
      // the race to the running one, and loop until the timeout.
      throw StateError("Can't inspect shared container `$name` "
          '(exit code: ${result.exitCode}): $stderr');
    }

    var parts = '${result.stdout}'.trim().split('|');
    String part(int i) => i < parts.length ? parts[i].trim() : '';

    return _SharedContainerState(
      id: part(0),
      status: part(1),
      exitCode: int.tryParse(part(2)),
      health: part(3),
      configHash: part(4),
      autoRemove: part(5) == 'true',
      // RFC 3339 with nanoseconds (`2026-01-02T03:04:05.123456789Z`):
      // `DateTime.tryParse` keeps the microseconds. `null` if unparseable.
      createdAt: DateTime.tryParse(part(6)),
      // `<no value>` (no label): `null`.
      stopWhenProcessExits: int.tryParse(part(7)),
    );
  }

  /// Returns the last lines of the logs of the container [containerId],
  /// formatted to be appended to an error message (or an empty string if
  /// they can't be read). Used by [_runShared] to show why a shared
  /// container exited.
  Future<String> _containerLogsTail(String containerId,
      {int lines = 20}) async {
    try {
      var result = await Process.run(
          dockerBinaryPath!, ['logs', '--tail', '$lines', containerId]);
      // The container's STDOUT and STDERR, in no particular order:
      var output = '${result.stdout}${result.stderr}'.trim();
      if (output.isEmpty) return '';
      return '\nLast log lines:\n$output';
    } catch (_) {
      return '';
    }
  }

  /// Starts the shared container [name] with a `docker run` attached to its
  /// output (not `-d`), whose process the run that started it then follows
  /// (see [_runShared]).
  ///
  /// Attached from before the start: a container that crashes at once
  /// keeps its output and exit code, even with `--rm`. Detached, its
  /// output would have to be read with `docker logs` after the start,
  /// which Docker refuses once the container is being removed.
  ///
  /// - `--sig-proxy=false`: Docker doesn't forward the signals of the
  ///   `docker run` process to the container, which is shared: the
  ///   process ignores `SIGTERM` and `SIGINT` then (a release kills it
  ///   with `SIGKILL`, see [_releaseRunner]), and the container outlives
  ///   it, as it would a detached one. If this process ends without a
  ///   release, the `docker run` ends when the container does, or at its
  ///   next output (its pipe closed).
  /// - `--quiet`: no image pull progress in the container's output.
  ///
  /// Returns the container ID and the `docker run` process once the
  /// container started (or already ran), or `null` if another run took
  /// the name first (see [DockerRunOptions.reuse]). Throws a [StateError]
  /// with Docker's error for any other failure, after removing the
  /// container this run created, if any. Used by [_runShared].
  Future<(String, Process)?> _startSharedContainer(
      String image,
      String? version,
      List<String>? imageArgs,
      String name,
      DockerRunOptions runOptions) async {
    var containerInfos =
        buildContainerArgsWithOptions('run', image, version, name, runOptions,
            // Docker writes the ID when it creates the container, even if
            // starting it then fails: identifies a container this run created.
            addCIDFile: true);

    var cmdArgs = containerInfos.args!;
    cmdArgs.insertAll(1, ['--sig-proxy=false', '--quiet']);

    if (imageArgs != null) {
      cmdArgs.addAll(imageArgs);
    }

    _log.info('run[CMD]>\t$dockerBinaryPath ${_logArgs(cmdArgs)}');

    var idFile = containerInfos.idFile!;

    var process = await Process.start(dockerBinaryPath!, cmdArgs);

    int? exitCode;
    var exited = process.exitCode.then((c) => exitCode = c);

    try {
      // Until the container started, or `docker run` exited. Its output
      // isn't read meanwhile: it waits in the pipes for the runner.
      var retry = 0;
      while (exitCode == null) {
        var id = _readContainerIDFile(idFile);
        // A whole ID (the file could be read while being written):
        if (id != null && id.length == 64 && await _wasStarted(id) == true) {
          return (id, process);
        }

        ++retry;
        await Future.any([
          exited,
          Future.delayed(Duration(milliseconds: Math.min(500, 20 * retry))),
        ]);
      }

      var id = _readContainerIDFile(idFile);

      // Exited before seen started. If the container ran (and already
      // exited), the exit code is the container's: the runner reports it,
      // with its output. If it was never started, it's Docker's failure to
      // start it (125, or 126/127 for a command that can't run), and the
      // container is left `created`. If it's already gone (`--rm`), only
      // the exit code tells: 125 is Docker's own failure, any other the
      // container's (a container exiting with 125 itself reads as a
      // failure).
      var started = id != null ? await _wasStarted(id) : false;
      if (started ?? exitCode != 125) {
        return (id!, process);
      }

      // Exited: its pipes are at their end.
      var stderrFuture =
          process.stderr.transform(systemEncoding.decoder).join();
      await process.stdout.drain<void>();
      var stderr = (await stderrFuture).trim();

      // Lost the race for the name: the only failure that means another
      // run is starting this container. Docker reserves the name when
      // creating, so the error is the reliable sign:
      // `Conflict. The container name "/x" is already in use by container...`
      if (stderr.contains('is already in use')) {
        return null;
      }

      // Any other failure is a real error, reported as is. The container
      // may have been created but not started (e.g. a host port already
      // allocated: exit code 125, state `created`), which would block
      // later runs: removed by the ID this run got, never by name.
      if (id != null) {
        await DockerCMD.removeContainer(this, id, force: true);
      }

      throw StateError('Error running shared container `$name` '
          '(exit code: $exitCode): $stderr');
    } catch (_) {
      // Not left running when this run gives up on it (`SIGKILL`: it
      // ignores `SIGTERM`, see above). Already exited, if it failed.
      process.kill(ProcessSignal.sigkill);
      rethrow;
    } finally {
      try {
        if (idFile.existsSync()) idFile.deleteSync();
      } catch (_) {}
    }
  }

  /// Returns `true` if the container [containerId] was ever started (its
  /// `State.StartedAt`, kept after it exits, isn't Docker's zero time),
  /// `false` if not (yet), or `null` if it can't be inspected (already
  /// removed). Used by [_startSharedContainer].
  Future<bool?> _wasStarted(String containerId) async {
    var result = await Process.run(dockerBinaryPath!, [
      'container',
      'inspect',
      '--format',
      '{{.State.StartedAt}}',
      containerId,
    ]);
    if (result.exitCode != 0) return null;
    var startedAt = '${result.stdout}'.trim();
    return startedAt.isNotEmpty && !startedAt.startsWith('0001-');
  }

  /// Returns the container ID in the cidfile [idFile] (`docker run
  /// --cidfile`), or `null` if it doesn't exist (yet) or is empty.
  /// Unlike [_getContainerID] it doesn't wait for the file: polled by
  /// [_startSharedContainer] while its `docker run` runs, and read once
  /// it exited.
  static String? _readContainerIDFile(File idFile) {
    try {
      if (!idFile.existsSync()) return null;
      var id = idFile.readAsStringSync().trim();
      return id.isNotEmpty ? id : null;
    } catch (_) {
      return null;
    }
  }

  /// Whether the process [pid] (on this machine) exists, checked as the
  /// [spawnContainerReaper] watcher does (`kill -0`, or `Get-Process` on
  /// Windows), so both agree on when the container is to be removed (with
  /// `kill -0`, a process of another user counts as gone for both). If the
  /// check itself can't run, `true`: nothing is removed on a guess.
  ///
  /// Used by [_runShared] before attaching to a container with an explicit
  /// name started for another process.
  static Future<bool> isProcessRunning(int pid) async {
    try {
      var result = Platform.isWindows
          ? await Process.run('powershell', [
              '-NoProfile',
              '-NonInteractive',
              '-Command',
              'if (Get-Process -Id $pid -ErrorAction SilentlyContinue) '
                  '{ exit 0 } else { exit 1 }',
            ])
          // `$1`: the `pid`, a positional parameter (no quoting needed).
          : await Process.run('/bin/sh',
              ['-c', r'kill -0 "$1" 2>/dev/null', 'docker_commander', '$pid']);
      return result.exitCode == 0;
    } catch (e) {
      _log.warning("Can't check whether process $pid exists", e);
      return true;
    }
  }

  /// Spawns a detached process that waits until the process [pid] (on
  /// this machine) no longer exists, then removes the container
  /// [containerId] (`docker rm -f`). See
  /// [DockerRunOptions.stopWhenProcessExits].
  ///
  /// - By ID, never by name: when [pid] exits, the container may be long
  ///   gone, and its name taken by another, unrelated container.
  /// - Every 10 seconds it also checks that the container still exists,
  ///   and ends (removing nothing) once Docker reports it doesn't
  ///   (`No such container`), so watchers don't pile up. Any other
  ///   inspect error (the daemon unreachable for a moment) keeps it
  ///   watching.
  ///
  /// The watcher runs in its own session (`ProcessStartMode.detached`), so
  /// it outlives the calling process, even when that one is killed. It
  /// checks every second; the operating system could give a new process
  /// the same [pid] within that second, which isn't a practical concern.
  ///
  /// Returns `false` (and logs a warning) if the watcher can't be started.
  static Future<bool> spawnContainerReaper(
      String dockerBinaryPath, int pid, String containerId) async {
    late final String executable;
    late final List<String> args;

    if (Platform.isWindows) {
      // Single-quoted PowerShell strings: a `'` is escaped as `''`.
      String quote(String s) => "'${s.replaceAll("'", "''")}'";

      var docker = quote(dockerBinaryPath);
      var id = quote(containerId);

      executable = 'powershell';
      args = [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        '\$p = $pid; \$i = 0; '
            'while (Get-Process -Id \$p -ErrorAction SilentlyContinue) { '
            'Start-Sleep -Seconds 1; \$i++; '
            'if (\$i % 10 -eq 0) { '
            '\$o = & $docker container inspect --format . $id 2>&1 '
            '| Out-String; '
            "if (\$LASTEXITCODE -ne 0 -and \$o -match 'No such') { exit 0 } "
            '} }; '
            '& $docker rm -f $id *> \$null',
      ];
    } else {
      // The values are passed as positional parameters (`$1`...), so they
      // need no quoting inside the script. `kill -0` only checks that the
      // process exists.
      executable = '/bin/sh';
      args = [
        '-c',
        r'i=0; '
            r'while kill -0 "$1" 2>/dev/null; do '
            r'sleep 1; i=$((i+1)); '
            r'if [ $((i % 10)) -eq 0 ]; then '
            r'o=$("$2" container inspect --format . "$3" 2>&1) || '
            r'case "$o" in *"No such"*) exit 0;; esac; '
            r'fi; '
            r'done; '
            r'"$2" rm -f "$3" >/dev/null 2>&1',
        'docker_commander-reaper',
        '$pid',
        dockerBinaryPath,
        containerId,
      ];
    }

    try {
      await Process.start(executable, args, mode: ProcessStartMode.detached);
      _log.info('Container `$containerId` will be removed when process '
          '$pid exits');
      return true;
    } catch (e, s) {
      _log.warning(
          "Can't start the watcher that removes container `$containerId` "
          'when process $pid exits',
          e,
          s);
      return false;
    }
  }

  /// Attaches a runner to the running container [containerName]
  /// (see [DockerRunOptions.reuse]), following its logs.
  /// - [containerId]: the ID of that container, as [_runShared] found or
  ///   started it. Its logs and its exit are followed by ID, not by name.
  /// - [isReused]: `false` for the run that started the container.
  /// - [restarted]: this run started the stopped container again
  ///   (`docker start`, see [_runShared]); [isReused] is then `false`.
  /// - [replayStartupOutputOnAttach]: see [run].
  /// - [follow]: for the run that started the container, its `docker run`
  ///   (see [_startSharedContainer]) and `docker wait`; otherwise they're
  ///   started here (see [_followContainer]).
  ///
  /// The run that started the container follows its `docker run` (see
  /// [_startSharedContainer]), or, if [restarted], its logs since its last
  /// start (see [_currentRunLogsAfter]), and waits for its output to be
  /// ready as a plain [run] does.
  ///
  /// A run that attaches to a container already running doesn't keep its
  /// past output: replaying the whole log into every attached runner's
  /// buffer grows with every client (with `log_statement=all`, roughly
  /// quadratically). Instead:
  /// - Without ready functions ([hasReadyFunction] `false`): it follows the
  ///   logs from now on only (`--tail 0`) and is ready at once.
  /// - With ready functions: they are first checked against a one-shot
  ///   snapshot of the logs of the container's current run (see
  ///   [_readLogsSnapshot]). If ready there, the snapshot is dropped, and
  ///   it follows from now on only (`--tail 0`), ready at once. Otherwise
  ///   the container is still starting (the run that started it may still
  ///   be waiting for its ready output): the runner keeps the snapshot's
  ///   output and follows the lines after its last one (no gap, and no
  ///   line passed twice to the ready functions), and is ready when its
  ///   ready functions say so, as a plain [run].
  /// - For a remote caller with ready functions
  ///   ([replayStartupOutputOnAttach]): it replays the head of the log of
  ///   the container's current run (see [_readLogsHead]), then follows the
  ///   lines after it (or from now on, if the log went on after both
  ///   streams' heads),
  ///   and is ready at once: the caller checks the replayed output.
  ///
  /// A Docker healthcheck, if any, is also waited on (see [_runShared]),
  /// and the database configs check connections in their
  /// `initializeContainer` (`pg_isready`, `mysqladmin ping`).
  Future<DockerRunner> _attachRunner(
      int instanceID,
      String containerName,
      String containerId,
      String image,
      DockerRunOptions runOptions,
      bool outputAsLines,
      int? outputLimit,
      OutputReadyFunction stdoutReadyFunction,
      OutputReadyFunction stderrReadyFunction,
      OutputReadyType outputReadyType,
      {required bool isReused,
      required bool restarted,
      required bool hasReadyFunction,
      required bool replayStartupOutputOnAttach,
      _ContainerFollow? follow}) async {
    // For an attached run: follow from now on only (`--tail 0`), or the
    // lines after a timestamp (`--since`), see above.
    var followFromNow = false;
    String? followAfter;
    // A snapshot of the logs read to its end without being ready: the
    // runner takes it over and follows the lines after it.
    _LogsSnapshot? notReadySnapshot;
    // The head of the log replayed for a remote caller (see
    // [replayStartupOutputOnAttach]): the runner's initial output.
    (OutputStream, OutputStream)? replayedHead;

    if (follow != null) {
      // The `docker run` that started the container, attached to its whole
      // output (see [_startSharedContainer]).
    } else if (restarted) {
      // Started again by this run (`docker start`): its log still holds
      // the output of its previous run(s), whose ready lines must not make
      // this runner ready before the new start is. Only the output of this
      // run is followed (or the whole log, if the inspect fails).
      followAfter = await _currentRunLogsAfter(containerId);
    } else if (isReused && replayStartupOutputOnAttach) {
      // The caller checks readiness itself (a remote client, see [run]):
      // the startup output is replayed for its ready functions, and this
      // runner, with none of its own, is ready at once.
      //
      // Only the head of the current run's log is replayed (see
      // [_readLogsHead]), not the whole of it: the runner's buffer keeps
      // the last `outputLimit` entries, so a long log would push the
      // startup (ready) lines out before the caller's first sync, and it
      // would wait for them forever.
      var head = await _readLogsHead(
          containerId,
          await _currentRunLogsAfter(containerId),
          outputAsLines,
          outputLimit,
          stdoutReadyFunction,
          stderrReadyFunction);
      replayedHead = head.outputStreams;
      if (head.truncated) {
        // Both heads full before the end of the log: the lines after them
        // are skipped, from now on only.
        followFromNow = true;
      } else {
        // The whole log was read: the lines after it (no gap).
        followAfter = head.lastTimestamp;
      }
      outputReadyType = OutputReadyType.startsReady;
    } else if (isReused) {
      if (!hasReadyFunction) {
        followFromNow = true;
      } else {
        // Without the end of a previous run (never restarted, or the
        // inspect failed), the whole log: still correct, only more to read.
        var snapshot = await _readLogsSnapshot(
            containerId,
            await _currentRunLogsAfter(containerId),
            outputAsLines,
            outputLimit,
            stdoutReadyFunction,
            stderrReadyFunction,
            outputReadyType);
        if (snapshot.ready) {
          followFromNow = true;
        } else {
          // Still starting (the run that started it may still be waiting
          // for its ready output): only the lines after the snapshot, so
          // the ready functions see each line once.
          notReadySnapshot = snapshot;
          followAfter = snapshot.lastTimestamp;
        }
      }

      if (followFromNow) {
        // Its past output isn't replayed: the ready functions would never
        // see it (already checked, or none).
        outputReadyType = OutputReadyType.startsReady;
      }
    }

    var (process, containerWait) = follow ??
        await _followContainer(containerId, containerName,
            fromNow: followFromNow, after: followAfter);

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
        isShared: true,
        containerId: containerId,
        initialOutputStreams: notReadySnapshot?.outputStreams ?? replayedHead);

    runner._setContainerWait(containerWait);

    _runners[instanceID] = runner;
    _processes[instanceID] = runner;

    var ok = await _initializeAndWaitReady(runner, () async {
      // Only the run that started it configures the network, as [run] does:
      if (!isReused && containerNetwork != null) {
        await _configureContainerNetwork(containerNetwork, runner);
      }
    });

    // Its followed process ended while the container still runs (see
    // [DockerRunnerLocal._followEnded]): the runner was released, which
    // marks its output ready, but no ready output was ever seen. A clear
    // error, instead of a runner that looks ready but isn't running. The
    // container keeps running for its other runners.
    if (runner._followEnded) {
      throw StateError("Can't follow the output of shared container "
          '`$containerName` ($containerId): it ended while the container is '
          "still running (a logging driver that can't be read, like "
          '`--log-driver none`?). The container keeps running; this run is '
          'released.');
    }

    if (ok) {
      await runner.resolvePorts();
      _log.info('Runner[${isReused ? 'reused' : 'shared'}]: $runner');
    }

    return runner;
  }

  /// Starts following the container [containerId] (named [containerName])
  /// for a shared runner, by ID (the name may already belong to another
  /// container):
  /// 1. `docker wait` (see [DockerRunnerLocal._startContainerWait]), first:
  ///    a container that exits at once (and, with `--rm`, is removed) is
  ///    then already waited on, so its exit code is known.
  /// 2. `docker logs --follow`: the whole log; from now on only with
  ///    [fromNow] (`--tail 0`); or only the lines after the timestamp
  ///    [after] (a key of [_dockerLogTimestampKey]), read with
  ///    `--timestamps` and stripped of them (see
  ///    [_LogTimestampsStrippedProcess]), since Docker's `--since` also
  ///    keeps the lines at that timestamp.
  ///
  /// Used by [_attachRunner] (the run that started the container follows
  /// its `docker run` instead, see [_startSharedContainer]).
  Future<_ContainerFollow> _followContainer(
      String containerId, String containerName,
      {bool fromNow = false, String? after}) async {
    var containerWait = await DockerRunnerLocal._startContainerWait(
        this, containerId, containerName);

    var cmdArgs = [
      'logs',
      '--follow',
      if (fromNow) ...['--tail', '0'],
      if (after != null) ...['--timestamps', '--since', after],
      containerId,
    ];
    _log.info('attach[CMD]>\t$dockerBinaryPath ${cmdArgs.join(' ')}');

    try {
      var process = await Process.start(dockerBinaryPath!, cmdArgs);
      return (
        after != null ? _LogTimestampsStrippedProcess(process, after) : process,
        containerWait
      );
    } catch (_) {
      // Not left waiting for a container no runner follows:
      containerWait?.$1.kill();
      rethrow;
    }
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
    // Not kept until it expires as an exited process: a released runner has
    // no exit time (see [DockerRunnerLocal.release]).
    _processes.remove(runner.instanceID);

    // Before killing its processes: their exit must read as a release, not
    // as the container's exit.
    runner._released = true;
    // `SIGKILL`: the `docker run` followed by the runner that started the
    // container ignores `SIGTERM` (see [_startSharedContainer]). It holds
    // nothing to clean up, nor does `docker logs`.
    runner.process.kill(ProcessSignal.sigkill);
    runner._containerWaitProcess?.kill();

    _log.info('Runner released: $runner');
    return true;
  }

  /// The command arguments [args] joined for a log line, with secrets
  /// redacted per argument before joining (see
  /// [DockerHost.redactSecretArgs]): `-e POSTGRES_PASSWORD=...` of a
  /// `docker run`, `MYSQL_PWD=...` of a `docker exec`. Used by every
  /// `[CMD]>` log line of this host.
  static String _logArgs(List<String> args) =>
      DockerHost.redactSecretArgs(args).join(' ');

  /// Returns the timestamp (a key of [_dockerLogTimestampKey]) after which
  /// the log lines of the container [containerId] belong to its current
  /// run, or `null` if they all do (or it can't be inspected).
  ///
  /// A container started again (`docker start`, or by its restart policy)
  /// keeps the log of its previous runs. Its `State.FinishedAt` is when the
  /// previous run ended: the lines of that run are timestamped before it,
  /// and those of the current run after it, as the current run started
  /// later. Never restarted, it's Docker's zero time (`0001-01-01...`):
  /// the whole log is the current run's.
  ///
  /// Not `State.StartedAt`: the first lines of a run can be timestamped a
  /// moment before it (Docker records it after the process started), so a
  /// ready line printed at once would be cut off, and wait forever.
  ///
  /// Used by [_attachRunner].
  Future<String?> _currentRunLogsAfter(String containerId) async {
    var result = await Process.run(dockerBinaryPath!, [
      'container',
      'inspect',
      '--format',
      '{{.State.FinishedAt}}',
      containerId,
    ]);
    if (result.exitCode != 0) return null;
    var finishedAt = '${result.stdout}'.trim();
    // Docker's zero time: never stopped.
    if (finishedAt.startsWith('0001-')) return null;
    return _dockerLogTimestampKey(finishedAt);
  }

  /// Checks the ready functions against the output of the container
  /// [containerId] so far: a one-shot `docker logs --timestamps` (of the
  /// lines after [after], see [_currentRunLogsAfter], without `--follow`),
  /// streamed into [OutputStream]s built like a runner's (same functions,
  /// line mode and limit), so a function that looks at the stream's
  /// previous data (like PostgreSQL's) works as on a followed log.
  ///
  /// If ready, the streams are dropped: nothing of the past output stays
  /// in memory. If not (the log was read to its end), the result holds the
  /// streams and the timestamp of the last line read, so the runner goes on
  /// from there (see [_LogsSnapshot]): its ready functions never see a line
  /// twice (a function counting lines would count them twice).
  ///
  /// Bounded in memory and time:
  /// - The log is streamed in chunks, as a runner reads it, never loaded
  ///   whole: the streams keep at most their limit (the last `outputLimit`
  ///   lines, 1000 by default, as a runner), which holds the few dozen
  ///   startup lines the database ready functions look back at.
  /// - It stops reading (killing `docker logs`) as soon as the output is
  ///   ready. The ready lines are at the start of the log (the startup
  ///   output), so a long-running container with a large log (e.g.
  ///   `log_statement=all`) is read only up to them, not to its end. A
  ///   `--tail` would be the wrong bound: it keeps the end and drops them.
  ///
  /// Used by [_attachRunner] for a run attaching to a shared container.
  Future<_LogsSnapshot> _readLogsSnapshot(
      String containerId,
      String? after,
      bool outputAsLines,
      int? outputLimit,
      OutputReadyFunction stdoutReadyFunction,
      OutputReadyFunction stderrReadyFunction,
      OutputReadyType outputReadyType) async {
    if (outputReadyType == OutputReadyType.startsReady) {
      return _LogsSnapshot.ready();
    }

    var process = await Process.start(dockerBinaryPath!, [
      'logs',
      '--timestamps',
      // Docker's `--since` keeps the lines at [after] too: dropped below.
      if (after != null) ...['--since', after],
      containerId,
    ]);

    // The latest timestamp read, on either stream (both come from the same
    // log): the runner follows the lines after it.
    var lastTimestamp = after;
    void onTimestamp(String key) {
      if (lastTimestamp == null || key.compareTo(lastTimestamp!) > 0) {
        lastTimestamp = key;
      }
    }

    var anyReadyCompleter = Completer<bool>();
    var subscriptions = <StreamSubscription>[];
    var outputsDone = <Future<void>>[];

    late final OutputStream stdout;
    late final OutputStream stderr;

    bool isReady() => switch (outputReadyType) {
          OutputReadyType.stdout => stdout.isReady,
          OutputReadyType.stderr => stderr.isReady,
          OutputReadyType.any => stdout.isReady || stderr.isReady,
          OutputReadyType.startsReady => true,
        };

    // Completed by the first chunk after which the output is ready (per
    // [outputReadyType]): reading stops there.
    var readyFound = Completer<void>();

    OutputStream feed(OutputStreamType type, Stream<List<int>> timestamped,
        OutputReadyFunction readyFunction) {
      var output = _stripDockerLogTimestamps(timestamped,
          after: after, onTimestamp: onTimestamp);

      var done = Completer<void>();
      outputsDone.add(done.future);
      void onDone() {
        if (!done.isCompleted) done.complete();
      }

      void checkReady() {
        if (!readyFound.isCompleted && isReady()) readyFound.complete();
      }

      // As [DockerProcessLocal._buildOutputStream] reads a runner's output:
      if (outputAsLines) {
        var outputStream = OutputStream<String>(type, systemEncoding, true,
            outputLimit ?? 1000, readyFunction, anyReadyCompleter);
        subscriptions.add(output.transform(systemEncoding.decoder).listen((s) {
          outputStream.addLines(s);
          checkReady();
        }, onDone: onDone));
        return outputStream;
      } else {
        var outputStream = OutputStream<int>(type, systemEncoding, false,
            outputLimit ?? 1024 * 128, readyFunction, anyReadyCompleter);
        subscriptions.add(output.listen((b) {
          outputStream.addAll(b);
          checkReady();
        }, onDone: onDone));
        return outputStream;
      }
    }

    stdout = feed(OutputStreamType.stdout, process.stdout, stdoutReadyFunction);
    stderr = feed(OutputStreamType.stderr, process.stderr, stderrReadyFunction);

    // The ready output, or the end of the log (both streams done):
    await Future.any([readyFound.future, Future.wait(outputsDone)]);

    var ready = isReady();

    // Ready before the end of the log: the rest isn't needed.
    process.kill();
    for (var s in subscriptions) {
      await s.cancel();
    }

    // Reaps the process. Its exit code doesn't matter: a failed
    // `docker logs` (e.g. the container gone) has no ready output.
    await process.exitCode;

    if (ready) {
      stdout.dispose();
      stderr.dispose();
      return _LogsSnapshot.ready();
    }

    // Read to its end, not ready: the runner takes the streams over.
    return _LogsSnapshot.notReady((stdout, stderr), lastTimestamp);
  }

  /// The most bytes (of log output without timestamps, both streams)
  /// [_readLogsHead] reads once the head of one stream is full, waiting for
  /// the other's head: past it, reading stops (truncated). 1 MiB by
  /// default: well beyond any startup output, so the ready lines of a quiet
  /// stream are still found, while a multi-GB log isn't read to its end.
  static int logsHeadReadAfterHeadFullLimit = 1024 * 1024;

  /// The longest [_readLogsHead] keeps reading once the head of one stream
  /// is full (see [logsHeadReadAfterHeadFullLimit]): a slow `docker logs`
  /// doesn't delay the attach either.
  static Duration logsHeadReadAfterHeadFullTimeout = Duration(seconds: 2);

  /// Reads the head of the log of the container [containerId] (the lines
  /// after [after], see [_currentRunLogsAfter]): a one-shot `docker logs
  /// --timestamps`, without `--follow`, into [OutputStream]s built like a
  /// runner's (same functions, line mode and limit), which the runner then
  /// takes over (see [DockerProcessLocal]).
  ///
  /// The head is at most half the runner's limit (`outputLimit`: 1000
  /// lines, or 128 KiB in byte mode, by default) per stream: the startup
  /// output, where the ready lines are, fits in it, and the other half
  /// leaves room for the output that follows until the remote caller's
  /// first sync, so it doesn't push the head out of the buffer.
  ///
  /// Each stream has its own head: a noisy stream (e.g. PostgreSQL's
  /// STDERR with `log_statement=all`) filling its head must not stop the
  /// reading of the other, whose ready line may come later in the log. A
  /// stream whose head is full is still read (its lines dropped, only their
  /// timestamps kept) until the other's head is full too, or the log ends,
  /// or a bound is reached: [logsHeadReadAfterHeadFullLimit] bytes read (on
  /// both streams) or [logsHeadReadAfterHeadFullTimeout] elapsed since the
  /// first head filled, whichever comes first. Reading stops (killing
  /// `docker logs`) there, so a long-running container with a large log
  /// isn't read to its end, even with a quiet stream (e.g. PostgreSQL: all
  /// its output on STDERR, almost nothing on STDOUT, which never fills).
  ///
  /// The result's `truncated` tells if the log wasn't read to its end (both
  /// heads full, or a bound reached): the lines after the heads (or after
  /// the bound) aren't replayed, and the runner
  /// follows from now on. If not, `lastTimestamp` is that of the last line
  /// read on either stream, dropped ones included (or [after]): the runner
  /// follows the lines after it, so no line is lost or passed twice (a
  /// stream whose head was full skips the dropped lines).
  ///
  /// Used by [_attachRunner] for a remote caller's run attaching to a
  /// shared container (see [run]'s `replayStartupOutputOnAttach`).
  Future<
          ({
            (OutputStream, OutputStream) outputStreams,
            bool truncated,
            String? lastTimestamp
          })>
      _readLogsHead(
          String containerId,
          String? after,
          bool outputAsLines,
          int? outputLimit,
          OutputReadyFunction stdoutReadyFunction,
          OutputReadyFunction stderrReadyFunction) async {
    var limit = outputLimit ?? (outputAsLines ? 1000 : 1024 * 128);
    // Entries per stream: lines, or bytes in byte mode.
    var headLimit = limit ~/ 2;
    if (headLimit < 1) headLimit = 1;

    var process = await Process.start(dockerBinaryPath!, [
      'logs',
      '--timestamps',
      // Docker's `--since` keeps the lines at [after] too: dropped by
      // [_stripDockerLogTimestamps].
      if (after != null) ...['--since', after],
      containerId,
    ]);

    // The latest timestamp read, on either stream (both come from the same
    // log), including the lines dropped past a full head. Only used if the
    // log is read to its end (not truncated).
    var lastTimestamp = after;
    void onTimestamp(String key) {
      if (lastTimestamp == null || key.compareTo(lastTimestamp!) > 0) {
        lastTimestamp = key;
      }
    }

    // The streams (of 2) whose head is full. Each stream counts once.
    var headsFull = 0;
    // Completed when both heads are full, or when a bound past the first
    // full head is reached (see [logsHeadReadAfterHeadFullLimit]): reading
    // stops there.
    var stopReading = Completer<void>();
    void stop() {
      if (!stopReading.isCompleted) stopReading.complete();
    }

    // Bytes read (both streams, without timestamps) since the first head
    // filled, and the timer bounding that reading's duration.
    var readAfterHeadFull = 0;
    Timer? afterHeadFullTimer;

    var anyReadyCompleter = Completer<bool>();
    var subscriptions = <StreamSubscription>[];
    var outputsDone = <Future<void>>[];
    // Whether each stream was read to its end, by index (0: STDOUT, 1:
    // STDERR): the log was read to its end only if both were.
    var streamsEnded = [false, false];

    OutputStream feed(OutputStreamType type, Stream<List<int>> timestamped,
        OutputReadyFunction readyFunction) {
      var output = _stripDockerLogTimestamps(timestamped,
          after: after, onTimestamp: onTimestamp);

      var outputStream = outputAsLines
          ? OutputStream<String>(type, systemEncoding, true, limit,
              readyFunction, anyReadyCompleter)
          : OutputStream<int>(type, systemEncoding, false, limit, readyFunction,
              anyReadyCompleter);

      var done = Completer<void>();
      outputsDone.add(done.future);
      var streamIndex = type == OutputStreamType.stdout ? 0 : 1;

      // Lines (or bytes) taken so far.
      var taken = 0;
      // This stream's head is full: its next lines are dropped (still read,
      // so their timestamps count, see `onTimestamp`).
      var full = false;

      subscriptions.add(output.listen((chunk) {
        // Chunks still delivered before the subscriptions are cancelled:
        // the replay is decided (truncated), they're not part of it.
        if (stopReading.isCompleted) return;

        // Waiting for the other stream's head: bounded (see
        // [logsHeadReadAfterHeadFullLimit]).
        if (headsFull > 0) {
          readAfterHeadFull += chunk.length;
          if (readAfterHeadFull > logsHeadReadAfterHeadFullLimit) {
            stop();
            return;
          }
        }

        if (full) return;

        // Cut the chunk at the end of the head: a chunk (whole lines, see
        // [_stripDockerLogTimestamps]) can hold more lines than the limit,
        // which would push the first ones out of the stream.
        var end = chunk.length;
        if (outputAsLines) {
          for (var i = 0; i < chunk.length; ++i) {
            if (chunk[i] == 10 && ++taken >= headLimit) {
              end = i + 1;
              break;
            }
          }
        } else {
          if (end > headLimit - taken) end = headLimit - taken;
          taken += end;
        }

        var head = end == chunk.length ? chunk : chunk.sublist(0, end);
        if (outputStream is OutputStream<String>) {
          // Whole lines: no character split between chunks.
          outputStream.addLines(systemEncoding.decode(head));
        } else {
          (outputStream as OutputStream<int>).addAll(head);
        }

        if (taken >= headLimit) {
          full = true;
          if (++headsFull == 2) {
            stop();
          } else {
            // The first full head: the other stream is read for at most
            // this long (see [logsHeadReadAfterHeadFullTimeout]).
            afterHeadFullTimer = Timer(logsHeadReadAfterHeadFullTimeout, stop);
          }
        }
      }, onDone: () {
        streamsEnded[streamIndex] = true;
        if (!done.isCompleted) done.complete();
      }));

      return outputStream;
    }

    var stdout =
        feed(OutputStreamType.stdout, process.stdout, stdoutReadyFunction);
    var stderr =
        feed(OutputStreamType.stderr, process.stderr, stderrReadyFunction);

    // Both heads full, a bound reached, or the end of the log (both streams
    // done):
    await Future.any([stopReading.future, Future.wait(outputsDone)]);
    afterHeadFullTimer?.cancel();

    // Before the kill below, which ends the streams too: read to its end
    // only if both streams had ended by themselves (and no bound stopped
    // the reading first: then some chunks were left out of the heads).
    var truncated =
        stopReading.isCompleted || !(streamsEnded[0] && streamsEnded[1]);
    stop();

    process.kill();
    for (var s in subscriptions) {
      await s.cancel();
    }
    // Reaps the process. Its exit code doesn't matter: a failed `docker
    // logs` (e.g. the container gone) replays nothing.
    await process.exitCode;

    return (
      outputStreams: (stdout, stderr),
      truncated: truncated,
      lastTimestamp: lastTimestamp,
    );
  }

  /// A hash of what defines a reusable container: [image], [version],
  /// [containerName], [imageArgs] and [options], except the
  /// [DockerRunOptions.labelSession] label, so any session (including
  /// remote clients) finds the same container. See [DockerRunOptions.reuse].
  ///
  /// [DockerRunOptions.stopWhenProcessExits] (not a Docker argument) is
  /// part of it only without a [containerName]: each process then gets its
  /// own container. With an explicit name (one container per name), a new
  /// process reusing the name while the previous process's container still
  /// exists (its watcher not done yet, or its removal failed) would
  /// otherwise be refused as "another configuration": [_runShared] handles
  /// it instead (see [DockerRunOptions.stopWhenProcessExits]).
  static String computeConfigHash(
      String image,
      String? version,
      String? containerName,
      List<String>? imageArgs,
      DockerRunOptions options) {
    options = _withoutSessionLabel(options);

    var hasExplicitName = isNotEmptyString(containerName, trim: true);

    var key = [
      DockerHost.resolveImage(image, version),
      containerName ?? '',
      ...?imageArgs,
      '--',
      ...options.toArgs(),
      // Not a Docker argument, but without a name a container removed when
      // another process exits is another container (see above):
      if (options.stopWhenProcessExits != null && !hasExplicitName)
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

  /// Returns [options] without the [DockerRunOptions.labelSession] label.
  /// Used by [computeConfigHash] (any session finds the same container) and
  /// by [_runShared]: a shared container belongs to no session, so
  /// [DockerCommander.cleanupSession] of the session that started it never
  /// removes it while other sessions use it.
  static DockerRunOptions _withoutSessionLabel(DockerRunOptions options) {
    var labels = options.labels;
    if (labels == null || !labels.containsKey(DockerRunOptions.labelSession)) {
      return options;
    }
    return DockerRunOptions.fromJson({
      ...options.toJson(),
      'labels': {...labels}..remove(DockerRunOptions.labelSession),
    });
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
    _log.info('docker exec [CMD]>\t$dockerBinaryPath ${_logArgs(cmdArgs)}');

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
    _log.info('docker command [CMD]>\t$dockerBinaryPath ${_logArgs(cmdArgs)}');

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
      this.isShared = false,
      String? containerId,
      super.initialOutputStreams})
      : _id = containerId,
        super(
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

  /// Set by [DockerHostLocal._releaseRunner], before it kills [process]:
  /// its exit is then a release, not the container's exit (see
  /// [_resolveExitCode]).
  bool _released = false;

  /// Returns `true` if this shared runner was released (see [release]).
  bool get isReleased => _released;

  /// For a shared runner: a `docker wait <id>` (see [_startContainerWait]),
  /// started by [DockerHostLocal._attachRunner] before it follows the logs.
  /// [process] is a `docker logs --follow`, whose exit code is that of
  /// `docker logs` (`0` when the container stops, whatever its exit code),
  /// not the container's. `docker wait` prints the container's exit code
  /// when it stops, also for a container removed on exit (`--rm`), which
  /// can't be inspected afterwards. Killed on [release].
  Process? _containerWaitProcess;

  /// The STDOUT of [_containerWaitProcess]: the container's exit code.
  Future<String>? _containerWaitOutput;

  /// Starts `docker wait <containerId>` for a shared runner of the
  /// container [containerName] (see [_containerWaitProcess]), with its
  /// STDOUT collected. Returns `null` (and logs a warning) if it can't be
  /// started: the exit code then falls back (see [_resolveExitCode]).
  static Future<(Process, Future<String>)?> _startContainerWait(
      DockerHostLocal dockerHost,
      String containerId,
      String containerName) async {
    try {
      var waitProcess = await Process.start(
          dockerHost.dockerBinaryPath!, ['wait', containerId]);
      var output = waitProcess.stdout.transform(systemEncoding.decoder).join();
      // Drained, so the process never blocks on a full pipe:
      waitProcess.stderr.drain<void>();
      return (waitProcess, output);
    } catch (e) {
      _log.warning("Can't run `docker wait` for $containerName: $e");
      return null;
    }
  }

  /// Sets the [_containerWaitProcess] started by [_startContainerWait].
  /// Used by [DockerHostLocal._attachRunner].
  void _setContainerWait((Process, Future<String>)? containerWait) {
    if (containerWait == null) return;
    var (waitProcess, output) = containerWait;
    _containerWaitProcess = waitProcess;
    _containerWaitOutput = output;
  }

  @override
  Future<bool> initialize() async {
    var ok = await super.initialize();

    // A shared runner already has its container's ID (see
    // [DockerHostLocal._attachRunner]): never looked up again by name,
    // which may belong to another container by now.
    _id ??= await dockerHost._getContainerID(containerName, idFile);

    _ip = await DockerCMD.getContainerIP(dockerHost, id);

    return ok;
  }

  /// How long [_resolveExitCode] waits for `docker wait` once the followed
  /// [process] ended. When the container stops, both end together, so this
  /// is only reached if the logs ended while the container still runs (see
  /// [_followEnded]): without a bound, the runner would never exit nor be
  /// ready, and a [DockerHost.run] waiting for its ready output would hang.
  static const Duration _containerWaitAfterFollowEnd = Duration(seconds: 5);

  /// Set (with [isReleased]) when this shared runner's followed [process]
  /// ended while its container is still running: e.g. `docker logs
  /// --follow` failing at once on a container whose logging driver can't
  /// be read (`--log-driver none`), or the Docker CLI killed. The runner
  /// no longer follows the container: it's released, without an exit code
  /// (see [_resolveExitCode]). [DockerHostLocal._attachRunner] then fails
  /// the run, if not over yet.
  bool _followEnded = false;

  /// For a shared runner, the exit code of the container, not of its
  /// `docker logs --follow` [process] (see [_containerWaitProcess]):
  /// - `null` if released (see [release]): the container may still run.
  /// - Otherwise, waits for `docker wait` (the logs may end a moment before
  ///   the container does), at most [_containerWaitAfterFollowEnd]; if it
  ///   fails or times out, inspects the container: still running, the
  ///   followed process ended on its own (see [_followEnded]): the runner
  ///   is released, and `null` returned (no exit code); stopped, its
  ///   `State.ExitCode`; if it can't be inspected either (already
  ///   removed), the [processExitCode].
  @override
  Future<int?> _resolveExitCode(int processExitCode) async {
    if (!isShared) return processExitCode;
    if (_released) return null;

    var waitProcess = _containerWaitProcess;
    if (waitProcess != null) {
      // `null` on timeout: the container may still be running.
      var waitExitCode = await waitProcess.exitCode
          .then<int?>((c) => c)
          .timeout(_containerWaitAfterFollowEnd, onTimeout: () => null);
      if (_released) return null;
      if (waitExitCode != null) {
        var output = await _containerWaitOutput;
        var code = int.tryParse(output?.trim() ?? '');
        if (waitExitCode == 0 && code != null) return code;
      }
    }

    var containerId = _id;
    if (containerId != null && containerId.isNotEmpty) {
      var result = await Process.run(dockerHost.dockerBinaryPath!, [
        'container',
        'inspect',
        '--format',
        '{{.State.Running}}|{{.State.ExitCode}}',
        containerId,
      ]);
      if (result.exitCode == 0) {
        var parts = '${result.stdout}'.trim().split('|');
        if (parts[0] == 'true') {
          // Still running (also when paused or restarting): only the
          // followed process ended. Not an exit: released instead, which
          // also kills the pending `docker wait`.
          if (_released) return null;
          _log.warning('The output of shared container `$containerName` '
              '($containerId) is no longer followed: its followed process '
              '(`docker logs --follow`, or the `docker run` that started '
              'it) ended while the container is still running (a logging '
              "driver that can't be read, like `--log-driver none`?). "
              'Releasing its runner.');
          _followEnded = true;
          await dockerHost._releaseRunner(this);
          return null;
        }
        var code = parts.length > 1 ? int.tryParse(parts[1]) : null;
        if (code != null) return code;
      }
    }

    return processExitCode;
  }

  /// A released runner no longer follows its container: not running.
  @override
  bool get isRunning => !_released && super.isRunning;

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

  /// A shared runner stopped with [force] stops its container by ID (or
  /// name), not through [DockerHost.stopByInstanceID]: it also works after
  /// this runner was released (no longer registered in its host).
  @override
  Future<bool> stop({Duration? timeout, bool force = false}) {
    if (isShared) {
      if (!force) return release();
      var containerId = id;
      return dockerHost.stopByName(
          containerId != null && containerId.isNotEmpty
              ? containerId
              : containerName,
          timeout: timeout);
    }
    return dockerHost.stopByInstanceID(instanceID, timeout: timeout);
  }

  /// Releases this shared runner (see [DockerRunner.release]). Afterwards
  /// it isn't running ([isRunning] `false`), and [waitExit] returns `null`
  /// at once, without an [exitCode]: its container may still be running
  /// for other runners, and its exit is no longer followed.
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

  /// The STDOUT and STDERR [OutputStream]s to take over, already holding
  /// output read before [process] (with the same ready functions, line
  /// mode and limit), which [process]'s output then continues: a shared
  /// runner that attached to a container still starting (see
  /// [DockerHostLocal._readLogsSnapshot]). `null` for new streams.
  final (OutputStream, OutputStream)? _initialOutputStreams;

  DockerProcessLocal(
      DockerHostLocal dockerHost,
      int instanceID,
      String containerName,
      this.process,
      this.outputAsLines,
      this._outputLimit,
      this._stdoutReadyFunction,
      this._stderrReadyFunction,
      this._outputReadyType,
      {(OutputStream, OutputStream)? initialOutputStreams})
      : _initialOutputStreams = initialOutputStreams,
        super(dockerHost, instanceID, containerName);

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
      _setExitCode(await _resolveExitCode(exitCode));
    });

    var anyOutputReadyCompleter = Completer<bool>();

    setupStdout(_buildOutputStream(OutputStreamType.stdout, process.stdout,
        _stdoutReadyFunction, anyOutputReadyCompleter,
        initial: _initialOutputStreams?.$1));
    setupStderr(_buildOutputStream(OutputStreamType.stderr, process.stderr,
        _stderrReadyFunction, anyOutputReadyCompleter,
        initial: _initialOutputStreams?.$2));
    setupOutputReadyType(_outputReadyType);

    return true;
  }

  /// The exit code to report for [process]'s exit code
  /// [processExitCode]: the same, except for a shared runner (see
  /// [DockerRunnerLocal._resolveExitCode]). `null` means no exit to report
  /// (a released runner).
  Future<int?> _resolveExitCode(int processExitCode) async => processExitCode;

  /// Records the exit, with [exitCode] from [_resolveExitCode]. A `null`
  /// [exitCode] (a released runner) completes [waitExit] with `null`,
  /// without an [exitCode] or [exitTime].
  void _setExitCode(int? exitCode) {
    if (_exitCode != null || _exitCompleter.isCompleted) return;

    if (exitCode == null) {
      _log.info('RELEASED[instanceID: $instanceID]');
      _exitCompleter.complete(null);
      this.stdout?.getOutputStream().markReady();
      this.stderr?.getOutputStream().markReady();
      Future.delayed(Duration(seconds: 30), () => dispose());
      return;
    }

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

  /// Builds the [OutputStream] fed by [output], or feeds [initial] (see
  /// [_initialOutputStreams]), which keeps its own any-output-ready
  /// completer (shared with the other initial stream).
  OutputStream _buildOutputStream(
      OutputStreamType outputStreamType,
      Stream<List<int>> output,
      OutputReadyFunction outputReadyFunction,
      Completer<bool> anyOutputReadyCompleter,
      {OutputStream? initial}) {
    var done = Completer<void>();
    _outputsDone.add(done);
    void onDone() {
      if (!done.isCompleted) done.complete();
    }

    if (outputAsLines!) {
      var outputStream = initial as OutputStream<String>? ??
          OutputStream<String>(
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
      var outputStream = initial as OutputStream<int>? ??
          OutputStream<int>(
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

/// The state of a container with a shared name (see
/// [DockerRunOptions.reuse]), from `docker container inspect`. Used by
/// [DockerHostLocal._runShared] to decide whether to attach to it, wait,
/// or remove it.
class _SharedContainerState {
  /// The full container ID: removals target this container only, even if
  /// another one takes the name meanwhile.
  final String id;

  /// `created`, `running`, `exited`, `dead`, `restarting`, `removing` or
  /// `paused`.
  final String status;

  /// The exit code of an `exited` container.
  final int? exitCode;

  /// The Docker healthcheck status (`starting`, `healthy`, `unhealthy`),
  /// or empty without a healthcheck.
  final String health;

  /// The [DockerRunOptions.labelConfigHash] label (`<no value>` if
  /// missing).
  final String configHash;

  /// `true` if run with `--rm` (`HostConfig.AutoRemove`): Docker removes
  /// it when it stops, so it holds nothing worth keeping.
  final bool autoRemove;

  /// When Docker created it (`Created`), or `null` if it can't be parsed.
  /// Tells a `created` container left by a killed run from one being
  /// started (see [DockerHostLocal.sharedContainerCreatedGracePeriod]).
  final DateTime? createdAt;

  /// The [DockerRunOptions.labelStopWhenProcessExits] label: the `pid` of
  /// the process the container is removed with, or `null` if none.
  final int? stopWhenProcessExits;

  _SharedContainerState(
      {required this.id,
      required this.status,
      required this.exitCode,
      required this.health,
      required this.configHash,
      required this.autoRemove,
      required this.createdAt,
      required this.stopWhenProcessExits});
}

/// The processes that follow a shared container for a runner: the one
/// whose output the runner reads (a `docker logs --follow`, see
/// [DockerHostLocal._followContainer], or the `docker run` that started
/// it, see [DockerHostLocal._startSharedContainer]), and its `docker wait`
/// (see [DockerRunnerLocal._startContainerWait]), `null` if that one
/// couldn't be started.
typedef _ContainerFollow = (
  Process output,
  (Process, Future<String>)? containerWait
);

/// The result of [DockerHostLocal._readLogsSnapshot].
class _LogsSnapshot {
  /// `true` if the ready functions accepted the logs read.
  final bool ready;

  /// When not [ready]: the output streams the logs were read into, with
  /// their ready functions already called on every line read. The runner
  /// takes them over (see [DockerProcessLocal]), so it keeps that output
  /// (bounded by its limit) for functions that look back at it, and never
  /// passes those lines to the functions again.
  final (OutputStream, OutputStream)? outputStreams;

  /// When not [ready]: the timestamp (a key of [_dockerLogTimestampKey])
  /// of the last line read, or of the start of the logs read if none: the
  /// runner follows only the lines after it (see
  /// [DockerHostLocal._followContainer]). `null` to follow the whole log
  /// (nothing read, and no start time).
  final String? lastTimestamp;

  _LogsSnapshot.ready()
      : ready = true,
        outputStreams = null,
        lastTimestamp = null;

  _LogsSnapshot.notReady(this.outputStreams, this.lastTimestamp)
      : ready = false;
}

/// Matches a Docker log timestamp: RFC 3339 in UTC, with up to 9 digits of
/// fraction (`docker logs --timestamps` drops trailing zeros, as does
/// `docker inspect`). Used by [_dockerLogTimestampKey].
final RegExp _dockerLogTimestampPattern =
    RegExp(r'^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))?Z$');

/// Returns the Docker timestamp [timestamp] with its fraction padded to 9
/// digits, or `null` if it isn't one (see [_dockerLogTimestampPattern]).
///
/// Docker trims trailing zeros of the fraction, so its timestamps don't
/// compare as strings (`.1Z` > `.12Z`); padded, they do, to the
/// nanosecond (a [DateTime] keeps only microseconds). The key is still a
/// valid timestamp for `docker logs --since`.
String? _dockerLogTimestampKey(String timestamp) {
  var match = _dockerLogTimestampPattern.firstMatch(timestamp);
  if (match == null) return null;
  return '${match[1]}.${(match[2] ?? '').padRight(9, '0')}Z';
}

/// Strips the timestamp of each line of a `docker logs --timestamps`
/// [output] (`<timestamp> <line>`), and drops the lines timestamped at or
/// before [after] (a key of [_dockerLogTimestampKey]), if given.
/// [onTimestamp] receives the key of every line's timestamp.
///
/// Works on bytes, by whole lines (buffering a partial one), so it serves
/// both the line and the byte output modes. A line without a timestamp
/// passes as is. A log message longer than Docker's 16 KiB buffer is
/// stored in parts, each with its own timestamp but no line break between
/// them: only the first part's timestamp is stripped (not a concern for
/// the startup output that ready functions look at).
///
/// Used by [DockerHostLocal._readLogsSnapshot] and
/// [_LogTimestampsStrippedProcess].
Stream<List<int>> _stripDockerLogTimestamps(Stream<List<int>> output,
    {String? after, void Function(String timestampKey)? onTimestamp}) async* {
  const newline = 10;
  const space = 32;

  void addLine(List<int> line, List<int> out) {
    // A timestamp is ~30 bytes: a space further away isn't its end.
    var spaceIdx = line.indexOf(space);
    if (spaceIdx > 0 && spaceIdx <= 40) {
      var key = _dockerLogTimestampKey(String.fromCharCodes(line, 0, spaceIdx));
      if (key != null) {
        onTimestamp?.call(key);
        if (after != null && key.compareTo(after) <= 0) return;
        out.addAll(line.getRange(spaceIdx + 1, line.length));
        return;
      }
    }
    out.addAll(line);
  }

  var pending = <int>[];

  await for (var chunk in output) {
    pending.addAll(chunk);

    var out = <int>[];
    var lineStart = 0;
    while (true) {
      var lineEnd = pending.indexOf(newline, lineStart);
      if (lineEnd < 0) break;
      addLine(pending.sublist(lineStart, lineEnd + 1), out);
      lineStart = lineEnd + 1;
    }
    pending = pending.sublist(lineStart);

    if (out.isNotEmpty) yield out;
  }

  // A last line without a line break:
  if (pending.isNotEmpty) {
    var out = <int>[];
    addLine(pending, out);
    if (out.isNotEmpty) yield out;
  }
}

/// A `docker logs --follow --timestamps` [Process] whose [stdout] and
/// [stderr] have the timestamps stripped and the lines at or before
/// [after] dropped (see [_stripDockerLogTimestamps]): what a runner reads,
/// as if followed without timestamps from just after [after]. Used by
/// [DockerHostLocal._followContainer].
class _LogTimestampsStrippedProcess implements Process {
  final Process _process;

  @override
  final Stream<List<int>> stdout;

  @override
  final Stream<List<int>> stderr;

  _LogTimestampsStrippedProcess(this._process, String after)
      : stdout = _stripDockerLogTimestamps(_process.stdout, after: after),
        stderr = _stripDockerLogTimestamps(_process.stderr, after: after);

  @override
  IOSink get stdin => _process.stdin;

  @override
  int get pid => _process.pid;

  @override
  Future<int> get exitCode => _process.exitCode;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) =>
      _process.kill(signal);
}
