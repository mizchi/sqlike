///|
/// What where.c reads of an `Index`.
priv struct PlanIndex {
  /// The cache key of its entries.
  name : String
  /// 0 the rowid (where.c's `sPk`), 1 a WITHOUT ROWID PRIMARY KEY, 2 other.
  kind : Int32
  /// SQLITE_IDXTYPE_PRIMARYKEY: made by a PRIMARY KEY constraint.
  primary : Bool
  /// `aiColumn`: -1 the rowid, an INTEGER PRIMARY KEY read as the rowid.
  columns : Array[Int32]
  /// `aiColumn` as stored: an INTEGER PRIMARY KEY keeps its column number.
  raw_columns : Array[Int32]
  collations : Array[String]
  descending : Array[Bool]
  key_count : Int32
  unique : Bool
  uniq_not_null : Bool
  /// `aiRowLogEst`, zero past the key as allocated; reads past it give up.
  rows : Array[Int32]
  width : Int32
  covering : Bool
  /// `colNotIdxed` per table column.
  not_indexed : Array[Bool]
  /// The order of its entries, for the rows of a scan.
  fields : Array[IndexField]
}

///|
/// `aCol[i].notNull`: declared NOT NULL, or a WITHOUT ROWID PRIMARY KEY column.
fn plan_column_not_null(table : Table, column : Int32) -> Bool {
  let col = table.columns[column]
  col.not_null || (table.without_rowid && col.primary > 0)
}

///|
/// `sqlite3DefaultRowEst` over `length` entries.
fn plan_default_rows(
  key_count : Int32,
  unique : Bool,
  length : Int32,
) -> Array[Int32] {
  let defaults = [33, 32, 30, 28, 26]
  let rows = Array::make(length, 0)
  rows[0] = 200
  for i in 1..<=key_count {
    rows[i] = if i <= defaults.length() { defaults[i - 1] } else { 23 }
  }
  if unique {
    rows[key_count] = 0
  }
  rows
}

///|
/// The indexes of `table` in the order whereLoopAddBtree probes them: the rowid,
/// then `pTab->pIndex`, which holds each index ahead of those created before
/// it. Raises where the planner would need what it does not model.
fn plan_indexes(
  store : Store,
  table : Table,
) -> Array[PlanIndex] raise SqlError {
  guard table.columns.length() < 63 else { fail("wide table") }
  guard !table.columns.any(generated_column) else { fail("generated column") }
  let ipk = integer_primary(table)
  let primary = primary_key(table)
  let directions = primary_directions(table)
  let width_of = (columns : Array[Int32]) => plan_index_width(table, columns)
  let indexes : Array[PlanIndex] = []
  if !table.without_rowid {
    indexes.push({
      name: "",
      kind: 0,
      primary: false,
      columns: [-1],
      raw_columns: [-1],
      collations: ["binary"],
      descending: [false],
      key_count: 1,
      unique: true,
      uniq_not_null: false,
      rows: [200, 0],
      width: 3,
      covering: false,
      not_indexed: table.columns.map(_ => true),
      fields: [],
    })
  }
  let declared : Array[(MetadataIndex, Bool)] = []
  for index in implicit_indexes(table) {
    declared.push((index, false))
  }
  for object in store.objects {
    if object.kind == "index" &&
      identifier(object.table) == identifier(table.name) {
      guard object.index_predicate is None else { fail("partial index") }
      declared.push((declared_index(table, object), true))
    }
  }
  declared.rev_in_place()
  for entry in declared {
    let (index, explicit) = entry
    let keys = index.fields
    for i, key in keys {
      guard key.column >= 0 else { fail("expression index") }
      for j in 0..<i {
        guard keys[j].column != key.column else {
          fail("repeated index column")
        }
      }
    }
    let pk = index.origin == "pk"
    let key_count = keys.length()
    let raw = keys.map(k => k.column)
    let collations = keys.map(k => k.collation)
    let descending = keys.map(k => k.descending)
    let fields = keys.copy()
    let length = if table.without_rowid {
      if pk {
        for i, column in table.columns {
          if !raw.contains(i) {
            raw.push(i)
            collations.push(column.collation)
            descending.push(false)
          }
        }
        key_count + 1
      } else {
        let before = key_count + 1
        for k, column in primary {
          let collation = table.columns[column].collation
          let dup = keys.any(f => f.column == column && f.collation == collation)
          if !dup {
            raw.push(column)
            collations.push(collation)
            descending.push(explicit && directions[k])
            fields.push({
              column,
              collation,
              descending: explicit && directions[k],
            })
          }
        }
        if explicit {
          raw.length() + 1
        } else if raw.length() > before {
          raw.length()
        } else {
          before + 1
        }
      }
    } else {
      raw.push(-1)
      collations.push("binary")
      descending.push(false)
      raw.length() + 1
    }
    let columns = raw.map(c => if c >= 0 && c == ipk { -1 } else { c })
    let uniq_not_null = index.unique &&
      (
        (pk && table.without_rowid) ||
        keys.all(k => {
          k.column == ipk ||
          (if explicit {
            plan_column_not_null(table, k.column)
          } else {
            table.columns[k.column].not_null
          })
        })
      )
    // `colNotIdxed`: a UNIQUE constraint of a WITHOUT ROWID table keeps the
    // set of its key, computed before the key gained the PRIMARY KEY columns.
    let counted = if table.without_rowid && !pk && !explicit {
      raw[:key_count].to_owned()
    } else {
      raw
    }
    let not_indexed = table.columns.mapi((i, _) => !counted.contains(i))
    let covering = if pk && table.without_rowid {
      true
    } else if explicit && raw.length() >= table.columns.length() {
      table.columns.mapi((i, _) => i).all(i => i == ipk || raw.contains(i))
    } else {
      false
    }
    indexes.push({
      name: plan_index_key(index.name),
      kind: if pk && table.without_rowid {
        1
      } else {
        2
      },
      primary: pk,
      columns,
      raw_columns: raw,
      collations,
      descending,
      key_count,
      unique: index.unique,
      uniq_not_null,
      rows: plan_default_rows(key_count, index.unique, length),
      width: width_of(raw),
      covering,
      not_indexed,
      fields,
    })
  }
  indexes
}
