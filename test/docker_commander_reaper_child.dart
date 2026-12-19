// A child process for `docker_commander_shared_test.dart` (not a test
// itself): starts a container removed when this process exits
// (`DockerRunOptions.stopWhenProcessExits`), prints its name and this
// process' `pid`, then exits or waits to be killed.
//
// Arguments: `<label> <shared|foreground> <exit|wait>`
// - `label`: the value of a `docker_commander.test` label, to find the
//   container.
// - `shared`: run with `reuse` (detached container); `foreground`: a plain
//   `docker run`.
// - `exit`: exits right away; `wait`: waits to be killed.
import 'dart:io';

import 'package:docker_commander/docker_commander_vm.dart';

Future<void> main(List<String> args) async {
  var label = args[0];
  var shared = args[1] == 'shared';
  var waitKill = args[2] == 'wait';

  var dockerCommander = DockerCommander(DockerHostLocal());
  await dockerCommander.initialize();

  var container = await dockerCommander.run(
    'alpine',
    imageArgs: ['sh', '-c', 'echo started; sleep 600'],
    options: DockerRunOptions(
      reuse: shared,
      stopWhenProcessExits: pid,
      labels: {'docker_commander.test': label},
    ),
    stdoutReadyFunction: (output, data) => true,
  );

  stdout.writeln('CONTAINER:${container!.name}');
  stdout.writeln('PID:$pid');
  await stdout.flush();

  if (waitKill) {
    await Future.delayed(Duration(minutes: 5));
  }

  exit(0);
}
