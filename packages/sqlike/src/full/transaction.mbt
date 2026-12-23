///|
priv struct TransactionFrame {
  name : String
  store : Store
}

///|
priv struct TransactionRuntime {
  frames : Array[TransactionFrame]
  mut explicit : Bool
  // SQLite's foreign key counters (`OP_FkCounter`): the violations the
  // statement added to its immediate keys (`nFkConstraint`), those of the
  // deferred keys (`nDeferredCons`) and those `defer_foreign_keys` deferred
  // (`nDeferredImmCons`). A savepoint keeps the deferred ones.
  mut foreign_statement : Int
  mut foreign_deferred : Int
  mut foreign_deferred_immediate : Int
}

///|
fn transaction_runtime() -> TransactionRuntime {
  {
    frames: [],
    explicit: false,
    foreign_statement: 0,
    foreign_deferred: 0,
    foreign_deferred_immediate: 0,
  }
}

///|
/// SQLite fails a COMMIT, and a statement outside a transaction, while the
/// deferred counters do not sum to zero (`sqlite3VdbeCheckFkDeferred`), also
/// below zero.
fn foreign_check_deferred(store : Store) -> Unit raise SqlError {
  let tx = store.transactions
  if FEATURE_FOREIGN_KEYS &&
    tx.foreign_deferred + tx.foreign_deferred_immediate != 0 {
    fail("FOREIGN KEY constraint failed")
  }
}

///|
fn foreign_reset_deferred(store : Store) -> Unit {
  store.transactions.foreign_deferred = 0
  store.transactions.foreign_deferred_immediate = 0
}

///|
pub fn database_autocommit(db : Database) -> Bool {
  db.store.transactions.frames.is_empty()
}

///|
/// Rollback restores schema/data/dirty edits, retaining connection-local counters.
fn restore_transaction(store : Store, state : Store) -> Unit {
  schema_hash_rollback(store, state)
  let copy = copy_store(state)
  store.tables.clear()
  for table in copy.tables {
    store.tables.push(table)
  }
  store.objects.clear()
  for object in copy.objects {
    store.objects.push(object)
  }
  store.cookie = copy.cookie
  store.user_version = copy.user_version
  store.encoding = copy.encoding
  store.dirty = copy.dirty
  store.indexes.clear()
  store.index_probes.clear()
  store.scan_plans.clear()
  store.primary_indexes.clear()
  store.triggers.programs.clear()
  store.triggers.foreign_buckets.clear()
  // The deferred counters the savepoint saw (`Savepoint.nDeferredCons`).
  store.transactions.foreign_deferred = state.transactions.foreign_deferred
  store.transactions.foreign_deferred_immediate = state.transactions.foreign_deferred_immediate
}

///|
fn execute_transaction(
  store : Store,
  op : String,
  name : String,
) -> Array[Environment] raise SqlError {
  guard store.triggers.active.is_empty() else {
    fail("transaction control inside trigger")
  }
  let tx = store.transactions
  if op == "begin" || op == "savepoint" {
    if op == "begin" {
      guard tx.frames.is_empty() else {
        fail("cannot start a transaction within a transaction")
      }
    }
    guard tx.frames.length() < 1000 else { fail("savepoint resource limit") }
    let saved = copy_store(store)
    if tx.frames.is_empty() {
      tx.explicit = op == "begin"
    }
    tx.frames.push({
      name: if op == "begin" {
        ""
      } else {
        identifier(name)
      },
      store: saved,
    })
  } else if op == "commit" || op == "rollback" {
    guard !tx.frames.is_empty() else {
      fail("cannot " + op + " - no transaction is active")
    }
    if op == "commit" {
      foreign_check_deferred(store)
    } else {
      restore_transaction(store, tx.frames[0].store)
    }
    foreign_reset_deferred(store)
    schema_hash_commit(store)
    tx.frames.clear()
    tx.explicit = false
    store.deferred = false
  } else {
    let mut index = tx.frames.length() - 1
    while index >= 0 && tx.frames[index].name != identifier(name) {
      index -= 1
    }
    guard index >= 0 else { fail("no such savepoint: " + name) }
    if op == "rollback to" {
      restore_transaction(store, tx.frames[index].store)
      while tx.frames.length() > index + 1 {
        ignore(tx.frames.pop())
      }
    } else {
      if index == 0 && !tx.explicit {
        foreign_check_deferred(store)
      }
      while tx.frames.length() > index {
        ignore(tx.frames.pop())
      }
      if tx.frames.is_empty() {
        store.deferred = false
        tx.explicit = false
        foreign_reset_deferred(store)
        schema_hash_commit(store)
      }
    }
  }
  []
}
