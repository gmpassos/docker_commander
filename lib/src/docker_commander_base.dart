import 'package:swiss_knife/swiss_knife.dart';

import 'docker_commander_commands.dart';
import 'docker_commander_host.dart';
import 'docker_commander_run_options.dart';

/// The Docker manager.
class DockerCommander extends DockerCMDExecutor {
  /// The current version of `docker_commander` package.
  // ignore: non_constant_identifier_names
  static final String VERSION = '3.2.0';

  /// Docker machine host.
  final DockerHost dockerHost;

  DockerCommander(this.dockerHost);

  /// Returns [dockerHost.session]
  int get session => dockerHost.session;

  bool? _initialized;
  Future<bool>? _initializing;

  /// Initializes instance.
  Future<bool> initialize() async {
    var initialized = _initialized;
    if (initialized != null) return initialized;

    return _initializing ??= dockerHost.initialize(this).then((hostOk) {
      _initialized = hostOk;
      _initializing = null;
      return hostOk;
    });
  }

  /// Returns [true] if is initialized, even if is initialized with errors.
  bool get isInitialized => _initialized != null;

  /// Returns [true] if is successfully initialized.
  bool get isSuccessfullyInitialized => _initialized ?? false;

  /// Ensures that this instance is initialized.
  Future<bool> ensureInitialized() async {
    if (isInitialized) return true;
    return initialize();
  }

  DateTime? _lastDaemonCheck;

  /// Returns the last [DateTime] that Docker daemon was checked.
  DateTime? get lastDaemonCheck => _lastDaemonCheck;

  /// Checks if Docker daemon is accessible.
  Future<void> checkDaemon() async {
    await ensureInitialized();

    if (!(await isDaemonRunning())) {
      throw StateError('Docker Daemon not running. DockerHost: $dockerHost');
    }

    _lastDaemonCheck = DateTime.now();
  }

  /// Returns [true] if Docker daemon is accessible.
  Future<bool> isDaemonRunning() async {
    return dockerHost.checkDaemon();
  }

  /// Creates a Docker container with [containerName], [image] and optional [version].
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
    // Before anything else, and also for a remote host:
    DockerHost.resolveRunOptions(
      cleanContainer: cleanContainer,
      restart: restart,
      options: options,
    ).validate();

    await ensureInitialized();
    return dockerHost.createContainer(
      containerName,
      imageName,
      version: version,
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
  }

  /// Removes a container by [containerNameOrID].
  Future<bool> removeContainer(String containerNameOrID,
          {bool force = false}) =>
      dockerHost.removeContainer(containerNameOrID, force: force);

  /// Starts a container by [containerNameOrID].
  Future<bool> startContainer(String containerNameOrID) =>
      dockerHost.startContainer(containerNameOrID);

  /// Stops a container by [containerNameOrID] with an optional [timeout].
  Future<bool> stopContainer(String containerNameOrID, {Duration? timeout}) =>
      dockerHost.stopByName(containerNameOrID, timeout: timeout);

  /// Runs a Docker container, using [image] and optional [version].
  ///
  /// [options] are merged over the other named parameters.
  ///
  /// Throws an [ArgumentError] for a [restart] policy with [cleanContainer]
  /// (the default): see [DockerRunOptions.validate].
  Future<DockerContainer?> run(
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
    bool outputAsLines = true,
    int? outputLimit,
    OutputReadyFunction? stdoutReadyFunction,
    OutputReadyFunction? stderrReadyFunction,
    DockerContainerInstantiator? dockerContainerInstantiator,
  }) async {
    // Before anything else, and also for a remote host:
    DockerHost.resolveRunOptions(
      cleanContainer: cleanContainer,
      restart: restart,
      options: options,
    ).validate();

    await ensureInitialized();

    var runner = await dockerHost.run(
      image,
      version: version,
      imageArgs: imageArgs,
      containerName: containerName,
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
      outputAsLines: outputAsLines,
      outputLimit: outputLimit,
      stdoutReadyFunction: stdoutReadyFunction,
      stderrReadyFunction: stderrReadyFunction,
    );

    if (runner == null) return null;

    DockerContainer? dockerContainer;

    if (dockerContainerInstantiator != null) {
      dockerContainer = dockerContainerInstantiator(runner);
    }

    dockerContainer ??= DockerContainer(runner);

    return dockerContainer;
  }

  @override
  bool isContainerARunner(String containerName) =>
      dockerHost.isContainerARunner(containerName);

  @override
  bool isContainerRunnerRunning(String containerName) =>
      dockerHost.isContainerRunnerRunning(containerName);

  @override
  Future<DockerProcess?> exec(
    String containerName,
    String? command,
    List<String> args, {
    bool outputAsLines = true,
    int? outputLimit,
    OutputReadyFunction? stdoutReadyFunction,
    OutputReadyFunction? stderrReadyFunction,
    OutputReadyType? outputReadyType,
  }) async {
    await ensureInitialized();
    return dockerHost.exec(containerName, command!, args,
        outputAsLines: outputAsLines,
        outputLimit: outputLimit,
        stdoutReadyFunction: stdoutReadyFunction,
        stderrReadyFunction: stderrReadyFunction,
        outputReadyType: outputReadyType);
  }

  @override
  Future<DockerProcess?> command(
    String command,
    List<String> args, {
    bool outputAsLines = true,
    int? outputLimit,
    OutputReadyFunction? stdoutReadyFunction,
    OutputReadyFunction? stderrReadyFunction,
    OutputReadyType? outputReadyType,
  }) async {
    await ensureInitialized();
    return dockerHost.command(command, args,
        outputAsLines: outputAsLines,
        outputLimit: outputLimit,
        stdoutReadyFunction: stdoutReadyFunction,
        stderrReadyFunction: stderrReadyFunction,
        outputReadyType: outputReadyType);
  }

  /// Executes Docker command `docker ps --format "{{.Names}}"`
  Future<List<String>?> psContainerNames({bool all = true}) async =>
      DockerCMD.psContainerNames(this, all: all);

  /// Lists the names of the containers with all the [labels].
  /// See [DockerCMD.listContainersByLabel].
  Future<List<String>?> listContainersByLabel(Map<String, String> labels,
          {bool all = true}) async =>
      DockerCMD.listContainersByLabel(this, labels, all: all);

  /// Removes the containers with all the [labels].
  /// Returns the names of the removed containers.
  Future<List<String>> removeContainersByLabel(
          Map<String, String> labels) async =>
      DockerCMD.removeContainersByLabel(this, labels);

  /// Removes the containers started by this [session]
  /// (see [DockerRunOptions.labelSession]).
  /// Returns the names of the removed containers.
  ///
  /// Shared containers ([DockerRunOptions.reuse]) carry no session label,
  /// so they're never removed here, even by the session that started them:
  /// other sessions (and processes) may be using them. They're removed by
  /// their [DockerRunOptions.stopWhenProcessExits] watcher, or by an
  /// explicit `stop(force: true)` of one of their runners.
  Future<List<String>> cleanupSession() async => removeContainersByLabel(
      {DockerRunOptions.labelSession: '${dockerHost.session}'});

  /// Returns `true` if [image] (with optional [version]) is available locally.
  Future<bool> imageExists(String image, {String? version}) async =>
      DockerCMD.imageExists(this, DockerHost.resolveImage(image, version));

  /// Pulls [image] (with optional [version]).
  Future<bool> pullImage(String image, {String? version}) async =>
      DockerCMD.pullImage(this, DockerHost.resolveImage(image, version));

  /// Pulls [image] (with optional [version]) if it isn't available locally.
  Future<bool> ensureImage(String image, {String? version}) async =>
      DockerCMD.ensureImage(this, DockerHost.resolveImage(image, version));

  /// Returns the published ports of [containerNameOrID], as
  /// container port → host port.
  Future<Map<int, int>?> getContainerPortMappings(
          String containerNameOrID) async =>
      DockerCMD.getContainerPortMappings(this, containerNameOrID);

  /// Returns a list of services names.
  Future<List<String>?> listServicesNames() async =>
      DockerCMD.listServicesNames(this);

  /// Returns a list of [ServiceTaskInfos] of a service by [serviceName].
  Future<List<ServiceTaskInfos>?> listServiceTasks(String serviceName) async =>
      DockerCMD.listServiceTasks(this, serviceName);

  /// Opens a Container logs, by [containerNameOrID].
  Future<DockerProcess?> openContainerLogs(String containerNameOrID) =>
      dockerHost.openContainerLogs(containerNameOrID);

  /// Opens a Service logs, by [serviceNameOrTask].
  Future<DockerProcess?> openServiceLogs(String serviceNameOrTask) =>
      dockerHost.openServiceLogs(serviceNameOrTask);

  int _networkCounter = 0;

  /// Creates a Docker network with [networkName].
  Future<String?> createNetwork([String? networkName]) {
    if (isEmptyString(networkName, trim: true)) {
      networkName =
          'docker_commander_network-${dockerHost.session}-${++_networkCounter}';
    }
    return DockerCMD.createNetwork(this, networkName);
  }

  /// Removes a Docker network with [networkName].
  Future<bool> removeNetwork(String? networkName) =>
      DockerCMD.removeNetwork(this, networkName);

  /// Returns the container IP by [name].
  Future<String?> getContainerIP(String name) async =>
      DockerCMD.getContainerIP(this, name);

  SwarmInfos? _swarmInfos;

  /// Returns a [SwarmInfos]. Only if in Swarm mode.
  Future<SwarmInfos?> getSwarmInfos() async {
    _swarmInfos ??= await DockerCMD.getSwarmInfos(this);
    return _swarmInfos;
  }

  /// Initialize swarm mode. Returns the secret key to join the cluster.
  Future<SwarmInfos?> swarmInit(
      {String? advertiseAddress, String? listenAddress}) async {
    var swarmInfos = await DockerCMD.swarmInit(this,
        advertiseAddress: advertiseAddress, listenAddress: listenAddress);
    _swarmInfos = swarmInfos;
    return swarmInfos;
  }

  /// Leaves a swarm cluster.
  Future<bool> swarmLeave({bool force = false}) {
    _swarmInfos = null;
    return DockerCMD.swarmLeave(this, force: force);
  }

  /// Returns the node ID of the current Docker Daemon the swarm cluster.
  Future<String?> swarmSelfNodeID() => DockerCMD.swarmSelfNodeID(this);

  /// Returns true if this Docker Daemon is in Swarm mode.
  Future<bool> isInSwarmMode() async {
    var myNodeID = await swarmSelfNodeID();
    return isNotEmptyString(myNodeID, trim: true);
  }

  /// Creates a Docker service with [serviceName], [image] and optional [version].
  /// Note that the Docker Daemon should be in Swarm mode.
  Future<Service?> createService(
    String serviceName,
    String imageName, {
    String? version,
    int? replicas,
    List<String>? ports,
    String? network,
    String? hostname,
    Map<String, String>? environment,
    Map<String, String>? volumes,
    String? healthCmd,
    Duration? healthInterval,
    int? healthRetries,
    Duration? healthStartPeriod,
    Duration? healthTimeout,
  }) async {
    await ensureInitialized();
    return dockerHost.createService(
      serviceName,
      imageName,
      version: version,
      replicas: replicas,
      ports: ports,
      network: network,
      hostname: hostname,
      environment: environment,
      volumes: volumes,
      healthCmd: healthCmd,
      healthInterval: healthInterval,
      healthRetries: healthRetries,
      healthStartPeriod: healthStartPeriod,
      healthTimeout: healthTimeout,
    );
  }

  /// Closes this instances, and internal [dockerHost].
  Future<void> close() async {
    try {
      return await dockerHost.close();
    }
    // ignore: empty_catches
    catch (e) {}
  }

  @override
  String toString() {
    return 'DockerCommander{dockerHost: $dockerHost, initialized: $isInitialized. lastDaemonCheck: $lastDaemonCheck}';
  }

  /// Creates a temporary file.
  @override
  Future<String?> createTempFile(String content) =>
      dockerHost.createTempFile(content);

  /// Deletes a temporary [filePath].
  @override
  Future<bool> deleteTempFile(String filePath) =>
      dockerHost.deleteTempFile(filePath);

  /// List the current available formulas names.
  Future<List<String>> listFormulasNames() => dockerHost.listFormulasNames();

  /// Returns the class name of a formula.
  Future<String?> getFormulaClassName(String formulaName) =>
      dockerHost.getFormulaClassName(formulaName);

  /// Returns the formula fields/properties.
  Future<Map<String, Object>> getFormulaFields(String formulaName) =>
      dockerHost.getFormulaFields(formulaName);

  /// List the functions of a formula.
  Future<List<String>> listFormulasFunctions(String formulaName) =>
      dockerHost.listFormulasFunctions(formulaName);

  /// Executes a formula function.
  Future<dynamic> formulaExec(String formulaName, String functionName,
          [List? arguments, Map<String, dynamic>? fields]) =>
      dockerHost.formulaExec(formulaName, functionName, arguments, fields);
}

typedef DockerContainerInstantiator = DockerContainer? Function(
    DockerRunner runner);

/// A Docker container being executed.
class DockerContainer {
  final DockerRunner runner;

  DockerContainer(this.runner);

  /// Dart instance ID.
  int get instanceID => runner.instanceID;

  /// Name of the Docker container.
  String get name => runner.containerName;

  /// ID of the Docker container.
  String? get id => runner.id;

  /// Waits for the container, ensuring that is started.
  Future<bool> waitReady() => runner.waitReady();

  /// Waits container to exit. Returns the process exit code.
  Future<int?> waitExit() => runner.waitExit();

  /// Returns [true] if this container is started and ready.
  bool get isReady => runner.isReady;

  /// Returns [true] if this containers is running.
  bool get isRunning => runner.isRunning;

  /// Executes a [command] inside this container with [args]
  /// (if [isRunning] or returns null).
  Future<DockerProcess?>? exec(
    String command,
    List<String> args, {
    bool outputAsLines = true,
    int? outputLimit,
    OutputReadyFunction? stdoutReadyFunction,
    OutputReadyFunction? stderrReadyFunction,
    OutputReadyType? outputReadyType,
  }) {
    if (!isRunning) {
      return null;
    }
    return runner.dockerHost.exec(name, command, args,
        outputAsLines: outputAsLines,
        outputLimit: outputLimit,
        stdoutReadyFunction: stdoutReadyFunction,
        stderrReadyFunction: stderrReadyFunction,
        outputReadyType: outputReadyType);
  }

  /// Calls [exec] than [waitExit].
  Future<int?> execAndWaitExit(String command, List<String> args) async {
    var process = await exec(command, args);
    if (process == null) return null;
    return process.waitExit();
  }

  /// Calls [exec] than [waitStdout].
  Future<Output?> execAndWaitStdout(String command, List<String> args,
      {int? desiredExitCode}) async {
    var process = await exec(command, args);
    if (process == null) return null;
    return process.waitStdout(desiredExitCode: desiredExitCode);
  }

  /// Calls [exec] than [waitStderr].
  Future<Output?> execAndWaitStderr(String command, List<String> args,
      {int? desiredExitCode}) async {
    var process = await exec(command, args);
    if (process == null) return null;
    return process.waitStderr(desiredExitCode: desiredExitCode);
  }

  /// Calls [execAndWaitStdoutAsString] and returns [Output.asString].
  Future<String?> execAndWaitStdoutAsString(String command, List<String> args,
      {bool trim = false, int? desiredExitCode}) async {
    var output = await execAndWaitStdout(command, args,
        desiredExitCode: desiredExitCode);
    return _waitOutputAsString(output, trim);
  }

  /// Calls [execAndWaitStderrAsString] and returns [Output.asString].
  Future<String?> execAndWaitStderrAsString(String command, List<String> args,
      {bool trim = false, int? desiredExitCode}) async {
    var output = await execAndWaitStderr(command, args,
        desiredExitCode: desiredExitCode);
    return _waitOutputAsString(output, trim);
  }

  String? _waitOutputAsString(Output? output, bool trim) {
    if (output == null) return null;
    var s = output.asString;
    if (trim) {
      s = s.trim();
    }
    return s;
  }

  /// Call POSIX `which` command.
  /// Calls [exec] with command `which` and args [commandName].
  /// Caches response than returns the executable path for [commandName].
  Future<String?> execWhich(String commandName,
          {bool ignoreCache = false, String? def}) async =>
      runner.dockerHost
          .execWhich(name, commandName, ignoreCache: ignoreCache, def: def);

  /// Call POSIX `cat` command.
  /// Calls [exec] with command `cat` and args [filePath].
  /// Returns the executable path for [filePath].
  Future<String?> execCat(String filePath, {bool trim = false}) async {
    return DockerCMD.execCat(runner.dockerHost, name, filePath, trim: trim);
  }

  /// Executes a shell [script]. Tries to use `bash` or `sh`.
  /// Note that [script] should be inline, without line breaks (`\n`).
  Future<DockerProcess?> execShell(String script, {bool sudo = false}) async =>
      DockerCMD.execShell(runner.dockerHost, name, script, sudo: sudo);

  /// Save the file [filePath] with [content], inside this container.
  Future<bool> putFileContent(String filePath, String content,
          {bool sudo = false, bool append = false}) async =>
      DockerCMD.putFileContent(runner.dockerHost, name, filePath, content,
          sudo: sudo, append: append);

  /// Append to the file [filePath] with [content], inside this container.
  Future<bool> appendFileContent(String filePath, String content,
          {bool sudo = false}) async =>
      DockerCMD.appendFileContent(runner.dockerHost, name, filePath, content,
          sudo: sudo);

  /// Copy a host file, at [hostFilePath], inside this container,
  /// with internal file path [containerFilePath].
  Future<bool> copyFileToContainer(
          String hostFilePath, String containerFilePath) =>
      DockerCMD.copyFileToContainer(
          runner.dockerHost, name, hostFilePath, containerFilePath);

  /// Copy a file inside this container, with path [containerFilePath],
  /// to the host machine, at [hostFilePath].
  Future<bool> copyFileFromContainer(
          String containerFilePath, String hostFilePath) =>
      DockerCMD.copyFileFromContainer(
          runner.dockerHost, name, containerFilePath, hostFilePath);

  /// Stops this container.
  ///
  /// A shared container ([isShared], run with [DockerRunOptions.reuse]) is
  /// only released (see [release]), unless [force] is `true`.
  Future<bool> stop({Duration? timeout, bool force = false}) =>
      runner.stop(timeout: timeout, force: force);

  /// Releases this container's runner without stopping the container,
  /// which keeps running for its other runners. See [DockerRunner.release].
  Future<bool> release() => runner.release();

  /// The `STDOUT` of the container.
  Output? get stdout => runner.stdout;

  /// The `STDERR` of the container.
  Output? get stderr => runner.stderr;

  /// List of mapped ports.
  List<String> get ports => runner.ports;

  /// List of mapped ports as [Pair<int>] (host port, container port).
  /// A port bound to an IP (`ip:hostPort:containerPort`) ignores the IP.
  List<Pair<int>> get portsAsPair => ports.map((e) {
        var parts = e.split(':');
        if (parts.length > 2) parts = parts.sublist(parts.length - 2);
        var p1 = parseInt(parts[0])!;
        var p2 = parts.length > 1 ? (parseInt(parts[1]) ?? p1) : p1;
        return Pair(p1, p2);
      }).toList();

  /// List of host ports.
  List<int> get hostPorts => portsAsPair.map((e) => e.a).toList();

  /// List of container ports.
  List<int> get containerPorts => portsAsPair.map((e) => e.b).toList();

  /// The host port mapped to [containerPort], or `null` if not published.
  ///
  /// For a port published on a host port chosen by Docker (host port `0`,
  /// see [DockerRunOptions.ports]), this is the port Docker chose.
  int? hostPortFor(int containerPort) {
    for (var p in portsAsPair) {
      if (p.b == containerPort) return p.a > 0 ? p.a : null;
    }
    return null;
  }

  /// Returns `true` if this container was already running and was reused
  /// (see [DockerRunOptions.reuse]).
  bool get isReused => runner.isReused;

  /// Returns `true` if this container can be shared with other runners
  /// (see [DockerRunner.isShared]).
  bool get isShared => runner.isShared;

  /// Returns the health status of this container (`starting`, `healthy` or
  /// `unhealthy`), or `null` if it has no health check.
  Future<String?> healthStatus() =>
      DockerCMD.getContainerHealthStatus(runner.dockerHost, name);

  /// Waits for this container's health check to report `healthy`.
  /// Returns `false` if it reports `unhealthy`, has no health check, or
  /// [timeout] (default: 1 minute) passes.
  Future<bool> waitHealthy(
      {Duration? timeout,
      Duration interval = const Duration(milliseconds: 250)}) async {
    var deadline = DateTime.now().add(timeout ?? Duration(minutes: 1));

    while (true) {
      var status = await healthStatus();
      if (status == 'healthy') return true;
      if (status == null || status == 'unhealthy') return false;

      if (DateTime.now().isAfter(deadline)) return false;
      await Future.delayed(interval);
    }
  }

  @override
  String toString() {
    return 'DockerContainer{runner: $runner}';
  }

  /// Opens this Container logs:
  Future<DockerProcess?> openLogs(String containerNameOrID) =>
      runner.dockerHost.openContainerLogs(name);

  /// Returns this Container logs as [String].
  Future<String?> catLogs({
    bool stderr = false,
    Pattern? waitDataMatcher,
    Duration? waitDataTimeout,
    bool waitExit = false,
    int? desiredExitCode,
    bool follow = false,
  }) =>
      runner.dockerHost.catContainerLogs(name,
          stderr: stderr,
          waitDataMatcher: waitDataMatcher,
          waitDataTimeout: waitDataTimeout,
          waitExit: waitExit,
          desiredExitCode: desiredExitCode,
          follow: follow);
}
