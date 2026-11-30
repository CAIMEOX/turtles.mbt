///|
/// Mutant Schemata engine: packs eligible mutants per package into a single
/// source tree controlled by `TURTLES_MUTANT_ID`, filters out UNVIABLE or
/// schemata-incompatible mutants with fast `moon check` diagnostics/bisection,
/// then compiles once per worker and classifies each mutant by switching the
/// environment variable. Any excluded or incompatible mutant falls back to the
/// single-mutant pool so verdicts remain identical to `--no-schemata`.

///|
let schemata_env_var : String = "TURTLES_MUTANT_ID"

///|
let schemata_tag_prefix : String = "// turtles-mutant:"

///|
/// Extract the first ```moonbit ... ``` code signature line from a hover
/// `contents` array returned by `moon ide hover --json`.
fn hover_code_signature(contents : Array[Json]) -> String? {
  for item in contents {
    guard item is String(text) else { continue }
    match text.find("```moonbit\n") {
      Some(start) => {
        let rest = text[start + 11:].to_owned()
        match rest.find("\n```") {
          Some(end) => {
            let sig = rest[:end].to_owned().trim().to_owned()
            if sig != "" {
              return Some(sig)
            }
          }
          None => ()
        }
      }
      None => ()
    }
  }
  None
}

///|
/// Return true only for core/builtin types that implement `Add` (`+`) without
/// `Sub` (`-`) and are protected by MoonBit's orphan rule, so `+ -> -` is
/// guaranteed to fail `moon check` as UNVIABLE in any external module.
fn hover_add_without_sub(signature : String) -> Bool {
  if !signature.contains("(") {
    return false
  }
  let ret = match signature.rev_find(" -> ") {
    Some(pos) => signature[pos + 4:].to_owned().trim().to_owned()
    None => return false
  }
  ret == "String" ||
  ret == "Bytes" ||
  (ret.has_prefix("Array[") && ret.has_suffix("]"))
}

///|
/// Parse JSON output from `moon ide hover --no-check --json`. Single-`--loc`
/// queries emit a JSON object `{range, contents}`; multi-`--loc` batch queries
/// emit a JSON array `[{loc, result: {range, contents}} | {loc, error}]`.
fn parse_hover_signatures(
  json_text : String,
  locs : Array[String],
) -> Map[String, String] {
  let out : Map[String, String] = Map([])
  let trimmed = json_text.trim().to_owned()
  if trimmed == "" {
    return out
  }
  let parsed = @json.parse(trimmed) catch { _ => return out }
  match parsed {
    Object(fields) =>
      if locs.length() == 1 {
        match fields.get("contents") {
          Some(Array(contents)) =>
            match hover_code_signature(contents) {
              Some(sig) => out[locs[0]] = sig
              None => ()
            }
          _ => ()
        }
      }
    Array(items) =>
      for item in items {
        guard item is Object(entry) else { continue }
        guard entry.get("loc") is Some(String(loc)) else { continue }
        guard entry.get("result") is Some(Object(result)) else { continue }
        guard result.get("contents") is Some(Array(contents)) else { continue }
        match hover_code_signature(contents) {
          Some(sig) => out[loc] = sig
          None => ()
        }
      }
    _ => ()
  }
  out
}

///|
/// Query `moon ide hover --no-check --json` on the already-checked `baseline`
/// workspace to statically classify `+ -> -` mutations on String/Bytes/Array as
/// UNVIABLE before schemata packing. Best-effort: any unsupported target, old
/// toolchain, timeout, or parse failure silently yields an empty map.
async fn hover_prune_unviable(
  baseline : String,
  mutations : Array[Mutation],
  reuse : Array[MutationResult?],
  timeout_ms : Int32,
  timeout_command : String?,
  target~ : String? = None,
) -> Map[Int32, Bool] {
  let pruned : Map[Int32, Bool] = Map([])
  if @env.get_env_var("TURTLES_NO_HOVER_PRUNE") == Some("1") {
    return pruned
  }
  // `moon ide hover` rejects `--target all`; skip conservatively.
  if target == Some("all") {
    return pruned
  }
  // Orphan-rule guarantee applies to external modules, not moonbitlang/core itself.
  if module_name_of(baseline) == Some("moonbitlang/core") {
    return pruned
  }
  let candidates : Array[(Int32, String)] = []
  let unique_locs : Array[String] = []
  let seen_locs : Map[String, Bool] = Map([])
  for i in 0..<mutations.length() {
    if reuse[i] is Some(_) {
      continue
    }
    let m = mutations[i]
    if m.group == Arithmetic && m.original == "+" && m.replacement == "-" {
      let loc = "\{m.path}:\{m.line}:\{m.column}"
      candidates.push((i, loc))
      if !seen_locs.contains(loc) {
        seen_locs[loc] = true
        unique_locs.push(loc)
      }
    }
  }
  if unique_locs.is_empty() {
    return pruned
  }
  let sigs : Map[String, String] = Map([])
  let batch_size = 200
  let mut offset = 0
  while offset < unique_locs.length() {
    let end = if offset + batch_size < unique_locs.length() {
      offset + batch_size
    } else {
      unique_locs.length()
    }
    let batch : Array[String] = []
    let args : Array[String] = ["ide", "hover", "--no-check", "--json"]
    match target {
      Some(selected) => {
        args.push("--target")
        args.push(selected)
      }
      None => ()
    }
    for j in offset..<end {
      let loc = unique_locs[j]
      batch.push(loc)
      args.push("--loc")
      args.push(loc)
    }
    // `moon ide hover` returns exit code 1 when any single loc fails lookup,
    // while still emitting valid JSON for all other locs in the batch.
    let status = run_moon_command(
      baseline,
      args,
      timeout_ms,
      timeout_command,
      target=None,
    )
    if status != CommandTimeout {
      let raw = read_moon_output(baseline).unwrap_or("")
      for pair in parse_hover_signatures(raw, batch) {
        sigs[pair.0] = pair.1
      }
    }
    offset = end
  }
  for item in candidates {
    match sigs.get(item.1) {
      Some(sig) if hover_add_without_sub(sig) => pruned[item.0] = true
      _ => ()
    }
  }
  pruned
}

///|
struct SchemataEntry {
  original_index : Int32
  mutant_id : Int32
  mutation : Mutation
}

///|
enum RewriteNodeKind {
  BodyNode
  IfCondNode
  InfixNode(String, Int32, Int32, Int32, Int32, Bool)
  UnaryNode(String, Int32, Int32)
  BoolConstNode(String)
}

///|
fn RewriteNodeKind::priority(self : RewriteNodeKind) -> Int32 {
  match self {
    BodyNode => 0
    IfCondNode => 1
    _ => 2
  }
}

///|
struct RewriteNode {
  kind : RewriteNodeKind
  start : Int32
  end : Int32
  muts : Array[SchemataEntry]
}

///|
struct SchemataRewriteResult {
  rewritten : String
  included_ids : Map[Int32, Bool]
  fallback_ids : Map[Int32, Bool]
  line_to_id : Map[Int32, Int32]
}

///|
struct IsExprDetector {
  mut found : Bool
}

///|
impl @syntax.IterVisitor for IsExprDetector with fn visit_Expr_Is(
  self,
  expr~,
  pat~,
  loc~,
) {
  ignore((expr, pat, loc))
  self.found = true
}

///|
fn expr_contains_is(expr : @syntax.Expr) -> Bool {
  let detector = IsExprDetector::{ found: false, }
  @syntax.IterVisitor::visit_Expr(detector, expr)
  detector.found
}

///|
struct ControlFlowDetector {
  mut found : Bool
}

///|
impl @syntax.IterVisitor for ControlFlowDetector with fn visit_Expr_Return(
  self,
  return_value~,
  loc~,
) {
  ignore((return_value, loc))
  self.found = true
}

///|
impl @syntax.IterVisitor for ControlFlowDetector with fn visit_Expr_Break(
  self,
  arg~,
  label~,
  loc~,
) {
  ignore((arg, label, loc))
  self.found = true
}

///|
impl @syntax.IterVisitor for ControlFlowDetector with fn visit_Expr_Continue(
  self,
  args~,
  label~,
  loc~,
) {
  ignore((args, label, loc))
  self.found = true
}

///|
impl @syntax.IterVisitor for ControlFlowDetector with fn visit_Expr_Raise(
  self,
  err_value~,
  loc~,
) {
  ignore((err_value, loc))
  self.found = true
}

///|
impl @syntax.IterVisitor for ControlFlowDetector with fn visit_Expr_Function(
  _self,
  func~,
  loc~,
) {
  // Control flow inside a nested closure belongs to that closure, not the
  // enclosing short-circuit RHS.
  ignore((func, loc))
}

///|
fn expr_has_control_flow(expr : @syntax.Expr) -> Bool {
  let detector = ControlFlowDetector::{ found: false, }
  @syntax.IterVisitor::visit_Expr(detector, expr)
  detector.found
}

///|
fn span_key(start : Int32, end : Int32) -> String {
  "\{start}:\{end}"
}

///|
struct SchemataCollectVisitor {
  boundaries : Array[Int32]
  by_span : Map[String, Array[SchemataEntry]]
  claimed : Map[Int32, Bool]
  nodes : Array[RewriteNode]
  fallback_ids : Map[Int32, Bool]
  mut inside_const : Bool
}

///|
fn SchemataCollectVisitor::take_matching(
  self : SchemataCollectVisitor,
  start : Int32,
  end : Int32,
  pred : (Mutation) -> Bool,
) -> Array[SchemataEntry] {
  let found : Array[SchemataEntry] = []
  match self.by_span.get(span_key(start, end)) {
    Some(entries) =>
      for entry in entries {
        if !self.claimed.contains(entry.mutant_id) && pred(entry.mutation) {
          self.claimed[entry.mutant_id] = true
          found.push(entry)
        }
      }
    None => ()
  }
  found
}

///|
fn SchemataCollectVisitor::loc_byte_span(
  self : SchemataCollectVisitor,
  loc : @basic.Location,
) -> (Int32, Int32) {
  (
    source_byte_offset(self.boundaries, loc.start.cnum),
    source_byte_offset(self.boundaries, loc.end.cnum),
  )
}

///|
impl @syntax.IterVisitor for SchemataCollectVisitor with fn visit_Impl_TopLetDef(
  self,
  binder~,
  ty~,
  expr~,
  vis~,
  is_constant~,
  loc~,
  attrs~,
  doc~,
  is_declare~,
) {
  let prev = self.inside_const
  if is_constant {
    self.inside_const = true
  }
  @syntax.IterVisitor::visit_Impl_TopLetDef(
    @syntax.IterVisitor::base(self),
    binder~,
    ty~,
    expr~,
    vis~,
    is_constant~,
    loc~,
    attrs~,
    doc~,
    is_declare~,
  )
  self.inside_const = prev
}

///|
fn SchemataCollectVisitor::collect_body(
  self : SchemataCollectVisitor,
  decl_body : @syntax.DeclBody,
) -> Unit {
  guard decl_body is @syntax.DeclBody::DeclBody(expr~) else { return }
  let (start, end) = self.loc_byte_span(expr.loc())
  let muts = self.take_matching(start, end, m => m.group == Body)
  if muts.is_empty() {
    return
  }
  if self.inside_const {
    for entry in muts {
      self.fallback_ids[entry.mutant_id] = true
    }
    return
  }
  self.nodes.push({ kind: BodyNode, start, end, muts, })
}

///|
impl @syntax.IterVisitor for SchemataCollectVisitor with fn visit_Impl_TopFuncDef(
  self,
  fun_decl~,
  decl_body~,
  where_clause~,
  loc~,
) {
  self.collect_body(decl_body)
  @syntax.IterVisitor::visit_Impl_TopFuncDef(
    @syntax.IterVisitor::base(self),
    fun_decl~,
    decl_body~,
    where_clause~,
    loc~,
  )
}

///|
impl @syntax.IterVisitor for SchemataCollectVisitor with fn visit_Impl_TopImpl(
  self,
  self_ty~,
  trait_~,
  method_name~,
  quantifiers~,
  method_quantifiers~,
  params~,
  ret_ty~,
  err_ty~,
  nocancel_~,
  body~,
  vis~,
  loc~,
  attrs~,
  doc~,
) {
  self.collect_body(body)
  @syntax.IterVisitor::visit_Impl_TopImpl(
    @syntax.IterVisitor::base(self),
    self_ty~,
    trait_~,
    method_name~,
    quantifiers~,
    method_quantifiers~,
    params~,
    ret_ty~,
    err_ty~,
    nocancel_~,
    body~,
    vis~,
    loc~,
    attrs~,
    doc~,
  )
}

///|
impl @syntax.IterVisitor for SchemataCollectVisitor with fn visit_Expr_If(
  self,
  cond~,
  ifso~,
  ifnot~,
  loc~,
) {
  let (cond_start, cond_end) = self.loc_byte_span(cond.loc())
  let muts = self.take_matching(cond_start, cond_end, m => m.group == Condition)
  if !muts.is_empty() {
    if self.inside_const || expr_contains_is(cond) {
      for entry in muts {
        self.fallback_ids[entry.mutant_id] = true
      }
    } else {
      self.nodes.push({
        kind: IfCondNode,
        start: cond_start,
        end: cond_end,
        muts,
      })
    }
  }
  @syntax.IterVisitor::visit_Expr_If(
    @syntax.IterVisitor::base(self),
    cond~,
    ifso~,
    ifnot~,
    loc~,
  )
}

///|
impl @syntax.IterVisitor for SchemataCollectVisitor with fn visit_Expr_Infix(
  self,
  op~,
  lhs~,
  rhs~,
  loc~,
) {
  match op.name {
    @syntax.LongIdent::Ident(name~) => {
      let (op_start, op_end) = self.loc_byte_span(op.loc)
      let muts = self.take_matching(op_start, op_end, m => {
        m.group != Body && m.group != Condition
      })
      if !muts.is_empty() {
        if self.inside_const {
          for entry in muts {
            self.fallback_ids[entry.mutant_id] = true
          }
        } else {
          let (node_start, node_end) = self.loc_byte_span(loc)
          let (lhs_start, lhs_end) = self.loc_byte_span(lhs.loc())
          let (rhs_start, rhs_end) = self.loc_byte_span(rhs.loc())
          let rhs_cf = if name == "&&" || name == "||" {
            expr_has_control_flow(rhs)
          } else {
            false
          }
          self.nodes.push({
            kind: InfixNode(
              name, lhs_start, lhs_end, rhs_start, rhs_end, rhs_cf,
            ),
            start: node_start,
            end: node_end,
            muts,
          })
        }
      }
    }
    _ => ()
  }
  @syntax.IterVisitor::visit_Expr_Infix(
    @syntax.IterVisitor::base(self),
    op~,
    lhs~,
    rhs~,
    loc~,
  )
}

///|
impl @syntax.IterVisitor for SchemataCollectVisitor with fn visit_Expr_Unary(
  self,
  op~,
  expr~,
  loc~,
) {
  match op.name {
    @syntax.LongIdent::Ident(name~) => {
      let op_start = source_byte_offset(self.boundaries, op.loc.start.cnum)
      let op_end = source_byte_offset(
        self.boundaries,
        op.loc.start.cnum + name.char_length(),
      )
      let muts = self.take_matching(op_start, op_end, m => m.group == Arithmetic)
      if !muts.is_empty() {
        if self.inside_const {
          for entry in muts {
            self.fallback_ids[entry.mutant_id] = true
          }
        } else {
          let (node_start, node_end) = self.loc_byte_span(loc)
          let (arg_start, arg_end) = self.loc_byte_span(expr.loc())
          self.nodes.push({
            kind: UnaryNode(name, arg_start, arg_end),
            start: node_start,
            end: node_end,
            muts,
          })
        }
      }
    }
    _ => ()
  }
  @syntax.IterVisitor::visit_Expr_Unary(
    @syntax.IterVisitor::base(self),
    op~,
    expr~,
    loc~,
  )
}

///|
impl @syntax.IterVisitor for SchemataCollectVisitor with fn visit_Expr_Constant(
  self,
  c~,
  loc~,
) {
  match c {
    @syntax.Constant::Bool(value) => {
      let (start, end) = self.loc_byte_span(loc)
      let muts = self.take_matching(start, end, m => m.group == Literal)
      if !muts.is_empty() {
        if self.inside_const {
          for entry in muts {
            self.fallback_ids[entry.mutant_id] = true
          }
        } else {
          let original = if value { "true" } else { "false" }
          self.nodes.push({ kind: BoolConstNode(original), start, end, muts, })
        }
      }
    }
    _ => ()
  }
  @syntax.IterVisitor::visit_Expr_Constant(
    @syntax.IterVisitor::base(self),
    c~,
    loc~,
  )
}

///|
fn compare_rewrite_nodes(a : RewriteNode, b : RewriteNode) -> Int32 {
  if a.start != b.start {
    return a.start - b.start
  }
  if a.end != b.end {
    return b.end - a.end
  }
  a.kind.priority() - b.kind.priority()
}

///|
fn node_contains(outer : RewriteNode, inner : RewriteNode) -> Bool {
  outer.start <= inner.start && inner.end <= outer.end
}

///|
struct SchemataEmitter {
  bytes : Bytes
  active_fn : String
  nodes : Array[RewriteNode]
  children : Array[Array[Int32]]
  out : StringBuilder
  mut line : Int32
  mut temp_counter : Int32
  included_ids : Map[Int32, Bool]
  fallback_ids : Map[Int32, Bool]
  line_to_id : Map[Int32, Int32]
}

///|
fn SchemataEmitter::write(self : SchemataEmitter, text : String) -> Unit {
  self.out.write_string(text)
  let mut i = 0
  while i < text.length() {
    if text.code_unit_at(i) == '\n' {
      self.line = self.line + 1
    }
    i = i + 1
  }
}

///|
fn SchemataEmitter::write_slice(
  self : SchemataEmitter,
  start : Int32,
  end : Int32,
) -> Unit {
  if end <= start {
    return
  }
  self.write(@utf8.decode_lossy(self.bytes[start:end]))
}

///|
fn SchemataEmitter::next_temp(
  self : SchemataEmitter,
  prefix : String,
) -> String {
  let id = self.temp_counter
  self.temp_counter = id + 1
  "\{prefix}\{id}"
}

///|
fn SchemataEmitter::emit_span(
  self : SchemataEmitter,
  start : Int32,
  end : Int32,
  child_indices : Array[Int32],
) -> Unit {
  let mut cursor = start
  for idx in child_indices {
    let child = self.nodes[idx]
    if child.start < cursor || child.end > end {
      // Defensive: skip overlapping malformed spans and push to fallback.
      for entry in child.muts {
        self.fallback_ids[entry.mutant_id] = true
      }
      continue
    }
    self.write_slice(cursor, child.start)
    self.emit_node(idx)
    cursor = child.end
  }
  self.write_slice(cursor, end)
}

///|
fn SchemataEmitter::render_subspan(
  self : SchemataEmitter,
  start : Int32,
  end : Int32,
  child_indices : Array[Int32],
) -> (String, Map[Int32, Int32]) {
  // Render a sub-expression into a temporary buffer, tracking relative line
  // numbers so callers can shift them onto the exact output line when written.
  let sub = SchemataEmitter::{
    bytes: self.bytes,
    active_fn: self.active_fn,
    nodes: self.nodes,
    children: self.children,
    out: StringBuilder(),
    line: 0,
    temp_counter: self.temp_counter,
    included_ids: self.included_ids,
    fallback_ids: self.fallback_ids,
    line_to_id: Map([]),
  }
  sub.emit_span(start, end, child_indices)
  self.temp_counter = sub.temp_counter
  (sub.out.to_string(), sub.line_to_id)
}

///|
fn SchemataEmitter::write_rendered(
  self : SchemataEmitter,
  rendered : (String, Map[Int32, Int32]),
) -> Unit {
  let base_line = self.line
  for entry in rendered.1 {
    self.line_to_id[base_line + entry.0] = entry.1
  }
  self.write(rendered.0)
}

///|
fn SchemataEmitter::emit_arm_prefix(
  self : SchemataEmitter,
  mutant_id : Int32,
) -> Unit {
  self.included_ids[mutant_id] = true
  self.line_to_id[self.line] = mutant_id
  self.write("  \{mutant_id} => ")
}

///|
fn SchemataEmitter::emit_arm_suffix(
  self : SchemataEmitter,
  mutant_id : Int32,
) -> Unit {
  self.write(" \{schemata_tag_prefix}\{mutant_id}\n")
}

///|
fn SchemataEmitter::emit_node(self : SchemataEmitter, idx : Int32) -> Unit {
  let node = self.nodes[idx]
  let kids = self.children[idx]
  match node.kind {
    BodyNode => {
      self.write("match \{self.active_fn}() {\n")
      for entry in node.muts {
        self.emit_arm_prefix(entry.mutant_id)
        self.write(entry.mutation.replacement)
        self.emit_arm_suffix(entry.mutant_id)
      }
      self.write("  _ => {\n")
      self.emit_span(node.start, node.end, kids)
      self.write("\n  }\n}")
    }
    IfCondNode => {
      self.write("(match \{self.active_fn}() {\n")
      for entry in node.muts {
        self.emit_arm_prefix(entry.mutant_id)
        self.write(entry.mutation.replacement)
        self.emit_arm_suffix(entry.mutant_id)
      }
      self.write("  _ => (")
      self.emit_span(node.start, node.end, kids)
      self.write(")\n})")
    }
    BoolConstNode(original) => {
      self.write("(match \{self.active_fn}() {\n")
      for entry in node.muts {
        self.emit_arm_prefix(entry.mutant_id)
        self.write(entry.mutation.replacement)
        self.emit_arm_suffix(entry.mutant_id)
      }
      self.write("  _ => \{original}\n})")
    }
    UnaryNode(op, arg_start, arg_end) => {
      let arg_kids = kids.filter(k => {
        let c = self.nodes[k]
        c.start >= arg_start && c.end <= arg_end
      })
      let rendered_arg = self.render_subspan(arg_start, arg_end, arg_kids)
      if arg_kids.is_empty() {
        self.write("(match \{self.active_fn}() {\n")
        for entry in node.muts {
          self.emit_arm_prefix(entry.mutant_id)
          self.write("\{entry.mutation.replacement}(")
          self.write(rendered_arg.0)
          self.write(")")
          self.emit_arm_suffix(entry.mutant_id)
        }
        self.write("  _ => \{op}(")
        self.write_rendered(rendered_arg)
        self.write(")\n})")
      } else {
        let tmp = self.next_temp("__turtles_u_")
        self.write("({\n  let \{tmp} = (")
        self.write_rendered(rendered_arg)
        self.write(")\n  match \{self.active_fn}() {\n")
        for entry in node.muts {
          self.emit_arm_prefix(entry.mutant_id)
          self.write("\{entry.mutation.replacement}(\{tmp})")
          self.emit_arm_suffix(entry.mutant_id)
        }
        self.write("  _ => \{op}(\{tmp})\n  }\n})")
      }
    }
    InfixNode(op, lhs_start, lhs_end, rhs_start, rhs_end, rhs_has_cf) => {
      let lhs_kids = kids.filter(k => {
        let c = self.nodes[k]
        c.start >= lhs_start && c.end <= lhs_end
      })
      let rhs_kids = kids.filter(k => {
        let c = self.nodes[k]
        c.start >= rhs_start && c.end <= rhs_end
      })
      let short_circuit = op == "&&" || op == "||"
      if short_circuit && !rhs_kids.is_empty() && rhs_has_cf {
        // Cannot wrap a control-flow RHS in a closure without altering return/break;
        // defer this operator mutation to the single-mutant fallback while keeping
        // any nested child mutations in schemata.
        for entry in node.muts {
          self.fallback_ids[entry.mutant_id] = true
        }
        self.write("(")
        self.emit_span(lhs_start, lhs_end, lhs_kids)
        self.write(") \{op} (")
        self.emit_span(rhs_start, rhs_end, rhs_kids)
        self.write(")")
        return
      }
      let rendered_lhs = self.render_subspan(lhs_start, lhs_end, lhs_kids)
      let rendered_rhs = self.render_subspan(rhs_start, rhs_end, rhs_kids)
      let bind_lhs = !lhs_kids.is_empty()
      let bind_rhs = !rhs_kids.is_empty()
      if !bind_lhs && !bind_rhs {
        self.write("(match \{self.active_fn}() {\n")
        for entry in node.muts {
          self.emit_arm_prefix(entry.mutant_id)
          self.write("(")
          self.write(rendered_lhs.0)
          self.write(") \{entry.mutation.replacement} (")
          self.write(rendered_rhs.0)
          self.write(")")
          self.emit_arm_suffix(entry.mutant_id)
        }
        self.write("  _ => (")
        self.write_rendered(rendered_lhs)
        self.write(") \{op} (")
        self.write_rendered(rendered_rhs)
        self.write(")\n})")
      } else {
        self.write("({\n")
        let lhs_ref = if bind_lhs {
          let tmp = self.next_temp("__turtles_l_")
          self.write("  let \{tmp} = (")
          self.write_rendered(rendered_lhs)
          self.write(")\n")
          tmp
        } else {
          "(\{rendered_lhs.0})"
        }
        let rhs_ref = if bind_rhs {
          let tmp = self.next_temp("__turtles_r_")
          if short_circuit {
            self.write("  let \{tmp} = () => (")
            self.write_rendered(rendered_rhs)
            self.write(")\n")
            "\{tmp}()"
          } else {
            self.write("  let \{tmp} = (")
            self.write_rendered(rendered_rhs)
            self.write(")\n")
            tmp
          }
        } else {
          "(\{rendered_rhs.0})"
        }
        self.write("  match \{self.active_fn}() {\n")
        for entry in node.muts {
          self.emit_arm_prefix(entry.mutant_id)
          self.write("\{lhs_ref} \{entry.mutation.replacement} \{rhs_ref}")
          self.emit_arm_suffix(entry.mutant_id)
        }
        self.write("  _ => \{lhs_ref} \{op} \{rhs_ref}\n  }\n})")
      }
    }
  }
}

///|
/// Rewrite one source file with mutant schemata for the active entries in
/// `entries`. Entries that cannot be safely represented in schemata are
/// returned in `fallback_ids` rather than dropped.
fn rewrite_file_schemata(
  path : String,
  source : String,
  entries : Array[SchemataEntry],
  active_fn : String,
) -> SchemataRewriteResult {
  let fallback_ids : Map[Int32, Bool] = Map([])
  if entries.is_empty() {
    return {
      rewritten: source,
      included_ids: Map([]),
      fallback_ids,
      line_to_id: Map([]),
    }
  }
  let (impls, reports) = @parser.parse_string(source, name=path)
  if !reports.is_empty() {
    for entry in entries {
      fallback_ids[entry.mutant_id] = true
    }
    return {
      rewritten: source,
      included_ids: Map([]),
      fallback_ids,
      line_to_id: Map([]),
    }
  }
  let bytes = @utf8.encode(source)
  let boundaries = source_byte_boundaries(bytes)
  let by_span : Map[String, Array[SchemataEntry]] = Map([])
  for entry in entries {
    let key = span_key(entry.mutation.start, entry.mutation.end)
    match by_span.get(key) {
      Some(list) => list.push(entry)
      None => by_span[key] = [entry]
    }
  }
  let collector = SchemataCollectVisitor::{
    boundaries,
    by_span,
    claimed: Map([]),
    nodes: [],
    fallback_ids,
    inside_const: false,
  }
  impls.each(impl_ => @syntax.IterVisitor::visit_Impl(collector, impl_))
  for entry in entries {
    if !collector.claimed.contains(entry.mutant_id) {
      collector.fallback_ids[entry.mutant_id] = true
    }
  }
  if collector.nodes.is_empty() {
    return {
      rewritten: source,
      included_ids: Map([]),
      fallback_ids: collector.fallback_ids,
      line_to_id: Map([]),
    }
  }
  collector.nodes.sort_by(compare_rewrite_nodes)
  let count = collector.nodes.length()
  let children : Array[Array[Int32]] = Array::makei(count, _ => [])
  let roots : Array[Int32] = []
  let stack : Array[Int32] = []
  for i in 0..<count {
    let node = collector.nodes[i]
    while !stack.is_empty() {
      let top = stack[stack.length() - 1]
      if node_contains(collector.nodes[top], node) {
        break
      }
      ignore(stack.pop())
    }
    if stack.is_empty() {
      roots.push(i)
    } else {
      let parent = stack[stack.length() - 1]
      children[parent].push(i)
    }
    stack.push(i)
  }
  let emitter = SchemataEmitter::{
    bytes,
    active_fn,
    nodes: collector.nodes,
    children,
    out: StringBuilder(),
    line: 1,
    temp_counter: 0,
    included_ids: Map([]),
    fallback_ids: collector.fallback_ids,
    line_to_id: Map([]),
  }
  emitter.emit_span(0, bytes.length(), roots)
  {
    rewritten: emitter.out.to_string(),
    included_ids: emitter.included_ids,
    fallback_ids: emitter.fallback_ids,
    line_to_id: emitter.line_to_id,
  }
}

///|
fn pick_unused_alias(used : Array[(String, String?)], base : String) -> String {
  let taken : Map[String, Bool] = Map([])
  for entry in used {
    taken[pkg_import_alias(entry.0, entry.1)] = true
  }
  if !taken.contains(base) {
    return base
  }
  for suffix in 1..<=64 {
    let candidate = "\{base}_\{suffix}"
    if !taken.contains(candidate) {
      return candidate
    }
  }
  "\{base}_fallback"
}

///|
fn pkg_env_alias(entries : Array[(String, String?)]) -> String? {
  for entry in entries {
    if entry.0 == "moonbitlang/core/env" {
      return Some(pkg_import_alias(entry.0, entry.1))
    }
  }
  None
}

///|
/// Resolve `moonbitlang/core/env` in source scope, mirroring the conditional
/// safety checks used for QuickCheck in `witness.mbt`.
fn pkg_text_env_resolution(
  text : String,
  target~ : String? = None,
) -> (Bool, String?) {
  let parsed = @moon_config.parse_moon_pkg(text)
  if !parsed.diagnostics.errors.is_empty() {
    return (true, None)
  }
  let unconditional : Array[@moon_config.Statement] = []
  let conditional : Array[@moon_config.ImportItem] = []
  for statement in parsed.ast.0 {
    if statement
      is @moon_config.Statement::Import(
        items~,
        kind~,
        conditions~,
        keyword_loc~,
        list_loc~,
        loc~,
      ) {
      if kind is Normal && !conditions.is_empty() {
        if conditions.any(condition => {
            condition.parsed is Some(parsed_cond) &&
            quickcheck_condition_value(parsed_cond, target) == Some(false)
          }) {
          continue
        }
        if conditions.all(condition => {
            condition.parsed is Some(parsed_cond) &&
            quickcheck_condition_value(parsed_cond, target) == Some(true)
          }) {
          unconditional.push(
            @moon_config.Statement::Import(
              items~,
              kind~,
              conditions=[],
              keyword_loc~,
              list_loc~,
              loc~,
            ),
          )
          continue
        }
        for item in items {
          conditional.push(item)
        }
        continue
      }
    }
    unconditional.push(statement)
  }
  guard pkg_env_alias(pkg_ast_import_entries(unconditional, "source"))
    is Some(alias_) else {
    for item in conditional {
      if item.path == "moonbitlang/core/env" {
        return (true, None)
      }
    }
    return (false, None)
  }
  for item in conditional {
    if item.path == "moonbitlang/core/env" ||
      pkg_import_alias(item.path, item.alias_.map(pair => pair.0)) == alias_ {
      return (true, None)
    }
  }
  (true, Some(alias_))
}

///|
/// Ensure `moonbitlang/core/env` is imported in `pkg_dir`'s source scope and
/// return the alias to qualify `get_env_var` with. Returns `None` when the
/// manifest cannot be patched safely.
async fn ensure_env_import(
  workspace : String,
  pkg_dir : String,
  target~ : String? = None,
) -> String? {
  let dir = if pkg_dir == "." {
    workspace
  } else {
    path_join(workspace, pkg_dir)
  }
  let text_pkg = path_join(dir, "moon.pkg")
  let json_pkg = path_join(dir, "moon.pkg.json")
  if @fs.exists(text_pkg) {
    let text = @fs.read_file(text_pkg).text() catch { _ => return None }
    let parsed = @moon_config.parse_moon_pkg(text)
    if !parsed.diagnostics.errors.is_empty() {
      return None
    }
    let (present_or_ambiguous, existing_alias) = pkg_text_env_resolution(
      text,
      target~,
    )
    if present_or_ambiguous {
      return existing_alias
    }
    let effective = pkg_text_import_entries(text, "source")
    let alias_ = pick_unused_alias(effective, "turtles_env")
    let mut legacy : @moon_config.Expr? = None
    for statement in parsed.ast.0 {
      let fields = match statement {
        @moon_config.Statement::Assign(field) => [field]
        @moon_config.Statement::Expr(
          @moon_config.Expr::Apply(name="options", args~, ..),
        ) => args
        _ => []
      }
      for field in fields {
        if field.key == "import" {
          if legacy is Some(_) {
            return None
          }
          legacy = Some(field.value)
        }
      }
    }
    if legacy is Some(value) {
      guard pkg_legacy_import_entries(value) is Some(_) else { return None }
      guard value is @moon_config.Expr::Array(loc~, ..) else { return None }
      let mut start = 0
      let mut scalars = 0
      for ch in text {
        if scalars == loc.start.cnum {
          break
        }
        start += ch.to_string().length()
        scalars += 1
      }
      guard start >= 0 && start < text.length() && text[start] == '[' else {
        return None
      }
      let updated = text[:start + 1].to_owned() +
        "\n  { \"path\": \"moonbitlang/core/env\", \"alias\": \"\{alias_}\" }," +
        text[start + 1:].to_owned()
      @fs.write_file(text_pkg, updated) catch {
        _ => return None
      }
      return pkg_text_env_resolution(updated, target~).1
    }
    let updated = "\{text}\nimport {\n  \"moonbitlang/core/env\" @\{alias_},\n}\n"
    @fs.write_file(text_pkg, updated) catch {
      _ => return None
    }
    return pkg_text_env_resolution(updated, target~).1
  }
  if @fs.exists(json_pkg) {
    let text = @fs.read_file(json_pkg).text() catch { _ => return None }
    let json = @json.parse(text) catch { _ => return None }
    guard json is Object(fields) else { return None }
    let entries = match fields.get("import") {
      Some(Array(entries)) => entries
      Some(_) => return None
      None => []
    }
    let effective = pkg_last_path_entries(
      pkg_json_import_entries(text, "import"),
    )
    if pkg_env_alias(effective) is Some(existing) {
      return Some(existing)
    }
    let alias_ = pick_unused_alias(effective, "turtles_env")
    let updated = entries.copy()
    let item : Map[String, Json] = Map([])
    item["path"] = Json::string("moonbitlang/core/env")
    item["alias"] = Json::string(alias_)
    updated.push(Json::object(item))
    fields["import"] = Json::array(updated)
    @fs.write_file(json_pkg, json.stringify(indent=2)) catch {
      _ => return None
    }
    return Some(alias_)
  }
  None
}

///|
fn schemata_runtime_source(
  env_alias : String,
  active_fn : String,
  cache_var : String,
  parse_fn : String,
) -> String {
  (
    $|///|
    $|let \{cache_var} : Ref[Int] = { val: -1 }
    $|
    $|///|
    $|fn \{parse_fn}(text : String) -> Int {
    $|  let mut acc = 0
    $|  if text.length() == 0 {
    $|    return 0
    $|  }
    $|  let mut i = 0
    $|  while i < text.length() {
    $|    let code = text.code_unit_at(i).to_int()
    $|    if code < 48 || code > 57 {
    $|      return 0
    $|    }
    $|    acc = acc * 10 + (code - 48)
    $|    i = i + 1
    $|  }
    $|  acc
    $|}
    $|
    $|///|
    $|fn \{active_fn}() -> Int {
    $|  let cached = \{cache_var}.val
    $|  if cached >= 0 {
    $|    return cached
    $|  }
    $|  let id = match @\{env_alias}.get_env_var("\{schemata_env_var}") {
    $|    Some(value) => \{parse_fn}(value)
    $|    None => 0
    $|  }
    $|  \{cache_var}.val = id
    $|  id
    $|}
    $|
  )
}

///|
async fn choose_schemata_runtime_file(
  workspace : String,
  pkg_dir : String,
) -> String {
  let dir = if pkg_dir == "." {
    workspace
  } else {
    path_join(workspace, pkg_dir)
  }
  let base = "__turtles_schemata_rt.mbt"
  if !@fs.exists(path_join(dir, base)) {
    return if pkg_dir == "." { base } else { "\{pkg_dir}/\{base}" }
  }
  for suffix in 1..<=64 {
    let name = "__turtles_schemata_rt_\{suffix}.mbt"
    if !@fs.exists(path_join(dir, name)) {
      return if pkg_dir == "." { name } else { "\{pkg_dir}/\{name}" }
    }
  }
  if pkg_dir == "." {
    "__turtles_schemata_rt_fallback.mbt"
  } else {
    "\{pkg_dir}/__turtles_schemata_rt_fallback.mbt"
  }
}

///|
/// Parse mutant IDs directly named in `moon check` diagnostics, both via the
/// inline `// turtles-mutant:<id>` comment echoed on failing source lines and
/// via `[ <path>:<line>:<col> ]` error headers mapped against `file_line_map`.
fn parse_check_culprits(
  log : String,
  workspace : String,
  file_line_map : Map[String, Map[Int32, Int32]],
) -> (Array[Int32], Array[String]) {
  let seen_ids : Map[Int32, Bool] = Map([])
  let culprits : Array[Int32] = []
  let seen_files : Map[String, Bool] = Map([])
  let files : Array[String] = []
  let normalized_ws = workspace.replace_all(old="\\", new="/")
  for raw_line in log.split("\n") {
    let line = raw_line.to_owned()
    // 1. Direct `// turtles-mutant:<id>` tag echoed by moonc diagnostics.
    match line.find(schemata_tag_prefix) {
      Some(pos) => {
        let rest = line[pos + schemata_tag_prefix.length():].to_owned()
        let digits = StringBuilder()
        let mut i = 0
        while i < rest.length() {
          let ch = rest.code_unit_at(i).to_int()
          if ch >= 48 && ch <= 57 {
            digits.write_char(ch.unsafe_to_char())
          } else {
            break
          }
          i = i + 1
        }
        let digit_str = digits.to_string()
        if digit_str != "" {
          let id = @string.parse_int(digit_str) catch { _ => 0 }
          if id > 0 && !seen_ids.contains(id) {
            seen_ids[id] = true
            culprits.push(id)
          }
        }
      }
      None => ()
    }
    // 2. Diagnostic header `╭─[ /abs/path/file.mbt:LINE:COL ]` (or `[ path:LINE:COL ]`).
    match line.find("[ ") {
      Some(open) => {
        let after = line[open + 2:].to_owned()
        match after.find(" ]") {
          Some(close) => {
            let loc_str = after[:close]
              .to_owned()
              .replace_all(old="\\", new="/")
            // Strip `:col` then `:line` from the right so Windows drive colons survive.
            match loc_str.rev_find(":") {
              Some(col_colon) => {
                let without_col = loc_str[:col_colon].to_owned()
                match without_col.rev_find(":") {
                  Some(line_colon) => {
                    let raw_path = without_col[:line_colon].to_owned()
                    let line_str = without_col[line_colon + 1:].to_owned()
                    let line_num = @string.parse_int(line_str) catch { _ => 0 }
                    let rel = if raw_path.has_prefix(normalized_ws + "/") {
                      raw_path[normalized_ws.length() + 1:].to_owned()
                    } else {
                      raw_path
                    }
                    if file_line_map.contains(rel) {
                      if !seen_files.contains(rel) {
                        seen_files[rel] = true
                        files.push(rel)
                      }
                      if line_num > 0 {
                        match file_line_map.get(rel) {
                          Some(lines) =>
                            match lines.get(line_num) {
                              Some(id) =>
                                if !seen_ids.contains(id) {
                                  seen_ids[id] = true
                                  culprits.push(id)
                                }
                              None => ()
                            }
                          None => ()
                        }
                      }
                    }
                  }
                  None => ()
                }
              }
              None => ()
            }
          }
          None => ()
        }
      }
      None => ()
    }
  }
  (culprits, files)
}

///|
struct SchemataFileState {
  path : String
  pkg_dir : String
  original_source : String
  mut active_entries : Array[SchemataEntry]
}

///|
struct SchemataPkgRuntime {
  rt_rel_path : String
  active_fn : String
}

///|
struct SchemataPlan {
  /// Schemata entries verified by `moon check` and ready for env-switched runs.
  ready : Array[SchemataEntry]
  /// Indices (into `active_mutations`) that must run through the single-mutant pool.
  fallback_indices : Array[Int32]
  /// Pre-built schemata workspace directory (clean sources + runtime).
  schemata_ref : String
  /// Optional pre-warmed worker-0 workspace that already ran the ID=0 sanity check.
  warm_worker : String?
}

///|
async fn restore_file_from_ref(
  workspace : String,
  reference : String,
  rel_path : String,
) -> Unit {
  let src = path_join(reference, rel_path)
  let dst = path_join(workspace, rel_path)
  let bytes = @fs.read_file(src).binary()
  @fs.write_file(dst, bytes)
}

///|
async fn cleanup_unused_pkg_runtimes(
  schemata_ref : String,
  reference : String,
  file_states : Map[String, SchemataFileState],
  pkg_runtimes : Map[String, SchemataPkgRuntime],
) -> Unit {
  let pkg_used : Map[String, Bool] = Map([])
  for entry in file_states {
    if !entry.1.active_entries.is_empty() {
      pkg_used[entry.1.pkg_dir] = true
    }
  }
  let to_remove : Array[String] = []
  for entry in pkg_runtimes {
    if !pkg_used.contains(entry.0) {
      to_remove.push(entry.0)
    }
  }
  for pkg_dir in to_remove {
    match pkg_runtimes.get(pkg_dir) {
      Some(rt) => {
        let rt_abs = path_join(schemata_ref, rt.rt_rel_path)
        if @fs.exists(rt_abs) {
          @fs.remove(rt_abs) catch {
            _ => ()
          }
        }
        // Restore original package manifest so no unused `env` import remains.
        let pkg_text = if pkg_dir == "." {
          "moon.pkg"
        } else {
          "\{pkg_dir}/moon.pkg"
        }
        let pkg_json = if pkg_dir == "." {
          "moon.pkg.json"
        } else {
          "\{pkg_dir}/moon.pkg.json"
        }
        if @fs.exists(path_join(reference, pkg_text)) {
          restore_file_from_ref(schemata_ref, reference, pkg_text) catch {
            _ => ()
          }
        }
        if @fs.exists(path_join(reference, pkg_json)) {
          restore_file_from_ref(schemata_ref, reference, pkg_json) catch {
            _ => ()
          }
        }
        pkg_runtimes.remove(pkg_dir)
      }
      None => ()
    }
  }
}

///|
async fn apply_schemata_files(
  schemata_ref : String,
  reference : String,
  file_states : Map[String, SchemataFileState],
  pkg_runtimes : Map[String, SchemataPkgRuntime],
  fallback_set : Map[Int32, Bool],
) -> Map[String, Map[Int32, Int32]] {
  let file_line_map : Map[String, Map[Int32, Int32]] = Map([])
  for entry in file_states {
    let state = entry.1
    if state.active_entries.is_empty() {
      restore_file_from_ref(schemata_ref, reference, state.path) catch {
        _ => ()
      }
      continue
    }
    let rt = match pkg_runtimes.get(state.pkg_dir) {
      Some(rt) => rt
      None => {
        for item in state.active_entries {
          fallback_set[item.original_index] = true
        }
        state.active_entries = []
        restore_file_from_ref(schemata_ref, reference, state.path) catch {
          _ => ()
        }
        continue
      }
    }
    let result = rewrite_file_schemata(
      state.path,
      state.original_source,
      state.active_entries,
      rt.active_fn,
    )
    let remaining : Array[SchemataEntry] = []
    for item in state.active_entries {
      if result.included_ids.contains(item.mutant_id) &&
        !result.fallback_ids.contains(item.mutant_id) {
        remaining.push(item)
      } else {
        fallback_set[item.original_index] = true
      }
    }
    state.active_entries = remaining
    if remaining.is_empty() {
      restore_file_from_ref(schemata_ref, reference, state.path) catch {
        _ => ()
      }
    } else {
      @fs.write_file(path_join(schemata_ref, state.path), result.rewritten)
      file_line_map[state.path] = result.line_to_id
    }
  }
  cleanup_unused_pkg_runtimes(
    schemata_ref, reference, file_states, pkg_runtimes,
  )
  file_line_map
}

///|
/// Build and type-check a schemata workspace for all un-reused active mutants.
/// Uses `moon check` diagnostics (and bounded bisection if needed) to evict
/// UNVIABLE or schemata-incompatible mutants to the fallback pool, then runs
/// an ID=0 sanity test pass that also warms up worker-0's `_build` directory.
async fn prepare_schemata(
  temp : String,
  reference : String,
  mutations : Array[Mutation],
  reuse : Array[MutationResult?],
  check_timeout_ms : Int32,
  test_timeout_ms : Int32,
  timeout_command : String?,
  target~ : String? = None,
) -> SchemataPlan {
  let schemata_ref = path_join(temp, "schemata-ref")
  let fallback_set : Map[Int32, Bool] = Map([])
  let all_unreused : Array[Int32] = []
  for i in 0..<mutations.length() {
    if reuse[i] is None {
      all_unreused.push(i)
    }
  }
  if all_unreused.is_empty() {
    return { ready: [], fallback_indices: [], schemata_ref, warm_worker: None, }
  }
  @fs.mkdir(schemata_ref, recursive=true)
  copy_tree(reference, reference, schemata_ref)
  let pkg_dirs = collect_pkg_dirs(schemata_ref)
  let file_states : Map[String, SchemataFileState] = Map([])
  let id_to_index : Map[Int32, Int32] = Map([])
  let mut next_id = 1
  for idx in all_unreused {
    let mutation = mutations[idx]
    let path = mutation.path
    let pkg_dir = pkg_dir_of(pkg_dirs, path)
    let entry : SchemataEntry = {
      original_index: idx,
      mutant_id: next_id,
      mutation,
    }
    id_to_index[next_id] = idx
    next_id = next_id + 1
    match file_states.get(path) {
      Some(state) => state.active_entries.push(entry)
      None => {
        let source = @fs.read_file(path_join(reference, path)).text() catch {
          _ => {
            fallback_set[idx] = true
            continue
          }
        }
        file_states[path] = {
          path,
          pkg_dir,
          original_source: source,
          active_entries: [entry],
        }
      }
    }
  }
  // Inject runtime + env import per affected package.
  let pkg_runtimes : Map[String, SchemataPkgRuntime] = Map([])
  let needed_pkgs : Map[String, Bool] = Map([])
  for entry in file_states {
    needed_pkgs[entry.1.pkg_dir] = true
  }
  for pkg_entry in needed_pkgs {
    let pkg_dir = pkg_entry.0
    match ensure_env_import(schemata_ref, pkg_dir, target~) {
      Some(env_alias) => {
        let active_fn = "__turtles_schemata_active"
        let cache_var = "__turtles_schemata_cache"
        let parse_fn = "__turtles_schemata_parse"
        let rt_rel_path = choose_schemata_runtime_file(schemata_ref, pkg_dir)
        let rt_src = schemata_runtime_source(
          env_alias, active_fn, cache_var, parse_fn,
        )
        @fs.write_file(path_join(schemata_ref, rt_rel_path), rt_src) catch {
          _ => continue
        }
        pkg_runtimes[pkg_dir] = { rt_rel_path, active_fn, }
      }
      None => ()
    }
  }
  let mut file_line_map = apply_schemata_files(
    schemata_ref, reference, file_states, pkg_runtimes, fallback_set,
  )
  // Phase 2: Fast `moon check` filtering loop.
  let max_rounds = 16
  let mut round = 0
  let mut check_ok = false
  while !file_line_map.is_empty() && round < max_rounds {
    round = round + 1
    match
      run_moon_command(
        schemata_ref,
        ["check"],
        check_timeout_ms,
        timeout_command,
        target~,
      ) {
      CommandSuccess => {
        check_ok = true
        break
      }
      CommandTimeout => break
      CommandFailure => {
        let log = read_moon_output(schemata_ref).unwrap_or("")
        let (culprits, error_files) = parse_check_culprits(
          log, schemata_ref, file_line_map,
        )
        let evict_ids : Map[Int32, Bool] = Map([])
        for id in culprits {
          evict_ids[id] = true
        }
        if evict_ids.is_empty() {
          // Cascading/outer type error not anchored to a single arm line:
          // bisect or evict from the reported error file(s).
          let target_files = if error_files.is_empty() {
            let all : Array[String] = []
            for entry in file_line_map {
              all.push(entry.0)
            }
            all.sort()
            all
          } else {
            error_files
          }
          let mut evicted_any = false
          for file in target_files {
            match file_states.get(file) {
              Some(state) if !state.active_entries.is_empty() => {
                let n = state.active_entries.length()
                let cut = if n <= 1 { 0 } else { n / 2 }
                for i in cut..<n {
                  evict_ids[state.active_entries[i].mutant_id] = true
                }
                evicted_any = true
                break
              }
              _ => ()
            }
          }
          if !evicted_any {
            break
          }
        }
        for entry in file_states {
          let state = entry.1
          let kept : Array[SchemataEntry] = []
          for item in state.active_entries {
            if evict_ids.contains(item.mutant_id) {
              fallback_set[item.original_index] = true
            } else {
              kept.push(item)
            }
          }
          state.active_entries = kept
        }
        file_line_map = apply_schemata_files(
          schemata_ref, reference, file_states, pkg_runtimes, fallback_set,
        )
      }
    }
  }
  if !check_ok {
    // Evict any remaining entries cleanly to fallback.
    for entry in file_states {
      for item in entry.1.active_entries {
        fallback_set[item.original_index] = true
      }
      entry.1.active_entries = []
    }
    return {
      ready: [],
      fallback_indices: all_unreused,
      schemata_ref,
      warm_worker: None,
    }
  }
  // Collect verified schemata entries in original discovery order.
  let ready_by_idx : Map[Int32, SchemataEntry] = Map([])
  for entry in file_states {
    for item in entry.1.active_entries {
      ready_by_idx[item.original_index] = item
    }
  }
  let ready : Array[SchemataEntry] = []
  let fallback_indices : Array[Int32] = []
  for idx in all_unreused {
    match ready_by_idx.get(idx) {
      Some(item) => ready.push(item)
      None => fallback_indices.push(idx)
    }
  }
  if ready.is_empty() {
    return {
      ready: [],
      fallback_indices: all_unreused,
      schemata_ref,
      warm_worker: None,
    }
  }
  // Sanity test ID=0 in worker-0: confirms zero behavior drift under schemata
  // AND pre-builds worker-0's `_build` test binary so mutant #1 starts warm.
  let warm_worker = path_join(temp, "schemata-worker-0")
  @fs.mkdir(warm_worker, recursive=true)
  copy_tree(schemata_ref, schemata_ref, warm_worker)
  let warm_manifest = snapshot_workspace(warm_worker)
  let sanity = run_moon_command(
    warm_worker,
    mutant_test_args(None),
    test_timeout_ms * 2,
    timeout_command,
    target~,
  )
  sweep_workspace(warm_worker, schemata_ref, warm_manifest) catch {
    _ => {
      force_rmdir(warm_worker) catch {
        _ => ()
      }
      return {
        ready: [],
        fallback_indices: all_unreused,
        schemata_ref,
        warm_worker: None,
      }
    }
  }
  if sanity != CommandSuccess {
    println(
      "warning: schemata ID=0 sanity test did not pass; falling back to per-mutant compilation",
    )
    force_rmdir(warm_worker) catch {
      _ => ()
    }
    return {
      ready: [],
      fallback_indices: all_unreused,
      schemata_ref,
      warm_worker: None,
    }
  }
  ignore(id_to_index)
  { ready, fallback_indices, schemata_ref, warm_worker: Some(warm_worker), }
}

///|
async fn run_schemata_pool(
  temp : String,
  schemata_plan : SchemataPlan,
  total : Int32,
  jobs : Int32,
  test_timeout_ms : Int32,
  plan : TestPlan?,
  timeout_command : String?,
  target~ : String? = None,
  slots : Array[MutationResult?],
  completed : Ref[Int32],
) -> Array[Int32] {
  let ready = schemata_plan.ready
  let retry_indices : Array[Int32] = []
  if ready.is_empty() {
    return retry_indices
  }
  let next_pos = Ref(0)
  let worker_count = if jobs < ready.length() { jobs } else { ready.length() }
  @async.with_task_group(group => {
    for w in 0..<worker_count {
      group.spawn_bg(() => {
        let workspace = if w == 0 {
          match schemata_plan.warm_worker {
            Some(existing) => existing
            None => {
              let dir = path_join(temp, "schemata-worker-0")
              @fs.mkdir(dir, recursive=true)
              copy_tree(
                schemata_plan.schemata_ref,
                schemata_plan.schemata_ref,
                dir,
              )
              dir
            }
          }
        } else {
          let dir = path_join(temp, "schemata-worker-\{w}")
          @fs.mkdir(dir, recursive=true)
          copy_tree(schemata_plan.schemata_ref, schemata_plan.schemata_ref, dir)
          dir
        }
        let manifest = Ref(snapshot_workspace(workspace))
        while true {
          let pos = next_pos.val
          if pos >= ready.length() {
            break
          }
          next_pos.val = pos + 1
          let entry = ready[pos]
          let packages = match plan {
            Some(p) => p.test_packages_for(entry.mutation)
            None => None
          }
          let args = mutant_test_args(packages)
          let extra_env : Map[String, String] = {
            "TURTLES_MUTANT_ID": entry.mutant_id.to_string(),
          }
          let started = @async.now()
          errdefer @async.protect_from_cancel(() => {
            ignore(
              sweep_workspace(
                workspace,
                schemata_plan.schemata_ref,
                manifest.val,
              ) catch {
                _ => ()
              },
            )
          })
          let cmd_result = run_moon_command(
            workspace,
            args,
            test_timeout_ms,
            timeout_command,
            target~,
            extra_env~,
          )
          let (outcome, kills) = match cmd_result {
            CommandSuccess => (Survived, None)
            CommandFailure => (Killed, last_test_failures(workspace))
            CommandTimeout => (Timeout, None)
          }
          let duration_ms = @async.now() - started
          sweep_workspace(workspace, schemata_plan.schemata_ref, manifest.val) catch {
            _ =>
              manifest.val = rebuild_workspace(
                workspace,
                schemata_plan.schemata_ref,
              )
          }
          // An unattributed crash (non-zero exit without `--test-failure-json`
          // records) can result from stack overflow when schemata inhibits tail
          // call optimization on a recursive function. Re-verify in the
          // pristine single-mutant pool so verdicts stay identical to
          // `--no-schemata`.
          let unattributed_crash = outcome == Killed &&
            (match kills {
              None => true
              Some(list) => list.is_empty()
            })
          if unattributed_crash {
            retry_indices.push(entry.original_index)
            continue
          }
          let result : MutationResult = {
            mutation: entry.mutation,
            outcome,
            duration_ms,
            reused: false,
            packages,
            kills,
            witness: None,
            witness_skipped: None,
            amplified: None,
          }
          slots[entry.original_index] = Some(result)
          completed.val = completed.val + 1
          println(
            "[\{completed.val}/\{total}] \{outcome_name(result.outcome)} \{describe_mutation(entry.mutation)}\{describe_kills(result)}",
          )
        }
        force_rmdir(workspace) catch {
          _ => ()
        }
      })
    }
  })
  retry_indices.sort()
  retry_indices
}
