// Static result and parameter types of catalog statements against their DDL.
// Build-time only: no runtime reads these functions, and generated engines
// keep them private.

///|
/// SQLite storage classes, as the bits of an inferred type.
const TYPE_INTEGER : Int32 = 1

///|
const TYPE_REAL : Int32 = 2

///|
const TYPE_TEXT : Int32 = 4

///|
const TYPE_BLOB : Int32 = 8

///|
const TYPE_NULL : Int32 = 16

///|
const TYPE_VALUES : Int32 = 15

///|
const TYPE_ANY : Int32 = 31

///|
/// The table column a result column reads directly, as
/// sqlite3_column_table_name / origin_name / decltype report it.
priv struct TypeOrigin {
  table : String
  column : String
  declared : String?
}

///|
priv struct SqlType {
  mask : Int32
  origin : TypeOrigin?
}

///|
fn plain_type(mask : Int32) -> SqlType {
  { mask, origin: None, }
}

///|
fn any_type() -> SqlType {
  plain_type(TYPE_ANY)
}

///|
/// One inference. Each typed environment carries, in each binding's value, the
/// index of its type in `types`, so that the engine's own name resolution
/// (`find_context`, `using_row`, `star_columns`) finds the types.
priv struct Typing {
  sound : Bool
  types : Array[SqlType]
  params : Array[Int32]
}

///|
/// Within one SELECT: the row aggregate arguments read when the output reads
/// bare columns as NULL (an aggregate without GROUP BY), and whether its
/// groups always have a row.
priv struct TypeScope {
  plain : Evaluation?
  grouped : Bool
}

///|
fn Typing::mark_id(self : Typing, t : SqlType) -> Int64 {
  self.types.push(t)
  (self.types.length() - 1).to_int64()
}

///|
fn Typing::mark(self : Typing, t : SqlType) -> Value {
  Integer(self.mark_id(t))
}

///|
fn Typing::value_type(self : Typing, value : Value) -> SqlType {
  match value {
    Integer(id) => {
      let i = id.to_int()
      if id >= 0L && i < self.types.length() {
        self.types[i]
      } else {
        any_type()
      }
    }
    _ => any_type()
  }
}

///|
fn with_null(t : SqlType) -> SqlType {
  { ..t, mask: t.mask | TYPE_NULL, }
}

///|
/// A binding of an outer-joined side, which reads NULL for an unmatched row.
fn Typing::nullable_binding(self : Typing, b : Binding) -> Binding {
  let join_column = match b.join_column {
    Some(MergedJoinColumn(value, affinity, collation)) =>
      Some(
        MergedJoinColumn(
          self.mark(with_null(self.value_type(value))),
          affinity,
          collation,
        ),
      )
    other => other
  }
  { ..b, value: self.mark(with_null(self.value_type(b.value))), join_column, }
}

///|
/// What a CHECK constraint can evaluate to: a set of TRUE (1), FALSE (2) and
/// NULL (4). SQLite rejects a row only when a CHECK is FALSE.
const CHECK_TRUE : Int32 = 1

///|
const CHECK_FALSE : Int32 = 2

///|
const CHECK_NULL : Int32 = 4

///|
const CHECK_ANY : Int32 = 7

///|
fn check_combine(a : Int32, b : Int32, conjunction : Bool) -> Int32 {
  let mut out = 0
  for x in [CHECK_TRUE, CHECK_FALSE, CHECK_NULL] {
    for y in [CHECK_TRUE, CHECK_FALSE, CHECK_NULL] {
      if (a & x) != 0 && (b & y) != 0 {
        out = out |
          (if conjunction {
            if x == CHECK_FALSE || y == CHECK_FALSE {
              CHECK_FALSE
            } else if x == CHECK_TRUE && y == CHECK_TRUE {
              CHECK_TRUE
            } else {
              CHECK_NULL
            }
          } else if x == CHECK_TRUE || y == CHECK_TRUE {
            CHECK_TRUE
          } else if x == CHECK_FALSE && y == CHECK_FALSE {
            CHECK_FALSE
          } else {
            CHECK_NULL
          })
      }
    }
  }
  out
}

///|
fn check_holds(holds : Bool) -> Int32 {
  if holds {
    CHECK_TRUE
  } else {
    CHECK_FALSE
  }
}

///|
fn check_column(e : Expr, table : Table, index : Int32) -> Bool {
  match e {
    Column(q, n) =>
      (q == "" || identifier(q) == identifier(table.name)) &&
      identifier(n) == identifier(table.columns[index].name)
    _ => false
  }
}

///|
/// The values a CHECK expression can take on a row whose column `index`
/// holds storage class `class` (the name `typeof` returns). Only `typeof` of
/// that column compared with text literals (`=`, `==`, IS, `!=`, `<>`,
/// IS NOT, IN), `IS [NOT] NULL` of it, AND, OR and NOT are read; any other
/// expression can be anything.
fn check_truth(e : Expr, table : Table, index : Int32, class : String) -> Int32 {
  let kind = fn(x : Expr) -> Bool {
    x is Call("typeof", [arg]) && check_column(arg, table, index)
  }
  match e {
    Binary("and", l, r) =>
      check_combine(
        check_truth(l, table, index, class),
        check_truth(r, table, index, class),
        true,
      )
    Binary("or", l, r) =>
      check_combine(
        check_truth(l, table, index, class),
        check_truth(r, table, index, class),
        false,
      )
    Unary("not", x) => {
      let t = check_truth(x, table, index, class)
      (if (t & CHECK_TRUE) != 0 { CHECK_FALSE } else { 0 }) |
      (if (t & CHECK_FALSE) != 0 { CHECK_TRUE } else { 0 }) |
      (t & CHECK_NULL)
    }
    Binary(op, l, r) => {
      let equal = op == "=" || op == "==" || op == "is"
      guard equal || op == "!=" || op == "<>" || op == "is not" else {
        return CHECK_ANY
      }
      match (l, r) {
        (x, Literal(Text(name))) | (Literal(Text(name)), x) if kind(x) =>
          check_holds((name == class) == equal)
        (x, Literal(Null)) if (op == "is" || op == "is not") &&
          check_column(x, table, index) =>
          check_holds((class == "null") == equal)
        _ => CHECK_ANY
      }
    }
    Call("in", arguments) if arguments.length() > 0 && kind(arguments[0]) => {
      let mut found = false
      for i in 1..<arguments.length() {
        match arguments[i] {
          Literal(Text(name)) => found = found || name == class
          _ => return CHECK_ANY
        }
      }
      check_holds(found)
    }
    _ => CHECK_ANY
  }
}

///|
/// The storage classes (and NULL) that every CHECK of the table admits in
/// column `index`. SQLite checks the value after the column affinity converts
/// it, on every INSERT and UPDATE, and ALTER TABLE ADD COLUMN checks existing
/// rows; `PRAGMA ignore_check_constraints` is assumed off.
fn check_admits(table : Table, index : Int32) -> Int32 {
  let mut mask = 0
  for class in [
    ("null", TYPE_NULL),
    ("integer", TYPE_INTEGER),
    ("real", TYPE_REAL),
    ("text", TYPE_TEXT),
    ("blob", TYPE_BLOB),
  ] {
    let (name, bit) = class
    if table.checks.all(e => check_truth(e, table, index, name) != CHECK_FALSE) {
      mask = mask | bit
    }
  }
  mask
}

///|
/// The storage classes a non-NULL value of a column can have. `declared`
/// trusts the declared type (BOOLEAN reads INTEGER; DATE and TIME read the
/// three SQLite date forms); `sound` assumes only what SQLite enforces: STRICT
/// types, the INTEGER PRIMARY KEY, and the conversions of the column affinity.
fn column_values(table : Table, index : Int32, sound : Bool) -> Int32 {
  let c = table.columns[index]
  let strict = FEATURE_STRICT && table.strict == Some(true)
  let declared = c.declared.to_upper()
  if integer_primary(table) == index {
    TYPE_INTEGER
  } else if strict {
    match declared {
      "INT" | "INTEGER" => TYPE_INTEGER
      "REAL" => TYPE_REAL
      "TEXT" => TYPE_TEXT
      "BLOB" => TYPE_BLOB
      _ => TYPE_VALUES
    }
  } else {
    match affinity_name(c.declared) {
      "integer" => if sound { TYPE_VALUES } else { TYPE_INTEGER }
      "real" => if sound { TYPE_REAL | TYPE_TEXT | TYPE_BLOB } else { TYPE_REAL }
      "text" => if sound { TYPE_TEXT | TYPE_BLOB } else { TYPE_TEXT }
      "numeric" =>
        if sound {
          TYPE_VALUES
        } else if declared.contains("BOOL") {
          TYPE_INTEGER
        } else if declared.contains("DATE") || declared.contains("TIME") {
          TYPE_INTEGER | TYPE_REAL | TYPE_TEXT
        } else {
          TYPE_INTEGER | TYPE_REAL
        }
      _ =>
        if !sound && declared.contains("BLOB") {
          TYPE_BLOB
        } else {
          TYPE_VALUES
        }
    }
  }
}

///|
/// The storage classes a column can hold: those of `column_values`, narrowed
/// by the table's CHECK constraints (`check_admits`). When the CHECKs admit
/// none of the declared types, `declared` takes what they admit of `sound`.
fn Typing::column_type(self : Typing, table : Table, index : Int32) -> SqlType {
  let c = table.columns[index]
  let strict = FEATURE_STRICT && table.strict == Some(true)
  let ipk = integer_primary(table) == index
  let admits = if table.checks.is_empty() {
    TYPE_ANY
  } else {
    check_admits(table, index)
  }
  let mut values = column_values(table, index, self.sound) & admits
  if values == 0 && !self.sound {
    values = column_values(table, index, true) & admits
  }
  let not_null = c.not_null ||
    ipk ||
    (c.primary > 0 && (table.without_rowid || strict)) ||
    (admits & TYPE_NULL) == 0
  {
    mask: values | (if not_null { 0 } else { TYPE_NULL }),
    origin: Some({
      table: table.name,
      column: c.name,
      declared: if c.declared == "" {
        None
      } else {
        Some(c.declared)
      },
    }),
  }
}

///|
fn Typing::table_row(
  self : Typing,
  table : Table,
  qualifier : String,
) -> Environment {
  let values : Array[Value] = []
  for i in 0..<table.columns.length() {
    values.push(self.mark(self.column_type(table, i)))
  }
  let ipk = integer_primary(table)
  let id = self.mark_id({
    mask: TYPE_INTEGER,
    origin: Some({
      table: table.name,
      column: if ipk >= 0 {
        table.columns[ipk].name
      } else {
        "rowid"
      },
      declared: Some("INTEGER"),
    }),
  })
  row_environment(table, { id, values, }, qualifier)
}

///|
fn json_table_column_type(table : String, name : String) -> SqlType {
  let mask = match name {
    "key" => TYPE_INTEGER | TYPE_TEXT | TYPE_NULL
    "value" | "atom" => TYPE_INTEGER | TYPE_REAL | TYPE_TEXT | TYPE_NULL
    "type" | "fullkey" | "path" | "json" | "root" => TYPE_TEXT
    "parent" => TYPE_INTEGER | TYPE_NULL
    _ => TYPE_INTEGER
  }
  { mask, origin: Some({ table, column: name, declared: None, }), }
}

///|
fn schema_column_type(name : String) -> SqlType {
  let (mask, declared) = match name {
    "rootpage" | "rowid" => (TYPE_INTEGER | TYPE_NULL, "INT")
    "sql" => (TYPE_TEXT | TYPE_NULL, "TEXT")
    _ => (TYPE_TEXT, "TEXT")
  }
  {
    mask,
    origin: Some({
      table: "sqlite_master",
      column: name,
      declared: Some(declared),
    }),
  }
}

///|
/// The typed columns of one FROM source, as `empty_source` lays them out.
fn Typing::source_row(
  self : Typing,
  source : Source,
  ctx : Evaluation,
) -> Environment raise SqlError {
  if FEATURE_JSON_TABLE && json_table_source(source) {
    let (name, _, _, _) = json_table_parts(source)
    return json_table_template(source).map(b => {
      ..b,
      value: self.mark(json_table_column_type(name, b.name)),
    })
  }
  if ctx.ctes.get(identifier(source.name)) is Some(relation) {
    return relation.template.map(b => { ..b, qualifier: source.qualifier, })
  }
  if identifier(source.name) == "sqlite_schema" ||
    identifier(source.name) == "sqlite_master" {
    return ["type", "name", "tbl_name", "rootpage", "sql", "rowid"].map(n => {
      ..schema_binding(n, self.mark(schema_column_type(n))),
      qualifier: source.qualifier,
      hidden: n == "rowid",
    })
  }
  for object in ctx.store.objects {
    if identifier(object.name) == identifier(source.name) &&
      object.kind == "view" {
      guard object.selection is Some(select) else {
        fail("view has no compiled query")
      }
      let scope = {
        ..evaluation(ctx.store, ctx.params, []),
        depth: ctx.depth + 1,
      }
      let template = selection_template(select, scope)
      let types = self.selection(select, scope)
      return template.mapi((i, b) => {
        ..b,
        value: self.mark(types.get(i).unwrap_or(any_type())),
        qualifier: source.qualifier,
      })
    }
  }
  self.table_row(get_table(ctx.store, source.name), source.qualifier)
}

///|
/// Bind a CTE of `owner` to its typed relation. A recursive CTE starts from no
/// storage class and grows to the union of its arms; the masks only grow, so
/// this stops within a few rounds.
fn Typing::bind_cte(
  self : Typing,
  owner : Selection,
  name : String,
  query : Selection,
  ctx : Evaluation,
) -> Unit raise SqlError {
  let relation = prepare_cte(owner, name, query, ctx)
  let scope = { ..ctx, depth: ctx.depth + 1, }
  if CAP_QUERY_RECURSIVE_CTE && recursive_cte(owner, name, query) {
    let ids = relation.template.map(_ => self.mark_id(plain_type(0)))
    set_cte(ctx.ctes, name, {
      rows: [],
      template: relation.template.mapi((i, b) => {
        ..b,
        value: Integer(ids[i]),
      }),
    })
    let mut stable = false
    for _ in 0..<8 {
      let types = self.selection(query, scope)
      stable = true
      for i, id in ids {
        let old = self.types[id.to_int()]
        let next = types.get(i).unwrap_or(any_type())
        let mask = old.mask | next.mask
        if mask != old.mask {
          stable = false
        }
        self.types[id.to_int()] = {
          mask,
          origin: if old.mask == 0 {
            next.origin
          } else {
            old.origin
          },
        }
      }
      if stable {
        break
      }
    }
    if !stable {
      for id in ids {
        self.types[id.to_int()] = any_type()
      }
    }
  } else {
    let types = self.selection(query, scope)
    set_cte(ctx.ctes, name, {
      rows: [],
      template: relation.template.mapi((i, b) => {
        ..b,
        value: self.mark(types.get(i).unwrap_or(any_type())),
      }),
    })
  }
}

///|
/// `selection_source_context` with typed rows: outer joins make the other
/// side nullable, and a USING / NATURAL column reads the side SQLite reads.
fn Typing::source_context(
  self : Typing,
  select : Selection,
  context : Evaluation,
) -> Evaluation raise SqlError {
  guard context.depth <= 16 else { fail("SQL query recursion limit") }
  let ctes : Map[String, Relation] = Map(context.ctes.to_array())
  for (name, query) in select.ctes {
    self.bind_cte(select, name, query, { ..context, ctes, })
  }
  let mut row : Environment = []
  for source in select.sources {
    let right = self.source_row(source, { ..context, ctes, row, })
    let full = source.left && source.right == Some(true)
    let right_only = source.right == Some(true) && !source.left
    let pairs = using_pairs(source, row, right)
    let merged = using_row(
      source,
      if source.right == Some(true) {
        row.map(b => self.nullable_binding(b))
      } else {
        row
      },
      if source.left {
        right.map(b => self.nullable_binding(b))
      } else {
        right
      },
      pairs,
    )
    for pair in pairs {
      let (li, ri) = pair
      let a = match unqualified_binding(row[li]) {
        Some(b) => self.value_type(b.value)
        None => any_type()
      }
      let b = self.value_type(right[ri].value)
      // A FULL JOIN row of either side alone reads that side's value, NULL
      // when the side's key is NULL.
      let t = if full {
        plain_type(a.mask | b.mask)
      } else if right_only {
        b
      } else {
        a
      }
      if merged[li].join_column
        is Some(MergedJoinColumn(_, affinity, collation)) {
        merged[li] = {
          ..merged[li],
          join_column: Some(MergedJoinColumn(self.mark(t), affinity, collation)),
        }
      }
    }
    row = merged
  }
  { ..context, ctes, row, }
}

///|
/// Whether a scalar subquery can return no row, and so read NULL.
fn may_be_empty(s : Selection) -> Bool {
  if s.compound is Some(_) {
    return true
  }
  let limited = match s.limit {
    Literal(Integer(n)) => n == 0L
    _ => true
  }
  if limited || !(s.offset is Literal(Integer(0L))) {
    return true
  }
  let once = s.having is Literal(Integer(1L)) &&
    (
      (s.sources.is_empty() && s.predicate is Literal(Integer(1L))) ||
      (s.groups.is_empty() && s.projections.any(p => aggregate(p.expression)))
    )
  !once
}

///|
fn literal_mask(value : Value) -> Int32 {
  match value {
    Null => TYPE_NULL
    Integer(_) => TYPE_INTEGER
    Real(_) => TYPE_REAL
    Text(_) => TYPE_TEXT
    Blob(_) => TYPE_BLOB
  }
}

///|
/// The numbers a value of these classes converts to in arithmetic.
fn numeric_mask(mask : Int32) -> Int32 {
  (mask & (TYPE_INTEGER | TYPE_REAL)) |
  (if (mask & (TYPE_TEXT | TYPE_BLOB)) != 0 {
    TYPE_INTEGER | TYPE_REAL
  } else {
    0
  })
}

///|
fn nonzero_literal(e : Expr) -> Bool {
  match e {
    Literal(Integer(n)) => n != 0L
    Literal(Real(r)) => r != 0.0 && finite(r)
    Unary("-", x) | Unary("+", x) => nonzero_literal(x)
    _ => false
  }
}

///|
/// A divisor of `%`, which SQLite converts to an integer first, that is not
/// 0 there (`7 % 0.5` is NULL).
fn nonzero_integer_literal(e : Expr) -> Bool {
  match e {
    Literal(Integer(n)) => n != 0L
    Literal(Real(r)) => r >= 1.0 || r <= -1.0
    Unary("-", x) | Unary("+", x) => nonzero_integer_literal(x)
    _ => false
  }
}

///|
/// A number literal that is not infinite.
fn finite_literal(e : Expr) -> Bool {
  match e {
    Literal(Integer(_)) => true
    Literal(Real(r)) => finite(r)
    Unary("-", x) | Unary("+", x) => finite_literal(x)
    _ => false
  }
}

///|
/// Whether `e`, of type `t`, can read as an infinite number.
fn Typing::infinite(self : Typing, e : Expr, t : SqlType) -> Bool {
  if self.sound {
    (t.mask & TYPE_INFINITE) != 0 && !finite_literal(e)
  } else {
    contains_infinite_literal(e)
  }
}

///|
/// Whether `e` spells an infinite REAL literal anywhere in it. `declared`
/// reads columns and parameters as finite and REAL arithmetic as not
/// overflowing, but a written 1e999 is infinite in any mode.
fn contains_infinite_literal(e : Expr) -> Bool {
  match e {
    Literal(Real(r)) => !finite(r)
    Unary(_, x) | Collate(x, _) | Cast(x, _) => contains_infinite_literal(x)
    Binary(_, a, b) =>
      contains_infinite_literal(a) || contains_infinite_literal(b)
    Between(a, b, c) =>
      contains_infinite_literal(a) ||
      contains_infinite_literal(b) ||
      contains_infinite_literal(c)
    Call(_, args) | Window(_, args, _, _, _) =>
      args.iter().any(contains_infinite_literal)
    Case(operand, branches, otherwise) =>
      (match operand {
        Some(x) => contains_infinite_literal(x)
        None => false
      }) ||
      branches
      .iter()
      .any(b => contains_infinite_literal(b.0) || contains_infinite_literal(b.1)) ||
      contains_infinite_literal(otherwise)
    ScalarSelect(s) => selection_has_infinite_literal(s)
    _ => false
  }
}

///|
fn selection_has_infinite_literal(s : Selection) -> Bool {
  s.projections.iter().any(p => contains_infinite_literal(p.expression)) ||
  (match s.compound {
    Some(parts) => parts.iter().any(p => selection_has_infinite_literal(p.1))
    None => false
  })
}

///|
fn finite(r : Double) -> Bool {
  r == r && r - r == 0.0
}

///|
/// Classes whose arithmetic value can be infinite: REAL, and TEXT or BLOB
/// that reads as one.
const TYPE_INFINITE : Int32 = 14

///|
fn cast_mask(name : String) -> Int32 {
  match affinity_name(name) {
    "integer" => TYPE_INTEGER
    "real" => TYPE_REAL
    "text" => TYPE_TEXT
    "blob" => TYPE_BLOB
    _ => TYPE_INTEGER | TYPE_REAL
  }
}

///|
fn Typing::note_param(self : Typing, e : Expr, mask : Int32) -> Unit {
  if e is Parameter(i) && i >= 0 && i < self.params.length() && mask != 0 {
    self.params[i] = self.params[i] | mask
  }
}

///|
/// A comparison's parameter takes the other side's storage classes.
fn Typing::note_compare(
  self : Typing,
  a : Expr,
  at : SqlType,
  b : Expr,
  bt : SqlType,
  nulls : Bool,
) -> Unit {
  let extra = if nulls { TYPE_NULL } else { 0 }
  if !(b is Parameter(_)) {
    self.note_param(a, (bt.mask & TYPE_VALUES) | extra)
  }
  if !(a is Parameter(_)) {
    self.note_param(b, (at.mask & TYPE_VALUES) | extra)
  }
}

///|
/// Type an expression only for what its parameters are compared with.
fn Typing::observe(
  self : Typing,
  e : Expr,
  ctx : Evaluation,
  scope : TypeScope,
) -> Unit {
  ignore(self.expression(e, ctx, scope)) catch {
    _ => ()
  }
}

///|
fn frame_may_be_empty(frame : WindowFrame) -> Bool {
  (frame.kind.contains(" exclude ") && !frame.kind.contains("no others")) ||
  frame.start is Following(_) ||
  frame.end is Preceding(_)
}

///|
fn Typing::arguments(
  self : Typing,
  args : Array[Expr],
  ctx : Evaluation,
  scope : TypeScope,
) -> Array[SqlType] raise SqlError {
  let types : Array[SqlType] = []
  for x in args {
    types.push(self.expression(x, ctx, scope))
  }
  types
}

///|
fn nulls_of(types : Array[SqlType]) -> Int32 {
  if types.any(t => (t.mask & TYPE_NULL) != 0) {
    TYPE_NULL
  } else {
    0
  }
}

///|
fn Typing::expression(
  self : Typing,
  e : Expr,
  ctx : Evaluation,
  scope : TypeScope,
) -> SqlType raise SqlError {
  match e {
    Literal(value) => plain_type(literal_mask(value))
    TruthLiteral(v) =>
      match find_context(ctx, "", if v { "true" } else { "false" }) {
        Some(b) => self.value_type(b.value)
        None => plain_type(TYPE_INTEGER)
      }
    CurrentTime(_) => plain_type(TYPE_TEXT)
    Parameter(_) => any_type()
    Column(q, n) => self.value_type(resolve_context(ctx, q, n).value)
    Star(_) => any_type()
    Unary(op, x) => {
      let t = self.expression(x, ctx, scope)
      let nulls = t.mask & TYPE_NULL
      match op {
        "-" =>
          match x {
            Literal(Integer(_)) => plain_type(TYPE_INTEGER)
            Literal(Real(_)) => plain_type(TYPE_REAL)
            _ => {
              let n = numeric_mask(t.mask)
              plain_type(
                (if (n & TYPE_INTEGER) != 0 {
                  if self.sound {
                    TYPE_INTEGER | TYPE_REAL
                  } else {
                    TYPE_INTEGER
                  }
                } else {
                  0
                }) |
                (n & TYPE_REAL) |
                nulls,
              )
            }
          }
        "+" => plain_type(t.mask)
        "not" | "~" => plain_type(TYPE_INTEGER | nulls)
        _ => any_type()
      }
    }
    Binary(op, a, b) => {
      let at = self.expression(a, ctx, scope)
      let bt = self.expression(b, ctx, scope)
      let nulls = (at.mask | bt.mask) & TYPE_NULL
      match op {
        "+" | "-" | "*" | "/" | "%" => {
          let x = numeric_mask(at.mask)
          let y = numeric_mask(bt.mask)
          let mut values = 0
          if (x & TYPE_VALUES) != 0 && (y & TYPE_VALUES) != 0 {
            if (x & TYPE_INTEGER) != 0 && (y & TYPE_INTEGER) != 0 {
              values = values | TYPE_INTEGER
              // Integer overflow yields REAL (and MIN / -1 does too).
              if self.sound && op != "%" {
                values = values | TYPE_REAL
              }
            }
            if ((x | y) & TYPE_REAL) != 0 {
              values = values | TYPE_REAL
            }
          }
          let divide = match op {
            "/" => !nonzero_literal(b)
            "%" => !nonzero_integer_literal(b)
            _ => false
          }
          // SQLite returns NULL for a NaN: inf - inf, inf * 0, inf / inf.
          // `declared` assumes the REAL values it reads are finite.
          let infinite_a = self.infinite(a, at)
          let infinite_b = self.infinite(b, bt)
          let nan = match op {
            "+" | "-" | "/" => infinite_a && infinite_b
            "*" =>
              (infinite_a && !nonzero_literal(b)) ||
              (infinite_b && !nonzero_literal(a))
            _ => false
          }
          plain_type(values | (if divide || nan { TYPE_NULL } else { nulls }))
        }
        "||" => plain_type(TYPE_TEXT | nulls)
        "&" | "|" | "<<" | ">>" => plain_type(TYPE_INTEGER | nulls)
        "=" | "==" | "!=" | "<>" | "<" | "<=" | ">" | ">=" | "like" => {
          self.note_compare(a, at, b, bt, false)
          plain_type(TYPE_INTEGER | nulls)
        }
        "is" | "is not" => {
          self.note_compare(a, at, b, bt, true)
          plain_type(TYPE_INTEGER)
        }
        "and" | "or" => plain_type(TYPE_INTEGER | nulls)
        _ => any_type()
      }
    }
    Call("$outer", [Literal(Integer(levels)), Literal(Integer(tag)), x]) =>
      if levels == 0L {
        self.expression(x, outer_scope(ctx, 0), scope)
      } else {
        self.expression(x, outer_reading(ctx, levels, tag), {
          plain: None,
          grouped: false,
        })
      }
    Call(name, args) => self.call(name, args, ctx, scope)
    Collate(x, _) => plain_type(self.expression(x, ctx, scope).mask)
    Cast(x, name) =>
      plain_type(
        cast_mask(name) | (self.expression(x, ctx, scope).mask & TYPE_NULL),
      )
    RowNumber(_) => plain_type(TYPE_INTEGER)
    Window(name, args, partitions, orders, frame) => {
      for x in partitions {
        self.observe(x, ctx, scope)
      }
      for o in orders {
        self.observe(o.expression, ctx, scope)
      }
      self.window(name, args, frame, ctx, scope)
    }
    Between(a, low, high) => {
      let types = self.arguments([a, low, high], ctx, scope)
      self.note_compare(a, types[0], low, types[1], false)
      self.note_compare(a, types[0], high, types[2], false)
      plain_type(TYPE_INTEGER | nulls_of(types))
    }
    Case(base, arms, other) => {
      let bt = match base {
        Some(x) => Some(self.expression(x, ctx, scope))
        None => None
      }
      let mut mask = self.expression(other, ctx, scope).mask
      for arm in arms {
        let ct = self.expression(arm.0, ctx, scope)
        if base is Some(x) && bt is Some(t) {
          self.note_compare(x, t, arm.0, ct, false)
        }
        mask = mask | self.expression(arm.1, ctx, scope).mask
      }
      plain_type(mask)
    }
    InSelect(x, s) => {
      let xt = self.expression(x, ctx, scope)
      let first = self.selection(s, ctx.nested()).get(0).unwrap_or(any_type())
      self.note_param(x, first.mask & TYPE_VALUES)
      plain_type(TYPE_INTEGER | ((xt.mask | first.mask) & TYPE_NULL))
    }
    ScalarSelect(s) => {
      let first = self.selection(s, ctx.nested()).get(0).unwrap_or(any_type())
      if may_be_empty(s) {
        with_null(first)
      } else {
        first
      }
    }
    Exists(s) => {
      ignore(self.selection(s, ctx.nested())) catch {
        _ => ()
      }
      plain_type(TYPE_INTEGER)
    }
  }
}

///|
/// The argument an aggregate reads under DISTINCT, ORDER BY and FILTER, and
/// whether a FILTER can leave its group empty.
fn Typing::aggregate_argument(
  self : Typing,
  e : Expr,
  ctx : Evaluation,
  scope : TypeScope,
) -> (Expr, Bool) {
  let mut x = e
  let mut filtered = false
  while true {
    match x {
      Call("$filter", [inner, predicate]) => {
        self.observe(predicate, ctx, scope)
        filtered = true
        x = inner
      }
      Call("$aggregate-order", sorts) if sorts.length() > 0 => {
        for i in 1..<sorts.length() {
          self.observe(sorts[i], ctx, scope)
        }
        x = sorts[0]
      }
      Call("$sort-asc", [inner]) | Call("$sort-desc", [inner]) => x = inner
      Call("$distinct", [inner]) => x = inner
      _ => break
    }
  }
  (x, filtered)
}

///|
fn Typing::aggregate_call(
  self : Typing,
  name : String,
  args : Array[Expr],
  ctx : Evaluation,
  scope : TypeScope,
  empty : Bool,
) -> SqlType raise SqlError {
  let actx = match scope.plain {
    Some(row) => row
    None => ctx
  }
  let inner_scope = { plain: None, grouped: scope.grouped, }
  let mut filtered = false
  let types : Array[SqlType] = []
  for i, a in args {
    let (x, f) = self.aggregate_argument(a, actx, inner_scope)
    if i == 0 {
      filtered = f
    }
    types.push(self.expression(x, actx, inner_scope))
  }
  let value = if name == "json_group_object" {
    types.get(1)
  } else {
    types.get(0)
  }
  let x = match value {
    Some(t) => t.mask
    None => TYPE_INTEGER
  }
  // A sum of REAL values that overflows both ways is NaN, which reads NULL.
  // `declared` assumes finite values, except where 1e999 is written.
  let nan = (name == "sum" || name == "total" || name == "avg") &&
    (if self.sound {
      (x & TYPE_INFINITE) != 0
    } else {
      args.iter().any(contains_infinite_literal)
    })
  let nulls = if empty || filtered || nan || (x & TYPE_NULL) != 0 {
    TYPE_NULL
  } else {
    0
  }
  match name {
    "count" => plain_type(TYPE_INTEGER)
    "sum" =>
      plain_type(
        (x & TYPE_INTEGER) |
        (x & TYPE_REAL) |
        (if (x & TYPE_TEXT) != 0 { TYPE_INTEGER | TYPE_REAL } else { 0 }) |
        (if (x & TYPE_BLOB) != 0 { TYPE_REAL } else { 0 }) |
        nulls,
      )
    "total" => plain_type(TYPE_REAL | (if nan { TYPE_NULL } else { 0 }))
    "avg" => plain_type(TYPE_REAL | nulls)
    "min" | "max" => plain_type((x & TYPE_VALUES) | nulls)
    "group_concat" | "string_agg" => plain_type(TYPE_TEXT | nulls)
    "json_group_array" | "json_group_object" => plain_type(TYPE_TEXT)
    _ => any_type()
  }
}

///|
fn Typing::window(
  self : Typing,
  name : String,
  args : Array[Expr],
  frame : WindowFrame,
  ctx : Evaluation,
  scope : TypeScope,
) -> SqlType raise SqlError {
  if aggregate_name(name, args.length()) {
    return self.aggregate_call(
      name,
      args,
      ctx,
      { plain: None, grouped: true, },
      frame_may_be_empty(frame),
    )
  }
  let types = self.arguments(args, ctx, scope)
  let x = match types.get(0) {
    Some(t) => t.mask
    None => TYPE_ANY
  }
  match name {
    "row_number" | "rank" | "dense_rank" | "ntile" => plain_type(TYPE_INTEGER)
    "percent_rank" | "cume_dist" => plain_type(TYPE_REAL)
    "lag" | "lead" =>
      plain_type(
        x |
        (match types.get(2) {
          Some(d) => d.mask
          None => TYPE_NULL
        }),
      )
    "first_value" | "last_value" =>
      plain_type(x | (if frame_may_be_empty(frame) { TYPE_NULL } else { 0 }))
    "nth_value" => plain_type(x | TYPE_NULL)
    _ => any_type()
  }
}

///|
fn Typing::call(
  self : Typing,
  name : String,
  args : Array[Expr],
  ctx : Evaluation,
  scope : TypeScope,
) -> SqlType raise SqlError {
  if aggregate_name(name, args.length()) {
    return self.aggregate_call(name, args, ctx, scope, !scope.grouped)
  }
  let types = self.arguments(args, ctx, scope)
  let nulls = nulls_of(types)
  let x = match types.get(0) {
    Some(t) => t.mask
    None => 0
  }
  let values = types.fold(init=0, (m, t) => m | (t.mask & TYPE_VALUES))
  let mask = match name {
    "lower" | "upper" | "trim" | "ltrim" | "rtrim" | "replace" | "unistr" =>
      TYPE_TEXT | nulls
    "substr" | "substring" =>
      (if (x & (TYPE_INTEGER | TYPE_REAL | TYPE_TEXT)) != 0 {
        TYPE_TEXT
      } else {
        0
      }) |
      (if (x & TYPE_BLOB) != 0 { TYPE_BLOB | TYPE_NULL } else { 0 }) |
      nulls
    "length" | "octet_length" | "instr" => TYPE_INTEGER | nulls
    "unicode" =>
      TYPE_INTEGER |
      (if (x & (TYPE_TEXT | TYPE_BLOB)) != 0 { TYPE_NULL } else { 0 }) |
      nulls
    "sign" =>
      (if (x & (TYPE_INTEGER | TYPE_REAL | TYPE_TEXT)) != 0 {
        TYPE_INTEGER
      } else {
        0
      }) |
      (if (x & (TYPE_TEXT | TYPE_BLOB)) != 0 { TYPE_NULL } else { 0 }) |
      nulls
    "abs" =>
      (x & TYPE_INTEGER) |
      (if (x & (TYPE_REAL | TYPE_TEXT | TYPE_BLOB)) != 0 {
        TYPE_REAL
      } else {
        0
      }) |
      nulls
    "round" => TYPE_REAL | nulls
    "ceil" | "ceiling" | "floor" | "trunc" =>
      (x & (TYPE_INTEGER | TYPE_REAL)) |
      (if (x & TYPE_TEXT) != 0 {
        TYPE_INTEGER | TYPE_REAL | TYPE_NULL
      } else {
        0
      }) |
      (if (x & TYPE_BLOB) != 0 { TYPE_NULL } else { 0 }) |
      nulls
    "typeof"
    | "hex"
    | "quote"
    | "char"
    | "unistr_quote"
    | "concat"
    | "sqlite_version" => TYPE_TEXT
    "concat_ws" => TYPE_TEXT | (x & TYPE_NULL)
    "printf" | "format" =>
      TYPE_TEXT |
      (match args.get(0) {
        Some(Literal(Text(s))) if s != "" => 0
        _ => TYPE_NULL
      })
    "unhex" => TYPE_BLOB | TYPE_NULL
    "likely" | "unlikely" | "likelihood" => x
    "coalesce" | "ifnull" =>
      values |
      (if types.all(t => (t.mask & TYPE_NULL) != 0) { TYPE_NULL } else { 0 })
    "nullif" => x | TYPE_NULL
    // iif(c1, v1, c2, v2, ..., [else]): every value, and NULL without else.
    "iif" | "if" => {
      let mut mask = 0
      for i = 1; i < types.length(); i = i + 2 {
        mask = mask | types[i].mask
      }
      let n = types.length()
      mask | (if n % 2 == 1 && n > 1 { types[n - 1].mask } else { TYPE_NULL })
    }
    "min" | "max" => values | nulls
    "date" | "time" | "datetime" | "strftime" => TYPE_TEXT | TYPE_NULL
    "julianday" => TYPE_REAL | TYPE_NULL
    "unixepoch" => {
      // 'subsec' as the time value, or as any modifier, gives a REAL.
      let input = match args.get(0) {
        Some(Literal(Text(m))) => {
          let m = m.to_lower()
          m == "subsec" || m == "subsecond"
        }
        Some(Literal(Blob(_))) => true
        Some(Literal(_)) | None => false
        Some(_) => (types[0].mask & (TYPE_TEXT | TYPE_BLOB)) != 0
      }
      let subsec = input ||
        args
        .iter()
        .drop(1)
        .any(a => {
          match a {
            Literal(Text(m)) => {
              let m = m.to_lower()
              m == "subsec" || m == "subsecond"
            }
            _ => true
          }
        })
      TYPE_INTEGER | TYPE_NULL | (if subsec { TYPE_REAL } else { 0 })
    }
    "changes" | "last_insert_rowid" | "total_changes" | "random" => TYPE_INTEGER
    "randomblob" | "zeroblob" => TYPE_BLOB
    "json" => TYPE_TEXT | (x & TYPE_NULL)
    "json_valid" => TYPE_INTEGER | (x & TYPE_NULL)
    "json_quote" | "json_array" | "json_object" => TYPE_TEXT
    "json_extract" =>
      if args.length() == 2 {
        TYPE_INTEGER | TYPE_REAL | TYPE_TEXT | TYPE_NULL
      } else {
        TYPE_TEXT | TYPE_NULL
      }
    "json_type" | "json_patch" | "->" => TYPE_TEXT | TYPE_NULL
    "json_array_length" => TYPE_INTEGER | TYPE_NULL
    "json_set" | "json_insert" | "json_replace" | "json_remove" =>
      TYPE_TEXT | (x & TYPE_NULL)
    "->>" => TYPE_INTEGER | TYPE_REAL | TYPE_TEXT | TYPE_NULL
    "glob" | "like" => TYPE_INTEGER | nulls
    "in" => {
      if args.length() > 0 {
        for i in 1..<args.length() {
          self.note_compare(args[0], types[0], args[i], types[i], false)
        }
      }
      TYPE_INTEGER | nulls
    }
    "raise" => TYPE_NULL
    _ => TYPE_ANY
  }
  plain_type(mask)
}

///|
/// The types of a SELECT's result columns, in `selection_template` order.
fn Typing::selection(
  self : Typing,
  select : Selection,
  context : Evaluation,
) -> Array[SqlType] raise SqlError {
  let select = resolve_result_names(select, context)
  let base = self.source_context(select, context)
  let grouped = !select.groups.is_empty()
  let aggregated = grouped ||
    select.projections.any(p => aggregate(p.expression)) ||
    aggregate(select.having)
  // Without GROUP BY an aggregate returns one row for an empty input, whose
  // bare columns are NULL.
  let (outside, scope) = if aggregated && !grouped {
    (
      { ..base, row: base.row.map(b => self.nullable_binding(b)), },
      { plain: Some(base), grouped: false, },
    )
  } else {
    (base, { plain: None, grouped, })
  }
  let row_scope = { plain: None, grouped, }
  for source in select.sources {
    if !(FEATURE_JSON_TABLE && json_table_source(source)) {
      self.observe(source.on, base, row_scope)
    }
  }
  self.observe(select.predicate, base, row_scope)
  for g in select.groups {
    self.observe(g, base, row_scope)
  }
  let output : Array[SqlType] = []
  for p in select.projections {
    match p.expression {
      Star(q) =>
        for b in star_columns(q, outside.row) {
          let value = if q == "" {
            match unqualified_binding(b) {
              Some(u) => u.value
              None => b.value
            }
          } else {
            b.value
          }
          output.push(self.value_type(value))
        }
      e =>
        output.push(
          self.expression(e, outside, scope) catch {
            _ => any_type()
          },
        )
    }
  }
  self.observe(select.having, outside, scope)
  for o in select.orders {
    self.observe(ordering_expression(o.expression), outside, scope)
  }
  self.note_param(select.limit, TYPE_INTEGER)
  self.note_param(select.offset, TYPE_INTEGER)
  if select.compound is Some(arms) {
    for arm in arms {
      let types = self.selection(arm.1, { ..context, ctes: base.ctes, })
      for i, t in types {
        if i < output.length() {
          output[i] = { ..output[i], mask: output[i].mask | t.mask, }
        }
      }
    }
  }
  output
}

///|
fn Typing::projections(
  self : Typing,
  projections : Array[Projection],
  ctx : Evaluation,
) -> Array[SqlType] {
  let scope = { plain: None, grouped: true, }
  let output : Array[SqlType] = []
  for p in projections {
    match p.expression {
      Star(q) =>
        for b in star_columns(q, ctx.row) {
          output.push(self.value_type(b.value))
        }
      e => output.push(self.expression(e, ctx, scope) catch { _ => any_type() })
    }
  }
  output
}

///|
/// A parameter written into a column takes the column's classes; INSERT may
/// write NULL to the INTEGER PRIMARY KEY, which assigns a rowid.
fn Typing::note_column(
  self : Typing,
  e : Expr,
  table : Table,
  index : Int32,
  insert : Bool,
) -> Unit {
  let t = self.column_type(table, index)
  let ipk = insert && integer_primary(table) == index
  self.note_param(e, t.mask | (if ipk { TYPE_NULL } else { 0 }))
}

///|
fn Typing::setters(
  self : Typing,
  table : Table,
  setters : Array[(String, Expr)],
  ctx : Evaluation,
) -> Unit {
  let scope = { plain: None, grouped: true, }
  for setter in setters {
    let (name, e) = setter
    let key = identifier(name)
    let mut found = false
    for i, c in table.columns {
      if identifier(c.name) == key && e is Parameter(_) {
        self.note_column(e, table, i, false)
        found = true
      }
    }
    if !found {
      self.observe(e, ctx, scope)
    }
  }
}

///|
/// An INSERT SELECT parameter takes the classes of the column it fills: its
/// result column, after `*` expands, in every arm of a compound.
fn Typing::note_inserted(
  self : Typing,
  select : Selection,
  ctx : Evaluation,
  table : Table,
  columns : Array[Int32],
) -> Unit {
  let arms = [select]
  if select.compound is Some(rest) {
    for arm in rest {
      arms.push(arm.1)
    }
  }
  let stars = arms.any(arm => arm.projections.any(p => p.expression is Star(_)))
  // The arms see the CTEs of the first. Only the layout of each FROM row is
  // needed, not its ON clauses, which may name an AS name.
  let first = if stars {
    selection_source_context(select, ctx, conditions=false) catch {
      _ => return
    }
  } else {
    ctx
  }
  for i, arm in arms {
    let row = if !arm.projections.any(p => p.expression is Star(_)) {
      []
    } else if i == 0 {
      first.row
    } else {
      selection_source_context(
        arm,
        { ..ctx, ctes: first.ctes, },
        conditions=false,
      ).row catch {
        _ => continue
      }
    }
    let offsets = projection_offsets(arm.projections, row)
    for k, p in arm.projections {
      let at = offsets[k]
      if at < columns.length() && columns[at] >= 0 {
        self.note_column(p.expression, table, columns[at], true)
      }
    }
  }
}

///|
/// The result columns of the PRAGMAs a catalog may read, in the order of
/// `prepared_names`, as SQLite's pragma.c fills them. A column name is NULL
/// for the rowid and expression keys of `index_info` / `index_xinfo`, a
/// default and a foreign key target column may be absent, and
/// `foreign_key_check` has no rowid for a WITHOUT ROWID child.
fn pragma_types(name : String) -> Array[SqlType] {
  let i = plain_type(TYPE_INTEGER)
  let t = plain_type(TYPE_TEXT)
  let maybe = plain_type(TYPE_TEXT | TYPE_NULL)
  match name {
    "index_list" => [i, t, i, t, i]
    "index_info" => [i, i, maybe]
    "index_xinfo" => [i, i, maybe, i, t, i]
    "table_info" => [i, t, t, i, maybe, i]
    "table_xinfo" => [i, t, t, i, maybe, i, i]
    "foreign_key_list" => [i, i, t, t, maybe, t, t, t]
    "foreign_key_check" => [t, plain_type(TYPE_INTEGER | TYPE_NULL), t, i]
    "encoding" | "journal_mode" => [t]
    "recursive_triggers"
    | "foreign_keys"
    | "defer_foreign_keys"
    | "schema_version"
    | "user_version" => [i]
    _ => []
  }
}

///|
/// The kind and result column types of a catalog statement.
fn Typing::statement(
  self : Typing,
  store : Store,
  statement : DataStatement,
) -> (String, Array[SqlType]) raise SqlError {
  let params = Array::make(self.params.length(), Value::Null)
  let scope = { plain: None, grouped: true, }
  match statement {
    PreparedTransaction(_, _) => ("transaction", [])
    PreparedPragma(name, _) => ("pragma", pragma_types(name))
    PreparedSelect(select) =>
      ("select", self.selection(select, evaluation(store, params, [])))
    PreparedInsert(insertion) => {
      let table = dml_table(store, insertion.table)
      let columns = if insertion.columns.is_empty() {
        insert_columns(table)
      } else {
        let indexes : Array[Int32] = []
        for name in insertion.columns {
          indexes.push(insertion_column(table, name))
        }
        indexes
      }
      let empty = evaluation(store, params, [])
      for row in insertion.values {
        for k, value in row {
          if value is Parameter(_) && k < columns.length() && columns[k] >= 0 {
            self.note_column(value, table, columns[k], true)
          } else {
            self.observe(value, empty, scope)
          }
        }
      }
      if insertion.selection is Some(select) {
        ignore(self.selection(select, empty)) catch {
          _ => ()
        }
        self.note_inserted(select, empty, table, columns)
      }
      let row = self.table_row(table, table.name)
      let excluded = self.table_row(table, "excluded")
      self.setters(
        table,
        insertion.updates,
        evaluation(store, params, row + excluded),
      )
      self.observe(
        insertion.predicate,
        evaluation(store, params, row + excluded),
        scope,
      )
      (
        "insert",
        self.projections(insertion.returning, evaluation(store, params, row)),
      )
    }
    PreparedUpdate(name, setters, predicate, returning) => {
      let table = dml_table(store, name)
      let row = self.table_row(table, table.name)
      let returning_context = evaluation(store, params, row)
      if FEATURE_UPDATE_FROM && update_from_expression(predicate) {
        // SET and WHERE read the target, under its alias, joined to FROM.
        let (_, inner) = update_with_parts(predicate)
        guard inner
          is Call(
            "$update-from",
            [Literal(Text(qualifier)), ScalarSelect(source)],
          ) else {
          fail("invalid UPDATE FROM metadata")
        }
        let base = self.source_context(source, evaluation(store, params, []))
        let joined = {
          ..base,
          row: row.map(b => { ..b, qualifier, }) + base.row,
        }
        self.setters(table, setters, joined)
        // ON reads the FROM sources, as in SELECT, not the UPDATE target.
        for from in source.sources {
          if !(FEATURE_JSON_TABLE && json_table_source(from)) {
            self.observe(from.on, base, scope)
          }
        }
        self.observe(source.predicate, joined, scope)
        return ("update", self.projections(returning, returning_context))
      }
      let (target_alias, condition) = update_target(predicate)
      let context = if target_alias == "" {
        returning_context
      } else {
        evaluation(
          store,
          params,
          row.map(b => { ..b, qualifier: target_alias, }),
        )
      }
      self.setters(table, setters, context)
      self.observe(condition, context, scope)
      ("update", self.projections(returning, returning_context))
    }
    PreparedDelete(name, predicate, returning) => {
      let table = dml_table(store, name)
      let context = evaluation(store, params, self.table_row(table, name))
      self.observe(predicate, context, scope)
      ("delete", self.projections(returning, context))
    }
  }
}

///|
fn type_names(mask : Int32) -> Json {
  let names : Array[Json] = []
  for
    pair in [
      (TYPE_INTEGER, "integer"),
      (TYPE_REAL, "real"),
      (TYPE_TEXT, "text"),
      (TYPE_BLOB, "blob"),
    ] {
    if (mask & pair.0) != 0 {
      names.push(Json::string(pair.1))
    }
  }
  Json::array(names)
}

///|
fn type_json(name : Json, t : SqlType) -> Json {
  let fields : Map[String, Json] = {
    "name": name,
    "types": type_names(t.mask),
    "nullable": Json::boolean((t.mask & TYPE_NULL) != 0),
  }
  if t.origin is Some(origin) {
    fields["table"] = Json::string(origin.table)
    fields["column"] = Json::string(origin.column)
    fields["declared"] = match origin.declared {
      Some(d) => Json::string(d)
      None => Json::null()
    }
  }
  Json::object(fields)
}

///|
#derive(FromJson)
priv struct DescribeInput {
  schema : Array[String]
  queries : Array[QueryInput]
  types : String?
}

///|
/// The parameter and result column types of each catalog query, against the
/// catalog's DDL. `types` is "declared" (default: trust declared column types)
/// or "sound" (only what SQLite enforces). A query SQLike cannot prepare
/// carries its error instead.
pub fn describe_program(request : String) -> String {
  try {
    guard request.length() <= 1048576 else {
      fail("compiler input resource limit")
    }
    let input : DescribeInput = @json.from_json(@json.parse(request))
    let mode = input.types.unwrap_or("declared")
    guard mode == "declared" || mode == "sound" else {
      fail("describe types must be declared or sound")
    }
    let db = catalog_database(input.schema)
    let queries : Array[Json] = []
    for query in input.queries {
      queries.push(
        try {
          let parser = lex(query.sql)
          let statement = catalog_statement(parse_statement(parser))
          let names = prepared_names(db.store, statement, parser.parameter)
          let typing : Typing = {
            sound: mode == "sound",
            types: [],
            params: Array::make(parser.parameter, 0),
          }
          let (kind, columns) = typing.statement(db.store, statement) catch {
            _ => ("", [])
          }
          let kind = if kind == "" {
            match statement {
              PreparedSelect(_) => "select"
              PreparedInsert(_) => "insert"
              PreparedUpdate(_, _, _, _) => "update"
              PreparedDelete(_, _, _) => "delete"
              PreparedPragma(_, _) => "pragma"
              PreparedTransaction(_, _) => "transaction"
            }
          } else {
            kind
          }
          let output : Array[Json] = []
          for i, name in names {
            output.push(
              type_json(
                Json::string(name),
                if columns.length() == names.length() {
                  columns[i]
                } else {
                  any_type()
                },
              ),
            )
          }
          let labels : Array[Json] = Array::make(parser.parameter, Json::null())
          for label, index in parser.parameter_names {
            if index >= 0 && index < labels.length() {
              labels[index] = Json::string(label)
            }
          }
          let parameters : Array[Json] = []
          for i, mask in typing.params {
            let t = plain_type(if mask == 0 { TYPE_ANY } else { mask })
            let entry = type_json(labels[i], t)
            if entry is Object(fields) {
              fields["index"] = Json::number((i + 1).to_double())
            }
            parameters.push(entry)
          }
          (
            {
              "name": query.name,
              "kind": kind,
              "parameters": Json::array(parameters),
              "columns": Json::array(output),
            } : Json)
        } catch {
          error =>
            (
              {
                "name": query.name,
                "error": match error {
                  SqlError(message) | TriggerAbort(message) => message
                  TriggerIgnore => "RAISE(IGNORE) escaped its trigger frame"
                },
              } : Json)
        },
      )
    }
    (
      {
        "format": "sqlike-describe@1",
        "types": mode,
        "queries": Json::array(queries),
      } : Json).stringify()
  } catch {
    error =>
      (
        {
          "error": match error {
            SqlError(message) => message
            SqliteError(msg=message, ..) => message
            _ => error.to_string()
          },
        } : Json).stringify()
  }
}
