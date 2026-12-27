///|
/// Execution-only JS entry: binary definitions in, JS values in and out. It
/// reads no image and parses no JSON program or bindings.
pub fn open(schema : Bytes, statements : Bytes) -> @sqlike.DefinedDatabase {
  @sqlike.defined_open_program(schema, statements)
}

///|
pub fn info(db : @sqlike.DefinedDatabase) -> String {
  @sqlike.defined_info(db)
}

///|
pub fn set_clock(db : @sqlike.DefinedDatabase, millis : String) -> String {
  @sqlike.defined_set_clock(db, millis)
}

///|
pub fn seed_random(seed : String) -> String {
  @sqlike.defined_seed_random(seed)
}

///|
pub fn execute_typed(
  db : @sqlike.DefinedDatabase,
  name : String,
  bindings : @native.NativeValue,
) -> @native.NativeValue {
  match @native.typed_bindings(bindings) {
    Err(message) => @native.binding_error(message)
    Ok(bindings) =>
      @native.typed_execution(
        @sqlike.defined_native_execute(db, name, bindings),
      )
  }
}
