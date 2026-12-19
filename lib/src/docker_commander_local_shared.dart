/// Internal decisions of `DockerHostLocal`'s shared containers
/// (`DockerRunOptions.reuse`), kept apart so they can be unit-tested
/// without a Docker container in each state. Not exported by the package.
library;

/// What a run does with a stopped shared container holding its name (see
/// [stoppedSharedContainerAction]).
enum StoppedSharedContainerAction {
  /// Starts it again (`docker start`), keeping its data.
  start,

  /// Refuses it (throws): a `dead` container kept on purpose, which must be
  /// handled by the user, never removed (its data would be lost).
  refuseDead,

  /// Waits for Docker to remove it (`--rm`), hurrying it with a removal.
  waitRemoval,

  /// Removes it, to free the name for a new container.
  remove,
}

/// Decides what a run does with a stopped shared container: [status] is
/// its Docker state (`exited` or `dead`), [hasExplicitName] whether the
/// run gave the container's name, and [autoRemove] whether it runs with
/// `--rm`.
///
/// A container with an explicit name and no `--rm` (`cleanContainer:
/// false`) is kept on purpose: its data (e.g. in an anonymous volume)
/// outlives a stop. `exited`, it's started again; `dead` (Docker failed to
/// stop or remove it, e.g. a busy mount), it can't be started, and
/// removing it would lose the data: it's refused, for the user to handle.
/// Any other stopped container is only a leftover of a previous run
/// (with `--rm`, being removed by Docker), removed to free the name.
///
/// Used by `DockerHostLocal._runShared`.
StoppedSharedContainerAction stoppedSharedContainerAction(String status,
    {required bool hasExplicitName, required bool autoRemove}) {
  if (status != 'exited' && status != 'dead') {
    throw ArgumentError.value(status, 'status', 'Not a stopped state');
  }
  if (hasExplicitName && !autoRemove) {
    return status == 'dead'
        ? StoppedSharedContainerAction.refuseDead
        : StoppedSharedContainerAction.start;
  }
  if (autoRemove) return StoppedSharedContainerAction.waitRemoval;
  return StoppedSharedContainerAction.remove;
}
