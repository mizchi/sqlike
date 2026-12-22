/** The engine has no entropy of its own: random() and randomblob() fail until
 * the host keys the runtime instance's source with 44 bytes, once. The source
 * belongs to the runtime instance that owns the seed export, so the export
 * function is the key: wrappers that copy it (as each opened connection does)
 * share it, and a second key would restart the stream. Hosts seed before they
 * open or restore an image and again before each statement, since Workers
 * refuse randomness at module scope: a refusal leaves the runtime unkeyed for
 * the next try. (Reading an image calls no random(): a CHECK constraint may
 * not call it, and a DEFAULT runs only when a row is inserted.) A
 * runtime without the export (an older build) or a host without Web Crypto
 * keeps random() failing explicitly. */
const seeded = new WeakSet<object>();
export function seedRandom(
  runtime: object,
  seed: ((hex: string) => string) | undefined,
): void {
  if (typeof seed !== "function" || seeded.has(seed)) return;
  const crypto = globalThis.crypto;
  if (typeof crypto?.getRandomValues !== "function") return;
  let bytes: Uint8Array;
  try {
    bytes = crypto.getRandomValues(new Uint8Array(44));
  } catch {
    return;
  }
  let hex = "";
  for (const byte of bytes) hex += byte.toString(16).padStart(2, "0");
  const result = JSON.parse(seed.call(runtime, hex)) as { error?: string };
  if (result.error) throw new Error(result.error);
  seeded.add(seed);
}
