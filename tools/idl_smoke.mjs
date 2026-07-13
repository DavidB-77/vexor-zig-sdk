// Node smoke test for the emitted IDLs — proves a plain JS client (no Anchor,
// no npm packages, just built-in JSON) can load a vexor-sdk IDL and read the
// fields it needs to encode instructions. Run:
//
//   node tools/idl_smoke.mjs examples/counter/idl.json examples/vault/idl.json
//
// Exits non-zero if any required field is missing or malformed. This is the
// "the whole point" interop check from the other side of the wire: if this
// passes, a hand-rolled or Codama-generated TS client has everything it needs.

import { readFileSync } from "node:fs";

function assert(cond, msg) {
  if (!cond) {
    console.error("FAIL:", msg);
    process.exit(1);
  }
}

function checkIdl(path) {
  const idl = JSON.parse(readFileSync(path, "utf8"));
  assert(typeof idl.name === "string" && idl.name.length > 0, `${path}: name`);
  assert(typeof idl.address === "string" && idl.address.length > 0, `${path}: address`);
  assert(Array.isArray(idl.instructions) && idl.instructions.length > 0, `${path}: instructions[]`);

  for (const ix of idl.instructions) {
    assert(typeof ix.name === "string", `${path}: instruction name`);
    // The vexor-sdk convention: a 1-byte discriminator a client prepends.
    assert(Array.isArray(ix.discriminator) && ix.discriminator.length === 1, `${path}: ${ix.name} discriminator is a 1-byte array`);
    assert(Number.isInteger(ix.discriminator[0]), `${path}: ${ix.name} discriminator byte`);
    assert(Array.isArray(ix.accounts), `${path}: ${ix.name} accounts[]`);
    for (const a of ix.accounts) {
      assert(typeof a.name === "string", `${path}: account name`);
      assert(typeof a.isMut === "boolean", `${path}: ${a.name} isMut`);
      assert(typeof a.isSigner === "boolean", `${path}: ${a.name} isSigner`);
      if (a.pda) {
        assert(Array.isArray(a.pda.seeds) && a.pda.seeds.length > 0, `${path}: ${a.name} pda.seeds`);
      }
    }
    assert(Array.isArray(ix.args), `${path}: ${ix.name} args[]`);
    for (const arg of ix.args) {
      assert(typeof arg.name === "string" && arg.type !== undefined, `${path}: arg ${arg.name}`);
    }
  }

  // Account types: struct fields + a (possibly empty) discriminator byte array.
  assert(Array.isArray(idl.accounts), `${path}: accounts[]`);
  for (const at of idl.accounts) {
    assert(typeof at.name === "string", `${path}: account type name`);
    assert(Array.isArray(at.discriminator), `${path}: ${at.name} discriminator array`);
    assert(at.type && at.type.kind === "struct" && Array.isArray(at.type.fields), `${path}: ${at.name} struct fields`);
  }

  const ixNames = idl.instructions.map((i) => `${i.name}#${i.discriminator[0]}`).join(", ");
  console.log(`OK  ${path}: ${idl.name} @ ${idl.address} — ${idl.instructions.length} ix [${ixNames}], ${idl.accounts.length} account type(s)`);
}

const paths = process.argv.slice(2);
assert(paths.length > 0, "usage: node idl_smoke.mjs <idl.json>...");
for (const p of paths) checkIdl(p);
console.log("IDL SMOKE OK");
