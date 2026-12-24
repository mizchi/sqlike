///|
/// An index of a table as SQLite declares it: PRAGMA index_list and the scan
/// planner (scan_plan_index.mbt) read it.
priv struct MetadataIndex {
  name : String
  unique : Bool
  origin : String
  partial : Bool
  fields : Array[IndexField]
}

///|
/// The indexes the PRIMARY KEY and UNIQUE constraints of `table` make, in the
/// order SQLite creates them.
fn implicit_indexes(table : Table) -> Array[MetadataIndex] raise SqlError {
  let primary = primary_key(table)
  let keys = table.unique_keys.copy()
  let ipk = integer_primary(table) >= 0
  // The parser appends the PRIMARY KEY constraint last. SQLite creates its
  // index in order of appearance (`table_primary_slot`), or last for a WITHOUT
  // ROWID INTEGER key, as `unique_indexes` orders them.
  if !primary.is_empty() && keys.last() == Some(primary) {
    ignore(keys.pop())
    if !ipk {
      let slot = if primary_index_last(table) || keys.all(k => k == primary) {
        keys.length()
      } else {
        table_primary_slot(table)
      }
      guard slot >= 0 && slot <= keys.length() else {
        fail(
          "unsupported implicit index metadata: rebuild with declaration metadata",
        )
      }
      keys.insert(slot, primary)
    }
  }
  let distinct : Array[Array[Int32]] = []
  for key in keys {
    if !distinct.any(k => k == key) {
      distinct.push(key)
    }
  }
  distinct.mapi((i, key) => {
    let pk = !ipk && key == primary
    {
      name: "sqlite_autoindex_" + table.name + "_" + (i + 1).to_string(),
      unique: true,
      origin: if pk {
        "pk"
      } else {
        "u"
      },
      partial: false,
      fields: if pk {
        primary_fields(table)
      } else {
        key.map(column => {
          column,
          collation: table.columns[column].collation,
          descending: false,
        })
      },
    }
  })
}

///|
/// The index a CREATE INDEX makes.
fn declared_index(
  table : Table,
  object : SchemaObject,
) -> MetadataIndex raise SqlError {
  {
    name: object.name,
    unique: object.unique,
    origin: "c",
    partial: object.index_predicate is Some(_),
    fields: index_keys(table, object).map(k => {
      column: k.column,
      collation: k.collation,
      descending: k.descending,
    }),
  }
}
