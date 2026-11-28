///|
/// Byte offset of ASCII `needle` inside `text` — mutation spans are byte
/// offsets, so test mutations are anchored the same way the scanner's are.
fn byte_offset_of(text : String, needle : String) -> Int32 {
  let bytes = @utf8.encode(text)
  let n = @utf8.encode(needle)
  let mut i = 0
  while i + n.length() <= bytes.length() {
    if bytes[i:i + n.length()] == n {
      return i
    }
    i = i + 1
  }
  -1
}

///|
fn span_mutation(
  path : String,
  start : Int32,
  end : Int32,
  original : String,
) -> Mutation {
  {
    path,
    start,
    end,
    line: 1,
    column: 1,
    group: Arithmetic,
    original,
    replacement: "-",
    visibility: Public,
  }
}

///|
/// A survived result row carrying `mutation` — analyses only read the
/// mutation, outcome, and packages fields.
fn survived_result(mutation : Mutation) -> MutationResult {
  {
    mutation,
    outcome: Survived,
    duration_ms: 0,
    reused: false,
    packages: Some(["pkg"]),
    kills: None,
    witness: None,
    witness_skipped: None,
    amplified: None,
  }
}

///|
/// Clone a symbol/test table and add `extra` keys.
fn table_with(
  base : Map[String, Bool],
  extra : Array[String],
) -> Map[String, Bool] {
  let out : Map[String, Bool] = Map([])
  for name, marked in base {
    out[name] = marked
  }
  for name in extra {
    out[name] = true
  }
  out
}

///|
/// Module exercising every eligibility branch: pure `dup`, a `Ref`
/// mutator, a self-recursive fn, a mutually recursive pair, a `#cfg`
/// fn, an `encode`/`decode` round-trip pair, and a labelled param.
let index_fixture : String =
  #|let counter : Ref[Int] = { val: 0 }
  #|
  #|pub fn dup(x : Int) -> Int {
  #|  x + x
  #|}
  #|
  #|pub fn tally(x : Int) -> Int {
  #|  counter.val += x
  #|  counter.val
  #|}
  #|
  #|pub fn down(n : Int) -> Int {
  #|  if n <= 0 { 0 } else { down(n - 1) }
  #|}
  #|
  #|pub fn even_to_zero(n : Int) -> Int {
  #|  if n <= 0 { 0 } else { odd_to_zero(n - 1) }
  #|}
  #|
  #|pub fn odd_to_zero(n : Int) -> Int {
  #|  if n <= 0 { 1 } else { even_to_zero(n - 1) }
  #|}
  #|
  #|#cfg(target = "wasm")
  #|pub fn cfgonly(x : Int) -> Int {
  #|  x + 1
  #|}
  #|
  #|pub fn encode_s(x : Int) -> String {
  #|  x.to_string()
  #|}
  #|
  #|pub fn decode_s(s : String) -> Int {
  #|  s.length()
  #|}
  #|
  #|pub fn labelled(x : Int, k~ : Int) -> Int {
  #|  x + k
  #|}
  #|

///|
async fn write_index_module(dir : String) -> Unit {
  @fs.write_file(
    path_join(dir, "moon.mod"),
    "name = \"turtles/index_wbtest\"\nversion = \"0.1.0\"\n",
  )
  @fs.write_file(path_join(dir, "moon.pkg"), "")
  @fs.write_file(path_join(dir, "lib.mbt"), index_fixture)
}

///|
async test "recursive SCCs exclude both self-recursion and mutual recursion" {
  let dir = @fs.tmpdir(prefix="turtles-index")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    let index = build_module_index(dir)
    inspect(index.recursive.contains(fn_node(".", "down")), content="true")
    inspect(
      index.recursive.contains(fn_node(".", "even_to_zero")),
      content="true",
    )
    inspect(
      index.recursive.contains(fn_node(".", "odd_to_zero")),
      content="true",
    )
    inspect(index.recursive.contains(fn_node(".", "dup")), content="false")
    inspect(index.recursive.contains(fn_node(".", "tally")), content="false")
  })
}

///|
async test "witness eligibility maps each disqualifier to its skip reason" {
  let dir = @fs.tmpdir(prefix="turtles-index")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    let index = build_module_index(dir)
    let pkg = index.pkgs["."]
    inspect(witness_eligible(index, pkg.fns["dup"]) is None, content="true")
    inspect(
      witness_eligible(index, pkg.fns["tally"]) is Some(EffectsUnknown),
      content="true",
    )
    inspect(
      witness_eligible(index, pkg.fns["down"]) is Some(Recursive),
      content="true",
    )
    inspect(
      witness_eligible(index, pkg.fns["even_to_zero"]) is Some(Recursive),
      content="true",
    )
    inspect(
      witness_eligible(index, pkg.fns["cfgonly"]) is Some(Cfg),
      content="true",
    )
  })
}

///|
test "package ownership accepts Windows separators" {
  let pkg_dirs = Map([(".", true), ("pkg", true), ("pkg/nested", true)])
  assert_eq(pkg_dir_of(pkg_dirs, "pkg\\nested\\lib.mbt"), "pkg/nested")
  assert_eq(pkg_dir_of(pkg_dirs, "pkg/nested/lib.mbt"), "pkg/nested")
}

///|
async test "witness helper names embed the mutant id and retry up to 16" {
  let dir = @fs.tmpdir(prefix="turtles-index")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    let index = build_module_index(dir)
    let pkg = index.pkgs["."]
    let entry = pkg.fns["dup"]
    let candidates = witness_helper_candidates(entry, "m-00ab")
    inspect(candidates.length(), content="16")
    inspect(candidates[0], content="dup__turtles_orig__mut00ab")
    inspect(candidates[15], content="dup__turtles_orig__mut00ab_15")
    // A package symbol colliding with the base name falls back to _1,
    // including colliding generated test names.
    let collision : PkgIndex = {
      ..pkg,
      symbols: table_with(pkg.symbols, ["dup__turtles_orig__mut00ab"]),
      tests: table_with(pkg.tests, [
        "turtles witness m-00ab dup guard", "turtles witness m-00ab dup",
      ]),
    }
    match choose_witness_names(entry, "m-00ab", collision) {
      Some((helper, _, _)) =>
        inspect(helper, content="dup__turtles_orig__mut00ab_1")
      None => panic()
    }
    // Saturating every candidate yields the name-collision signal.
    let saturated : PkgIndex = {
      ..pkg,
      symbols: table_with(pkg.symbols, candidates),
    }
    inspect(
      choose_witness_names(entry, "m-00ab", saturated) is None,
      content="true",
    )
  })
}

///|
async test "witness appendix clones the original body and emits both tests" {
  let dir = @fs.tmpdir(prefix="turtles-index")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    let index = build_module_index(dir)
    let entry = index.pkgs["."].fns["dup"]
    let appendix = witness_appendix(
      entry, index_fixture, "dup__turtles_orig__mut00ab", "turtles witness m-00ab dup guard",
      "turtles witness m-00ab dup",
    )
    assert_true(
      appendix.contains("pub fn dup__turtles_orig__mut00ab(x : Int) -> Int"),
    )
    assert_true(appendix.contains("x + x"))
    assert_true(appendix.contains("test \"turtles witness m-00ab dup guard\""))
    assert_true(appendix.contains("test \"turtles witness m-00ab dup\""))
    assert_true(
      appendix.contains("dup(arg0) == dup__turtles_orig__mut00ab(arg0)"),
    )
    // The guard reruns the ORIGINAL on the same input.
    assert_true(
      appendix.contains(
        "dup__turtles_orig__mut00ab(arg0) == dup__turtles_orig__mut00ab(arg0)",
      ),
    )
  })
}

///|
async test "labelled parameters are forwarded by name in the witness call" {
  let dir = @fs.tmpdir(prefix="turtles-index")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    let index = build_module_index(dir)
    let entry = index.pkgs["."].fns["labelled"]
    inspect(witness_call_args(entry), content="arg0, k = arg1")
  })
}

///|
async test "amplify rewrites scale budgets and shift seeds" {
  let dir = @fs.tmpdir(prefix="turtles-index")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    @fs.write_file(
      path_join(dir, "moon.pkg"),
      "import { \"moonbitlang/core/quickcheck\", } for \"test\"\n",
    )
    let index = build_module_index(dir)
    let source =
      #|test "p" {
      #|  @quickcheck.check((x : Int) => dup(x) == x)
      #|}
      #|
      #|test "p2" {
      #|  @quickcheck.check((x : Int) => dup(x) == x, count = 10, seed = 7)
      #|}
      #|
      #|test "p3" {
      #|  @quickcheck.check(
      #|    (x : Int) => dup(x) == x,
      #|  )
      #|}
      #|
    let rewritten = amplify_rewrite_file(source, "lib_test.mbt", index, 4)
    match rewritten {
      None => panic()
      Some(text) => {
        // missing args -> count = 400 and the shifted seed appended
        assert_true(
          text.contains(
            "@quickcheck.check((x : Int) => dup(x) == x, count = 400, seed = \{amplify_seed})",
          ),
        )
        // count *= factor, seed += seed-offset
        assert_true(text.contains("(10 * 4)"))
        assert_true(text.contains("(7 + \{amplify_seed})"))
        // a trailing comma must not produce `,,`
        assert_true(!text.contains(",,"))
        assert_true(text.contains("count = 400, seed = \{amplify_seed}"))
      }
    }
  })
}

///|
async test "amplify leaves non-quickcheck check callees untouched" {
  let dir = @fs.tmpdir(prefix="turtles-index")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    let index = build_module_index(dir)
    // `check` unqualified with no quickcheck import -> not a QuickCheck call.
    let source =
      #|test "p" {
      #|  check((x : Int) => dup(x) == x)
      #|}
      #|
    inspect(
      amplify_rewrite_file(source, "lib_test.mbt", index, 4) is None,
      content="true",
    )
  })
}

///|
async test "suggestion files pick the property family from the signature" {
  let dir = @fs.tmpdir(prefix="turtles-index")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    let index = build_module_index(dir)
    let pkg = index.pkgs["."]
    let mutation = {
      let i = byte_offset_of(index_fixture, "x + x")
      span_mutation("lib.mbt", i, i + 1, "+")
    }
    let result = survived_result(mutation)
    // (A) -> A -> idempotence + involution skeletons
    let body = suggestion_file(
      pkg.fns["dup"],
      pkg,
      result,
      Some("native"),
      Some("turtles/index_wbtest"),
    )
    assert_true(body.has_prefix(property_marker))
    assert_true(body.contains("// target: native"))
    assert_true(body.contains("idempotent"))
    assert_true(body.contains("involution"))
    // encode_i has a decode_i partner -> round-trip suggestion
    let encode_mutation = {
      let i = byte_offset_of(index_fixture, "x.to_string")
      span_mutation("lib.mbt", i, i + 1, "x")
    }
    let roundtrip = suggestion_file(
      pkg.fns["encode_s"],
      pkg,
      survived_result(encode_mutation),
      None,
      Some("turtles/index_wbtest"),
    )
    assert_true(roundtrip.contains("round-trip"))
    assert_true(roundtrip.contains("decode_s"))
    assert_true(roundtrip.contains("// target: none"))
    // labelled-only shapes still get the generic stub
    let labelled_body = suggestion_file(
      pkg.fns["labelled"],
      pkg,
      result,
      None,
      Some("turtles/index_wbtest"),
    )
    assert_true(labelled_body.contains("turtles suggestion"))
  })
}

///|
async test "emit_property_files writes live files and sweeps stale markers" {
  let dir = @fs.tmpdir(prefix="turtles-index")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    let index = build_module_index(dir)
    let mutation = {
      let i = byte_offset_of(index_fixture, "x + x")
      span_mutation("lib.mbt", i, i + 1, "+")
    }
    let out = path_join(dir, "out")
    @fs.mkdir(out, recursive=true)
    let listed = emit_property_files(
      out,
      [survived_result(mutation)],
      index,
      Some("turtles/index_wbtest"),
      Some("native"),
    )
    inspect(listed.length(), content="1")
    let mutid = mutation_id(mutation)
    inspect(listed[0], content="properties/\{mutid}.mbt")
    let body = @fs.read_file(path_join(out, "properties/\{mutid}.mbt")).text()
    assert_true(body.has_prefix(property_marker))
    // A stale marked file is swept; an unmarked file survives.
    @fs.write_file(
      path_join(out, "properties/stale.mbt"),
      "\{property_marker}\n// target: native\n",
    )
    @fs.write_file(
      path_join(out, "properties/keep.mbt"),
      "// user notes, no marker\n",
    )
    let listed2 = emit_property_files(
      out,
      [survived_result(mutation)],
      index,
      Some("turtles/index_wbtest"),
      Some("js"),
    )
    assert_eq(listed2, ["properties/\{mutid}.mbt"])
    inspect(@fs.exists(path_join(out, "properties/stale.mbt")), content="false")
    inspect(@fs.exists(path_join(out, "properties/keep.mbt")), content="true")
    // ... and the target line tracks the current run.
    let body2 = @fs.read_file(path_join(out, "properties/\{mutid}.mbt")).text()
    assert_true(body2.contains("// target: js"))
  })
}

///|
async test "ensure_quickcheck_import splices into regular imports only" {
  let dir = @fs.tmpdir(prefix="turtles-qc")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    // scoped test import only -> a regular block is appended
    @fs.write_file(
      path_join(dir, "moon.pkg"),
      "import {\n  \"moonbitlang/core/quickcheck\",\n} for \"test\"\n",
    )
    assert_eq(ensure_quickcheck_import(dir, "."), Some("quickcheck"))
    let first = @fs.read_file(path_join(dir, "moon.pkg")).text()
    assert_true(first.contains("} for \"test\""))
    let second = first[first.find("} for").unwrap() + 5:].to_owned()
    assert_true(second.contains("\"moonbitlang/core/quickcheck\""))
    // idempotent: already imported -> no second splice
    assert_eq(ensure_quickcheck_import(dir, "."), Some("quickcheck"))
    let again = @fs.read_file(path_join(dir, "moon.pkg")).text()
    inspect(again == first, content="true")
  })
}

///|
async test "ensure_quickcheck_import handles moon.pkg.json manifests" {
  let dir = @fs.tmpdir(prefix="turtles-qc")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    @fs.write_file(
      path_join(dir, "moon.pkg.json"),
      "{\n  \"import\": [\"moonbitlang/core/string\"]\n}\n",
    )
    assert_eq(ensure_quickcheck_import(dir, "."), Some("quickcheck"))
    let json = @fs.read_file(path_join(dir, "moon.pkg.json")).text()
    assert_true(json.contains("moonbitlang/core/quickcheck"))
    assert_true(json.contains("moonbitlang/core/string"))
  })
}

///|
test "the three PBT flags parse, and pbt-amplify rejects zero" {
  let config = parse_args([
    "turtles", "--dir", "x", "--emit-properties", "--pbt-witness", "--pbt-amplify",
    "4",
  ])
  inspect(config.emit_properties, content="true")
  inspect(config.pbt_witness, content="true")
  inspect(config.pbt_amplify is Some(4), content="true")
  inspect(
    parse_args(["turtles", "--dir", "x"]).emit_properties ||
    parse_args(["turtles", "--dir", "x"]).pbt_witness ||
    parse_args(["turtles", "--dir", "x"]).pbt_amplify is Some(_),
    content="false",
  )
  let rejected = try {
    ignore(parse_args(["turtles", "--dir", "x", "--pbt-amplify", "0"]))
    false
  } catch {
    _ => true
  }
  inspect(rejected, content="true")
}

///|
test "witness determinism failure takes precedence in either record order" {
  let guard_kill : Kill = {
    pkg: "p",
    filename: "lib.mbt",
    index: 0,
    test_name: "guard",
    kind: Property,
    counterexample: Some("1"),
  }
  let witness : Kill = {
    ..guard_kill,
    test_name: "witness",
    counterexample: Some("2"),
  }
  assert_true(
    witness_verdict_from_kills([guard_kill], "guard", "witness")
    is WitnessNondeterministic,
  )
  assert_true(
    witness_verdict_from_kills([witness], "guard", "witness")
    is WitnessFound("2"),
  )
  assert_true(
    witness_verdict_from_kills([guard_kill, witness], "guard", "witness")
    is WitnessNondeterministic,
  )
  assert_true(
    witness_verdict_from_kills([witness, guard_kill], "guard", "witness")
    is WitnessNondeterministic,
  )
}

///|
async test "witness follows local math imports and trusts resolved core aliases only" {
  let dir = @fs.tmpdir(prefix="turtles-imports")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    @fs.mkdir(path_join(dir, "math"))
    @fs.write_file(path_join(dir, "math/moon.pkg"), "")
    @fs.write_file(
      path_join(dir, "math/lib.mbt"),
      "let state : Ref[Int] = Ref(0)\npub fn tick(x : Int) -> Int { state.val = x; x }\n",
    )
    @fs.write_file(
      path_join(dir, "moon.pkg"),
      "import { \"turtles/index_wbtest/math\", \"turtles/index_wbtest/math\" @m, \"moonbitlang/core/math\" @core_math, }\n",
    )
    @fs.write_file(
      path_join(dir, "lib.mbt"),
      "pub fn default_alias(x : Int) -> Int { @math.tick(x) + 0 }\npub fn explicit_alias(x : Int) -> Int { @m.tick(x) + 0 }\npub fn pure_alias(x : Double) -> Double { @core_math.sqrt(x) }\n",
    )
    let index = build_module_index(dir)
    let pkg = index.pkgs["."]
    assert_true(
      witness_eligible(index, pkg.fns["default_alias"]) is Some(EffectsUnknown),
    )
    assert_true(
      witness_eligible(index, pkg.fns["explicit_alias"]) is Some(EffectsUnknown),
    )
    assert_true(!pkg.fns["pure_alias"].effects_unknown)
  })
}

///|
async test "amplify resolves scope and aliases and ignores unrelated and bare calls" {
  let dir = @fs.tmpdir(prefix="turtles-imports")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    @fs.write_file(
      path_join(dir, "moon.pkg"),
      "import { \"unrelated/package\" @quickcheck, }\nimport { \"moonbitlang/core/quickcheck\" @qc, } for \"test\"\nimport { \"moonbitlang/core/quickcheck\" @wb, } for \"wbtest\"\n",
    )
    let index = build_module_index(dir)
    let unrelated = "fn check(f : (Int) -> Bool) -> Unit { ignore(f) }\ntest { @quickcheck.check((x : Int) => true); @unrelated.check((x : Int) => true); check((x : Int) => true) }"
    assert_true(
      amplify_rewrite_file(unrelated, "lib_test.mbt", index, 4) is None,
    )
    let test_source = "test { @qc.check((x : Int) => true) }"
    assert_true(
      amplify_rewrite_file(test_source, "lib_test.mbt", index, 4) is Some(_),
    )
    assert_true(
      amplify_rewrite_file(test_source, "lib_wbtest.mbt", index, 4) is None,
    )
    assert_true(amplify_rewrite_file(test_source, "lib.mbt", index, 4) is None)
    let wb_source = "test { @wb.check((x : Int) => true) }"
    assert_true(
      amplify_rewrite_file(wb_source, "lib_wbtest.mbt", index, 4) is Some(_),
    )
  })
}

///|
async test "JSON import identities preserve source test and whitebox scopes" {
  let dir = @fs.tmpdir(prefix="turtles-imports")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    @fs.write_file(
      path_join(dir, "moon.pkg.json"),
      "{\"import\":[{\"path\":\"moonbitlang/core/math\",\"alias\":\"m\"}],\"test-import\":[{\"path\":\"moonbitlang/core/quickcheck\",\"alias\":\"qc\"}],\"wbtest-import\":[\"moonbitlang/core/quickcheck\"]}",
    )
    let source = pkg_import_map(dir, ".", Some("p"), Map([]), "source")
    let test_imports = pkg_import_map(dir, ".", Some("p"), Map([]), "test")
    let wb = pkg_import_map(dir, ".", Some("p"), Map([]), "wbtest")
    assert_eq(source.get("m"), Some("moonbitlang/core/math"))
    assert_true(source.get("qc") is None)
    assert_eq(test_imports.get("qc"), Some("moonbitlang/core/quickcheck"))
    assert_true(wb.get("qc") is None)
    assert_eq(wb.get("quickcheck"), Some("moonbitlang/core/quickcheck"))
  })
}

///|
test "manifest comments and spaced scopes do not grant import identity" {
  let source =
    #|// import { "moonbitlang/core/math", }
    #|import { "unrelated/math", }
    #|// import { "moonbitlang/core/quickcheck" @qc, } for "test"
    #|import { "moonbitlang/core/quickcheck" @qc, "unrelated/other" @other, } for    "test"
  let result = @moon_config.parse_moon_pkg(source)
  assert_eq(result.diagnostics.errors.map(r => r.msg), [])
  assert_eq(result.diagnostics.warnings.map(r => r.msg), [])
  assert_eq(pkg_text_import_entries(source, "source"), [
    ("unrelated/math", None),
  ])
  assert_eq(pkg_text_import_entries(source, "test"), [
    ("unrelated/math", None),
    ("moonbitlang/core/quickcheck", Some("qc")),
    ("unrelated/other", Some("other")),
  ])
}

///|
test "distinct aliases in repeated scope imports retain identities" {
  let source = "import { \"moonbitlang/core/quickcheck\", } for \"test\"\nimport { \"unrelated/pkg\", } for \"test\"\n"
  assert_eq(pkg_text_import_entries(source, "test"), [
    ("moonbitlang/core/quickcheck", None),
    ("unrelated/pkg", None),
  ])
}

///|
test "conditional or malformed manifest imports grant no analysis permissions" {
  for
    source in [
      "#cfg(target = \"js\")\nimport { \"moonbitlang/core/math\", }\n", "import { \"moonbitlang/core/math\", }\n#cfg(false)\nimport { \"unrelated/math\", }\n",
      "import { \"moonbitlang/core/math\", ",
    ] {
    assert_true(pkg_text_import_entries(source, "source").is_empty())
    assert_true(pkg_text_import_entries(source, "test").is_empty())
  }
}

///|
async test "manifest option deprecation preserves pure import and witness identity" {
  let deprecated =
    #|import { "moonbitlang/core/math" @m, }
    #|options("warn-list": "-1")
  let modern =
    #|import { "moonbitlang/core/math" @m, }
    #|warnings = "-1"
  let result = @moon_config.parse_moon_pkg(deprecated)
  assert_true(result.diagnostics.errors.is_empty())
  assert_false(result.diagnostics.warnings.is_empty())
  assert_eq(pkg_text_import_entries(deprecated, "source"), [
    ("moonbitlang/core/math", Some("m")),
  ])
  assert_eq(
    pkg_text_import_entries(deprecated, "source"),
    pkg_text_import_entries(modern, "source"),
  )
  let dir = @fs.tmpdir(prefix="turtles-import-warning")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    @fs.write_file(
      path_join(dir, "lib.mbt"),
      "pub fn pure_alias(x : Double) -> Double { @m.sqrt(x) }\n",
    )
    for manifest in [deprecated, modern] {
      @fs.write_file(path_join(dir, "moon.pkg"), manifest)
      let imports = pkg_import_map(
        dir,
        ".",
        Some("turtles/index_wbtest"),
        Map([]),
        "source",
      )
      assert_eq(imports.get("m"), Some("moonbitlang/core/math"))
      let index = build_module_index(dir)
      let entry = index.pkgs["."].fns["pure_alias"]
      assert_false(entry.effects_unknown)
      assert_true(witness_eligible(index, entry) is None)
    }
  })
}

///|
async test "legacy option imports preserve scopes aliases and pure witnesses" {
  let source =
    #|options(
    #|  "import": [{ "path": "moonbitlang/core/math", "alias": "m" }],
    #|  "test-import": [{ "path": "moonbitlang/core/quickcheck", "alias": "qc" }],
    #|  "wbtest-import": ["moonbitlang/core/quickcheck"],
    #|)
  let result = @moon_config.parse_moon_pkg(source)
  assert_true(result.diagnostics.errors.is_empty())
  assert_false(result.diagnostics.warnings.is_empty())
  assert_eq(pkg_text_import_entries(source, "source"), [
    ("moonbitlang/core/math", Some("m")),
  ])
  assert_eq(pkg_text_import_entries(source, "test"), [
    ("moonbitlang/core/math", Some("m")),
    ("moonbitlang/core/quickcheck", Some("qc")),
  ])
  assert_eq(pkg_text_import_entries(source, "wbtest"), [
    ("moonbitlang/core/math", Some("m")),
    ("moonbitlang/core/quickcheck", None),
  ])
  let dir = @fs.tmpdir(prefix="turtles-legacy-import")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    @fs.write_file(path_join(dir, "moon.pkg"), source)
    @fs.write_file(
      path_join(dir, "lib.mbt"),
      "pub fn pure_alias(x : Double) -> Double { @m.sin(x) }\n",
    )
    let imports = pkg_import_map(
      dir,
      ".",
      Some("turtles/index_wbtest"),
      Map([]),
      "source",
    )
    assert_eq(imports.get("m"), Some("moonbitlang/core/math"))
    let index = build_module_index(dir)
    let entry = index.pkgs["."].fns["pure_alias"]
    assert_false(entry.effects_unknown)
    assert_true(witness_eligible(index, entry) is None)
  })
}

///|
test "legacy and modern import blocks reject duplicate or malformed identities" {
  for
    source in [
      "options(\"import\": [42])", "options(\"import\": [{\"alias\": \"m\"}])", "options(\"import\": [{\"path\": \"moonbitlang/core/math\", \"alias\": 42}])",
      "options(\"import\": [{\"path\": \"moonbitlang/core/math\", \"path\": \"unrelated/math\"}])",
    ] {
    for scope in ["source", "test", "wbtest"] {
      assert_true(pkg_text_import_entries(source, scope).is_empty())
    }
  }
}

///|
async test "unrelated conditional imports and repeated blocks preserve source witnesses" {
  let conditional =
    #|import { "moonbitlang/core/math" @m }
    #|#cfg(target = "js")
    #|import { "unrelated/pkg" } for "test"
  let repeated =
    #|import { "moonbitlang/core/math" @m }
    #|import { "moonbitlang/core/json" }
  let mixed =
    #|options("import": [{"path": "moonbitlang/core/math", "alias": "m"}])
    #|import { "moonbitlang/core/json" }
  assert_eq(pkg_text_import_entries(conditional, "source"), [
    ("moonbitlang/core/math", Some("m")),
  ])
  assert_eq(pkg_text_import_entries(conditional, "wbtest"), [
    ("moonbitlang/core/math", Some("m")),
  ])
  assert_true(pkg_text_import_entries(conditional, "test").is_empty())
  let dir = @fs.tmpdir(prefix="turtles-import-scopes")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    @fs.write_file(
      path_join(dir, "lib.mbt"),
      "pub fn pure_alias(x : Double) -> Double { @m.sin(x) }\n",
    )
    for manifest in [conditional, repeated, mixed] {
      @fs.write_file(path_join(dir, "moon.pkg"), manifest)
      let index = build_module_index(dir)
      let entry = index.pkgs["."].fns["pure_alias"]
      assert_false(entry.effects_unknown)
      assert_true(witness_eligible(index, entry) is None)
    }
  })
}

///|
test "conflicting visible aliases fail closed while identical bindings deduplicate" {
  let conflict = "import { \"moonbitlang/core/math\" @m }\nimport { \"unrelated/math\" @m }"
  assert_true(pkg_text_import_entries(conflict, "source").is_empty())
  let scoped = "import { \"moonbitlang/core/math\" @m }\nimport { \"unrelated/math\" @m } for \"test\""
  assert_eq(pkg_text_import_entries(scoped, "source"), [
    ("moonbitlang/core/math", Some("m")),
  ])
  assert_true(pkg_text_import_entries(scoped, "test").is_empty())
  let repeated = "import { \"moonbitlang/core/math\" }\nimport { \"moonbitlang/core/math\" @math }"
  assert_eq(pkg_text_import_entries(repeated, "source"), [
    ("moonbitlang/core/math", Some("math")),
  ])
}

///|
test "legacy lists override modern identities per scope including empty lists" {
  let mixed =
    #|import { "moonbitlang/core/math" @m }
    #|options("import": [{"path": "unrelated/pkg", "alias": "m"}])
  assert_eq(pkg_text_import_entries(mixed, "source"), [
    ("unrelated/pkg", Some("m")),
  ])
  assert_true(
    pkg_text_import_entries(
      "import { \"moonbitlang/core/math\" }\noptions(\"import\": [])", "source",
    ).is_empty(),
  )
  for key in ["test", "wbtest"] {
    let scoped = "import { \"moonbitlang/core/math\" } for \"\{key}\"\noptions(\"\{key}-import\": [\"unrelated/pkg\"])"
    assert_eq(pkg_text_import_entries(scoped, key), [("unrelated/pkg", None)])
  }
}

///|
async test "legacy effective imports receive quickcheck and produce real witness" {
  let dir = @fs.tmpdir(prefix="turtles-legacy-witness")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    let manifest =
      #|// 日本語 😀 keeps parser offsets honest
      #|import { "moonbitlang/core/json" } for "test"
      #|options("import": [{"path": "moonbitlang/core/math", "alias": "m"}])
    let source = "pub fn changed(x : Double) -> Double { @m.sin(x) + 1.0 }\n"
    @fs.write_file(path_join(dir, "moon.pkg"), manifest)
    @fs.write_file(path_join(dir, "lib.mbt"), source)
    let index = build_module_index(dir)
    let entry = index.pkgs["."].fns["changed"]
    assert_true(witness_eligible(index, entry) is None)
    let offset = byte_offset_of(source, "+")
    let result = {
      ..survived_result(span_mutation("lib.mbt", offset, offset + 1, "+")),
      packages: None,
    }
    assert_true(ensure_quickcheck_import(dir, ".") is Some(_))
    let witnessed = witness_one(
      dir,
      entry,
      result,
      "changed_original",
      "legacy guard",
      "legacy witness",
      60000,
      None,
      Some("native"),
    )
    assert_eq(witnessed.witness_skipped, None)
    assert_true(witnessed.witness is Some(value) && value != "none")
    let updated = @fs.read_file(path_join(dir, "moon.pkg")).text()
    assert_true(
      pkg_text_import_entries(updated, "source").contains(
        ("moonbitlang/core/quickcheck", None),
      ),
    )
    assert_true(ensure_quickcheck_import(dir, ".") is Some(_))
    assert_eq(@fs.read_file(path_join(dir, "moon.pkg")).text(), updated)
  })
}

///|
async test "legacy override prevents purity from ignored modern imports" {
  let dir = @fs.tmpdir(prefix="turtles-legacy-purity")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    @fs.write_file(
      path_join(dir, "moon.pkg"),
      "import { \"moonbitlang/core/math\" @m }\noptions(\"import\": [{\"path\": \"unknown/pkg\", \"alias\": \"m\"}])",
    )
    @fs.write_file(
      path_join(dir, "lib.mbt"),
      "pub fn changed(x : Double) -> Double { @m.sin(x) + 1.0 }\n",
    )
    let index = build_module_index(dir)
    assert_true(index.pkgs["."].fns["changed"].effects_unknown)
    assert_true(
      witness_eligible(index, index.pkgs["."].fns["changed"])
      is Some(EffectsUnknown),
    )
  })
}

///|
async test "quickcheck legacy insertion respects empty lists and aliases" {
  let dir = @fs.tmpdir(prefix="turtles-legacy-quickcheck")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    for
      manifest in [
        "options(\"import\": [])", "options(\"import\": [{\"path\": \"moonbitlang/core/quickcheck\", \"alias\": \"qc\"}])",
      ] {
      @fs.write_file(path_join(dir, "moon.pkg"), manifest)
      assert_true(ensure_quickcheck_import(dir, ".") is Some(_), msg=manifest)
      let entries = pkg_text_import_entries(
        @fs.read_file(path_join(dir, "moon.pkg")).text(),
        "source",
      )
      assert_true(
        entries.any(entry => entry.0 == "moonbitlang/core/quickcheck"),
      )
    }
    let conflict = "options(\"import\": [{\"path\": \"other/pkg\", \"alias\": \"quickcheck\"}])"
    @fs.write_file(path_join(dir, "moon.pkg"), conflict)
    assert_true(ensure_quickcheck_import(dir, ".") is None)
    assert_eq(@fs.read_file(path_join(dir, "moon.pkg")).text(), conflict)
  })
}

///|
test "same-scope duplicate package paths keep their final alias before conflicts" {
  for
    text in [
      "import { \"moonbitlang/core/math\" @m, \"moonbitlang/core/math\" @math2, \"moonbitlang/core/json\" @m }",
      "import { \"moonbitlang/core/math\" @m }\nimport { \"moonbitlang/core/math\" @math2, \"moonbitlang/core/json\" @m }",
      "options(\"import\": [{\"path\": \"moonbitlang/core/math\", \"alias\": \"m\"}, {\"path\": \"moonbitlang/core/math\", \"alias\": \"math2\"}, {\"path\": \"moonbitlang/core/json\", \"alias\": \"m\"}])",
    ] {
    assert_eq(pkg_text_import_entries(text, "source"), [
      ("moonbitlang/core/math", Some("math2")),
      ("moonbitlang/core/json", Some("m")),
    ])
  }
}

///|
async test "effective quickcheck aliases and duplicate paths produce Moon witnesses" {
  for
    (filename, manifest, math_alias, qc_alias) in [
      (
        "moon.pkg", "import { \"moonbitlang/core/math\" @m, \"moonbitlang/core/quickcheck\" @qc }",
        "m", "qc",
      ),
      (
        "moon.pkg", "options(\"import\": [{\"path\": \"moonbitlang/core/math\", \"alias\": \"m\"}, {\"path\": \"moonbitlang/core/quickcheck\", \"alias\": \"qc\"}])",
        "m", "qc",
      ),
      (
        "moon.pkg.json", "{\"import\": [{\"path\": \"moonbitlang/core/math\", \"alias\": \"m\"}, {\"path\": \"moonbitlang/core/quickcheck\", \"alias\": \"qc\"}]}",
        "m", "qc",
      ),
      (
        "moon.pkg", "import { \"moonbitlang/core/math\" @m, \"moonbitlang/core/math\" @math2, \"moonbitlang/core/json\" @m }",
        "math2", "quickcheck",
      ),
    ] {
    let dir = @fs.tmpdir(prefix="turtles-effective-witness")
    @async.with_task_group(group => {
      group.add_defer(() => @fs.rmdir(dir, recursive=true))
      @fs.write_file(
        path_join(dir, "moon.mod"),
        "name = \"turtles/alias_test\"\nversion = \"0.1.0\"\n",
      )
      @fs.write_file(path_join(dir, filename), manifest)
      if filename == "moon.pkg.json" {
        assert_eq(ensure_quickcheck_import(dir, "."), Some(qc_alias))
        assert_eq(@fs.read_file(path_join(dir, filename)).text(), manifest)
        // Latest Moon requires migration; verify the JSON API before migrating.
        assert_true(
          run_moon_command(dir, ["fmt"], 60000, None) is CommandSuccess,
        )
      }
      let source = "pub fn changed(x : Double) -> Double { @\{math_alias}.sin(x) + 1.0 }\n"
      @fs.write_file(path_join(dir, "lib.mbt"), source)
      let index = build_module_index(dir)
      let entry = index.pkgs["."].fns["changed"]
      assert_true(witness_eligible(index, entry) is None)
      assert_eq(ensure_quickcheck_import(dir, "."), Some(qc_alias))
      if qc_alias == "qc" && filename != "moon.pkg.json" {
        assert_eq(@fs.read_file(path_join(dir, filename)).text(), manifest)
      }
      let offset = byte_offset_of(source, "+")
      let result = {
        ..survived_result(span_mutation("lib.mbt", offset, offset + 1, "+")),
        packages: None,
      }
      let witnessed = witness_one(
        dir,
        entry,
        result,
        "changed_original",
        "alias guard",
        "alias witness",
        60000,
        None,
        Some("native"),
      )
      assert_eq(witnessed.witness_skipped, None, msg=manifest)
      assert_true(witnessed.witness is Some(value) && value != "none")
    })
  }
}

///|
test "legacy path selection preserves retained modern alias metadata" {
  for
    text in [
      "import { \"moonbitlang/core/math\" @modern }\noptions(\"import\": [{\"path\": \"moonbitlang/core/math\", \"alias\": \"legacy\"}])",
      "options(\"import\": [{\"path\": \"moonbitlang/core/math\", \"alias\": \"legacy\"}])\nimport { \"moonbitlang/core/math\" @modern }",
      "import { \"moonbitlang/core/math\" @modern }\noptions(\"import\": [\"moonbitlang/core/math\"])",
    ] {
    assert_eq(pkg_text_import_entries(text, "source"), [
      ("moonbitlang/core/math", Some("modern")),
    ])
  }
  assert_eq(
    pkg_text_import_entries(
      "import { \"moonbitlang/core/math\" }\noptions(\"import\": [{\"path\": \"moonbitlang/core/math\", \"alias\": \"legacy\"}])",
      "source",
    ),
    [("moonbitlang/core/math", Some("legacy"))],
  )
  let scoped = "import { \"moonbitlang/core/quickcheck\" @q }\nimport { \"moonbitlang/core/quickcheck\" @qc, \"moonbitlang/core/math\" @q } for \"wbtest\""
  assert_eq(pkg_text_import_entries(scoped, "wbtest"), [
    ("moonbitlang/core/quickcheck", Some("qc")),
    ("moonbitlang/core/math", Some("q")),
  ])
}

///|
async test "conflicting mixed aliases cannot turn effectful local calls into pure math" {
  let dir = @fs.tmpdir(prefix="turtles-mixed-purity")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    @fs.mkdir(path_join(dir, "impure"))
    @fs.write_file(path_join(dir, "impure/moon.pkg"), "")
    @fs.write_file(
      path_join(dir, "impure/lib.mbt"),
      "pub fn sin(x : Double) -> Double { println(\"effect\"); x }\n",
    )
    let modern = "import { \"moonbitlang/core/math\" @original, \"turtles/index_wbtest/impure\" @m }"
    let legacy = "options(\"import\": [{\"path\": \"moonbitlang/core/math\", \"alias\": \"m\"}, {\"path\": \"turtles/index_wbtest/impure\", \"alias\": \"original\"}])"
    @fs.write_file(
      path_join(dir, "lib.mbt"),
      "pub fn changed(x : Double) -> Double { @m.sin(x) + 1.0 }\n",
    )
    for manifest in [modern + "\n" + legacy, legacy + "\n" + modern] {
      @fs.write_file(path_join(dir, "moon.pkg"), manifest)
      let index = build_module_index(dir)
      assert_true(
        witness_eligible(index, index.pkgs["."].fns["changed"])
        is Some(EffectsUnknown),
      )
      // Moon 0.1.20261126+ rejects mixing modern `import` and legacy
      // `options("import": ...)` in the same scope (`duplicate field 'import'`),
      // while turtles continues to fail closed on purity (`EffectsUnknown`).
      assert_true(
        run_moon_command(dir, ["check"], 60000, None, target=Some("native"))
        is CommandFailure,
      )
    }
  })
}

///|
async test "quickcheck aliases match generated test file scope" {
  let dir = @fs.tmpdir(prefix="turtles-scoped-qc")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    let manifest = "import { \"moonbitlang/core/quickcheck\" @base }\nimport { \"moonbitlang/core/quickcheck\" @white } for \"wbtest\"\nimport { \"moonbitlang/core/quickcheck\" @black } for \"test\""
    @fs.write_file(path_join(dir, "moon.pkg"), manifest)
    for
      (scope, file, alias_) in [
        ("source", "lib.mbt", "base"),
        ("wbtest", "lib_wbtest.mbt", "white"),
        ("test", "lib_test.mbt", "black"),
      ] {
      assert_eq(ensure_quickcheck_import(dir, ".", scope~), Some(alias_))
      @fs.write_file(
        path_join(dir, file),
        "test \"scope \{scope}\" { @\{alias_}.check((x : Int) => x == x) }\n",
      )
      assert_true(
        run_moon_command(dir, ["test"], 60000, None, target=Some("native"))
        is CommandSuccess,
      )
      @fs.remove(path_join(dir, file))
    }
    assert_eq(@fs.read_file(path_join(dir, "moon.pkg")).text(), manifest)
    // The existing source-appended harness is compiled again with white-box
    // imports. Different aliases across those compilations are unsupported:
    // report harness-error, never a successful witness or witness:none.
    let source = "pub fn changed(x : Int) -> Int { x + 1 }\n"
    @fs.write_file(path_join(dir, "lib.mbt"), source)
    @fs.write_file(
      path_join(dir, "lib_wbtest.mbt"),
      "test \"whitebox\" { assert_true(true) }\n",
    )
    let index = build_module_index(dir)
    let offset = byte_offset_of(source, "+")
    let result = {
      ..survived_result(span_mutation("lib.mbt", offset, offset + 1, "+")),
      packages: None,
    }
    let witnessed = witness_one(
      dir,
      index.pkgs["."].fns["changed"],
      result,
      "changed_original",
      "scope guard",
      "scope witness",
      60000,
      None,
      Some("native"),
    )
    assert_eq(witnessed.witness_skipped, Some("harness-error"))
    assert_eq(witnessed.witness, None)
    // A modern alias on a path excluded by the legacy list becomes effective
    // when the witness adds that path back to the legacy source list.
    @fs.write_file(
      path_join(dir, "moon.pkg"),
      "import { \"moonbitlang/core/quickcheck\" @qc }\noptions(\"import\": [])",
    )
    assert_eq(ensure_quickcheck_import(dir, "."), Some("qc"))
  })
}

///|
test "QuickCheck binding ignores unrelated conditions without relaxing purity" {
  let unrelated = "import { \"moonbitlang/core/quickcheck\" @qc }\n#cfg(target = \"js\")\nimport { \"moonbitlang/core/math\" }"
  assert_true(pkg_text_import_entries(unrelated, "source").is_empty())
  assert_eq(pkg_text_quickcheck_alias(unrelated, "source"), Some("qc"))
  for
    conditional in [
      "import { \"moonbitlang/core/quickcheck\" @other }", "import { \"moonbitlang/core/math\" @qc }",
    ] {
    let manifest = "import { \"moonbitlang/core/quickcheck\" @qc }\n#cfg(target = \"js\")\n" +
      conditional
    assert_eq(pkg_text_quickcheck_alias(manifest, "source"), None)
    assert_true(pkg_text_import_entries(manifest, "source").is_empty())
  }
  assert_eq(
    pkg_text_quickcheck_alias(
      unrelated +
      "\n#cfg(target = \"js\")\nimport { \"moonbitlang/core/math\" @qc } for \"test\"",
      "source",
    ),
    Some("qc"),
  )
  assert_eq(
    pkg_text_quickcheck_alias(
      unrelated +
      "\n#cfg(target = \"js\")\nimport { \"moonbitlang/core/math\" @qc } for \"test\"",
      "test",
    ),
    None,
  )
}

///|
async test "unrelated conditional import produces a real witness but shadows fail closed" {
  let dir = @fs.tmpdir(prefix="turtles-conditional-qc")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    for
      conditional in [
        "import { \"moonbitlang/core/math\" }", "import { \"moonbitlang/core/quickcheck\" @other }",
        "import { \"moonbitlang/core/math\" @qc }",
      ] {
      let manifest = "import { \"moonbitlang/core/quickcheck\" @qc }\n#cfg(target = \"js\")\n" +
        conditional
      @fs.write_file(path_join(dir, "moon.pkg"), manifest)
      let source = "pub fn changed(x : Int) -> Int { x + 1 }\n"
      @fs.write_file(path_join(dir, "lib.mbt"), source)
      let index = build_module_index(dir)
      let offset = byte_offset_of(source, "+")
      let result = {
        ..survived_result(span_mutation("lib.mbt", offset, offset + 1, "+")),
        packages: None,
      }
      let witnessed = witness_one(
        dir,
        index.pkgs["."].fns["changed"],
        result,
        "changed_original",
        "conditional guard",
        "conditional witness",
        60000,
        None,
        if conditional == "import { \"moonbitlang/core/math\" }" {
          Some("native")
        } else {
          None
        },
      )
      if conditional == "import { \"moonbitlang/core/math\" }" {
        assert_eq(witnessed.witness_skipped, None)
        assert_true(witnessed.witness is Some(value) && value != "none")
        assert_eq(@fs.read_file(path_join(dir, "moon.pkg")).text(), manifest)
      } else {
        assert_eq(witnessed.witness_skipped, Some("harness-error"))
        assert_eq(witnessed.witness, None)
      }
    }
  })
}

///|
test "QuickCheck condition evaluation is three valued and target explicit" {
  let unknown = @moon_config.Condition::Target("js")
  assert_eq(quickcheck_condition_value(unknown, None), None)
  assert_eq(quickcheck_condition_value(Target("future"), Some("native")), None)
  assert_eq(quickcheck_condition_value(unknown, Some("native")), Some(false))
  assert_eq(quickcheck_condition_value(Not(Bool(false)), None), Some(true))
  assert_eq(
    quickcheck_condition_value(All([Bool(false), unknown]), None),
    Some(false),
  )
  assert_eq(quickcheck_condition_value(All([Bool(true), unknown]), None), None)
  assert_eq(
    quickcheck_condition_value(Any([Bool(true), unknown]), None),
    Some(true),
  )
  assert_eq(quickcheck_condition_value(Any([Bool(false), unknown]), None), None)
  for
    cfg in [
      "false", "not(true)", "all(false, target = \"js\")", "any(false, false)",
    ] {
    let text = "import { \"moonbitlang/core/quickcheck\" @qc }\n#cfg(\{cfg})\nimport { \"moonbitlang/core/math\" @qc }"
    assert_eq(pkg_text_quickcheck_alias(text, "source"), Some("qc"))
    assert_true(pkg_text_import_entries(text, "source").is_empty())
  }
  let shadow = "import { \"moonbitlang/core/quickcheck\" @qc }\n#cfg(target = \"js\")\nimport { \"moonbitlang/core/quickcheck\" @other }"
  assert_eq(pkg_text_quickcheck_alias(shadow, "source"), None)
  assert_eq(
    pkg_text_quickcheck_alias(shadow, "source", target=Some("js")),
    Some("other"),
  )
  assert_eq(
    pkg_text_quickcheck_alias(shadow, "source", target=Some("native")),
    Some("qc"),
  )
}

///|
async test "first conditional block never captures inserted QuickCheck" {
  let dir = @fs.tmpdir(prefix="turtles-first-condition")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    for cfg in ["false", "target = \"js\"", "target = \"native\""] {
      let manifest = "#cfg(\{cfg})\nimport { \"moonbitlang/core/math\" }"
      @fs.write_file(path_join(dir, "moon.pkg"), manifest)
      let source = "pub fn changed(x : Int) -> Int { x + 1 }\n"
      @fs.write_file(path_join(dir, "lib.mbt"), source)
      let index = build_module_index(dir)
      let offset = byte_offset_of(source, "+")
      let result = {
        ..survived_result(span_mutation("lib.mbt", offset, offset + 1, "+")),
        packages: None,
      }
      let witnessed = witness_one(
        dir,
        index.pkgs["."].fns["changed"],
        result,
        "changed_original",
        "cfg guard",
        "cfg witness",
        60000,
        None,
        Some("native"),
      )
      assert_eq(witnessed.witness_skipped, None)
      assert_true(witnessed.witness is Some(value) && value != "none")
      let updated = @fs.read_file(path_join(dir, "moon.pkg")).text()
      assert_true(updated.has_prefix(manifest + "\nimport {"))
    }
  })
}

///|
test "import resolution distinguishes unknown from an empty scope" {
  assert_eq(pkg_text_import_resolution("", "source"), Some([]))
  assert_eq(
    pkg_text_import_resolution(
      "#cfg(false)\nimport { \"moonbitlang/core/math\" }", "source",
    ),
    None,
  )
  assert_eq(pkg_text_import_resolution("import {", "source"), None)
  assert_eq(pkg_json_import_resolution("{}", "import"), Some([]))
  assert_eq(pkg_json_import_resolution("{\"import\": [42]}", "import"), None)
}

///|
async test "unknown imports never acquire an implicit self alias" {
  let dir = @fs.tmpdir(prefix="turtles-unknown-self")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    @fs.write_file(path_join(dir, "moon.mod"), "name = \"x/demo\"\n")
    @fs.mkdir(path_join(dir, "impure"))
    @fs.write_file(path_join(dir, "impure/moon.pkg"), "")
    @fs.write_file(
      path_join(dir, "impure/lib.mbt"),
      "pub fn foo(x : Int) -> Int { println(\"effect\"); x }\n",
    )
    @fs.write_file(
      path_join(dir, "lib.mbt"),
      "pub fn foo(x : Int) -> Int { x }\npub fn changed(x : Int) -> Int { @demo.foo(x) + 1 }\n",
    )
    for extra in ["", "\n#cfg(false)\nimport { \"moonbitlang/core/math\" }"] {
      @fs.write_file(
        path_join(dir, "moon.pkg"),
        "import { \"x/demo/impure\" @demo }" + extra,
      )
      let index = build_module_index(dir)
      assert_true(
        witness_eligible(index, index.pkgs["."].fns["changed"])
        is Some(EffectsUnknown),
      )
      let imports = pkg_import_map(
        dir,
        ".",
        Some("x/demo"),
        { "impure": true },
        "source",
      )
      if extra != "" {
        assert_eq(imports.get("demo"), None)
      }
      assert_true(
        run_moon_command(dir, ["check"], 60000, None, target=Some("native"))
        is CommandSuccess,
      )
    }
    // A genuinely empty valid scope may still provide the implicit self alias.
    @fs.write_file(path_join(dir, "moon.pkg"), "")
    assert_eq(
      pkg_import_map(dir, ".", Some("x/demo"), Map([]), "source").get("demo"),
      Some("."),
    )
    @fs.write_file(
      path_join(dir, "moon.pkg"),
      "#cfg(false)\nimport { \"moonbitlang/core/math\" }",
    )
    let index = build_module_index(dir)
    assert_true(
      witness_eligible(index, index.pkgs["."].fns["changed"])
      is Some(EffectsUnknown),
    )
  })
}

///|
async test "definitely active conditional QuickCheck imports generate witnesses" {
  let dir = @fs.tmpdir(prefix="turtles-active-qc")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    for cfg in ["true", "target = \"native\"", "all(true, target = \"native\")"] {
      let manifest = "#cfg(\{cfg})\nimport { \"moonbitlang/core/quickcheck\" @qc }"
      @fs.write_file(path_join(dir, "moon.pkg"), manifest)
      let source = "pub fn changed(x : Int) -> Int { x + 1 }\n"
      @fs.write_file(path_join(dir, "lib.mbt"), source)
      let index = build_module_index(dir)
      let offset = byte_offset_of(source, "+")
      let result = {
        ..survived_result(span_mutation("lib.mbt", offset, offset + 1, "+")),
        packages: None,
      }
      let witnessed = witness_one(
        dir,
        index.pkgs["."].fns["changed"],
        result,
        "changed_original",
        "active guard",
        "active witness",
        60000,
        None,
        Some("native"),
      )
      assert_eq(witnessed.witness_skipped, None)
      assert_true(witnessed.witness is Some(value) && value != "none")
      assert_eq(@fs.read_file(path_join(dir, "moon.pkg")).text(), manifest)
      assert_eq(pkg_text_import_resolution(manifest, "source"), None)
    }
  })
}

///|
async test "black-box implicit self alias cannot masquerade as core QuickCheck" {
  let dir = @fs.tmpdir(prefix="turtles-blackbox-self")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    @fs.write_file(path_join(dir, "moon.mod"), "name = \"u/qc\"\n")
    for scope in ["source", "test", "wbtest"] {
      let suffix = if scope == "source" { "" } else { " for \"\{scope}\"" }
      @fs.write_file(
        path_join(dir, "moon.pkg"),
        "import { \"moonbitlang/core/quickcheck\" @qc }" + suffix,
      )
      let imports = pkg_import_map(dir, ".", Some("u/qc"), Map([]), scope)
      let alias_ = ensure_quickcheck_import(dir, ".", scope~)
      if scope == "test" {
        assert_eq(imports.get("qc"), None)
        assert_eq(alias_, None)
      } else {
        assert_eq(imports.get("qc"), Some("moonbitlang/core/quickcheck"))
        assert_eq(alias_, Some("qc"))
      }
    }
    @fs.write_file(
      path_join(dir, "moon.pkg"),
      "import {} for \"test\"\noptions(\"test-import\": [{\"path\": \"moonbitlang/core/quickcheck\", \"alias\": \"qc\"}])",
    )
    assert_eq(
      pkg_import_map(dir, ".", Some("u/qc"), Map([]), "test").get("qc"),
      None,
    )
    assert_eq(ensure_quickcheck_import(dir, ".", scope="test"), None)
    @fs.mkdir(path_join(dir, "qc"))
    @fs.write_file(
      path_join(dir, "qc/moon.pkg"),
      "import { \"moonbitlang/core/quickcheck\" @qc } for \"test\"",
    )
    assert_eq(
      pkg_import_map(dir, "qc", Some("u/root"), Map([]), "test").get("qc"),
      None,
    )
    assert_eq(ensure_quickcheck_import(dir, "qc", scope="test"), None)
  })
}

///|
async test "text manifest takes precedence over ignored JSON without invalid-text fallback" {
  let dir = @fs.tmpdir(prefix="turtles-text-precedence")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(dir, recursive=true))
    write_index_module(dir)
    @fs.write_file(
      path_join(dir, "moon.pkg"),
      "import { \"moonbitlang/core/math\" @m }",
    )
    @fs.write_file(path_join(dir, "moon.pkg.json"), "{")
    @fs.write_file(
      path_join(dir, "lib.mbt"),
      "pub fn changed(x : Double) -> Double { @m.sin(x) + 1.0 }\n",
    )
    let imports = pkg_import_map(
      dir,
      ".",
      Some("turtles/index_wbtest"),
      Map([]),
      "source",
    )
    assert_eq(imports.get("m"), Some("moonbitlang/core/math"))
    let index = build_module_index(dir)
    assert_true(witness_eligible(index, index.pkgs["."].fns["changed"]) is None)
    assert_true(
      run_moon_command(dir, ["check"], 60000, None, target=Some("native"))
      is CommandSuccess,
    )
    @fs.write_file(path_join(dir, "moon.pkg"), "import {")
    @fs.write_file(
      path_join(dir, "moon.pkg.json"),
      "{\"import\": [{\"path\": \"moonbitlang/core/math\", \"alias\": \"m\"}]}",
    )
    let unknown = pkg_import_map(
      dir,
      ".",
      Some("turtles/index_wbtest"),
      Map([]),
      "source",
    )
    assert_eq(unknown.get("m"), None)
    assert_eq(unknown.get("index_wbtest"), None)
  })
}

///|
async test "black-box self collision withholds only that alias" {
  let root = @fs.tmpdir(prefix="turtles-partial-self")
  @async.with_task_group(group => {
    group.add_defer(() => @fs.rmdir(root, recursive=true))
    @fs.write_file(path_join(root, "moon.mod"), "name = \"review/math\"\n")
    @fs.write_file(
      path_join(root, "moon.pkg"),
      "import { \"moonbitlang/core/math\", \"moonbitlang/core/quickcheck\" @active }\n",
    )
    for scope in ["source", "wbtest", "test"] {
      let imports = pkg_import_map(
        root,
        ".",
        Some("review/math"),
        Map([]),
        scope,
      )
      assert_eq(imports.get("active"), Some("moonbitlang/core/quickcheck"))
      if scope == "test" {
        assert_eq(imports.get("math"), None)
      } else {
        assert_eq(imports.get("math"), Some("moonbitlang/core/math"))
      }
    }
    assert_eq(ensure_quickcheck_import(root, ".", scope="test"), Some("active"))
  })
}
