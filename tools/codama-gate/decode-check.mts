// Codama-gate step 2: decode `fixture.bin` — a REAL Borsh byte buffer written
// by `tools/codama_fixture.zig` (this SDK's own `vexor.borsh.serializeAlloc`)
// — using the Codama-*generated* JS decoder rendered from
// `examples/memo/idl.json`. If the decoded values match what the Zig side
// encoded, the two implementations of "Borsh + our IDL's type mapping" agree
// byte-for-byte, end to end: Zig encode -> Codama/JS decode.
//
// Run via `npm run gate` (invokes gate.mjs, which runs this after rendering).
// Requires: `zig build codama-fixture` to have produced fixture.bin, and
// `zig build idl` to have produced examples/memo/idl.json (both already
// checked into the repo; gate.mjs re-runs the render step fresh each time).

import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));
const renderedDir = join(here, ".rendered");

// Imported from the freshly-rendered Codama JS client (gate.mjs renders it to
// .rendered/ before spawning this script).
const { getPostMemoInstructionDataDecoder } = await import(
  join(renderedDir, "src/generated/instructions/postMemo.ts")
);

const fixturePath = join(here, "fixture.bin");
const bytes = new Uint8Array(readFileSync(fixturePath));

const decoded = getPostMemoInstructionDataDecoder().decode(bytes);

// Expected values — MUST match tools/codama_fixture.zig's `fixture_value`.
const EXPECTED = {
  discriminator: [0],
  text: "hello vexor",
  tags: "phase-d", // compared as UTF-8 of the raw bytes
  scores: [10, 20, 30],
  referrer: "Memo111111111111111111111111111111111111111", // base58, comptimeFromBase58 of this exact string
};

function fail(msg: string): never {
  console.error(`codama-gate DECODE MISMATCH: ${msg}`);
  process.exit(1);
}

if (decoded.discriminator.length !== 1 || decoded.discriminator[0] !== EXPECTED.discriminator[0]) {
  fail(`discriminator: got ${JSON.stringify(Array.from(decoded.discriminator))}, want ${JSON.stringify(EXPECTED.discriminator)}`);
}
if (decoded.text !== EXPECTED.text) {
  fail(`text: got ${JSON.stringify(decoded.text)}, want ${JSON.stringify(EXPECTED.text)}`);
}
const decodedTagsUtf8 = Buffer.from(decoded.tags).toString("utf8");
if (decodedTagsUtf8 !== EXPECTED.tags) {
  fail(`tags: got ${JSON.stringify(decodedTagsUtf8)}, want ${JSON.stringify(EXPECTED.tags)}`);
}
if (
  decoded.scores.length !== EXPECTED.scores.length ||
  !decoded.scores.every((v: number, i: number) => v === EXPECTED.scores[i])
) {
  fail(`scores: got ${JSON.stringify(decoded.scores)}, want ${JSON.stringify(EXPECTED.scores)}`);
}
// referrer decodes as { __option: 'Some', value: Address } (Option<T>, non-fixed).
if (decoded.referrer?.__option !== "Some" || decoded.referrer.value !== EXPECTED.referrer) {
  fail(`referrer: got ${JSON.stringify(decoded.referrer)}, want Some(${EXPECTED.referrer})`);
}

console.log("codama-gate: PASS — Zig-encoded bytes decoded correctly by the Codama-generated JS codec");
console.log(`  text="${decoded.text}" tags="${decodedTagsUtf8}" scores=[${decoded.scores}] referrer=${decoded.referrer.value}`);
