#!/usr/bin/env node
// Codama-gate (Phase D) — the acceptance gate the framework-compatibility
// study (§5, point 8) and the README's Phase-C roadmap both name as the
// "not yet gated" item: "pipe idl.json through @codama/nodes-from-anchor
// rootNodeFromAnchor() -> @codama/renderers-js in CI and decode a real
// account [here: a real instruction payload] with the generated client."
//
// Deliberately NOT wired into `zig build` (this is node/npm tooling, not
// Zig) — run explicitly:
//
//   cd tools/codama-gate
//   npm install       # once
//   npm run gate
//
// Three checks, each failing loudly (non-zero exit) on any drift:
//   1. rootNodeFromAnchor(examples/memo/idl.json) produces the EXACT Codama
//      node shapes the framework study's §5b predicted for our new
//      Vec/Option/String/bytes IDL types (sizePrefixTypeNode+u32-LE for
//      Vec/bytes/string, arrayTypeNode+prefixedCountNode for a typed Vec,
//      optionTypeNode+u8-tag for Option) — a structural proof that Codama's
//      Anchor bridge understands what our IDL emitter produces.
//   2. renderVisitor(...) — the SAME renderer `codama` CLI / `renderers-js`
//      ships — renders a full Solana Kit TS client from our IDL without
//      throwing (proves the whole pipeline is usable, not just parseable).
//   3. decode-check.mts (spawned after rendering) decodes a REAL Borsh byte
//      buffer this SDK itself wrote (`tools/codama_fixture.zig`, run via
//      `zig build codama-fixture`) using the Codama-*generated* decoder, and
//      asserts every field matches — Zig encode -> Codama/JS decode,
//      byte-for-byte, the strongest form of "a rendered client can decode
//      us" the README's roadmap names as the acceptance bar.

import { readFileSync, existsSync } from "node:fs";
import { spawnSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const here = dirname(fileURLToPath(import.meta.url));
const repoRoot = join(here, "..", "..");

function fail(msg) {
  console.error(`codama-gate FAIL: ${msg}`);
  process.exit(1);
}

// --- 1. rootNodeFromAnchor structural shape checks --------------------------

const { rootNodeFromAnchor } = await import("@codama/nodes-from-anchor");

const idlPath = join(repoRoot, "examples/memo/idl.json");
if (!existsSync(idlPath)) fail(`${idlPath} not found — run 'zig build idl' first`);
const idl = JSON.parse(readFileSync(idlPath, "utf8"));
const root = rootNodeFromAnchor(idl);

const ix = root.program.instructions.find((i) => i.name === "postMemo" || i.name === "post_memo");
if (!ix) fail("post_memo instruction not found in the converted root node");
const byName = Object.fromEntries(ix.arguments.map((a) => [a.name, a]));

function expectKind(node, kind, label) {
  if (node?.kind !== kind) fail(`${label}: expected kind "${kind}", got ${JSON.stringify(node)}`);
}

// text: String -> sizePrefixTypeNode(stringTypeNode, u32 LE prefix)
expectKind(byName.text.type, "sizePrefixTypeNode", "text.type");
expectKind(byName.text.type.type, "stringTypeNode", "text.type.type");
expectKind(byName.text.type.prefix, "numberTypeNode", "text.type.prefix");
if (byName.text.type.prefix.format !== "u32" || byName.text.type.prefix.endian !== "le")
  fail(`text length prefix: expected u32 le, got ${JSON.stringify(byName.text.type.prefix)}`);

// tags: []const u8 (bytes) -> sizePrefixTypeNode(bytesTypeNode, u32 LE prefix)
expectKind(byName.tags.type, "sizePrefixTypeNode", "tags.type");
expectKind(byName.tags.type.type, "bytesTypeNode", "tags.type.type");

// scores: []const u32 (vec) -> arrayTypeNode(numberTypeNode u32, prefixedCountNode u32 LE)
expectKind(byName.scores.type, "arrayTypeNode", "scores.type");
expectKind(byName.scores.type.item, "numberTypeNode", "scores.type.item");
if (byName.scores.type.item.format !== "u32") fail(`scores element: expected u32, got ${byName.scores.type.item.format}`);
expectKind(byName.scores.type.count, "prefixedCountNode", "scores.type.count");

// referrer: ?PublicKey (option) -> optionTypeNode(publicKeyTypeNode, u8 prefix)
expectKind(byName.referrer.type, "optionTypeNode", "referrer.type");
expectKind(byName.referrer.type.item, "publicKeyTypeNode", "referrer.type.item");
if (byName.referrer.type.prefix?.format !== "u8") fail(`referrer tag: expected u8 prefix, got ${JSON.stringify(byName.referrer.type.prefix)}`);

console.log("codama-gate: [1/3] PASS — rootNodeFromAnchor produces the predicted Codama node shapes for Vec/Option/String/bytes");

// --- 2. renderVisitor — render a full Solana Kit TS client ------------------

const { createFromRoot } = await import("codama");
const { renderVisitor } = await import("@codama/renderers-js");

const outDir = join(here, ".rendered");
const codama = createFromRoot(root);
await codama.accept(renderVisitor(outDir));

const postMemoPath = join(outDir, "src/generated/instructions/postMemo.ts");
if (!existsSync(postMemoPath)) fail(`renderVisitor did not produce ${postMemoPath}`);
console.log(`codama-gate: [2/3] PASS — renderVisitor rendered a full Solana Kit TS client to ${outDir}`);

// --- 3. decode a REAL Zig-encoded byte buffer with the generated decoder ----

const fixturePath = join(here, "fixture.bin");
if (!existsSync(fixturePath)) fail(`${fixturePath} not found — run 'zig build codama-fixture' first`);

const tsxBin = join(here, "node_modules", ".bin", "tsx");
const result = spawnSync(tsxBin, [join(here, "decode-check.mts")], {
  cwd: here,
  stdio: "inherit",
});
if (result.status !== 0) fail("decode-check.mts failed (see output above)");

console.log("codama-gate: [3/3] PASS — see decode-check.mts output above");
console.log("codama-gate: ALL CHECKS PASSED");
