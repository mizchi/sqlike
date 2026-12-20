///|
/// SQLite keeps the tables, views and `sqlite_sequence` of a schema in a hash
/// table (`hash.c`), and an unqualified `PRAGMA foreign_key_check` visits the
/// tables in its iteration order. This replays that table as a 64-bit build
/// with an exact allocator lays it out: 16-byte buckets, at most 64 of them
/// under the default 1024-byte `SQLITE_MALLOC_SOFT_LIMIT`. Derived state; it
/// is rebuilt from `records` wherever SQLite reloads the schema.
priv struct SchemaHash {
  // Names in iteration order, and their hashes. The elements of a bucket are
  // contiguous and its chain starts at the first of them.
  order : Array[String]
  codes : Array[Int32]
  mut size : Int32
  // Table-like schema records in creation (rowid) order, without
  // `sqlite_master`, which a load inserts first.
  records : Array[String]
  // Loads so far, to tell whether a failed statement reloaded the schema.
  mut loads : Int32
  // `DBFLAG_SchemaChange`: the open transaction ran a schema statement, so
  // ROLLBACK and ROLLBACK TO reload the schema. A commit clears it.
  mut changed : Bool
}

///|
fn same_name(a : String, b : String) -> Bool {
  identifier(a) == identifier(b)
}

///|
fn has_name(names : Array[String], name : String) -> Bool {
  names.any(n => same_name(n, name))
}

///|
/// `insertElement`: before the first element of its bucket, else first.
fn SchemaHash::place(self : SchemaHash, name : String, code : Int32) -> Unit {
  let mut at = 0
  if self.size > 0 {
    let size = self.size.reinterpret_as_uint()
    for i, c in self.codes {
      if c.reinterpret_as_uint() % size == code.reinterpret_as_uint() % size {
        at = i
        break
      }
    }
  }
  self.order.insert(at, name)
  self.codes.insert(at, code)
}

///|
/// `sqlite3HashInsert` of a new key, with `rehash` to at most 64 buckets.
fn SchemaHash::insert(self : SchemaHash, name : String) -> Unit {
  let mut code = 0U
  for b in @utf8.encode(name) {
    code = (code + (b.to_int().reinterpret_as_uint() & 0xdfU)) * 0x9e3779b1U
  }
  let count = self.order.length() + 1
  if count >= 5 && count > 2 * self.size {
    let size = if count * 3 > 64 { 64 } else { count * 3 }
    if size != self.size {
      self.size = size
      let order = self.order.copy()
      let codes = self.codes.copy()
      self.order.clear()
      self.codes.clear()
      for i, n in order {
        self.place(n, codes[i])
      }
    }
  }
  self.place(name, code.reinterpret_as_int())
}

///|
/// `removeElement`; an emptied table drops its buckets.
fn SchemaHash::remove(self : SchemaHash, name : String) -> Unit {
  guard self.order.search_by(n => same_name(n, name)) is Some(i) else { return }
  ignore(self.order.remove(i))
  ignore(self.codes.remove(i))
  if self.order.is_empty() {
    self.size = 0
  }
}

///|
/// `sqlite3InitOne`: `sqlite_master`, then each record in rowid order.
fn SchemaHash::load(self : SchemaHash) -> Unit {
  self.order.clear()
  self.codes.clear()
  self.size = 0
  self.loads += 1
  self.insert("sqlite_master")
  for name in self.records {
    self.insert(name)
  }
}

///|
fn SchemaHash::copy(self : SchemaHash) -> SchemaHash {
  {
    order: self.order.copy(),
    codes: self.codes.copy(),
    size: self.size,
    records: self.records.copy(),
    loads: self.loads,
    changed: self.changed,
  }
}

///|
fn schema_hash_of(records : Array[String]) -> SchemaHash {
  let hash = {
    order: [],
    codes: [],
    size: 0,
    records,
    loads: 0,
    changed: false,
  }
  hash.load()
  hash
}

///|
/// The record order of a schema whose history is unknown (a restored image or
/// compiled catalog): tables as stored, `sqlite_sequence` after the first
/// AUTOINCREMENT table, then views. SQLike does not keep the rowids of schema
/// records, so a view created between tables reads as created after them.
fn schema_records(store : Store) -> Array[String] {
  let records : Array[String] = []
  let mut sequence = store.tables.any(t => same_name(t.name, "sqlite_sequence"))
  for table in store.tables {
    records.push(table.name)
    if table.autoincrement && !sequence {
      records.push("sqlite_sequence")
      sequence = true
    }
  }
  for object in store.objects {
    if object.kind == "view" {
      records.push(object.name)
    }
  }
  records
}

///|
fn store_schema_hash(store : Store) -> SchemaHash {
  match store.schema_hash {
    Some(hash) => hash
    None => {
      let hash = schema_hash_of(schema_records(store))
      store.schema_hash = Some(hash)
      hash
    }
  }
}

///|
/// After a schema statement: insert what it created (an AUTOINCREMENT table's
/// `sqlite_sequence` first, then the table, as SQLite parses them), remove what
/// it dropped, and reload after ALTER TABLE as `renameReloadSchema` does.
fn schema_hash_update(
  store : Store,
  reload~ : Bool = false,
  renamed~ : (String, String)? = None,
) -> Unit {
  if !FEATURE_FOREIGN_KEYS {
    return
  }
  let hash = store_schema_hash(store)
  if !store.transactions.frames.is_empty() {
    hash.changed = true
  }
  let records = hash.records
  if renamed is Some((from, to)) {
    for i, name in records {
      if same_name(name, from) {
        records[i] = to
      }
    }
  }
  let current = schema_records(store)
  for name in records.copy() {
    if !same_name(name, "sqlite_sequence") && !has_name(current, name) {
      ignore(
        records.remove(records.search_by(r => same_name(r, name)).unwrap()),
      )
      if !reload {
        hash.remove(name)
      }
    }
  }
  for name in current {
    if has_name(records, name) {
      continue
    }
    let sequence = !has_name(records, "sqlite_sequence") &&
      store.tables.any(t => t.autoincrement && same_name(t.name, name))
    if !reload {
      if sequence {
        hash.insert("sqlite_sequence")
      }
      hash.insert(name)
    }
    records.push(name)
    if sequence {
      records.push("sqlite_sequence")
    }
  }
  if reload {
    hash.load()
  }
}

///|
/// ALTER TABLE has rewritten `sqlite_master` and reloaded the schema
/// (`renameReloadSchema`): a failure from here on leaves it reloaded, and in a
/// transaction it counts as a schema change.
fn schema_hash_rewritten(store : Store) -> Unit {
  if !FEATURE_FOREIGN_KEYS {
    return
  }
  let hash = store_schema_hash(store)
  hash.load()
  if !store.transactions.frames.is_empty() {
    hash.changed = true
  }
}

///|
/// ROLLBACK and ROLLBACK TO restore the schema of `state`. SQLite reloads it
/// when the transaction changed the schema; otherwise the hash stays as it is,
/// including a reload a failed statement caused.
fn schema_hash_rollback(store : Store, state : Store) -> Unit {
  if !FEATURE_FOREIGN_KEYS {
    return
  }
  guard store.schema_hash is Some(hash) && hash.changed else { return }
  let records = match state.schema_hash {
    Some(saved) => saved.records.copy()
    None => schema_records(state)
  }
  hash.records.clear()
  hash.records.append(records)
  hash.load()
}

///|
/// A commit ends the transaction's schema change.
fn schema_hash_commit(store : Store) -> Unit {
  if store.schema_hash is Some(hash) {
    hash.changed = false
  }
}

///|
/// A failed statement restores `previous`, but a reload it caused stays: an
/// ALTER TABLE that fails after `schema_hash_rewritten`.
fn schema_hash_failed(previous : Store, failed : Store) -> Unit {
  if !FEATURE_FOREIGN_KEYS {
    return
  }
  // A hash made lazily for the failed statement starts with one load.
  guard failed.schema_hash is Some(after) &&
    after.loads > previous.schema_hash.map(h => h.loads).unwrap_or(1) else {
    return
  }
  let before = store_schema_hash(previous)
  before.load()
  before.changed = before.changed || after.changed
}

///|
/// The tables an unqualified `PRAGMA foreign_key_check` visits, in order.
fn schema_hash_tables(store : Store) -> Array[Table] {
  let order = store_schema_hash(store).order
  let tables = order.filter_map(name => {
    store.tables
    .search_by(t => same_name(t.name, name))
    .map(i => store.tables[i])
  })
  for table in store.tables {
    if !has_name(order, table.name) {
      tables.push(table)
    }
  }
  tables
}
