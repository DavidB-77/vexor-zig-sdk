// Node smoke test for the emitted IDLs — proves a plain JS client (no Anchor,
// no npm packages, just built-in JSON) can load a vexor-sdk IDL and read the
// fields it needs to encode instructions, in the Anchor-0.30 shape. Run:
//
//   node tools/idl_smoke.mjs examples/counter/idl.json examples/vault/idl.json
//
// Exits non-zero if any required field is missing or malformed. This checks
// interop from the other side of the wire: if this passes, a hand-rolled or
// IDL-driven TS client has everything it needs. (It does NOT run Codama —
// that requires installing @codama/nodes-from-anchor and is the planned
// Phase-D acceptance gate.)

import { readFileSync } from "node:fs";

function assert(cond, msg) {
  if (!cond) {
    console.error("FAIL:", msg);
    process.exit(1);
  }
}

function checkIdl(path) {
  const idl = JSON.parse(readFileSync(path, "utf8"));

  // 0.30 shape: address + metadata{name, version, spec: "0.1.0"}.
  assert(typeof idl.address === "string" && idl.address.length > 0, `${path}: address`);
  assert(idl.metadata && typeof idl.metadata.name === "string", `${path}: metadata.name`);
  assert(idl.metadata.spec === "0.1.0", `${path}: metadata.spec must be "0.1.0"`);
  assert(idl.name === undefined && idl.version === undefined, `${path}: legacy top-level name/version must not exist`);
  for (const k of ["instructions", "accounts", "types", "events", "errors", "constants"]) {
    assert(Array.isArray(idl[k]), `${path}: top-level ${k}[]`);
  }
  assert(idl.instructions.length > 0, `${path}: instructions[] non-empty`);

  for (const ix of idl.instructions) {
    assert(typeof ix.name === "string", `${path}: instruction name`);
    // 0.30: explicit discriminator byte array (any non-zero length; ours = 1).
    assert(Array.isArray(ix.discriminator) && ix.discriminator.length >= 1, `${path}: ${ix.name} discriminator non-empty array`);
    assert(ix.discriminator.every(Number.isInteger), `${path}: ${ix.name} discriminator bytes`);
    assert(Array.isArray(ix.accounts), `${path}: ${ix.name} accounts[]`);
    for (const a of ix.accounts) {
      assert(typeof a.name === "string", `${path}: account name`);
      assert(typeof a.writable === "boolean", `${path}: ${a.name} writable (0.30 key)`);
      assert(typeof a.signer === "boolean", `${path}: ${a.name} signer (0.30 key)`);
      assert(a.isMut === undefined && a.isSigner === undefined, `${path}: ${a.name} legacy isMut/isSigner must not exist`);
      if (a.pda) {
        assert(Array.isArray(a.pda.seeds) && a.pda.seeds.length > 0, `${path}: ${a.name} pda.seeds`);
        for (const s of a.pda.seeds) {
          assert(s.kind === "const" || s.kind === "account", `${path}: ${a.name} seed kind`);
        }
      }
    }
    assert(Array.isArray(ix.args), `${path}: ${ix.name} args[]`);
    for (const arg of ix.args) {
      assert(typeof arg.name === "string" && arg.type !== undefined, `${path}: arg ${arg.name}`);
    }
  }

  // 0.30: accounts[] = {name, discriminator}; layout is a types[] struct node.
  const typeNames = new Set(idl.types.map((t) => t.name));
  for (const at of idl.accounts) {
    assert(typeof at.name === "string", `${path}: account type name`);
    assert(Array.isArray(at.discriminator), `${path}: ${at.name} discriminator array`);
    assert(at.type === undefined, `${path}: ${at.name} layout must NOT be inline (legacy)`);
    assert(typeNames.has(at.name), `${path}: ${at.name} needs a types[] node (Codama ACCOUNT_TYPE_MISSING)`);
  }
  for (const t of idl.types) {
    assert(t.type && t.type.kind === "struct" && Array.isArray(t.type.fields), `${path}: type ${t.name} struct fields`);
  }

  // errors[]: 6000-offset custom codes (Anchor convention).
  for (const e of idl.errors) {
    assert(Number.isInteger(e.code) && e.code >= 6000, `${path}: error ${e.name} code must be >= 6000`);
    assert(typeof e.name === "string", `${path}: error name`);
  }

  const ixNames = idl.instructions.map((i) => `${i.name}#[${i.discriminator.join(" ")}]`).join(", ");
  console.log(`OK  ${path}: ${idl.metadata.name} @ ${idl.address} — ${idl.instructions.length} ix [${ixNames}], ${idl.accounts.length} account type(s), ${idl.errors.length} error(s)`);
}

const paths = process.argv.slice(2);
assert(paths.length > 0, "usage: node idl_smoke.mjs <idl.json>...");
for (const p of paths) checkIdl(p);
console.log("IDL SMOKE OK");
