import { aotBindings, aotValue, toBase64 } from "./aot-values.ts";
import { seedRandom } from "./sqlike-random.ts";
import type { Value, ResultCell } from "./contract.ts";
import type { NativeExecution } from "./sqlike-native-runtime.ts";
import type { AotExecutor, AotExecutorOptions } from "./sqlike-aot-executor.ts";

/** An execution-only defined runtime: binary definitions in, host values in
 * and out. The JS build exports it directly; definedExecutorCell adapts the
 * Cell JSON exports, which also link for Wasm GC. */
export interface DefinedExecutionRuntime<Database = unknown> {
  open(schema: Uint8Array, statements: Uint8Array): Database;
  info(db: Database): string;
  set_clock(db: Database, milliseconds: string): string;
  /** Keys random(); without it, random() fails. */
  seed_random?(seed: string): string;
  execute_typed(
    db: Database,
    name: string,
    params: readonly Value[],
  ): NativeExecution;
}
/** The two binary frames of a defined catalog, as buildDefinedCatalog returns them. */
export interface DefinedExecutorCatalog {
  schema: Uint8Array;
  statements: Uint8Array;
}
/** Cell JSON exports of an execution-only defined runtime. */
export interface DefinedCellRuntime<Database = unknown> {
  defined_open_program_base64(schema: string, statements: string): Database;
  defined_info(db: Database): string;
  defined_set_clock(db: Database, milliseconds: string): string;
  defined_seed_random?(seed: string): string;
  defined_execute(db: Database, name: string, bindings: string): string;
}
const checked = <T>(text: string): T => {
  const result = JSON.parse(text);
  if (result.error)
    throw Object.assign(Error(result.error), { code: result.code });
  return result as T;
};
// One bound seed function per (export, object) pair: seedRandom keys each
// source once, the export runs with its own object as `this`, and objects that
// share one method (instances of a wrapper class) keep separate sources.
type Seed = (seed: string) => string;
const boundSeeds = new WeakMap<Seed, WeakMap<object, Seed>>();
function boundSeed<D>(cell: DefinedCellRuntime<D>) {
  const seed = cell.defined_seed_random!;
  let byCell = boundSeeds.get(seed);
  if (!byCell) boundSeeds.set(seed, (byCell = new WeakMap()));
  let bound = byCell.get(cell);
  if (!bound) byCell.set(cell, (bound = seed.bind(cell)));
  return bound;
}
function validate(runtime: object, names: readonly string[], kind: string) {
  for (const name of names)
    if (typeof (runtime as Record<string, unknown>)[name] !== "function")
      throw Error(`missing ${kind} export ${name}`);
}
/** Engine-free, execute-only host for binary definitions. Statement writes
 * keep the engine's atomic write and rollback; there are no images, host
 * transactions or prepared handles. */
export function openDefinedExecutor<D>(
  runtime: DefinedExecutionRuntime<D>,
  catalog: DefinedExecutorCatalog,
  options: AotExecutorOptions = {},
): AotExecutor {
  validate(
    runtime,
    ["open", "info", "set_clock", "execute_typed"],
    "defined execution",
  );
  if (
    !(catalog?.schema instanceof Uint8Array) ||
    !(catalog.statements instanceof Uint8Array)
  )
    throw Error("defined catalog requires schema and statements bytes");
  let db: D | undefined = runtime.open(catalog.schema, catalog.statements),
    closed = false;
  checked(runtime.info(db));
  return {
    execute(name, params = []) {
      if (closed) throw Error("Sqlike connection is closed");
      if (!Array.isArray(params)) throw Error("AOT bindings require an array");
      const milliseconds = (options.clock ?? Date.now)();
      if (!Number.isFinite(milliseconds))
        throw Error("clock must return finite milliseconds");
      seedRandom(runtime, runtime.seed_random);
      checked(runtime.set_clock(db!, String(milliseconds)));
      return runtime.execute_typed(db!, name, params);
    },
    close() {
      closed = true;
      db = undefined;
    },
  };
}
/** Adapt Cell JSON exports (a Wasm GC instance, or the JS build without the
 * typed ABI) to openDefinedExecutor. Bytes cross as base64 and values as Cell
 * JSON, inside this adapter. */
export function definedExecutorCell<D>(
  exports: DefinedCellRuntime<D> | WebAssembly.Exports,
): DefinedExecutionRuntime<D> {
  const cell = exports as DefinedCellRuntime<D>;
  validate(
    cell,
    [
      "defined_open_program_base64",
      "defined_info",
      "defined_set_clock",
      "defined_execute",
    ],
    "defined execution",
  );
  return {
    open: (schema, statements) =>
      cell.defined_open_program_base64(toBase64(schema), toBase64(statements)),
    info: (db) => cell.defined_info(db),
    set_clock: (db, milliseconds) => cell.defined_set_clock(db, milliseconds),
    ...(typeof cell.defined_seed_random === "function"
      ? { seed_random: boundSeed(cell) }
      : {}),
    execute_typed(db, name, params) {
      const result = checked<
        Omit<NativeExecution, "rows"> & { rows: ResultCell[][] }
      >(cell.defined_execute(db, name, aotBindings([...params])));
      return { ...result, rows: result.rows.map((row) => row.map(aotValue)) };
    },
  };
}
