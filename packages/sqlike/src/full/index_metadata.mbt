///|
fn index_metadata_rows(
  table : Table,
  index : MetadataIndex,
  wide : Bool,
) -> Array[Environment] {
  let fields = index.fields.copy()
  let keys = fields.length()
  if wide {
    if table.without_rowid {
      // A CREATE INDEX copies the key's directions to the key columns it
      // appends; the UNIQUE constraints of a CREATE TABLE append them
      // ascending.
      let directions = primary_directions(table)
      let columns = if index.origin == "pk" {
        table.columns.mapi((i, _) => i)
      } else {
        primary_key(table)
      }
      for k, column in columns {
        let collation = table.columns[column].collation
        if !fields.any(f => f.column == column && f.collation == collation) {
          fields.push({
            column,
            collation,
            descending: index.origin == "c" && directions[k],
          })
        }
      }
    } else {
      fields.push({ column: -1, collation: "binary", descending: false, })
    }
  }
  fields.mapi((i, f) => {
    let row = [
      binding("seqno", Integer(i.to_int64())),
      binding("cid", Integer(f.column.to_int64())),
      binding(
        "name",
        if f.column >= 0 {
          Text(table.columns[f.column].name)
        } else {
          Null
        },
      ),
    ]
    if wide {
      row.push(binding("desc", boolean(f.descending)))
      row.push(
        binding(
          "coll",
          Text(
            match f.collation {
              "nocase" => "NOCASE"
              "rtrim" => "RTRIM"
              _ => "BINARY"
            },
          ),
        ),
      )
      row.push(binding("key", boolean(i < keys)))
    }
    row
  })
}

///|
fn index_metadata(
  store : Store,
  pragma : String,
  name : String,
) -> Array[Environment] raise SqlError {
  let lookup = identifier(name)
  if pragma == "index_list" {
    let found = store.tables.filter(t => identifier(t.name) == lookup)
    if found.is_empty() {
      return []
    }
    let table = found[0]
    let indexes : Array[MetadataIndex] = []
    for i = store.objects.length() - 1; i >= 0; i = i - 1 {
      let object = store.objects[i]
      if object.kind == "index" && identifier(object.table) == lookup {
        indexes.push(declared_index(table, object))
      }
    }
    let implicit = implicit_indexes(table)
    for i = implicit.length() - 1; i >= 0; i = i - 1 {
      indexes.push(implicit[i])
    }
    return indexes.mapi((i, index) => {
      [
        binding("seq", Integer(i.to_int64())),
        binding("name", Text(index.name)),
        binding("unique", boolean(index.unique)),
        binding("origin", Text(index.origin)),
        binding("partial", boolean(index.partial)),
      ]
    })
  }
  for object in store.objects {
    if object.kind == "index" && identifier(object.name) == lookup {
      let table = get_table(store, object.table)
      return index_metadata_rows(
        table,
        declared_index(table, object),
        pragma == "index_xinfo",
      )
    }
  }
  for table in store.tables {
    if (table.without_rowid && identifier(table.name) == lookup) ||
      lookup.has_prefix("sqlite_autoindex_" + identifier(table.name) + "_") {
      for index in implicit_indexes(table) {
        if identifier(index.name) == lookup ||
          (
            table.without_rowid &&
            identifier(table.name) == lookup &&
            index.origin == "pk"
          ) {
          return index_metadata_rows(table, index, pragma == "index_xinfo")
        }
      }
    }
  }
  []
}
