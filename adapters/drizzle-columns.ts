import { customType } from "drizzle-orm/sqlite-core";
import type { StorageClass } from "../src/describe-contract.ts";

const bytesFromDriver = (value: Uint8Array) => Uint8Array.from(value);
const int64FromDriver = (value: bigint) => {
  if (typeof value !== "bigint") throw TypeError("expected int64 driver value");
  return value;
};

export const sqliteBytes = customType<{
  data: Uint8Array;
  driverData: Uint8Array;
}>({
  dataType: () => "blob",
  toDriver: (value) => value.slice(),
  fromDriver: bytesFromDriver,
});
export const sqliteInt64 = customType<{ data: bigint; driverData: bigint }>({
  dataType: () => "integer",
  toDriver: (value) => value,
  fromDriver: int64FromDriver,
});

/** The storage class each SQLike custom column writes and reads back to its
 * type, keyed by the decoder Drizzle keeps on the column. */
export const sqlikeColumnReads: ReadonlyMap<
  unknown,
  { name: string; reads: readonly StorageClass[] }
> = new Map<unknown, { name: string; reads: readonly StorageClass[] }>([
  [bytesFromDriver, { name: "sqliteBytes", reads: ["blob"] }],
  [int64FromDriver, { name: "sqliteInt64", reads: ["integer"] }],
]);
