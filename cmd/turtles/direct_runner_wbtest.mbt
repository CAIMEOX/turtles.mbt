///|
test "count_test_ranges counts single, multi-file, and comma-separated ranges" {
  inspect(count_test_ranges("math_test.mbt:0-5").unwrap_or(-1), content="5")
  inspect(
    count_test_ranges("lib_test.mbt:0-13/README.mbt.md:0-1").unwrap_or(-1),
    content="14",
  )
  inspect(
    count_test_ranges("a.mbt:0-2,4-6/b.mbt:1-3").unwrap_or(-1),
    content="6",
  )
  assert_true(count_test_ranges("") is None)
  assert_true(count_test_ranges("no_colon") is None)
  assert_true(count_test_ranges("a.mbt:3-2") is None)
  assert_true(count_test_ranges("a.mbt:0-0") is None)
}

///|
test "parse_test_artifact_path resolves package dir and test info json across targets" {
  match
    parse_test_artifact_path(
      "./_build/native/debug/test/turtles_fixture.blackbox_test.exe",
    ) {
    Some((rel, pkg_dir, info)) => {
      inspect(
        rel,
        content="_build/native/debug/test/turtles_fixture.blackbox_test.exe",
      )
      inspect(pkg_dir, content=".")
      inspect(
        info,
        content="_build/native/debug/test/__blackbox_test_info.json",
      )
    }
    None => fail("expected native root blackbox artifact to parse")
  }
  match
    parse_test_artifact_path(
      "./_build/native/debug/test/sub/deep/deep.whitebox_test.exe",
    ) {
    Some((_, pkg_dir, info)) => {
      inspect(pkg_dir, content="sub/deep")
      inspect(
        info,
        content="_build/native/debug/test/sub/deep/__whitebox_test_info.json",
      )
    }
    None => fail("expected nested whitebox artifact to parse")
  }
  match
    parse_test_artifact_path(
      "./_build/wasm-gc/debug/test/pkg.internal_test.wasm",
    ) {
    Some((_, pkg_dir, info)) => {
      inspect(pkg_dir, content=".")
      inspect(
        info,
        content="_build/wasm-gc/debug/test/__internal_test_info.json",
      )
    }
    None => fail("expected wasm-gc internal artifact to parse")
  }
  assert_true(
    parse_test_artifact_path("./_build/native/debug/build/app.exe") is None,
  )
}

///|
test "parse_total_tests_from_verbose_log sums multi-target runs and rejects failures" {
  let single =
    #|[tmp/pkg] test a_test.mbt:1 ("ok") ok
    #|Total tests: 5, passed: 5, failed: 0.
    #|
  inspect(parse_total_tests_from_verbose_log(single).unwrap_or(-1), content="5")
  let all_targets =
    #|Total tests: 2, passed: 2, failed: 0. [wasm]
    #|Total tests: 2, passed: 2, failed: 0. [wasm-gc]
    #|Total tests: 3, passed: 3, failed: 0. [js]
    #|Total tests: 4, passed: 4, failed: 0. [native]
    #|
  inspect(
    parse_total_tests_from_verbose_log(all_targets).unwrap_or(-1),
    content="11",
  )
  let failed = "Total tests: 5, passed: 4, failed: 1.\n"
  assert_true(parse_total_tests_from_verbose_log(failed) is None)
}

///|
test "parse_direct_test_output attributes snapshot, property, doctest, and pass counts" {
  let output =
    #|----- BEGIN MOON TEST RESULT -----
    #|{"type":"start","file":"root_test.mbt","index":0}
    #|----- END MOON TEST RESULT -----
    #|----- BEGIN MOON TEST RESULT -----
    #|{"type":"result","file":"root_test.mbt","index":0,"message":"@EXPECT_FAILED {\"expect\":\"3\",\"actual\":\"1\"}"}
    #|----- END MOON TEST RESULT -----
    #|----- BEGIN MOON TEST RESULT -----
    #|{"type":"start","file":"root_test.mbt","index":1}
    #|----- END MOON TEST RESULT -----
    #|----- BEGIN MOON TEST RESULT -----
    #|{"type":"result","file":"root_test.mbt","index":1,"message":"root_test.mbt:2:1 FAILED: QuickCheck falsified after 1 test(s)\ncounterexample: (0, 1)\nsize: 0"}
    #|----- END MOON TEST RESULT -----
    #|----- BEGIN MOON TEST RESULT -----
    #|{"type":"start","file":"README.mbt.md","index":0}
    #|----- END MOON TEST RESULT -----
    #|----- BEGIN MOON TEST RESULT -----
    #|{"type":"result","file":"README.mbt.md","index":0,"message":""}
    #|----- END MOON TEST RESULT -----
    #|
  let names : Map[String, String] = Map([])
  names[test_name_key("root_test.mbt", 0)] = "snap"
  names[test_name_key("root_test.mbt", 1)] = "prop"
  let (completed, kills) = parse_direct_test_output(output, "tmp/pkg", names)
  inspect(completed, content="3")
  inspect(kills.length(), content="2")
  inspect(kills[0].pkg, content="tmp/pkg")
  inspect(kills[0].test_name, content="snap")
  inspect(test_kind_name(kills[0].kind), content="snapshot")
  inspect(kills[1].test_name, content="prop")
  inspect(test_kind_name(kills[1].kind), content="property")
  inspect(kills[1].counterexample.unwrap_or("none"), content="(0, 1)")
}

///|
async test "direct runner matches --no-schemata on multi-package module with --affected and QuickCheck kills" {
  let temp = @fs.tmpdir(prefix="turtles-direct-e2e-")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(temp, recursive=true))
    let mod_dir = path_join(temp, "mod")
    let sub_dir = path_join(mod_dir, "sub")
    @fs.mkdir(sub_dir, recursive=true)
    @fs.write_file(
      path_join(mod_dir, "moon.mod"),
      "name = \"tmp/direct_e2e\"\nversion = \"0.1.0\"\n",
    )
    @fs.write_file(
      path_join(mod_dir, "moon.pkg"),
      "import {\n  \"tmp/direct_e2e/sub\",\n}\nimport {\n  \"moonbitlang/core/quickcheck\",\n} for \"test\"\n",
    )
    @fs.write_file(
      path_join(mod_dir, "root.mbt"),
      "///|\npub fn f(x : Int) -> Int {\n  @sub.g(x) + 1\n}\n",
    )
    @fs.write_file(
      path_join(mod_dir, "root_test.mbt"),
      (
        #|///|
        #|test "root_snap" {
        #|  inspect(@direct_e2e.f(1), content="3")
        #|}
        #|
        #|///|
        #|test "root_prop" {
        #|  @quickcheck.check((x : Int) => @direct_e2e.f(x) == x + 2)
        #|}
        #|
      ),
    )
    @fs.write_file(
      path_join(mod_dir, "root_wbtest.mbt"),
      "///|\ntest \"root_wb\" {\n  assert_eq(f(2), 4)\n}\n",
    )
    @fs.write_file(path_join(sub_dir, "moon.pkg"), "")
    @fs.write_file(
      path_join(sub_dir, "sub.mbt"),
      "///|\npub fn g(x : Int) -> Int {\n  x + 1\n}\n",
    )
    @fs.write_file(
      path_join(sub_dir, "sub_test.mbt"),
      "///|\ntest \"sub_snap\" {\n  inspect(@sub.g(1), content=\"2\")\n}\n",
    )
    let mutations = discover_mutations(
      mod_dir,
      None,
      default_project_config(),
      [],
      [],
    )
    inspect(mutations.length(), content="2")
    let (_, _, _, direct_results, _, _, _) = run_mutations(
      mod_dir,
      mutations,
      120000,
      None,
      2,
      true,
      Array::make(mutations.length(), None),
      target=Some("native"),
      schemata=true,
    )
    let (_, _, _, plain_results, _, _, _) = run_mutations(
      mod_dir,
      mutations,
      120000,
      None,
      2,
      true,
      Array::make(mutations.length(), None),
      target=Some("native"),
      schemata=false,
    )
    assert_eq(direct_results.length(), plain_results.length())
    for i in 0..<direct_results.length() {
      assert_eq(
        outcome_name(direct_results[i].outcome),
        outcome_name(plain_results[i].outcome),
      )
      assert_true(direct_results[i].outcome == Killed)
      let d_kills = direct_results[i].kills.unwrap_or([])
      let p_kills = plain_results[i].kills.unwrap_or([])
      assert_eq(d_kills.length(), p_kills.length())
      assert_true(
        d_kills.any(k => k.kind == Property && k.counterexample is Some(_)),
      )
    }
  })
}

///|
#cfg(not(platform="windows"))
async test "schemata rechecks a direct timeout with Moon and the same mutant ID" {
  let temp = @fs.tmpdir(prefix="turtles-direct-timeout-")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(temp, recursive=true))
    let reference = path_join(temp, "reference")
    let worker = path_join(temp, "worker")
    @fs.mkdir(reference, recursive=true)
    @fs.write_file(
      path_join(reference, "moon.mod"),
      "name = \"test/direct_timeout\"\n",
    )
    @fs.write_file(
      path_join(reference, "moon.pkg"),
      "import { \"moonbitlang/core/env\" }\n",
    )
    let source =
      #|///|
      #|pub fn value() -> Int {
      #|  if @env.get_env_var("TURTLES_MUTANT_ID") == Some("1") { 8 } else { 7 }
      #|}
      #|
    @fs.write_file(path_join(reference, "lib.mbt"), source)
    @fs.write_file(
      path_join(reference, "lib_test.mbt"),
      "///|\ntest \"original value\" { assert_eq(@direct_timeout.value(), 7) }\n",
    )
    @fs.mkdir(worker, recursive=true)
    copy_tree(reference, reference, worker)
    let timeout_command = probe_group_timeout(temp)
    assert_true(
      run_moon_command(
        worker,
        ["test", "--test-failure-json"],
        60000,
        timeout_command,
        target=Some("native"),
      )
      is CommandSuccess,
    )
    let mutation = scan_source("lib.mbt", source, default_project_config())[0]
    // Force the direct attempt to time out independently of Moon's scheduling
    // and check that the warmed Moon test run supplies the actual verdict.
    let command : DirectTestCommand = {
      executable: "sh",
      args: ["-c", "exec sleep 10"],
      pkg_name: "test/direct_timeout",
      test_names: Map([]),
      expected_tests: 1,
    }
    let slots : Array[MutationResult?] = [None]
    let retry = run_schemata_pool(
      temp,
      {
        ready: [{ original_index: 0, mutant_id: 1, mutation, }],
        fallback_indices: [],
        schemata_ref: reference,
        warm_worker: Some(worker),
        direct_plan: Some({ commands: [command], expected_total: 1, }),
      },
      1,
      1,
      3000,
      None,
      timeout_command,
      target=Some("native"),
      slots,
      Ref(0),
    )
    assert_true(retry.is_empty())
    guard slots[0] is Some(result) else { fail("expected a replay verdict") }
    assert_true(result.outcome == Killed)
    assert_true(
      result.kills.unwrap_or([]).any(kill => kill.test_name == "original value"),
    )
  })
}
