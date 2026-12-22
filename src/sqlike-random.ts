/** The engine has no entropy of its own: random() and randomblob() fail until
 * the host keys the runtime instance's source with 44 bytes, once. Hosts key
 * it lazily, before a statement runs, since Workers refuse randomness at
 * module scope. A runtime without the export (an older build) or a host
 * without Web Crypto keeps random() failing explicitly. */
const seeded = new WeakSet<object>();
export function seedRandom(
  runtime: object,
  seed: ((hex: string) => string) | undefined,
): void {
  if (seeded.has(runtime) || typeof seed !== "function") return;
  const crypto = globalThis.crypto;
  if (typeof crypto?.getRandomValues !== "function") return;
  let hex = "";
  for (const byte of crypto.getRandomValues(new Uint8Array(44)))
    hex += byte.toString(16).padStart(2, "0");
  const result = JSON.parse(seed(hex)) as { error?: string };
  if (result.error) throw new Error(result.error);
  seeded.add(runtime);
}
