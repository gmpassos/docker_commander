# docker_commander

[![pub package](https://img.shields.io/pub/v/docker_commander.svg?logo=dart&logoColor=00b9fc)](https://pub.dartlang.org/packages/docker_commander)
[![Null Safety](https://img.shields.io/badge/null-safety-brightgreen)](https://dart.dev/null-safety)

[![Docker image size](https://img.shields.io/docker/image-size/gmpassos/docker_commander?label=docker%20image%20size)](https://hub.docker.com/r/gmpassos/docker_commander)
[![Docker puuls](https://img.shields.io/docker/pulls/gmpassos/docker_commander)](https://hub.docker.com/r/gmpassos/docker_commander)
[![Docker build](https://img.shields.io/docker/cloud/build/gmpassos/docker_commander)](https://hub.docker.com/r/gmpassos/docker_commander/builds)

[![Dart CI](https://github.com/gmpassos/docker_commander/actions/workflows/dart.yml/badge.svg?branch=master)](https://github.com/gmpassos/docker_commander/actions/workflows/dart.yml)

[![GitHub Tag](https://img.shields.io/github/v/tag/gmpassos/docker_commander?logo=git&logoColor=white)](https://github.com/gmpassos/docker_commander/releases)
[![New Commits](https://img.shields.io/github/commits-since/gmpassos/docker_commander/latest?logo=git&logoColor=white)](https://github.com/gmpassos/docker_commander/network)
[![Last Commits](https://img.shields.io/github/last-commit/gmpassos/docker_commander?logo=git&logoColor=white)](https://github.com/gmpassos/docker_commander/commits/master)
[![Pull Requests](https://img.shields.io/github/issues-pr/gmpassos/docker_commander?logo=github&logoColor=white)](https://github.com/gmpassos/docker_commander/pulls)
[![Code size](https://img.shields.io/github/languages/code-size/gmpassos/docker_commander?logo=github&logoColor=white)](https://github.com/gmpassos/docker_commander)

[![License](https://img.shields.io/github/license/gmpassos/docker_commander?logo=open-source-initiative&logoColor=green)](https://github.com/gmpassos/docker_commander/blob/master/LICENSE)

`docker_commander` is a [Docker][docker] manager to easily automate a
Docker Daemon, or a Docker Swarm, with:
  - Local and remote management.
  - Helpers to build a Docker network and automatically configure running containers.
  - Helpers to manipulate files inside a running container.
  - Formulas: pre-defined code to install/uninstall containers.
  - Built-in pre-configured containers:
    - [PostgreSQL][postgresql]
    - [Apache HTTPD][apache]
    - [NGINX][nginx]

[docker]:https://www.docker.com/

-------------------------------------------------------------------------------

## Running `docker_commander` [image][docker_commander_server_image]

A [Docker][docker] image of `docker_commander` is provided at [Docker HUB][docker_commander_server_image],
allowing an easy and fast way to use `docker_commander` in any environment with Docker (even without Dart).

Pull the Docker image:

```shell
docker pull gmpassos/docker_commander
```

### SERVER MODE (docker_commander_server):

Run the `docker_commander` image in SERVER mode, mapping port `8099` and Docker Host Daemon socket file (`/var/run/docker.sock`).

```shell
docker run --name docker_commander_server -d -t --rm -v /var/run/docker.sock:/var/run/docker.sock -p 8099:8099 gmpassos/docker_commander --server userx pass123
```

You need to provide an username and password (the parameters `userx`and `pass123` above) to control the access to this `docker_commander` server.
You will pass this credential, and the public mapped port (8099) to the `DockerHostRemote`, allowing it to connect to the server container.
If you need to restrict address access, pass the parameter `--private`.

Follow the server output:

```shell
docker logs docker_commander_server -f
```

*NOTE:
To enable control of Docker Daemon from the `docker_commander` server container, you need
to map the Docker Host Daemon socket file (`/var/run/docker.sock`). This won't require to run the
container in a `--privileged` context or as root.*

### CONSOLE MODE (docker_commander_console):

Run the `docker_commander` image in CONSOLE mode, passing `--console`:

```shell
docker run -it --rm gmpassos/docker_commander --console userx your.server.host 8099
```

Console example:

```text
<CONSOLE MODE>
ARGS: [--console, userx, your.server.host, 8099]

[docker_commander server: your.server.host:8099]
Please, provide the password for user 'userx':
password> pass123
------------------------------------------------------------------------------
DockerCommanderConsole{dockerCommander: DockerCommander{dockerHost: DockerHostRemote{serverHost: your.server.host, serverPort: 8099, secure: false, username: userx}, initialized: false. lastDaemonCheck: null}}
Initializing...
Initialization: true
------------------------------------------------------------------------------

$> ps
------------------------------------------------------------------------------
>> CONTAINER ID   IMAGE                       COMMAND                  CREATED             STATUS             PORTS                    NAMES
>> 0f229773e36f   gmpassos/docker_commander   "/usr/bin/dart run b…"   About an hour ago   Up About an hour   0.0.0.0:8099->8099/tcp   docker_commander_server
------------------------------------------------------------------------------
EXIT_CODE: 0

$> help
...
```

### For more information:

- See the [Docker HUB Repository of `docker_commander`][docker_commander_server_image]

[docker_commander_server_image]:https://hub.docker.com/r/gmpassos/docker_commander

-------------------------------------------------------------------------------

## Formulas

Formulas are a very easy way to install/uninstall and handle containers and services
in `docker_commander`.

You can use `docker_commander` formulas from a repository. Below there's a simple
example of how to use the standard repository (`DockerCommanderFormulaRepositoryStandard`)
from a Dart code.

```dart
import 'package:docker_commander/docker_commander_vm.dart';

void main() async {
  // Creates a `DockerCommander` for a local host machine:
  var dockerCommander = DockerCommander(DockerHostLocal());
  
  // Initialize `DockerCommander`:
  await dockerCommander.initialize();
  
  // The formula repository to use:
  var repository = DockerCommanderFormulaRepositoryStandard();

  // Get the `apache` formula source:
  var formulaSource = await repository.getFormulaSource('apache');

  // Get the formula instance and perform setup:
  var formula = formulaSource!.toFormula() ;
  
  formula.setup(dockerCommander: dockerCommander);

  // Install the formula:
  var installed = await formula.install();

  //...

  // Stop the formula:
  var stopped = await formula.stop();

  //...
  
  // Start the formula:
  var start = await formula.start();

  //...
  
  // Uninstall the formula:
  var uninstalled = await formula.uninstall();
  
}

```

### Defining a Formula

Formulas are pre-defined codes to handle install, uninstall, start, stop and other extra operations
that a container, or group of containers, can have.

Formulas are defined using a high level languages, like `Dart` or `Java`. Any language supported
by [ApolloVM][ApolloVM] can be used.

Here's a simple example of an `Apache` formula source code in `Dart`:

```dart

class ApacheFormula {

  String getVersion() {
    return '1.0';
  }

  void install() {
    cmd('create-container apache httpd latest --port 80 --hostname apache');
    start();
  }

  void start() {
    cmd('start apache');
  }

  void stop() {
    cmd('stop apache');
  }

  void uninstall() {
    stop();
    cmd('remove-container apache --force');
  }

}

```

A formula source code will be parsed and executed by [ApolloVM][ApolloVM],
allowing dynamic loading and execution, in a sandbox, of any formula by `docker_commander`.

-------------------------------------------------------------------------------

## Using a Formula through `docker_commander_console`:

To list the available formulas in the server:

```shell
$> list-formulas

------------------------------------------------------------------------------
FORMULAS:

  apache gitlab

------------------------------------------------------------------------------
```

To show information of a formula:

```shell
$> show-formula gitlab
------------------------------------------------------------------------------
FORMULA: gitlab

CLASS NAME: GitLabFormula

FIELDS:

  - imageGitlab: gitlab/gitlab-ce
  - imageGitlabRunner: gitlab/gitlab-runner
  - imageRunner: google/dart
  - network: gitlab-net
  - hostGitlabConfigPath: /srv/gitlab-runner/config

FUNCTIONS:

  - getVersion
  - pull
  - pullRunner
  - install
  - installRunner
  - registerRunner
  - start
  - stop
  - startRunner
  - stopRunner
  - uninstall
  - uninstallRunner

------------------------------------------------------------------------------
```

Using a formula.

```shell
## Pull images:
$> formula-exec gitlab pull
$> formula-exec gitlab pullRunner

## Install images (create containers and start):
$> formula-exec gitlab install

## Install optional GitLab Runner,
## personalizing field "hostGitlabConfigPath":
$> formula-exec gitlab installRunner --hostGitlabConfigPath /host/path/to/gitlab-config-dir/

## Register GitLab Runner,
## passing the host and token of GitLab,
## and the personalized field "hostGitlabConfigPath":
$> formula-exec gitlab registerRunner 172.30.0.2 zysByxVr9tss18BvLFxj --hostGitlabConfigPath /host/path/to/gitlab-config-dir/

## Starts the GitLab Runner, once it's registered.
$> formula-exec gitlab startRunner
```

*NOTE: The function `installRunner` and `registerRunner`
are personalizing the path of the GitLab config directory in
the host machine using the field `hostGitlabConfigPath`.*

Stopping and uninstalling a formula:

```shell
$> formula-exec gitlab stop

$> formula-exec gitlab uninstall
```

-------------------------------------------------------------------------------

## ApolloVM

[ApolloVM][ApolloVM] is a simple and portable VM for `Dart` and `Java`,
that can at runtime dynamically parse, execute and generate code in any
platform (native, JS/Browser and Flutter).

[ApolloVM]: https://pub.dev/packages/apollovm

-------------------------------------------------------------------------------

## Dart Usage

### Local Docker

Here's a simple usage example in `Dart` for a local host machine:

```dart
import 'package:docker_commander/docker_commander_vm.dart';

void main() async {
  // Creates a `DockerCommander` for a local host machine:
  var dockerCommander = DockerCommander(DockerHostLocal());
  
  // Initialize `DockerCommander`:
  await dockerCommander.initialize();
  // Ensure that Docker daemon is running.
  await dockerCommander.checkDaemon();

  // Run Docker image `hello-world`:
  var dockerContainer = await dockerCommander.run('hello-world');

  // Waits the container to exit, and gets the exit code:
  var exitCode = await dockerContainer.waitExit();
  
  // Gets all the STDOUT as [String]. 
  var output = dockerContainer.stdout.asString;
  
  print(output);
  print('EXIT CODE: $exitCode');
}

```


### Remote Docker

Here's another usage example for a remote host machine:

#### Server

Start `DockerHostServer`:

```dart
import 'package:docker_commander/docker_commander_vm.dart';

void main() async {
  
  // A simple username and password table:
  var authenticationTable = AuthenticationTable({'admin': '123'});

  // A `DockerHost` Server at port 8099:
  var hostServer = DockerHostServer(
          (user, pass) async => authenticationTable.checkPassword(user, pass),
      8099);

  // Starts the server and wait initialization:
  await hostServer.startAndWait();
  
}

```

#### Client

Client side using `DockerHostRemote`. Note that the code below
can run in any platform, like JS (in a Web Browser) or any Flutter platform (Android, iOS, Web, Linux, macOS, Windows):

```dart
import 'package:docker_commander/docker_commander.dart';

void main() async {

  // Connect to a `DockerHost` running at '10.0.0.52:8099'
  var dockerHostRemote = DockerHostRemote('10.0.0.52', 8099, username: 'admin', password: '123');

  // Creates a `DockerCommander` for a remote host machine:
  var dockerCommander = DockerCommander(dockerHostRemote);
  
  // Initialize `DockerCommander` (at remote server):
  await dockerCommander.initialize();
  // Ensure that Docker daemon is running (at remote server):
  await dockerCommander.checkDaemon();

  // Run Docker image `hello-world` (at remote server):
  var dockerContainer = await dockerCommander.run('hello-world');

  // The behavior is the same of the example using `DockerHostLocal`.
  // The internal `DockerRunner` will sync remote output (stdout/sdterr) automatically!

  // ...
  
  // Gets all the STDOUT as [String]. 
  var output = dockerContainer.stdout.asString;
  print(output);
  
  // ...
  
}

```

-------------------------------------------------------------------------------

## PostgreSQLContainer

A pre-configured [PostgreSQL][postgresql] Container:

```dart
import 'package:docker_commander/docker_commander_vm.dart';

void main() async {

  // Creates a `DockerCommander` for a local host machine:
  var dockerCommander = DockerCommander(DockerHostLocal());
  // Initialize `DockerCommander`:
  await dockerCommander.initialize();
  
  // Start PostgreSQL container:
  var dockerContainer = await PostgreSQLContainerConfig().run(dockerCommander);

  // Print the current STDOUT of the container:
  var output = dockerContainer.stdout!.asString;
  print(output);

  // Execute inside the container a `psql` command:
  var execPsql = await dockerContainer.exec('/usr/bin/psql',
      ['-d','postgres', '-U','postgres', '-c','\\l']);

  // Wait command to execute:
  var execPsqlExitCode = await execPsql!.waitExit();

  // Command output:
  print( execPsql.stdout!.asString );
  
  // Stops PostgreSQL, with a timeout of 20s:
  await dockerContainer.stop(timeout: Duration(seconds: 20));

  // Wait PostgreSQL to exit and get exit code:
  var exitCode = await dockerContainer.waitExit();

  // ...

}

```

### Throwaway databases for tests

`ephemeral: true` turns durability off (`fsync`, `synchronous_commit` and
`full_page_writes`), runs `initdb --no-sync`, and keeps the data directory in
memory (`tmpfs`). Its data is lost when the container stops.

With `hostPort: 0`, Docker picks a free host port, so parallel test runs don't
collide:

```dart
var postgres = await PostgreSQLContainerConfig(
  hostPort: 0,
  ephemeral: true,
  settings: {'max_connections': '200'}, // Any `-c key=value`.
).run(dockerCommander);

var port = postgres.hostPortFor(5432); // The port Docker picked.

// SQL scripts of any size, stopping at the first error:
await postgres.runSQLScript(schemaSQL);
```

`MySQLContainerConfig` has the same `ephemeral`, `settings` and
`extraEnvironment` parameters.

### Multiple databases

One server, a database per test (or per test file):

```dart
await postgres.createDatabase('test_a');
await postgres.runSQLScript(schemaSQL, database: 'test_a');

// A copy of `test_a` (schema and data), much faster than the schema again:
await postgres.createDatabase('test_b', template: 'test_a');

await postgres.listDatabases();          // [postgres, test_a, test_b]
await postgres.databaseExists('test_b'); // true

// Closes its open connections first:
await postgres.dropDatabase('test_b', force: true);
```

`MySQLContainer` has the same methods (no `template`: MySQL has none).
New database names are letters, digits and `_` (`databaseNamePattern`); an
existing database (a `template`, `databaseExists`, `dropDatabase`, the
`database` parameters) may also have a config's name, like `my-app`
(`configNamePattern`). Any database can be a template, the config's
included, as long as nothing else is connected to it.

Known limitations of shared containers (`DockerRunOptions(reuse: true)`):
the Windows `stopWhenProcessExits` watcher isn't run in CI; and through a
remote host, the run that *starts* a shared container with ready functions
can still miss a ready line if the container prints more than
`outputLimit` lines before the client's first sync.

`PostgreSQLContainer` and `MySQLContainer` wait until the server accepts
connections (`pg_isready`, `mysqladmin ping`) before `run` returns.

[postgresql]:https://www.postgresql.org/

-------------------------------------------------------------------------------

## Run options

`DockerRunOptions` holds every `docker run` option, and works the same with
local and remote hosts. Pass it to `DockerCommander.run`,
`DockerCommander.createContainer` or any container config (`options:`):

```dart
var container = await dockerCommander.run(
  'redis',
  options: DockerRunOptions(
    ports: ['0:6379'],             // `0`: a free host port chosen by Docker.
    tmpfs: {'/data': 'size=64m'},
    memory: '256m',
    labels: {'owner': 'my-tests'},
    healthCmd: 'redis-cli ping',
    healthInterval: Duration(seconds: 1),
    extraArgs: ['--read-only'],    // Anything not modelled yet.
  ),
);

await container!.waitHealthy();
```

Also: `shmSize`, `cpus`, `ulimits`, `user`, `workdir`, `entrypoint`, `init`,
`stopSignal`, `stopTimeout`, `platform`, `pull` and `addHosts`.

- **Cleanup:** every container is labelled with its session.
  `dockerCommander.cleanupSession()` removes this session's containers, and
  `removeContainersByLabel({...})` removes containers by any label, for example
  the ones left behind by an interrupted test run.
- **Reuse:** with `reuse: true`, a run attaches to a running container started
  with the same image and options instead of starting a new one
  (`container.isReused`). The container is named after its options, so of
  runs starting at the same moment (in any process) exactly one starts it.
  Its runners are shared: `stop()` releases a runner and leaves the container
  running for the others; `stop(force: true)` stops it. An attaching run with
  ready functions waits until they accept the container's output (checked
  against its logs so far, without keeping them). A released runner's
  `waitExit()` returns `null`; otherwise it's the container's exit code. A
  stopped container with an explicit name and `cleanContainer: false` is
  started again (its data kept), not removed. A shared container has no
  session label: `cleanupSession()` never removes it (other sessions may use
  it); remove it with `stopWhenProcessExits` or `stop(force: true)`.
- **Removed when a process exits:** `stopWhenProcessExits: pid` removes the
  container when that process exits, even if it's killed (a detached watcher,
  on the local host only). With `reuse`, a `dart test` run (one process for
  all its test files) shares one container, removed when the run ends:

  ```dart
  import 'dart:io' show pid;

  var postgres = await PostgreSQLContainerConfig(
    hostPort: 0,
    ephemeral: true,
    options: DockerRunOptions(reuse: true, stopWhenProcessExits: pid),
  ).run(dockerCommander);

  await postgres.createDatabase(myTestFileDatabase);
  // ... the tests ...
  await postgres.dropDatabase(myTestFileDatabase, force: true);
  await postgres.stop(); // Released: still running for the other files.
  ```
- **Images:** `dockerCommander.ensureImage('postgres', version: '16')` pulls the
  image only if it isn't available yet.

-------------------------------------------------------------------------------

## ApacheHttpdContainer

A pre-configured container for the famous [Apache HTTPD][apache]:

```dart
import 'package:docker_commander/docker_commander_vm.dart';
import 'package:mercury_client/mercury_client.dart';

void main() async {
    var dockerCommander = DockerCommander(DockerHostLocal());
    // Initialize `DockerCommander`:
    await dockerCommander.initialize();
    
    // The host port to map internal container port (httpd at port 80).
    var apachePort = 8081;
    
    var dockerContainer = await ApacheHttpdContainer()
        .run(dockerCommander, hostPorts: [apachePort]);
    
    // Get HTTPD configuration file:
    var httpdConf = await dockerContainer.execCat('/usr/local/apache2/conf/httpd.conf');

    // Get the host port of Apache HTTPD.
    var hostPort = dockerContainer.hostPorts[0];
    // Request a HTTP GET using hostPort:
    var response = await HttpClient('http://localhost:$hostPort/').get('index.html');
    
    // The body of the response
    var content = response.bodyAsString;
    print(content);
    
    // Stop Apache HTTPD:
    await dockerContainer.stop(timeout: Duration(seconds: 5));

}

```

[apache]:https://httpd.apache.org/

-------------------------------------------------------------------------------

## NginxContainer

A pre-configured container for the famous [NGINX][nginx] proxy server.

This example shows a [NGINX][nginx] reverse proxy, that redirects HTTP requests at `localhost:4082`
to the internal Apache container, with hostname `apache`, at port `80`.

```dart
import 'package:docker_commander/docker_commander_vm.dart';
import 'package:mercury_client/mercury_client.dart';

void main() async {
  var dockerCommander = DockerCommander(DockerHostLocal());
  // Initialize `DockerCommander`:
  await dockerCommander.initialize();

  // Docker Network for Apache HTTPD and NGINX containers:
  var network = await dockerCommander.createNetwork();

  // Start Apache HTTPD, mapping port 80 to 4081.
  var apacheContainer = await ApacheHttpdContainer().run(dockerCommander,
      hostPorts: [4081], network: network, hostname: 'apache');

  // Generate a NGINX configuration, mapping domain `localhost` to
  // docker host `apache` at port 80 (without HTTPS).
  var nginxConfig = NginxReverseProxyConfigurer(
      [NginxServerConfig('localhost', 'apache', 80, false)]).build();

  // Start a NGINX container using generated configuration.
  var nginxContainer = await NginxContainer(nginxConfig, hostPorts: [4082])
      .run(dockerCommander, network: network, hostname: 'nginx');

  // Request apache:80 (mapped in the host machine to localhost:4081)
  // trough NGINX reverse proxy at localhost:4082
  var response = await HttpClient('http://localhost:4082/').get('');

  // The Apache HTTPD response content:
  var apacheContent = response.bodyAsString;

  print(apacheContent);

  // Stop NGINX:
  await nginxContainer.stop(timeout: Duration(seconds: 5));

  // Apache Apache HTTPD:
  await apacheContainer.stop(timeout: Duration(seconds: 5));

  // Remove Docker network:
  await dockerCommander.removeNetwork(network);
}
```

[nginx]:https://www.nginx.com/

-------------------------------------------------------------------------------

## See Also

See [package docker_commander_test][docker_commander_test], for unit test framework with [Docker][docker] containers.

Thanks to [isoos@GitHub][github_isoos], author of the precursor package `docker_process`, that was substituted by this one. 

[docker_commander_test]:https://github.com/gmpassos/docker_commander_test
[docker]:https://www.docker.com/
[github_isoos]: https://github.com/isoos

## Features and bugs

Please file feature requests and bugs at the [issue tracker][tracker].

[tracker]: https://github.com/gmpassos/docker_commander/issues

## Author

Graciliano M. Passos: [gmpassos@GitHub][github_gmp].

[github_gmp]: https://github.com/gmpassos

## License

[Apache License - Version 2.0][apache_license]

[apache_license]: https://www.apache.org/licenses/LICENSE-2.0.txt
