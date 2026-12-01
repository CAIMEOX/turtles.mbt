///|
test "rewrite_file_schemata handles infix, condition, literal, unary, body, and nesting" {
  let source =
    #|///|
    #|pub fn calc(a : Int, b : Int, flag : Bool) -> Int {
    #|  if flag && a + b > 0 {
    #|    -a
    #|  } else {
    #|    if true { 1 } else { 2 }
    #|  }
    #|}
    #|
  let config : ProjectConfig = {
    include_patterns: [],
    exclude_patterns: [],
    operators: Some([
      Comparison,
      Boundary,
      Boolean,
      Arithmetic,
      Literal,
      Condition,
      Body,
    ]),
  }
  let mutations = scan_source("calc.mbt", source, config)
  assert_true(mutations.length() >= 10)
  let entries : Array[SchemataEntry] = []
  for i, m in mutations {
    entries.push({ original_index: i, mutant_id: i + 1, mutation: m, })
  }
  let result = rewrite_file_schemata(
    "calc.mbt", source, entries, "__turtles_schemata_active",
  )
  // Every mutant in this pure function should be packed with zero fallbacks.
  assert_eq(result.fallback_ids.length(), 0)
  assert_eq(result.included_ids.length(), entries.length())
  // The rewritten file must parse cleanly as valid MoonBit syntax.
  let (_, reports) = @parser.parse_string(result.rewritten, name="calc.mbt")
  assert_eq(reports.length(), 0)
  // Every included mutant ID must have an exact line mapping and inline marker.
  for entry in entries {
    assert_true(
      result.rewritten.contains("// turtles-mutant:\{entry.mutant_id}"),
    )
    let mut found_line = false
    for pair in result.line_to_id {
      if pair.1 == entry.mutant_id {
        found_line = true
        break
      }
    }
    assert_true(found_line)
  }
}

///|
test "rewrite_file_schemata sends const and if-is conditions to fallback" {
  let source =
    #|///|
    #|const LIMIT : Int = 1 + 2
    #|
    #|///|
    #|pub fn unwrap_or_add(x : Int?, y : Int) -> Int {
    #|  if x is Some(v) {
    #|    v + y
    #|  } else {
    #|    LIMIT
    #|  }
    #|}
    #|
  let mutations = scan_source("edge.mbt", source, default_project_config())
  let entries : Array[SchemataEntry] = []
  for i, m in mutations {
    entries.push({ original_index: i, mutant_id: i + 1, mutation: m, })
  }
  let result = rewrite_file_schemata(
    "edge.mbt", source, entries, "__turtles_schemata_active",
  )
  // `1 + 2` inside `const LIMIT` and `x is Some(v)` condition must go to fallback,
  // while `v + y` stays packed in schemata.
  let mut const_in_fallback = false
  let mut is_cond_in_fallback = false
  let mut add_in_schemata = false
  for entry in entries {
    if entry.mutation.line == 2 && entry.mutation.original == "+" {
      const_in_fallback = result.fallback_ids.contains(entry.mutant_id)
    }
    if entry.mutation.group == Condition {
      is_cond_in_fallback = result.fallback_ids.contains(entry.mutant_id)
    }
    if entry.mutation.line == 7 && entry.mutation.original == "+" {
      add_in_schemata = result.included_ids.contains(entry.mutant_id)
    }
  }
  assert_true(const_in_fallback)
  assert_true(is_cond_in_fallback)
  assert_true(add_in_schemata)
  // Rewritten code must remain syntactically valid and keep `const` and `if x is Some(v)` intact.
  let (_, reports) = @parser.parse_string(result.rewritten, name="edge.mbt")
  assert_eq(reports.length(), 0)
  assert_true(result.rewritten.contains("const LIMIT : Int = 1 + 2"))
  assert_true(result.rewritten.contains("if x is Some(v)"))
}

///|
test "parse_check_culprits extracts IDs from inline markers and diagnostic headers" {
  let log =
    #|Error: [4018]
    #|   ╭─[ /tmp/ws/src/lib.mbt:14:12 ]
    #|   │
    #|14 │     2 => a - b // turtles-mutant:2
    #|   │            ┬
    #|   │            ╰── Type String does not implement trait Sub
    #|───╯
    #|Error: [4018]
    #|   ╭─[ /tmp/ws/src/other.mbt:22:5 ]
    #|   │
    #|22 │     x
    #|───╯
    #|
  let file_line_map : Map[String, Map[Int32, Int32]] = {
    "src/lib.mbt": { 14: 2 },
    "src/other.mbt": { 22: 7 },
  }
  let (culprits, files) = parse_check_culprits(log, "/tmp/ws", file_line_map)
  json_inspect(culprits, content=[2, 7])
  json_inspect(files, content=["src/lib.mbt", "src/other.mbt"])
}

///|
async test "ensure_env_import adds aliased import and reuses existing env import" {
  let temp = @fs.tmpdir(prefix="turtles-schemata-env-")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(temp, recursive=true))
    // 1. Empty modern moon.pkg gets aliased `turtles_env`.
    let pkg1 = path_join(temp, "pkg1")
    @fs.mkdir(pkg1, recursive=true)
    @fs.write_file(path_join(pkg1, "moon.pkg"), "")
    let alias1 = ensure_env_import(temp, "pkg1")
    inspect(alias1.unwrap_or("none"), content="turtles_env")
    let updated1 = @fs.read_file(path_join(pkg1, "moon.pkg")).text()
    assert_true(updated1.contains("\"moonbitlang/core/env\" @turtles_env"))
    // 2. Existing `moonbitlang/core/env` is reused without adding a duplicate import.
    let pkg2 = path_join(temp, "pkg2")
    @fs.mkdir(pkg2, recursive=true)
    let orig2 = "import {\n  \"moonbitlang/core/env\",\n}\n"
    @fs.write_file(path_join(pkg2, "moon.pkg"), orig2)
    let alias2 = ensure_env_import(temp, "pkg2")
    inspect(alias2.unwrap_or("none"), content="env")
    let updated2 = @fs.read_file(path_join(pkg2, "moon.pkg")).text()
    assert_eq(updated2, orig2)
    // 3. Conflicting `turtles_env` alias picks a fresh suffix.
    let pkg3 = path_join(temp, "pkg3")
    @fs.mkdir(pkg3, recursive=true)
    @fs.write_file(
      path_join(pkg3, "moon.pkg"),
      "import {\n  \"moonbitlang/core/string\" @turtles_env,\n}\n",
    )
    let alias3 = ensure_env_import(temp, "pkg3")
    inspect(alias3.unwrap_or("none"), content="turtles_env_1")
  })
}

///|
async test "schemata matches per-mutant classification for nested and invalid edits" {
  let temp = @fs.tmpdir(prefix="turtles-schemata-e2e-")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(temp, recursive=true))
    let mod_dir = path_join(temp, "mod")
    @fs.mkdir(mod_dir, recursive=true)
    @fs.write_file(
      path_join(mod_dir, "moon.mod"),
      "name = \"test/schemata_e2e\"\nversion = \"0.1.0\"\n",
    )
    @fs.write_file(path_join(mod_dir, "moon.pkg"), "")
    @fs.write_file(
      path_join(mod_dir, "lib.mbt"),
      (
        #|///|
        #|const BASE : Int = 1 + 2
        #|
        #|///|
        #|pub fn join_str(a : String, b : String) -> String {
        #|  // `+ -> -` is UNVIABLE for String: schemata must evict it via moon check
        #|  // and still report UNVIABLE via fallback verification.
        #|  a + b
        #|}
        #|
        #|///|
        #|pub fn safe_div_gt(x : Int) -> Bool {
        #|  // Tests short-circuit preservation when RHS also contains a mutant.
        #|  x != 0 && 10 / x > 1
        #|}
        #|
        #|///|
        #|pub fn maybe_inc(opt : Int?) -> Int {
        #|  if opt is Some(v) {
        #|    v + BASE
        #|  } else {
        #|    0
        #|  }
        #|}
        #|
        #|///|
        #|pub fn unused_cmp(a : Int, b : Int) -> Bool {
        #|  a < b
        #|}
        #|
        #|///|
        #|pub fn or_chain(a : Bool, b : Bool, c : Bool) -> Bool {
        #|  a || b || c
        #|}
        #|
        #|///|
        #|pub fn and_chain(a : Bool, b : Bool, c : Bool) -> Bool {
        #|  a && b && c
        #|}
        #|
        #|///|
        #|pub fn operand_order() -> Int {
        #|  let calls : Array[Int] = []
        #|  fn left() -> Int {
        #|    calls.push(10)
        #|    0
        #|  }
        #|  fn right() -> Int {
        #|    calls.push(20)
        #|    2
        #|  }
        #|  let value = left() + (right() + 1)
        #|  if value == 3 { 10 } else { calls[0] }
        #|}
        #|
      ),
    )
    @fs.write_file(
      path_join(mod_dir, "lib_test.mbt"),
      (
        #|///|
        #|test "join_str" {
        #|  inspect(@schemata_e2e.join_str("a", "b"), content="ab")
        #|}
        #|
        #|///|
        #|test "safe_div_gt" {
        #|  inspect(@schemata_e2e.safe_div_gt(0), content="false")
        #|  inspect(@schemata_e2e.safe_div_gt(2), content="true")
        #|  inspect(@schemata_e2e.safe_div_gt(10), content="false")
        #|}
        #|
        #|///|
        #|test "maybe_inc" {
        #|  inspect(@schemata_e2e.maybe_inc(Some(4)), content="7")
        #|  inspect(@schemata_e2e.maybe_inc(None), content="0")
        #|}
        #|
        #|///|
        #|test "boolean precedence" {
        #|  assert_true(@schemata_e2e.or_chain(false, false, true))
        #|  assert_false(@schemata_e2e.and_chain(false, false, true))
        #|}
        #|
        #|///|
        #|test "operand order" {
        #|  assert_eq(@schemata_e2e.operand_order(), 10)
        #|}
        #|
      ),
    )
    let mutations = discover_mutations(
      mod_dir,
      None,
      default_project_config(),
      [],
      [],
    )
    let (_, _, _, sch_results, _, _, _) = run_mutations(
      mod_dir,
      mutations,
      120000,
      None,
      2,
      false,
      Array::make(mutations.length(), None),
      schemata=true,
    )
    let (_, _, _, plain_results, _, _, _) = run_mutations(
      mod_dir,
      mutations,
      120000,
      None,
      2,
      false,
      Array::make(mutations.length(), None),
      schemata=false,
    )
    assert_eq(sch_results.length(), plain_results.length())
    let mut saw_unviable = false
    let mut saw_killed = false
    let mut saw_survived = false
    for i in 0..<sch_results.length() {
      assert_true(sch_results[i].mutation == plain_results[i].mutation)
      assert_eq(
        outcome_name(sch_results[i].outcome),
        outcome_name(plain_results[i].outcome),
      )
      match sch_results[i].outcome {
        Unviable => saw_unviable = true
        Killed => saw_killed = true
        Survived => saw_survived = true
        Timeout => ()
      }
    }
    assert_true(saw_unviable)
    assert_true(saw_killed)
    assert_true(saw_survived)
  })
}

///|
async test "schemata keeps a bare flag condition in the compiled batch" {
  let temp = @fs.tmpdir(prefix="turtles-schemata-flag-")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(temp, recursive=true))
    let reference = path_join(temp, "reference")
    @fs.mkdir(reference, recursive=true)
    @fs.write_file(
      path_join(reference, "moon.mod"),
      "name = \"test/flag_probe\"\n",
    )
    @fs.write_file(path_join(reference, "moon.pkg"), "")
    let source =
      #|///|
      #|pub fn choose(flag : Bool) -> Int {
      #|  if flag { 1 } else { 2 }
      #|}
      #|
    @fs.write_file(path_join(reference, "lib.mbt"), source)
    @fs.write_file(
      path_join(reference, "lib_test.mbt"),
      "///|\ntest { assert_eq(@flag_probe.choose(false), 2) }\n",
    )
    let mutations = scan_source("lib.mbt", source, default_project_config())
    assert_eq(mutations.length(), 2)
    let plan = prepare_schemata(
      temp,
      reference,
      mutations,
      [None, None],
      60000,
      60000,
      probe_group_timeout(temp),
      target=Some("native"),
    )
    assert_eq(plan.ready.length(), mutations.length())
    assert_true(plan.fallback_indices.is_empty())
  })
}

///|
test "hover signature parser handles single object, batch array, and Add-without-Sub classification" {
  // Single-loc JSON object shape.
  let single =
    #|{"range":"3:5-3:6","contents":["```moonbit\nfn Add::add(self : String, other : String) -> String\n```","doc"]}
  let single_map = parse_hover_signatures(single, ["lib.mbt:3:5"])
  inspect(
    single_map.get("lib.mbt:3:5").unwrap_or(""),
    content="fn Add::add(self : String, other : String) -> String",
  )
  assert_true(parse_hover_signatures(single, ["lib.mbt:3:6"]).is_empty())
  // Batch JSON array shape with an error entry mixed in.
  let batch =
    #|[{"loc":"a.mbt:1:5","result":{"range":"1:5-1:6","contents":["```moonbit\n(self : Array[Int], other : Array[Int]) -> Array[Int]\n```"]}},{"loc":"a.mbt:2:5","error":"not found"},{"loc":"a.mbt:3:5","result":{"range":"3:5-3:6","contents":["```moonbit\n(self : Bytes, other : Bytes) -> Bytes\n```"]}},{"loc":"a.mbt:4:5","result":{"range":"4:5-4:6","contents":["```moonbit\nfn Add::add(self : Int, other : Int) -> Int\n```"]}}]
  let batch_map = parse_hover_signatures(batch, [
    "a.mbt:1:5", "a.mbt:2:5", "a.mbt:3:5", "a.mbt:4:5",
  ])
  assert_true(hover_add_without_sub(single_map["lib.mbt:3:5"]))
  assert_true(!hover_add_without_sub(batch_map["a.mbt:1:5"]))
  assert_true(!batch_map.contains("a.mbt:2:5"))
  assert_true(hover_add_without_sub(batch_map["a.mbt:3:5"]))
  assert_true(!hover_add_without_sub(batch_map["a.mbt:4:5"]))
  assert_true(
    !hover_add_without_sub("fn Add::add(self : Vec2, other : Vec2) -> Vec2"),
  )
}

///|
async test "hover prunes String and Bytes while keeping Int and unresolved Array types" {
  let temp = @fs.tmpdir(prefix="turtles-hover-prune-")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(temp, recursive=true))
    let mod_dir = path_join(temp, "mod")
    @fs.mkdir(mod_dir, recursive=true)
    @fs.write_file(
      path_join(mod_dir, "moon.mod"),
      "name = \"test/hover_prune\"\nversion = \"0.1.0\"\n",
    )
    @fs.write_file(path_join(mod_dir, "moon.pkg"), "")
    @fs.write_file(
      path_join(mod_dir, "lib.mbt"),
      (
        #|///|
        #|pub fn s(a : String, b : String) -> String {
        #|  a + b
        #|}
        #|
        #|///|
        #|pub fn u(a : String) -> String {
        #|  "你好" + a
        #|}
        #|
        #|///|
        #|pub fn arr(a : Array[Int], b : Array[Int]) -> Array[Int] {
        #|  a + b
        #|}
        #|
        #|///|
        #|pub fn bs(a : Bytes, b : Bytes) -> Bytes {
        #|  a + b
        #|}
        #|
        #|///|
        #|pub fn num(a : Int, b : Int) -> Int {
        #|  a + b
        #|}
        #|
      ),
    )
    let mutations = discover_mutations(
      mod_dir,
      None,
      default_project_config(),
      [],
      [],
    )
    inspect(mutations.length(), content="5")
    assert_true(
      run_moon_command(mod_dir, ["check"], 60000, None, target=Some("native"))
      is CommandSuccess,
    )
    let pruned = hover_prune_unviable(
      mod_dir,
      mutations,
      Array::make(mutations.length(), None),
      60000,
      None,
      target=Some("native"),
    )
    inspect(pruned.length(), content="3")
    assert_true(pruned.contains(0))
    assert_true(pruned.contains(1))
    assert_true(!pruned.contains(2))
    assert_true(pruned.contains(3))
    assert_true(!pruned.contains(4))
  })
}

///|
async test "hover keeps a compilable subtraction on a local Array type" {
  let root = @fs.tmpdir(prefix="turtles-hover-array-")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(root, recursive=true))
    @fs.write_file(path_join(root, "moon.mod"), "name = \"test/hover_array\"\n")
    @fs.write_file(path_join(root, "moon.pkg"), "")
    let file = path_join(root, "lib.mbt")
    let source =
      #|///|
      #|priv struct Array[T] { item : T }
      #|
      #|///|
      #|impl Add for Array[Int] with add(self, _other) { self }
      #|
      #|///|
      #|impl Sub for Array[Int] with sub(_self, other) { other }
      #|
      #|///|
      #|pub fn get() -> Int {
      #|  let a : Array[Int] = { item: 5 }
      #|  let b : Array[Int] = { item: 2 }
      #|  (a + b).item
      #|}
      #|
    @fs.write_file(file, source)
    let mutations = scan_source("lib.mbt", source, default_project_config())
    assert_eq(mutations.length(), 1)
    let timeout_command = probe_group_timeout(root)
    let check = () => {
      let status = run_moon_command(
        root,
        ["check"],
        60000,
        timeout_command,
        target=Some("native"),
      )
      guard status is CommandSuccess else {
        fail(read_moon_output(root).unwrap_or("moon check failed"))
      }
    }
    check()
    let pruned = hover_prune_unviable(
      root,
      mutations,
      [None],
      60000,
      timeout_command,
      target=Some("native"),
    )
    assert_true(pruned.is_empty())
    @fs.write_file(file, apply_mutation(source, mutations[0]))
    check()
  })
}
