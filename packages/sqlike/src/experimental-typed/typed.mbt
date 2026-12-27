///|
/// Optional JS-only experiment. No default runtime or npm entry imports this.
#external
pub type NativeValue

///|
extern "js" fn null_value() -> NativeValue =
  #| () => null

///|
extern "js" fn integer_value(n : BigInt) -> NativeValue =
  #| n => n

///|
extern "js" fn real_value(n : Double) -> NativeValue =
  #| n => n

///|
extern "js" fn text_value(s : String) -> NativeValue =
  #| s => s

///|
extern "js" fn blob_value(b : Bytes) -> NativeValue =
  #| b => new Uint8Array(b)

///|
fn array_value(a : FixedArray[NativeValue]) -> NativeValue = "%identity"

///|
extern "js" fn failure(message : String) -> NativeValue =
  #| message => { throw new Error(message) }

///|
pub fn open() -> @sqlike.Database {
  @sqlike.database_open()
}

///|
pub fn exec(db : @sqlike.Database, sql : String, bindings : String) -> String {
  @sqlike.database_exec(db, sql, bindings, false)
}

///|
pub fn restore(db : @sqlike.Database, image : String) -> String {
  @sqlike.database_restore(db, image)
}

///|
pub fn snapshot(db : @sqlike.Database) -> String {
  @sqlike.database_dump(db)
}

///|
pub fn set_clock(db : @sqlike.Database, millis : String) -> String {
  @sqlike.database_set_clock(db, millis)
}

///|
pub fn prepare(db : @sqlike.Database, sql : String) -> @sqlike.SqlPrepared {
  @sqlike.database_prepare(db, sql)
}

///|
pub fn values(query : @sqlike.SqlPrepared, bindings : String) -> NativeValue {
  native_result(@sqlike.query_prepared_values(query, bindings))
}

///|
/// Shared by optional JS adapters; not a default runtime or JS export.
pub fn native_result(
  result : Result[Array[Array[@sqlike.Value]], String],
) -> NativeValue {
  match result {
    Err(message) => failure(message)
    Ok(rows) => {
      let rows = rows.map(row => {
        let row = row.map(value => {
          match value {
            Null => null_value()
            Integer(n) => integer_value(@bigint.BigInt::from_int64(n))
            Real(n) => real_value(n)
            Text(s) => text_value(s)
            Blob(b) => blob_value(b)
          }
        })
        array_value(FixedArray::from_array(row[:]))
      })
      array_value(FixedArray::from_array(rows[:]))
    }
  }
}

///|
/// The JS boundary admits only the public Value union, never MoonBit enums.
extern "js" fn binding_array(value : NativeValue) -> Bool =
  #| value => Array.isArray(value)

///|
extern "js" fn binding_kind(value : NativeValue) -> Int32 =
  #| v => v === null ? 0 : typeof v === 'bigint' ? 1 : typeof v === 'number' ? 2 : typeof v === 'string' && v.isWellFormed() ? 3 : v instanceof Uint8Array ? 4 : 5

///|
fn binding_items(value : NativeValue) -> FixedArray[NativeValue] = "%identity"

///|
fn binding_integer(value : NativeValue) -> BigInt = "%identity"

///|
fn binding_real(value : NativeValue) -> Double = "%identity"

///|
fn binding_text(value : NativeValue) -> String = "%identity"

///|
fn binding_blob(value : NativeValue) -> Bytes = "%identity"

///|
/// Throw a JS Error for bindings `typed_bindings` rejected.
pub extern "js" fn binding_error(message : String) -> NativeValue =
  #| message => { throw new Error(message) }

///|
extern "js" fn execution_error(json : String) -> NativeValue =
  #| json => { const r = JSON.parse(json); const e = new Error(r.error); if (r.code) e.code = r.code; throw e }

///|
extern "js" fn execution_result(
  names : FixedArray[String],
  rows : NativeValue,
  read_only : Bool,
  changes : Int32,
) -> NativeValue =
  #| (names, rows, readonly, changes) => ({ names, rows, readonly, changes })

///|
/// Read a JS array of public values. Shared by the typed AOT and defined
/// entries.
pub fn typed_bindings(
  bindings : NativeValue,
) -> Result[Array[@sqlike.Value], String] {
  guard binding_array(bindings) else {
    return Err("typed AOT bindings must be an array")
  }
  let values : Array[@sqlike.Value] = []
  for value in binding_items(bindings) {
    let value : @sqlike.Value = match binding_kind(value) {
      0 => Null
      1 => {
        let n = binding_integer(value)
        guard n.compare_int64(-9223372036854775808L) >= 0 &&
          n.compare_int64(9223372036854775807L) <= 0 else {
          return Err("INTEGER binding outside int64 range")
        }
        Integer(n.to_int64())
      }
      2 => {
        let n = binding_real(value)
        guard n.is_finite() else {
          return Err("typed AOT bindings require finite REAL values")
        }
        Real(n)
      }
      3 => Text(binding_text(value))
      // Borrow only until Statement.bind copies the bytes; Buffer/subarray are
      // accepted without relying on their potentially aliasing slice method.
      4 => Blob(binding_blob(value))
      _ =>
        return Err(
          "unsupported typed AOT binding: expected null, bigint, finite number, well-formed string or Uint8Array",
        )
    }
    values.push(value)
  }
  Ok(values)
}

///|
/// A JS execution result, or a thrown JS Error with the engine's code.
pub fn typed_execution(
  result : Result[@sqlike.AotNativeResult, String],
) -> NativeValue {
  match result {
    Err(json) => execution_error(json)
    Ok(result) =>
      execution_result(
        FixedArray::from_array(result.names[:]),
        native_result(Ok(result.rows)),
        result.read_only,
        result.changes,
      )
  }
}

///|
/// JS result rows, or a thrown JS Error with the engine's code.
pub fn typed_rows(
  result : Result[Array[Array[@sqlike.Value]], String],
) -> NativeValue {
  match result {
    Err(json) => execution_error(json)
    Ok(rows) => native_result(Ok(rows))
  }
}
