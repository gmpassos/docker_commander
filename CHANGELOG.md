## 3.2.0

Shared containers: one database server for a whole test run (all the test
files of a `dart test` run, which runs them in one process), with a database
per test file, removed when the run ends.

- **`apollovm` ^2.36.3**: 2.36.1 and 2.36.2 fail to load the formulas
  (`Can't find variable: 'name'`, for a class field read in a string
  interpolation while the formulas load concurrently).

- **Race-free reuse** (`DockerRunOptions(reuse: true)`): the container is named
  after its config hash (`DockerHostLocal.sharedContainerName`), unless a name
  is given. `docker run --name` refuses a name in use, so of runs starting at
  the same moment, in any process, exactly one starts the container; the
  others wait until it runs (`DockerHostLocal.sharedContainerWaitTimeout`)
  and attach to it. The starting runner follows its `docker run
  --sig-proxy=false` (attached from before the start, so a container that
  crashes at once keeps its output and exit code, even with `--rm`; its
  signals aren't forwarded, so the container outlives it; a release kills
  it with `SIGKILL`, as it ignores `SIGTERM`). An attached runner follows
  the logs, and keeps no past output (no replay of the whole log into every
  client's buffer). Without ready functions, it follows from attach time
  (`docker logs --follow --tail 0`) and is ready at once. With ready
  functions, they're first checked against a one-shot snapshot of the logs
  of the container's current run (streamed, and read only until the output
  is ready, so a long log isn't read to its end): if ready, the snapshot is
  dropped and it follows from attach time; if not (the container is still
  starting), it keeps the snapshot and follows only the lines after its last
  one (`docker logs --timestamps --since <last>`, timestamps stripped), so
  each line reaches the ready functions once, and is ready when they say
  so, as a plain run. The current run's lines are those after the previous
  run ended (`State.FinishedAt`; the whole log if never stopped), not after
  `State.StartedAt`, before which the first lines can be timestamped. It
  also waits for the container's Docker healthcheck, if any; the database
  configs then wait for `pg_isready` / `mysqladmin ping`.
  - A shared runner's `exitCode` / `waitExit()` are the container's exit
    code (from `docker wait`, also for a container removed on exit), not
    those of the `docker logs --follow` process it follows. Both follow the
    container by the ID the run started or found (never looked up again by
    name), and `docker wait` starts before the logs are followed, so a
    container that exits at once (and is removed, `--rm`) still reports its
    exit code.
  - If a shared runner's followed process ends while its container still
    runs (e.g. `docker logs` can't read a `--log-driver none` container),
    it waits at most 5s for `docker wait`, then is released (no exit code,
    not running), instead of waiting forever; a run still waiting for its
    ready output then throws a `StateError`.
  - Only a `docker run` failing because the name is in use counts as losing
    the race. Any other failure (e.g. a host port already allocated) throws
    a `StateError` with Docker's error at once, after removing the container
    that run created (by its ID, from the cidfile).
  - A container with that name but another config hash (an explicit name) is
    an error: it's never attached to nor removed.
  - A stopped container with that name and hash, given an explicit name and
    run without `--rm` (`cleanContainer: false`), is kept on purpose (its
    data, e.g. in an anonymous volume, outlives a stop): it's started again
    (`docker start`, by ID) and attached to, never removed. The run that
    started it again is its starter (`isReused` is `false`: it configures
    the network host mapping and spawns the `stopWhenProcessExits` watcher),
    follows its logs since that start only (`--since <State.StartedAt>`, so
    the previous run's ready lines don't count), and its runner is still
    shared. If it stops again after this run started it, the run throws a
    `StateError` with its exit code and last log lines. Such a container
    found `dead` (Docker failed to stop or remove it) is never removed
    either (its data would be lost): the run throws a `StateError`, for the
    user to handle it.
  - A stopped container with that name and hash run with `--rm` is being
    removed by Docker (e.g. after another process's `stop(force: true)`):
    the run waits for the name to be free (also removing it by ID) and
    starts a new one. Never reported as failing on start: the run that
    starts a container reports its exit itself.
  - Any other stopped container with that name and hash (the generated
    name, no `--rm`) is removed (by ID) to free the name, once per run: if
    another container (another ID) with that name is then found stopped
    too, the run throws a `StateError` with its exit code and last log
    lines (a container failing on start isn't restarted in a loop). The
    same container seen again (its removal failed) is only removed again.
  - A container left `created` (its run killed between create and start) is
    removed, and the run starts it, only once it's older (by its Docker
    `Created` time, or by how long this run has seen it `created`) than
    `DockerHostLocal.sharedContainerCreatedGracePeriod` (2 minutes): a
    younger one may still be being started by its run (a slow Docker
    Desktop), so it's waited on (up to `sharedContainerWaitTimeout`). Stuck
    again, it throws.
  - Shared containers carry no session label: `cleanupSession()` never
    removes them, not even for the session that started them, as other
    sessions may be using them. They're removed by their
    `stopWhenProcessExits` watcher, or by `stop(force: true)`.
  - Through a remote host, a run with ready functions sends
    `hasReadyFunction`: a server attaching to a running shared container
    then replays the head of its current run's log (at most half of
    `outputLimit` per stream, where the startup output is, so a long log
    can't push the ready lines out of the server runner's buffer before the
    client's first sync; each stream has its own head, so a noisy stream
    doesn't hide the other's ready line; once one head is full, the other
    stream is read for at most 1 MiB or 2s,
    `DockerHostLocal.logsHeadReadAfterHeadFullLimit` / `...Timeout`, so a
    quiet STDOUT doesn't make a multi-GB STDERR log, as PostgreSQL's, be read
    to its end on every attach; past it, the replay is truncated) and
    follows it from there, and answers
    `replaysStartupOutput`, so the client's ready functions check (and wait
    for) the startup output, as a local attached run does. An older server
    ignores it (and doesn't answer it): the client's attached runner is
    then ready at once, as before. `DockerHostLocal.run` takes
    `replayStartupOutputOnAttach` for this.
- **Release on stop**: `DockerRunner.isShared` / `DockerContainer.isShared`: a
  runner of a `reuse` run. `stop()` on a shared runner only releases it
  (`release()`): it stops following the logs and is forgotten, and the
  container keeps running for its other runners. `stop(force: true)` stops it
  for all, by container ID (also after the runner was released). Runners of
  other containers stop as before (their `release()` does nothing and
  returns `false`).
  - A released runner isn't running (`isRunning` is `false`), and its
    `waitExit()` returns `null`, without an `exitCode`: its container may
    still run, and its exit isn't followed anymore.
  - `DockerHost.stopRunners()` releases shared runners (stops the others).
  - **Behavior change:** in 3.1.0 `stop()` stopped a reused container for all
    its runners; pass `force: true` for that now.
  - Through a remote host, `release()` also releases the server's runner
    (new server operation `release`). With an older server, it's logged and
    only the client's runner is released.
- **Removed when a process exits**:
  `DockerRunOptions.stopWhenProcessExits` (a `pid` on the Docker host
  machine): when a container is started (not when attached to), a detached
  watcher waits until that process no longer exists, then runs
  `docker rm -f` on the container's ID (never its name, which a later,
  unrelated container may have taken). It ends early, removing nothing,
  once the container no longer exists (checked every 10s). It outlives the
  process that spawned it, also when killed (`kill -9`). macOS/Linux: a
  `sh` loop on `kill -0`; Windows: a PowerShell loop on `Get-Process`.
  `DockerHostLocal.spawnContainerReaper`.
  - Not a Docker argument; part of `toJson` / `fromJson` and of the console
    properties (`stop-when-process-exits`). Part of the config hash only
    without a container name (runs of other processes get other
    containers). With an explicit name (one container per name) it isn't,
    so a new process reusing the name isn't refused as "another
    configuration": it attaches to the running container, still removed
    with the process that started it (label
    `DockerRunOptions.labelStopWhenProcessExits`). If that process no longer
    exists (its watcher not done yet, or its removal failed), the run
    removes the container itself and starts a new one, instead of attaching
    to a container about to be removed (`DockerHostLocal.isProcessRunning`).
  - A remote host refuses it (`ArgumentError`): the `pid` would be of another
    machine. The server also ignores it (logging a warning) in the options
    of a `run` / `create` request, so another client can't make it remove
    a container started there.
- **Readiness**: `PostgreSQLContainer.waitReadyForConnections` (`pg_isready`)
  and `MySQLContainer.waitReadyForConnections` (`mysqladmin ping`), through
  the Unix socket inside the container (independent of `listen_addresses` /
  `bind-address`; PostgreSQL on the server's port, MySQL on the `socket` of
  the settings, if set), once the image's entrypoint handed over to the
  server, so the temporary server of the first-time setup doesn't count.
  Their configs wait for it (up to
  `defaultReadyForConnectionsTimeout`, 60s) after starting or attaching, and
  throw a `StateError` if the server never accepts connections. The
  entrypoint counts as running only while a process's program or first
  argument is `docker-entrypoint*`, and an init process (`docker-init` of
  `DockerRunOptions(init: true)`, or `tini`) is skipped: with one, PID 1's
  command line names the entrypoint for the container's whole life.
- `DockerContainerConfig.run`: if `initializeContainer` throws (e.g. a
  database never ready), the container is stopped before the error is
  rethrown, so it doesn't keep running (and holding its ports) with no
  caller to stop it. A shared container is never stopped there, even by the
  run that started it (other runs may already be attached: a container
  without a healthcheck is attachable as soon as it starts): its
  runner is only released.
- `OutputStream`: the entries over its limit are dropped in one
  `removeRange`, not one `removeAt(0)` each (quadratic on a large batch).
- **Multiple databases** on `PostgreSQLContainer` and `MySQLContainer`:
  `createDatabase(name, {template})` (a template copy: PostgreSQL only; MySQL
  throws an `UnsupportedError`), `dropDatabase(name, {force})` (PostgreSQL:
  `WITH (FORCE)`; MySQL: kills the database's connections first),
  `listDatabases()` (without templates / system schemas) and
  `databaseExists(name)`.
  - `runSQL`, `runSQLScript`, `psqlCMD` and `mysqlCMD` take an optional
    `database` (default: the config's).
  - A new database's name must match `databaseNamePattern` (ASCII letters,
    digits and `_`, not starting with a digit, at most 63 characters), else
    an `ArgumentError`. A name referring to an existing database (`template`,
    `databaseExists`, `dropDatabase`, the `database` parameters) may also be
    any `configNamePattern` name, like a config's `my-app`. Names are always
    quoted as identifiers (MySQL: backticks).
  - PostgreSQL's `createDatabase` / `dropDatabase` run connected to `postgres`
    (`template1` when `postgres` is involved), not to the config's database,
    so it can be the template of a copy (PostgreSQL refuses to copy a
    template with a connection to it).
- **Config names checked**: `PostgreSQLContainerConfig`'s `pgUser` /
  `pgDatabase` and `MySQLContainerConfig`'s `dbUser` / `dbName` must match
  `configNamePattern` (ASCII letters, digits, `_`, `.` and `-`, not starting
  with `.` or `-`), else an `ArgumentError`. `psqlCMD` and `mysqlCMD` pass
  every value (the command included, as is) as a separate argument, no
  longer inside a shell script.
- `DockerHostLocal.getRunnerByName` prefers a running runner (several can
  follow one shared container).
- `PostgreSQLContainerConfig.serverPort`: the `port` of `settings`, else
  `postgresPort`, else 5432. `psql` commands run inside the container
  (`runSQL`, `runSQLScript`, `psqlCMD`, the database methods) pass it, and
  the same host as the readiness check (the first `unix_socket_directories`
  of `settings`), so a server on another port or socket works. MySQL
  commands (`runSQL`, `mysqlCMD`, the database methods) pass the `socket` of
  `settings`, if set.
- **No passwords in logs**: the database commands run inside the containers
  read the password from the container's environment (`POSTGRES_PASSWORD`,
  `MYSQL_ROOT_PASSWORD`) instead of their command line, and the logged
  command lines (`run`, `create`, `exec`, `command`, the server's requests)
  have secret values redacted (`DockerHost.redactSecrets`: `*PASSWORD*=`,
  `*PWD*=`, `*SECRET*=`, `*TOKEN*=`). Command arguments are redacted one by
  one (`DockerHost.redactSecretArgs`): everything after the `=` of a secret
  argument, whatever it contains (`POSTGRES_PASSWORD=a,b c` →
  `POSTGRES_PASSWORD=***`). JSON values with escaped quotes are redacted
  whole, as are JSON array items that assign a secret (`docker inspect`'s
  `Env`: `"POSTGRES_PASSWORD=a b,c"`), up to their closing quote. The
  server's log of a failed request, and of an `exec` request, is redacted
  too. The `docker inspect` JSON (with the container's environment) is
  logged at `FINE`, redacted (also in the `SEVERE` log of a container IP it
  can't resolve).
- `PostgreSQLContainer.runSQLScript`: the temporary script name has a random
  part (runs from other processes can share the container).
- **Known limitations**:
  - The Windows `stopWhenProcessExits` watcher (PowerShell) isn't run in CI.
  - Through a remote host, the run that *starts* a shared container with
    ready functions can still miss a ready line if the container prints more
    than `outputLimit` lines before the client's first sync (the replayed
    head only applies to runs attaching to a running container).

## 3.1.0

- **`DockerRunOptions`**: every option of a `docker run` / `docker create`, in
  one class that builds the CLI arguments (`toArgs`) and the JSON sent to a
  remote host (`toJson` / `fromJson`). Local and remote hosts and the console
  all accept it. `DockerCommander.run`, `DockerCommander.createContainer`,
  `DockerHost.run`, `DockerHost.createContainer` and `DockerContainerConfig`
  take a new `options` parameter, merged over the existing named parameters,
  which keep working.
  - New options: `tmpfs`, `shmSize`, `memory`, `cpus`, `ulimits`, `user`,
    `workdir`, `entrypoint`, `init`, `stopSignal`, `stopTimeout`, `platform`,
    `pull`, `labels`, `addHosts`, and `extraArgs` for anything not modelled
    yet.
  - `DockerHost.buildContainerArgsWithOptions` builds the arguments;
    `buildContainerArgs` now delegates to it.
    `DockerHostLocal.buildContainerArgs` no longer takes `addCIDFile` (moved to
    `buildContainerArgsWithOptions`).

- **Host ports chosen by Docker**: a host port of `0` (`ports: ['0:5432']`, or
  `hostPort: 0` in the container configs) publishes on a free host port. The
  chosen port is resolved once the container is ready:
  `DockerContainer.hostPortFor(5432)`, `DockerContainer.ports` and
  `DockerCommander.getContainerPortMappings`. No race between parallel runs
  picking the same port.

- **Labels and cleanup**: every container run or created is labelled with its
  session (`docker_commander.session`).
  - `DockerCommander.cleanupSession`, `removeContainersByLabel` and
    `listContainersByLabel`.

- **Reuse**: `DockerRunOptions(reuse: true)` attaches to a running container
  started with the same image and options (found by a config-hash label),
  following its logs, instead of starting a new one. `DockerContainer.isReused`.
  The hash leaves out the session label, so other sessions and remote clients
  find the same container. Only for `run`.

- **Health checks**: `DockerContainer.waitHealthy` and `healthStatus`.

- **Images**: `DockerCommander.imageExists`, `pullImage` and `ensureImage`.

- `PostgreSQLContainerConfig`:
  - `settings` (each `-c key=value`), `initdbArgs` (`POSTGRES_INITDB_ARGS`),
    `extraEnvironment` and `options`.
  - `ephemeral`: a throwaway database for tests: `fsync`,
    `synchronous_commit` and `full_page_writes` off, `initdb --no-sync`, and
    the data directory on a `tmpfs` mount (through `PGDATA`, so it doesn't
    depend on the image's default data path).
  - `PostgreSQLContainer.runSQLScript`: runs a SQL script of any size, with
    line-breaks and quotes, through `psql -v ON_ERROR_STOP=1 -f`. The script
    is copied with `docker cp`, or, through a remote host (no temporary
    files), written in chunks that fit in a command-line argument.
  - Removed a leftover `print` from the ready check.
  - The empty-password error no longer prints the user name.

- `MySQLContainerConfig`: `settings` (each `--key=value`), `extraEnvironment`,
  `ephemeral` (durability off, no binary log, data directory on `tmpfs`) and
  `options`.

- Fixes:
  - The health options (`healthCmd`, `healthInterval`, `healthRetries`,
    `healthStartPeriod`, `healthTimeout`) were accepted but never passed to
    Docker. They are now.
  - `DockerCommander.run` dropped `restart`. It now passes it, and a restart
    policy other than `no` combined with `cleanContainer` (`--rm`, the default
    of `run`) throws an `ArgumentError` before contacting Docker (which would
    refuse it): pass `cleanContainer: false`. See `DockerRunOptions.validate`.
  - `DockerHost.getContainerIDByName` used `docker ps -f name=...`, which
    matches any name *containing* the given one (`app-7` also matched
    `app-70`, returning both IDs), and returned a truncated 12-character ID
    while a container started by `run` has the full ID (from `--cidfile`).
    It now uses `docker container inspect`: an exact match, and the full ID.
  - `docker_commander_server`: a remote `run` with `imageArgs` failed casting
    the decoded JSON list to `List<String>`.
  - The server's `create` response now returns the normalized ports, network
    and hostname.
  - Output could be incomplete right after a process exited:
    - Remote: `waitExit` (and so `waitStdout`, `runSQL`, `psqlCMD`,
      `execCat`...) returned as soon as the server reported the exit, while
      the output was still being synced in the background. It now fetches
      the remaining output first. Output syncs run one at a time, so they
      can't add the same entries twice.
    - Local: the exit was recorded when `Process.exitCode` completed, which
      can be before STDOUT/STDERR are fully read. It now waits for them
      (up to 5s).
  - A volume with an empty container path no longer produces `-v host:`.
  - `DockerRunOptions.normalizePorts` keeps a port bound to an IP
    (`127.0.0.1:80:80`) as it is.

- README: the PostgreSQL example used `PostgreSQLContainer()` instead of
  `PostgreSQLContainerConfig()`.

## 3.0.1

- `DockerCommander.close`: now awaits `dockerHost.close()` inside the `try`, so a
  failure while closing is actually caught by the surrounding `catch` instead of
  escaping as an unhandled asynchronous error.

- Dependency updates:
  - `swiss_knife`: ^3.3.14
  - `apollovm`: ^2.31.0
  - `test`: ^1.32.0

## 3.0.0

- `apollovm`: `^0.0.53` → `^2.0.0`.
  - ApolloVM 2.0.0 no longer depends on `wasm_run`, which dragged an FFI/Rust
    toolchain and a long-abandoned `flutter_rust_bridge` 1.x into every consumer
    of `docker_commander`. That pinned `shelf_web_socket ^1.0.2` /
    `web_socket_channel ^2.2.0` transitively, locking dependents out of a modern
    shelf/WebSocket stack.
  - The formulas API is unchanged; this is a major release because
    `DockerCommanderFormulaSource.getVM()` exposes ApolloVM types in its public
    API.
  - Wasm execution is not used by the formulas engine, so `apollovm_wasm` is not
    needed here.

- `DockerCommanderFormula`: a formula with no fields now runs its commands on a
  class instance, like any other formula.
  - ApolloVM builds a class instance only when it is given instance fields, and
    now rejects calling a non-static method without a `this`. Since formula
    commands are non-static methods, a field-less formula (`GitLabFormula`,
    `ApacheFormula`) failed with *"Can't call non-static method
    'X.getVersion' without a class instance"*. It previously ran against a
    missing `this` by accident.

## 2.1.8

- `DockerCMD`:
  - `copyFileToContainer` and `copyFileFromContainer`: updated input validation to use block braces for clarity.
  
- `DockerCommanderConsole`:
  - Removed default case returning `false` in command output handling switch.
  
- `ConsoleCMD`:
  - Removed default case setting `typeStr` to `null` in return type string conversion.

- Configuration:
  - Updated Dart SDK constraint to `>=3.6.0 <4.0.0`.
  - Dependency updates:
    - `swiss_knife`: ^3.3.5
    - `mercury_client`: ^2.3.0
    - `collection`: ^1.19.1
    - `test`: ^1.29.0

## 2.1.7

- `PostgreSQLContainerConfig`:
  - `postgresPort`, `maxConnections`, `logStatement`.

- `MySQLContainerConfig`:
  - `_buildImageArgs`: Ignore `forceNativePasswordAuthentication` for version 9+ (and latest).

- swiss_knife: ^3.2.2
- mercury_client: ^2.2.4
- logging: ^1.3.0

- test: ^1.25.8
- path: ^1.9.1

## 2.1.6

- `PostgreSQLContainerConfig`, `MySQLContainerConfig`, `ApacheHttpdContainerConfig`, `NginxContainerConfig`:
  - Constructor: expose `version` parameter.

- `MySQLContainerConfig`:
  - Fix `_buildImageArgs` for version `8.4.0`+.

- swiss_knife: ^3.2.0
- mercury_client: ^2.2.2
- apollovm: ^0.0.53
- version: ^3.0.2
- test: ^1.25.5
- path: ^1.9.0

## 2.1.5

- apollovm: ^0.0.45

## 2.1.4

- apollovm: ^0.0.43

## 2.1.3

- apollovm: ^0.0.42

## 2.1.2

- apollovm: ^0.0.41
- dependency_validator: ^3.2.3

## 2.1.1

- mercury_client: ^2.2.0
- apollovm: ^0.0.32

## 2.1.0

- sdk: '>=3.0.0 <4.0.0'

- swiss_knife: ^3.1.5
- mercury_client: ^2.1.8
- logging: ^1.2.0
- collection: ^1.18.0
- apollovm: ^0.0.31
- lints: ^2.1.1
- test: ^1.24.6
- dependency_validator: ^3.2.2
- path: ^1.8.3

## 2.0.15

- Fix `DockerHost` initialization concurrence issue.
- `DockerHost`.
  - Added `isDaemonRunning`.

## 2.0.14

- `OutputStream`:
  - Improve handling of multiple lines. 
- `DockerContainerConfig`:
  - Improved ready functions:
    - `MySQLContainerConfig`
    - `PostgreSQLContainerConfig` (updated)
    - `ApacheHttpdContainerConfig`
    - `NginxContainerConfig`
- Organize imports.
- Improve GitHub CI.
- sdk: '>=2.15.0 <3.0.0'
- swiss_knife: ^3.1.1
- mercury_client: ^2.1.6
- collection: ^1.16.0
- lints: ^2.0.0
- test: ^1.21.3
- dependency_validator: ^3.2.0
- pubspec: ^2.3.0
- path: ^1.8.2

## 2.0.13

- Added `MySQLContainer`.

## 2.0.12

- `DockerCMD.execShell`: improved inline script normalization.
- Added `getFreeListenPort`.
- Classes that extends `DockerContainerConfig` now have a suffix `config`:
  - `NginxContainerConfig`, `PostgreSQLContainerConfig`, `ApacheHttpdContainerConfig`.
- `PostgreSQLContainer`:
  - Added `runSQL` and `psqlCMD`.
- Improved containers tests.
- Added test tag `no_docker`, for tests that won't use the Docker Daemon.

## 2.0.11

- `apollovm` compatibility.
- Migrated from `pedantic` to `lints`.
- Fixed issue with `Formula` and `overwriteField`.
- Improved support for Docker on `Windows`.
- Improved tests.
- apollovm: ^0.0.30
- swiss_knife: ^3.0.8
- mercury_client: ^2.1.0
- lints: ^1.0.1
- dependency_validator: ^3.1.0

## 2.0.10

- `formulaExec`: added fields option.
- Improve `gitlab` formula.
- `docker_commander_console`: added get-formulas-fields.
- apollovm: ^0.0.22

## 2.0.9

- Improved formulas test.
- apollovm: ^0.0.21

## 2.0.8

- Add to `DockerCommander` formula commands: 
  - `listFormulasNames`
  - `getFormulaClassName`
  - `listFormulasFunctions`
  - `formulaExec`
- `docker_commander_console`:
  - Added formulas commands.
- Improve GitLab formula with class fields.
- Fix server issue with invalid request.
- apollovm: ^0.0.20

## 2.0.7

- apollovm: ^0.0.19

## 2.0.6

- Added GitLab Formula: `GitLabFormulaSource`
- apollovm: ^0.0.16

## 2.0.5

- Added `restart` to create/run container command.
- Added command `create-network` to `docker_commander_console`.
- Improve `README.md` Formulas section.

## 2.0.4

- Formula repository (`DockerCommanderFormulaRepository`):
  - Standard implementation: `DockerCommanderFormulaRepositoryStandard`:
    - `formulas/apache_formula.dart`
- Fix formula class name to `DockerCommanderFormula`
- Adjust `README.md` to show a formula example.

## 2.0.3

- Remove container: added `force` parameter.
- Create/run container: added health check parameters.
- `DockerCommanderConsole`:
  - Added command remove-container:
- Initial version of formulas: `DockerCommanderFormular`.
- apollovm: ^0.0.14
  - Parses and executes formulas.

## 2.0.2

- `Dockerfile`: using AOT (native) compilation to execute the server,
  with better response time and memory management. 

## 2.0.1

- Null Safety adjustments.
- Fix `ConsoleCMD` parse of properties.
- Improve read of container ID.

## 2.0.0

- Dart 2.12.0:
  - Sound null safety compatibility.
  - Update CI dart commands.
  - sdk: '>=2.12.0 <3.0.0'
- swiss_knife: ^3.0.6
- mercury_client: ^2.0.2
- logging: ^1.0.1
- collection: ^1.15.0

## 1.0.23

- Added `DockerHostServer.checkAuthenticationBasicSecurity`.

## 1.0.22

- Fix version self reference.

## 1.0.21

- Improve `console` `log` command output.

## 1.0.20

- Improve console `stdout/stderr` output.
- `Dockerfile`: `--server` and `--console` modes.
- `README.md`: improved Docker image usage.

## 1.0.19

- Improve console commands.
- Dart 2.12.0+ compliant: change DockerFile to use `dart run` instead of `dart pub run`.

## 1.0.18

- Added executable `docker_commander_console`: a console terminal to control a `docker_commander_server`.
- Fix `DockerHostRemote` output consumer.
- README: Improve Docker Image usage.
- Dart 2.12.0+ compliant: `dartfmt` and `dartanalyzer`.
- swiss_knife: ^2.5.26
- mercury_client: ^1.1.19

## 1.0.17

- `docker_commander_server.dart`: better console output.
- Fixed `path` dependency.
- README: Added Docker Image usage.

## 1.0.16

- Improve live mapping of hosts in the same network: avoid mapping of already mapped hosts. 
- Added executable `docker_commander_server`.
- Added Dockerfile for Docker Hub integration and `docker_commander/server` image.
- Fixed server response issue to encode UTF-8 characters.

## 1.0.15

- Added support to containers and services logs.
- `DockerProcess`: now has a `dispose` method, to finish any stdout/stderr consumer/client.

## 1.0.14

- Force usage of `cidfile` for better id resolution.
- Add Swarm mode and Services support.
- Added Swarm tests.

## 1.0.13

- Add support to create a container and start it.
- Add volume parameters for `run` and `createContainer`.

## 1.0.12

- Improve example.
- Improve README.
- Improve documentation.
- Fix typo.

## 1.0.11

- Improve NGINX integration.
- Improve README.
- `DockerHostRemote`: ensure that `waitReady` is called in initialization.

## 1.0.10

- `NginxContainer`: NGINX container with a `NginxReverseProxyConfigurer`.
- Added support to include in each container of the same network the IP of other hosts.
- Added command helpers `execShell`, `putFile` and `appendFile`. 
- Added helpers to wait data in stdout/stderr: `waitData` `waitForDataMatch`.
- Fix remote operations: `wait_ready` and `wait_exit`.

## 1.0.9

- `DockerHost.run` and `DockerHost.exec`: 
  - exposed parameter `outputReadyType`.
- Fixed `DockerProcessRemote` and `DockerRunnerRemote` to use
  local resolution of output ready state.
- Fixed sync of outputs of `DockerProcessRemote`:
  - now retries in case of network error and also finalizes sync loop,
    also checking if `DockerProcessRemote` was finished.
- Fixed read of `--cidfile`: now waits for the CID file to exist.
- Added `ApacheHttpdContainer` example to `README.md`.

## 1.0.8

- Fix `stop` command for `DockerHostRemote` and `DockerHostServer`.

## 1.0.7

- Added support for Docker exec.
  - `DockerProcess`: to handle `exec` calls.
  - `execWhich`: to facilitate binary path resolution inside containers.
  - `execCat`: to `cat` a file inside the container.
- Added `ApacheHttpdContainer`, to run a pre-configure Apache HTTPD.
- Improved `Output` and `OutputStream`:
  - Correctly detects that associated `DockerProcess` exited.
  - Improved ready state with `OutputReadyType`.
  - `DockerHostRemote`: `OutputClient` now sleeps when sync doesn't receive data,
    to reduce number of calls.
    
## 1.0.6

- Change libraries:
  - `docker_commander.dart`: standard and portable, even works in the browser through `DockerHostRemote`.
  - `docker_commander_vm.dart`: VM exclusive features, like `DockerHostLocal` and `DockerHostServer`.
- Fix Server token validation and ensure authentication in all operations. 

## 1.0.5

- Fix libraries names.

## 1.0.4

- Fix library exports.
- Added `timeout` parameters to stop methods.
- Organize imports.
- Improved README.md examples.

## 1.0.3

- Added support to be used in the browser (only with `DockerHostRemote`).
- `DockerHost.run()` new parameters:
  - imageArgs
  - ports
  - network
  - hostname
  - environment
- Added `DockerContainerConfig`, for pre-configured containers.
- Added `PostgreSQLContainer`, using pre-configured `DockerContainerConfig`.

## 1.0.2

- Added `DockerHostRemote` and `DockerHostServer`.
- `DockerHost`:
  - getRunnersInstanceIDs
  - getRunnersNames
  - getRunnerByInstanceID
  - getRunnerByName
  - stopByInstanceID
  - stopByName
  - stopRunners
- `DockerRunner`: 
  - isRunning
- Tests now runs with `loca` and `remote` contexts. 

## 1.0.1

- Fix README.

## 1.0.0

- Initial version.
