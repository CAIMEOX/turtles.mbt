///|
/// One place that turns a moon subcommand into argv: every `moon` turtles
/// drives — baseline, mutant check/test, dry-run planning, and the future
/// PBT analyses — goes through this so `--target` forwarding cannot drift
/// between call sites.
fn moon_args(args : Array[String], target : String?) -> Array[String] {
  let command_args = args.copy()
  match target {
    Some(selected) => {
      command_args.push("--target")
      command_args.push(selected)
    }
    None => ()
  }
  command_args
}

///|
/// Darwin can use Homebrew's `gtimeout`, while GNU/Linux commonly provides
/// `timeout`. Missing commands raise OSError, so probe failures simply leave
/// the direct-process cancellation path available.
#cfg(not(platform="windows"))
async fn probe_group_timeout_from(
  temp : String,
  candidates : Array[String],
) -> String? {
  for executable in candidates {
    let output = @process.redirect_to_file(temp + "/timeout-probe.log")
    let exit_code = @async.with_timeout_opt(5000, () => {
      @process.run(executable, ["--version"], stdout=output, stderr=output)
    }) catch {
      _ => None
    }
    if exit_code == Some(0) {
      return Some(executable)
    }
  }
  None
}

///|
#cfg(not(platform="windows"))
async fn probe_group_timeout(temp : String) -> String? {
  // Prefer Homebrew's name so the Darwin CI path exercises the same helper
  // users install there, even if a second coreutils alias is on PATH.
  probe_group_timeout_from(temp, ["gtimeout", "timeout"])
}

///|
#cfg(platform="windows")
fn probe_group_timeout(_temp : String) -> String? {
  // Windows has a different built-in command named `timeout`; never invoke it
  // with GNU timeout's arguments. Windows commands use a scoped Job Object.
  None
}

///|
/// GNU timeout can report a KILL timeout as exit 137, which is also a valid
/// child exit status. Process::wait_pid returns negative signal numbers when
/// the wrapper itself is signalled; for positive 137, require GNU timeout's
/// verbose diagnostic before treating it as a timeout.
#cfg(not(platform="windows"))
fn group_timeout_result(
  exit_code : Int32?,
  helper_sent_kill : Bool,
) -> CommandResult {
  match exit_code {
    None | Some(124) => CommandTimeout
    Some(0) => CommandSuccess
    Some(code) if code < 0 => CommandTimeout
    Some(137) if helper_sent_kill => CommandTimeout
    Some(_) => CommandFailure
  }
}

///|
#cfg(not(platform="windows"))
fn group_timeout_sent_kill(log : String) -> Bool {
  log.contains("sending signal KILL to command")
}

///|
#cfg(not(platform="windows"))
extern "C" fn turtles_darwin_supervisor_flag() -> String = "turtles_darwin_supervisor_flag"

///|
#cfg(not(platform="windows"))
extern "C" fn turtles_darwin_supervisor_timeout_marker() -> String = "turtles_darwin_supervisor_timeout_marker"

///|
#cfg(not(platform="windows"))
extern "C" fn turtles_darwin_supervisor_error_marker() -> String = "turtles_darwin_supervisor_error_marker"

///|
#cfg(not(platform="windows"))
extern "C" fn turtles_is_darwin() -> Bool = "turtles_is_darwin"

///|
#cfg(not(platform="windows"))
extern "C" fn turtles_darwin_executable_path() -> String = "turtles_darwin_executable_path"

///|
#cfg(not(platform="windows"))
fn darwin_supervisor_result(
  exit_code : Int32?,
  log : String,
) -> CommandResult raise {
  if log.contains(turtles_darwin_supervisor_error_marker()) {
    fail("Darwin process-group supervisor failed; see the moon output log")
  }
  if log.contains(turtles_darwin_supervisor_timeout_marker()) {
    return CommandTimeout
  }
  match exit_code {
    None => CommandTimeout
    Some(0) => CommandSuccess
    Some(_) => CommandFailure
  }
}

///|
#cfg(not(platform="windows"))
async fn run_supervised_command(
  root : String,
  executable : String,
  command_args : Array[String],
  timeout_ms : Int32,
  timeout_command : String?,
  extra_env~ : Map[String, String] = Map([]),
) -> CommandResult {
  // Nested command output must not reach our own stdout: when turtles runs
  // inside `moon test`, subprocess output interleaves with the test driver
  // protocol and corrupts result parsing. The log lives next to the
  // workspace so the copied tree stays pristine.
  let output = @process.redirect_to_file(root + "-moon-output.log")
  if timeout_command is Some(timeout_executable) {
    // GNU `timeout` runs the command in a fresh process group and signals the
    // GROUP on expiry — hard-killing only the direct pid orphans its
    // children, which then burn CPU until reaped (observed in dogfood:
    // orphaned test exes ran for hours). `with_timeout_opt` remains as a belt
    // around `timeout` itself.
    let secs = timeout_ms.to_double() / 1000.0
    let wrapped = ["--verbose", "--signal=KILL", secs.to_string(), executable]
    for arg in command_args {
      wrapped.push(arg)
    }
    let exit_code = @async.with_timeout_opt(timeout_ms + 5000, () => {
      @process.run(
        timeout_executable,
        wrapped,
        cwd=root,
        extra_env~,
        stdout=output,
        stderr=output,
      )
    })
    let helper_sent_kill = if exit_code == Some(137) {
      let log = @fs.read_file(root + "-moon-output.log").text() catch {
        _ => ""
      }
      group_timeout_sent_kill(log)
    } else {
      false
    }
    return group_timeout_result(exit_code, helper_sent_kill)
  }
  if turtles_is_darwin() {
    // Without coreutils, re-exec this binary as a small Darwin supervisor.
    // It owns a process group around the child so cancelling the helper cannot
    // leave compiler or test executables running in the background.
    let self_bin = turtles_darwin_executable_path()
    guard self_bin != "" else {
      fail(
        "could not resolve turtles executable path for Darwin timeout supervisor",
      )
    }
    let supervisor_args : Array[String] = [
      turtles_darwin_supervisor_flag(),
      timeout_ms.to_string(),
      "--",
      executable,
    ]
    for arg in command_args {
      supervisor_args.push(arg)
    }
    let exit_code = @async.with_timeout_opt(timeout_ms + 5000, () => {
      @process.run(
        self_bin,
        supervisor_args,
        cwd=root,
        extra_env~,
        stdout=output,
        stderr=output,
        cancel_handler=@process.graceful_cancel(timeout=1000),
      )
    })
    let log = @fs.read_file(root + "-moon-output.log").text() catch { _ => "" }
    return darwin_supervisor_result(exit_code, log)
  }
  let exit_code = @async.with_timeout_opt(timeout_ms, () => {
    @process.run(
      executable,
      command_args,
      cwd=root,
      extra_env~,
      stdout=output,
      stderr=output,
      cancel_handler=@process.hard_cancel(),
    )
  })
  match exit_code {
    None => CommandTimeout
    Some(0) => CommandSuccess
    Some(_) => CommandFailure
  }
}

///|
#cfg(not(platform="windows"))
async fn run_moon_command(
  root : String,
  args : Array[String],
  timeout_ms : Int32,
  timeout_command : String?,
  target~ : String? = None,
  extra_env~ : Map[String, String] = Map([]),
) -> CommandResult {
  run_supervised_command(
    root,
    "moon",
    moon_args(args, target),
    timeout_ms,
    timeout_command,
    extra_env~,
  )
}

///|
#cfg(platform="windows")
#external
priv type WindowsProcess

///|
#cfg(platform="windows")
#borrow(command_line, working_directory, output_path, extra_env_pair)
extern "C" fn windows_spawn_scoped_process(
  command_line : String,
  working_directory : String,
  output_path : String,
  extra_env_pair : String,
) -> WindowsProcess = "turtles_windows_spawn_scoped_process"

///|
#cfg(platform="windows")
extern "C" fn windows_process_is_null(process : WindowsProcess) -> Bool = "turtles_windows_process_is_null"

///|
#cfg(platform="windows")
extern "C" fn windows_process_is_exited(process : WindowsProcess) -> Int32 = "turtles_windows_process_is_exited"

///|
#cfg(platform="windows")
extern "C" fn windows_process_exit_code(process : WindowsProcess) -> Int32 = "turtles_windows_process_exit_code"

///|
#cfg(platform="windows")
extern "C" fn windows_job_active_processes(process : WindowsProcess) -> Int32 = "turtles_windows_job_active_processes"

///|
#cfg(platform="windows")
extern "C" fn windows_job_terminate(process : WindowsProcess) -> Int32 = "turtles_windows_job_terminate"

///|
#cfg(platform="windows")
extern "C" fn windows_job_members_exited(process : WindowsProcess) -> Int32 = "turtles_windows_job_members_exited"

///|
#cfg(platform="windows")
extern "C" fn windows_process_close(process : WindowsProcess) -> Int32 = "turtles_windows_process_close"

///|
#cfg(platform="windows")
extern "C" fn windows_process_last_error() -> Int32 = "turtles_windows_process_last_error"

///|
#cfg(platform="windows")
fn windows_error(operation : String) -> String {
  "\{operation} failed (Win32 error \{windows_process_last_error()})"
}

///|
#cfg(platform="windows")
fn StringBuilder::write_windows_escaped_arg(
  builder : StringBuilder,
  arg : StringView,
) -> Unit {
  if arg is "" {
    builder.write("\"\"")
    return
  }
  let need_quote = for char in arg.code_units() {
    if char is (' ' | '\t' | '"' | 0) {
      break true
    }
  } nobreak {
    false
  }
  if !need_quote {
    builder.write_stringview(arg)
    return
  }
  let mut segment_start = 0
  let mut index = 0
  let mut trailing_backslash = 0
  fn flush(skip : Int32) {
    if index > segment_start {
      builder.write_stringview(arg[segment_start:index - trailing_backslash])
      if trailing_backslash > 0 {
        builder.write_string(String::make(trailing_backslash * 2, '\\'))
      }
    }
    segment_start = index + skip
    trailing_backslash = 0
  }

  builder.write_char('"')
  while index < arg.length() {
    match arg.code_unit_at(index) {
      0 => break
      '"' => {
        flush(1)
        builder.write("\\\"")
      }
      '\\' => trailing_backslash += 1
      _ => trailing_backslash = 0
    }
    index += 1
  }
  flush(0)
  builder.write_char('"')
}

///|
#cfg(platform="windows")
fn windows_command_line(executable : String, args : Array[String]) -> String {
  let command_line = StringBuilder()
  command_line.write_windows_escaped_arg(executable)
  for arg in args {
    command_line..write_char(' ').write_windows_escaped_arg(arg)
  }
  command_line.to_string()
}

///|
#cfg(platform="windows")
fn windows_moon_command_line(args : Array[String]) -> String {
  windows_command_line("moon.exe", args)
}

///|
#cfg(platform="windows")
async fn windows_wait_for_process_tree(process : WindowsProcess) -> Int32 {
  let mut exit_code : Int32? = None
  while true {
    if exit_code is None {
      let is_exited = windows_process_is_exited(process)
      if is_exited < 0 {
        fail(windows_error("checking moon.exe process status"))
      }
      if is_exited == 1 {
        let code = windows_process_exit_code(process)
        if windows_process_last_error() != 0 {
          fail(windows_error("reading moon.exe exit status"))
        }
        exit_code = Some(code)
      }
    }
    let active = windows_job_active_processes(process)
    if active < 0 {
      fail(windows_error("checking moon.exe job status"))
    }
    if exit_code is Some(code) && active == 0 {
      return code
    }
    @async.sleep(25)
  } nobreak {
    fail("moon.exe process wait ended without an exit status")
  }
}

///|
#cfg(platform="windows")
async fn windows_wait_for_empty_job(process : WindowsProcess) -> Int32 {
  // Wait on retained handles for every verified job member. Job accounting
  // can reach zero before Windows signals the corresponding process handles.
  // Keep a finite poll budget so cleanup still reaches its close/error path.
  let mut attempts = 400
  while attempts > 0 {
    let exited = windows_job_members_exited(process)
    if exited < 0 {
      return -1
    }
    if exited == 1 {
      return 1
    }
    @async.sleep(25)
    attempts = attempts - 1
  } nobreak {
    0
  }
}

///|
#cfg(platform="windows")
async fn windows_cleanup_process(process : WindowsProcess) -> Unit {
  let mut cleanup_error : String? = None
  if windows_job_terminate(process) < 0 {
    cleanup_error = Some(
      windows_error("capturing and terminating the moon.exe job"),
    )
  }
  if cleanup_error is None {
    let empty = windows_wait_for_empty_job(process)
    match empty {
      1 => ()
      0 =>
        cleanup_error = Some(
          "Windows process job still had members after ten seconds",
        )
      _ =>
        cleanup_error = Some(
          windows_error("waiting for the moon.exe job members"),
        )
    }
  }
  let close_status = windows_process_close(process)
  if close_status < 0 && cleanup_error is None {
    cleanup_error = Some(windows_error("closing the moon.exe job"))
  }
  if cleanup_error is Some(message) {
    fail(message)
  }
}

///|
#cfg(platform="windows")
async fn run_supervised_command(
  root : String,
  executable : String,
  command_args : Array[String],
  timeout_ms : Int32,
  _timeout_command : String?,
  extra_env~ : Map[String, String] = Map([]),
) -> CommandResult {
  let extra_env_pair = match extra_env.get(schemata_env_var) {
    Some(value) => "\{schemata_env_var}=\{value}"
    None => ""
  }
  let process = windows_spawn_scoped_process(
    windows_command_line(executable, command_args),
    root,
    root + "-moon-output.log",
    extra_env_pair,
  )
  if windows_process_is_null(process) {
    fail(windows_error("starting \{executable} in a scoped Windows job"))
  }
  let wait_result = @async.handle_cancellation(() => {
    @async.with_timeout_opt(timeout_ms, () => {
      windows_wait_for_process_tree(process)
    })
  }) catch {
    error => {
      let message = "\{error}"
      @async.protect_from_cancel() <| () => { windows_cleanup_process(process) }
      fail("Windows \{executable} wait failed: \{message}")
    }
  }
  match wait_result {
    None => {
      // Parent cancellation must clean the process job before it propagates.
      @async.protect_from_cancel() <| () => { windows_cleanup_process(process) }
      @async.sleep(0)
      fail("Windows process cancellation completed without propagating")
    }
    Some(None) => {
      @async.protect_from_cancel() <| () => { windows_cleanup_process(process) }
      CommandTimeout
    }
    Some(Some(exit_code)) => {
      let status = windows_process_close(process)
      if status < 0 {
        fail(windows_error("closing the \{executable} process job"))
      }
      if exit_code == 0 {
        CommandSuccess
      } else {
        CommandFailure
      }
    }
  }
}

///|
#cfg(platform="windows")
async fn run_moon_command(
  root : String,
  args : Array[String],
  timeout_ms : Int32,
  timeout_command : String?,
  target~ : String? = None,
  extra_env~ : Map[String, String] = Map([]),
) -> CommandResult {
  run_supervised_command(
    root,
    "moon.exe",
    moon_args(args, target),
    timeout_ms,
    timeout_command,
    extra_env~,
  )
}

///|
async fn classify_mutant(
  root : String,
  mutation : Mutation,
  check_timeout_ms : Int32,
  test_timeout_ms : Int32,
  plan : TestPlan?,
  timeout_command : String?,
  target~ : String? = None,
) -> (Outcome, Array[String]?, Array[Kill]?) {
  match
    run_moon_command(
      root,
      ["check"],
      check_timeout_ms,
      timeout_command,
      target~,
    ) {
    CommandFailure => return (Unviable, None, None)
    CommandTimeout => return (Timeout, None, None)
    CommandSuccess => ()
  }
  let packages = match plan {
    Some(plan) => plan.test_packages_for(mutation)
    None => None
  }
  let args = mutant_test_args(packages)
  match
    run_moon_command(root, args, test_timeout_ms, timeout_command, target~) {
    CommandSuccess => (Survived, packages, None)
    CommandFailure => (Killed, packages, last_test_failures(root))
    CommandTimeout => (Timeout, packages, None)
  }
}

///|
/// Run an unchanged copy before classifying mutants: divergence between the
/// original module and its temporary workspace is a setup error, not mutant
/// evidence. The baseline gets a generous budget (10x the per-mutant
/// timeout): a slow-but-valid first build must not abort the run, while a
/// mutant that hangs is still bounded by `timeout_ms`.
async fn validate_workspace(
  workspace : String,
  reference : String,
  timeout_ms : Int32,
  timeout_command : String?,
  target~ : String? = None,
) -> (Int64, Int64) {
  let check_started = @async.now()
  match
    run_moon_command(workspace, ["check"], timeout_ms, timeout_command, target~) {
    CommandSuccess => ()
    CommandFailure =>
      fail(
        "temporary workspace failed `moon check`; refusing to classify mutants",
      )
    CommandTimeout =>
      fail("temporary workspace validation timed out during `moon check`")
  }
  let check_ms = @async.now() - check_started
  let test_ms = baseline_test_run(
    workspace,
    reference,
    timeout_ms,
    timeout_command,
    target~,
  )
  (check_ms, test_ms)
}

///|
/// Determinism guard: the baseline test suite runs twice with the
/// structured oracle, sweeping the workspace back to its pristine
/// snapshot in between — the same state every mutant workspace starts
/// from. Divergence therefore reports genuine nondeterminism (a
/// property seeded from time, or any other flaky test that can flip
/// KILLED/SURVIVED at random), not state the first run left behind;
/// it aborts naming the unstable tests.
async fn baseline_test_run(
  workspace : String,
  reference : String,
  timeout_ms : Int32,
  timeout_command : String?,
  target~ : String? = None,
) -> Int64 {
  let test_args = mutant_test_args(None)
  let manifest = snapshot_workspace(workspace)
  let first_started = @async.now()
  let first = run_moon_command(
    workspace,
    test_args,
    timeout_ms,
    timeout_command,
    target~,
  )
  let first_ms = @async.now() - first_started
  match first {
    CommandTimeout =>
      fail("temporary workspace validation timed out during `moon test`")
    _ => ()
  }
  let first_kills = last_test_failures(workspace)
  sweep_workspace(workspace, reference, manifest) catch {
    _ => ()
  }
  let second_started = @async.now()
  let second = run_moon_command(
    workspace,
    test_args,
    timeout_ms,
    timeout_command,
    target~,
  )
  let second_ms = @async.now() - second_started
  match second {
    CommandTimeout =>
      fail("temporary workspace validation timed out during `moon test`")
    _ => ()
  }
  let second_kills = last_test_failures(workspace)
  let first_failed = first == CommandFailure
  let second_failed = second == CommandFailure
  if first_failed != second_failed {
    abort_unstable_baseline(first_kills, second_kills)
  }
  if first_failed {
    match (first_kills, second_kills) {
      (Some(first_set), Some(second_set)) => {
        let unstable = unstable_kills(first_set, second_set)
        if unstable.length() > 0 {
          abort_unstable_baseline(first_kills, second_kills)
        }
      }
      _ => ()
    }
    fail("temporary workspace failed `moon test`; refusing to classify mutants")
  }
  if first_ms > second_ms {
    first_ms
  } else {
    second_ms
  }
}

///|
/// Abort the run when the two baseline executions disagree. When the
/// oracle produced failure records the unstable tests are named;
/// without them only the divergence itself can be reported.
fn abort_unstable_baseline(
  first_kills : Array[Kill]?,
  second_kills : Array[Kill]?,
) -> Unit raise {
  // A passing run reports no records at all, so treat a missing stream
  // as an empty failure set — its counterpart still names the tests.
  let first_set = match first_kills {
    Some(kills) => kills
    None => []
  }
  let second_set = match second_kills {
    Some(kills) => kills
    None => []
  }
  let unstable = unstable_kills(first_set, second_set)
  let names = if unstable.is_empty() {
    ""
  } else {
    "; unstable test(s): \{unstable.map(describe_kill).join(", ")}"
  }
  fail(
    "baseline `moon test` outcomes differ between two runs\{names}; fix or reseed flaky tests (e.g. pass an explicit `seed~` to `quickcheck.check`) before mutation testing",
  )
}

///|
/// Per-phase mutant timeouts. With `--timeout-multiplier`, each phase is
/// bounded by N times its measured baseline duration, floored at 10s so a
/// sub-second baseline cannot starve a legitimately slower mutant build.
/// The check bound is scaled off `max(check, test)`, not `check` alone:
/// the baseline check runs on a warm copy, while a mutant's check must
/// recompile the mutated package plus everything that links it — on a
/// hub package that recompile can exceed the entire warm test baseline
/// (observed: moonbitlang/core `internal/strconv` checks >10s).
fn effective_timeouts(
  timeout_ms : Int32,
  timeout_multiplier : Double?,
  baseline_check_ms : Int64,
  baseline_test_ms : Int64,
) -> (Int32, Int32) {
  match timeout_multiplier {
    None => (timeout_ms, timeout_ms)
    Some(multiplier) => {
      let floor = 10000
      let check_base = if baseline_check_ms > baseline_test_ms {
        baseline_check_ms
      } else {
        baseline_test_ms
      }
      let check_ms = (multiplier * check_base.to_double()).to_int()
      let test_ms = (multiplier * baseline_test_ms.to_double()).to_int()
      (
        if check_ms > floor {
          check_ms
        } else {
          floor
        },
        if test_ms > floor {
          test_ms
        } else {
          floor
        },
      )
    }
  }
}

///|
/// Run one mutation inside the worker's persistent workspace. The mutated
/// file is written in place (no copy), classified, and the workspace is
/// swept back to its snapshot — manifest files restored byte-for-byte and
/// stray files from test side effects removed. `_build` stays warm: n2
/// tracks content, so a restored source rebuilds cleanly and a
/// timeout-killed build leaves no stale outputs.
async fn run_one_mutant(
  workspace : String,
  reference : String,
  manifest : Ref[WorkspaceManifest],
  mutation : Mutation,
  classify : async (String, Mutation) -> (Outcome, Array[String]?, Array[Kill]?),
) -> MutationResult {
  let target = path_join(workspace, mutation.path)
  let original_source = @fs.read_file(target).text() catch {
    _ => {
      manifest.val = rebuild_workspace(workspace, reference)
      @fs.read_file(path_join(workspace, mutation.path)).text()
    }
  }
  let mutated_source = apply_mutation(original_source, mutation) catch {
    error => {
      // A failed apply means the workspace drifted from its snapshot;
      // rebuild once, then give up loudly if it still does not hold.
      manifest.val = rebuild_workspace(workspace, reference)
      let restored = @fs.read_file(path_join(workspace, mutation.path)).text()
      apply_mutation(restored, mutation) catch {
        _ =>
          fail(
            "mutation cannot be applied even after workspace rebuild: \{error}",
          )
      }
    }
  }
  @fs.write_file(target, mutated_source)
  let started = @async.now()
  // If classify raises, sweep best-effort before propagating so a failed
  // run cannot leave a mutated file for the next mutant.
  errdefer @async.protect_from_cancel(() => {
    ignore(
      sweep_workspace(workspace, reference, manifest.val) catch {
        _ => ()
      },
    )
  })
  let (outcome, packages, kills) = classify(workspace, mutation)
  let duration_ms = @async.now() - started
  sweep_workspace(workspace, reference, manifest.val) catch {
    _ => manifest.val = rebuild_workspace(workspace, reference)
  }
  {
    mutation,
    outcome,
    duration_ms,
    reused: false,
    packages,
    kills,
    witness: None,
    witness_skipped: None,
    amplified: None,
  }
}

///|
/// Fan mutants out to at most `jobs` workers. Each worker owns one
/// `worker-N` workspace for the whole run, pulling the next unclaimed
/// mutation index and writing the result into its own slot, so report order
/// always matches discovery order no matter how runs interleave. `reuse`
/// carries results recycled from a prior --iterate run; those indices are
/// recorded without running. A worker failure fails the task group, which
/// cancels the remaining workers.
async fn run_mutation_pool(
  temp : String,
  reference : String,
  mutations : Array[Mutation],
  jobs : Int32,
  reuse : Array[MutationResult?],
  classify : async (String, Mutation) -> (Outcome, Array[String]?, Array[Kill]?),
) -> Array[MutationResult] {
  let total = mutations.length()
  let slots : Array[MutationResult?] = Array::make(total, None)
  let next_index = Ref(0)
  let completed = Ref(0)
  let worker_count = if jobs < total { jobs } else { total }
  @async.with_task_group(group => {
    for w in 0..<worker_count {
      let workspace = path_join(temp, "worker-\{w}")
      group.spawn_bg(() => {
        @fs.mkdir(workspace, recursive=true)
        copy_tree(reference, reference, workspace)
        let manifest = Ref(snapshot_workspace(workspace))
        while true {
          let index = next_index.val
          if index >= total {
            break
          }
          next_index.val = index + 1
          match reuse[index] {
            Some(result) => {
              slots[index] = Some(result)
              completed.val = completed.val + 1
              println(
                "[\{completed.val}/\{total}] REUSED \{describe_mutation(mutations[index])}",
              )
              continue
            }
            None => ()
          }
          let result = run_one_mutant(
            workspace,
            reference,
            manifest,
            mutations[index],
            classify,
          )
          slots[index] = Some(result)
          completed.val = completed.val + 1
          println(
            "[\{completed.val}/\{total}] \{outcome_name(result.outcome)} \{describe_mutation(mutations[index])}\{describe_kills(result)}",
          )
        }
        // The workspace is worker-local scratch: the outer tmpdir teardown
        // removes it, but free the disk eagerly so large modules do not
        // accumulate N copies for the whole run.
        force_rmdir(workspace) catch {
          _ => ()
        }
      })
    }
  })
  slots.map(slot => slot.unwrap())
}

///|
/// The `reference` tree is snapshotted before any test runs and the baseline
/// executes on a disposable copy of it, so baseline side effects cannot leak
/// into mutants and the module's working tree is never touched. Mutants run
/// in persistent per-worker workspaces that keep `_build` warm at a stable
/// path; isolation comes from restoring the snapshot after each mutant
/// rather than recopying the tree.
async fn run_mutations(
  root : String,
  mutations : Array[Mutation],
  timeout_ms : Int32,
  timeout_multiplier : Double?,
  jobs : Int32,
  affected : Bool,
  reuse : Array[MutationResult?],
  target~ : String? = None,
  emit_properties~ : Bool = false,
  pbt_witness~ : Bool = false,
  pbt_amplify~ : Int32? = None,
  output_dir~ : String = "",
  schemata~ : Bool = true,
  hover_prune~ : Bool = true,
  diff_snapshots~ : Map[String, Bytes]? = None,
  expected_files~ : Map[String, String]? = None,
) -> (
  Int64,
  Int64,
  Int64,
  Array[MutationResult],
  Array[Mutation],
  String,
  Array[String]?,
) {
  let root = @fs.realpath(root)
  let temp = @fs.tmpdir(prefix="turtles")
  @async.with_task_group <| group => {
    group.add_defer(() => {
      @async.protect_from_cancel(() => force_rmdir(temp) catch { _ => () })
    })
    let reference = path_join(temp, "reference")
    @fs.mkdir(reference, recursive=true)
    copy_tree(root, root, reference)
    match diff_snapshots {
      Some(snapshots) => {
        verify_diff_snapshots(reference, snapshots)
        verify_diff_snapshots(root, snapshots)
      }
      None => ()
    }
    match expected_files {
      Some(files) => {
        guard fingerprints_match(files, fingerprint_files(reference)) else {
          fail("module inputs changed while creating the reference workspace")
        }
      }
      None => ()
    }
    // One dry-run serves both consumers of Moon's plan: active-source
    // discovery under an explicit --target, and the --affected package
    // graph. The selected backend is forwarded to the dry-run itself, so
    // both describe the same target.
    let moon_plan : MoonPlan? = if affected || target is Some(_) {
      Some(load_moon_plan(reference, target~)) catch {
        error =>
          match target {
            // The active-source set is what keeps backend-inactive files
            // out of the survivor set; a plan that cannot be read is a
            // setup error, not a degraded run.
            Some(_) => fail("cannot read the target-aware plan: \{error}")
            None => {
              println(
                "warning: --affected disabled; cannot read test plan: \{error}",
              )
              None
            }
          }
      }
    } else {
      None
    }
    let plan : TestPlan? = match moon_plan {
      Some(moon_plan) =>
        match moon_plan.test_plan {
          Some(resolved) if affected => Some(resolved)
          Some(_) => None
          None =>
            if affected {
              println(
                "warning: --affected disabled; dry-run plan has unresolved module-local imports",
              )
              None
            } else {
              None
            }
        }
      None => None
    }
    // Partition: only mutants in files Moon compiles for the selected
    // target are classified; the rest are reported target-inactive.
    let (active_mutations, active_reuse, inactive) = match moon_plan {
      Some(moon_plan) =>
        match target {
          Some(_) =>
            partition_by_active_source(
              mutations,
              reuse,
              moon_plan.active_sources,
            )
          None => (mutations, reuse, [])
        }
      None => (mutations, reuse, [])
    }
    match target {
      Some(selected) => {
        println(
          "Target: \{selected} — \{active_mutations.length()} active, \{inactive.length()} target-inactive mutation(s)",
        )
        let inactive_files = unique_sorted_paths(inactive)
        for file in inactive_files {
          println("  target-inactive: \{file}")
        }
      }
      None => ()
    }
    let baseline = path_join(temp, "baseline")
    @fs.mkdir(baseline, recursive=true)
    copy_tree(reference, reference, baseline)
    println("Baseline: moon check + moon test on pristine copy ...")
    let started = @async.now()
    // GNU coreutils uses `timeout` on Linux and `gtimeout` when installed
    // with Homebrew on macOS. Missing executables raise OSError from
    // @process.run, so the probe must treat that as an unavailable helper
    // and leave the native single-pid cancellation path usable.
    let timeout_command = probe_group_timeout(temp)
    let (baseline_check_ms, baseline_test_ms) = validate_workspace(
      baseline,
      reference,
      timeout_ms * 10,
      timeout_command,
      target~,
    )
    let baseline_duration_ms = @async.now() - started
    println("Baseline: ok")
    let (check_timeout_ms, test_timeout_ms) = effective_timeouts(
      timeout_ms, timeout_multiplier, baseline_check_ms, baseline_test_ms,
    )
    match timeout_multiplier {
      Some(_) =>
        println(
          "Timeouts: check \{check_timeout_ms / 1000}s, test \{test_timeout_ms / 1000}s (from baseline)",
        )
      None => ()
    }
    let classify = (workspace : String, mutation : Mutation) => {
      classify_mutant(
        workspace,
        mutation,
        check_timeout_ms,
        test_timeout_ms,
        plan,
        timeout_command,
        target~,
      )
    }
    let mut unreused_count = 0
    for i in 0..<active_mutations.length() {
      if active_reuse[i] is None {
        unreused_count = unreused_count + 1
      }
    }
    let results = if schemata && unreused_count >= 2 {
      let total = active_mutations.length()
      let slots : Array[MutationResult?] = Array::make(total, None)
      let completed = Ref(0)
      let schemata_reuse = active_reuse.copy()
      for i in 0..<total {
        match active_reuse[i] {
          Some(result) => {
            slots[i] = Some(result)
            completed.val = completed.val + 1
            println(
              "[\{completed.val}/\{total}] REUSED \{describe_mutation(active_mutations[i])}",
            )
          }
          None => ()
        }
      }
      if hover_prune {
        let pruned = hover_prune_unviable(
          baseline,
          active_mutations,
          schemata_reuse,
          check_timeout_ms,
          timeout_command,
          target~,
        )
        if !pruned.is_empty() {
          println(
            "Hover: pruned \{pruned.length()} statically UNVIABLE mutant(s)",
          )
          for i in 0..<total {
            if pruned.contains(i) {
              let result : MutationResult = {
                mutation: active_mutations[i],
                outcome: Unviable,
                duration_ms: 0L,
                reused: false,
                packages: None,
                kills: None,
                witness: None,
                witness_skipped: None,
                amplified: None,
              }
              slots[i] = Some(result)
              schemata_reuse[i] = Some(result)
              completed.val = completed.val + 1
              println(
                "[\{completed.val}/\{total}] UNVIABLE \{describe_mutation(active_mutations[i])}",
              )
            }
          }
        }
      }
      let schemata_plan = prepare_schemata(
        temp,
        reference,
        active_mutations,
        schemata_reuse,
        check_timeout_ms,
        test_timeout_ms,
        timeout_command,
        target~,
      )
      let all_fallbacks = schemata_plan.fallback_indices.copy()
      if !schemata_plan.ready.is_empty() {
        println(
          "Schemata: \{schemata_plan.ready.length()} mutant(s) packed, \{schemata_plan.fallback_indices.length()} fallback",
        )
        let retry_indices = run_schemata_pool(
          temp,
          schemata_plan,
          total,
          jobs,
          test_timeout_ms,
          plan,
          timeout_command,
          target~,
          slots,
          completed,
        )
        for idx in retry_indices {
          all_fallbacks.push(idx)
        }
      }
      if !all_fallbacks.is_empty() {
        all_fallbacks.sort()
        let fb_muts : Array[Mutation] = []
        let fb_reuse : Array[MutationResult?] = []
        for idx in all_fallbacks {
          fb_muts.push(active_mutations[idx])
          fb_reuse.push(None)
        }
        let fb_results = run_mutation_pool(
          temp, reference, fb_muts, jobs, fb_reuse, classify,
        )
        for pos in 0..<all_fallbacks.length() {
          slots[all_fallbacks[pos]] = Some(fb_results[pos])
        }
      }
      force_rmdir(schemata_plan.schemata_ref) catch {
        _ => ()
      }
      slots.map(slot => slot.unwrap())
    } else {
      run_mutation_pool(
        temp, reference, active_mutations, jobs, active_reuse, classify,
      )
    }
    // Survivor analyses run after classification, in the issue's fixed
    // order: amplify first (it can still kill), witness and suggestions
    // see only the final survivors. Everything goes through `moon_args`
    // via run_moon_command, so --target keeps forwarding.
    let properties : Array[String]? = if emit_properties ||
      pbt_witness ||
      pbt_amplify is Some(_) {
      let analysis = path_join(temp, "analysis")
      @fs.mkdir(analysis, recursive=true)
      copy_tree(reference, reference, analysis)
      match (Some(build_module_index(reference)) catch { _ => None }) {
        Some(index) => {
          match pbt_amplify {
            Some(factor) =>
              run_pbt_amplify(
                analysis,
                reference,
                results,
                index,
                factor,
                check_timeout_ms,
                test_timeout_ms,
                timeout_command,
                target~,
              )
            None => ()
          }
          if pbt_witness {
            run_pbt_witness(
              analysis,
              reference,
              results,
              index,
              test_timeout_ms,
              timeout_command,
              target~,
            )
          }
          let listed : Array[String]? = if emit_properties {
            Some(
              emit_property_files(
                output_dir,
                results,
                index,
                module_name_of(reference),
                target,
              ),
            )
          } else {
            None
          }
          force_rmdir(analysis) catch {
            _ => ()
          }
          listed
        }
        None => {
          println(
            "warning: survivor analysis skipped; could not index the module",
          )
          force_rmdir(analysis) catch {
            _ => ()
          }
          None
        }
      }
    } else {
      None
    }
    let scope = match plan {
      Some(_) => "affected"
      None => "module"
    }
    (
      baseline_duration_ms, baseline_check_ms, baseline_test_ms, results, inactive,
      scope, properties,
    )
  }
}
