//! sbpf-verify: load + verify a .so exactly as Agave's deployment path does
//! (strict ELF parser, RequisiteVerifier, v3-only, static syscalls must be in
//! the registry) plus two checks the v3 loader does not make: no writable data
//! sections/segments, no unresolved calls. Exit 0 only if every file passes.
//!
//! usage: sbpf-verify [--profile testnet|all] [--enable NAME,...] [--disable NAME,...]
//!                    [--list] [--hashes] [--remove PATH] <file.so>...
use solana_sbpf::{
    declare_builtin_function, ebpf,
    elf::Executable,
    program::{BuiltinProgram, SBPFVersion},
    test_utils::TestContextObject,
    verifier::RequisiteVerifier,
    vm::Config,
};
use std::{collections::BTreeSet, sync::Arc};

declare_builtin_function!(
    Stub,
    fn rust(
        _vm: &mut TestContextObject,
        _a: u64,
        _b: u64,
        _c: u64,
        _d: u64,
        _e: u64,
    ) -> Result<u64, Box<dyn std::error::Error>> {
        Ok(0)
    }
);

/// Every syscall name Agave v4.5.0-rc.1 `create_program_runtime_environment` can register
/// (syscalls/src/lib.rs:363-525). `sol_alloc_free_` is omitted: it is not registered when
/// reject_deployment_of_broken_elfs is true (the deployment path).
pub const ALL: &[&str] = &[
    "abort", "sol_panic_", "sol_log_", "sol_log_64_", "sol_log_pubkey", "sol_log_compute_units_",
    "sol_create_program_address", "sol_try_find_program_address", "sol_sha256", "sol_keccak256",
    "sol_secp256k1_recover", "sol_blake3", "sol_sha512", "sol_curve_validate_point",
    "sol_curve_group_op", "sol_curve_multiscalar_mul", "sol_curve_decompress",
    "sol_curve_pairing_map", "sol_get_clock_sysvar", "sol_get_epoch_schedule_sysvar",
    "sol_get_fees_sysvar", "sol_get_rent_sysvar", "sol_get_last_restart_slot",
    "sol_get_epoch_rewards_sysvar", "sol_memcpy_", "sol_memmove_", "sol_memset_", "sol_memcmp_",
    "sol_get_processed_sibling_instruction", "sol_get_stack_height", "sol_set_return_data",
    "sol_get_return_data", "sol_invoke_signed_c", "sol_invoke_signed_rust",
    "sol_invoke_signed_v2", "sol_alt_bn128_group_op", "sol_big_mod_exp", "sol_poseidon",
    "sol_remaining_compute_units", "sol_alt_bn128_compression", "sol_get_sysvar",
    "sol_get_epoch_stake", "sol_log_data",
];

/// Syscalls NOT registered on Solana testnet as of 2026-12-07 (see docs/SBPF-V3.md):
///  - sol_blake3, sol_big_mod_exp, sol_remaining_compute_units: feature accounts reported
///    inactive by `solana -u testnet feature status` and by the parity probe (programs that
///    reference them fail to load);
///  - sol_get_fees_sysvar: registered only while `disable_fees_sysvar` is NOT active, and it
///    is active (JAN1trEU...);
///  - sol_invoke_signed_v2: gate `invoke_signed_v2` has no activation record; treated as off.
/// sol_sha512, sol_get_sysvar, sol_get_last_restart_slot, sol_get_epoch_stake, sol_poseidon
/// have feature accounts present on testnet. Override with --enable / --disable.
pub const TESTNET_INACTIVE: &[&str] = &[
    "sol_blake3", "sol_big_mod_exp", "sol_remaining_compute_units",
    "sol_get_fees_sysvar", "sol_invoke_signed_v2",
];

fn rd16(b: &[u8], o: usize) -> Option<u64> { Some(u16::from_le_bytes(b.get(o..o + 2)?.try_into().ok()?) as u64) }
fn rd32(b: &[u8], o: usize) -> Option<u64> { Some(u32::from_le_bytes(b.get(o..o + 4)?.try_into().ok()?) as u64) }
fn rd64(b: &[u8], o: usize) -> Option<u64> { Some(u64::from_le_bytes(b.get(o..o + 8)?.try_into().ok()?)) }

/// Reject writable data. The v3 strict ELF parser maps only the first two program headers
/// (rodata, text) and ignores every other header and all section headers, so a `.data`/`.bss`
/// section or a writable PT_LOAD is never mapped: the program would load and then read and write
/// stack memory at the address the linker gave the global. (The pre-v3 parser rejects writable
/// sections outright: "Found writable section, read-write data not supported".)
fn check_no_writable_data(b: &[u8]) -> Result<(), String> {
    let trunc = || "truncated ELF header table".to_string();
    // Program headers: no PT_LOAD with PF_W. Remember the address ranges of the first two (the
    // only ones the loader maps).
    let (phoff, phentsize, phnum) = (rd64(b, 0x20).ok_or_else(trunc)? as usize, rd16(b, 0x36).ok_or_else(trunc)? as usize, rd16(b, 0x38).ok_or_else(trunc)? as usize);
    let mut mapped: Vec<(u64, u64)> = vec![];
    for i in 0..phnum {
        let o = phoff + i * phentsize;
        let (ty, flags) = (rd32(b, o).ok_or_else(trunc)?, rd32(b, o + 4).ok_or_else(trunc)?);
        if ty == 1 && flags & 2 != 0 {
            return Err(format!("writable PT_LOAD segment (program header {i}): sBPF v3 maps no writable data"));
        }
        if i < 2 {
            let (vaddr, memsz) = (rd64(b, o + 16).ok_or_else(trunc)?, rd64(b, o + 40).ok_or_else(trunc)?);
            mapped.push((vaddr, vaddr.saturating_add(memsz)));
        }
    }
    // Section headers (present unless stripped): no allocated, writable, non-empty PROGBITS/NOBITS
    // outside the two mapped segments. (`.data.rel.ro` folded into `.rodata` carries SHF_WRITE but
    // lives in the read-only segment; it is fine.)
    let (shoff, shentsize, shnum) = (rd64(b, 0x28).ok_or_else(trunc)? as usize, rd16(b, 0x3a).ok_or_else(trunc)? as usize, rd16(b, 0x3c).ok_or_else(trunc)? as usize);
    if shoff == 0 { return Ok(()); }
    for i in 0..shnum {
        let o = shoff + i * shentsize;
        let (ty, flags, addr, size) = (rd32(b, o + 4).ok_or_else(trunc)?, rd64(b, o + 8).ok_or_else(trunc)?, rd64(b, o + 16).ok_or_else(trunc)?, rd64(b, o + 32).ok_or_else(trunc)?);
        if (ty == 1 || ty == 8) && flags & 3 == 3 && size > 0 {
            let inside = mapped.iter().any(|&(lo, hi)| addr >= lo && addr.saturating_add(size) <= hi);
            if !inside {
                return Err(format!("writable data section (section header {i}, {size} bytes at 0x{addr:x}, {}): outside the segments sBPF v3 maps; remove mutable globals", if ty == 8 { "NOBITS/.bss" } else { "PROGBITS/.data" }));
            }
        }
    }
    Ok(())
}

fn main() {
    let mut profile = "testnet".to_string();
    let mut enable: Vec<String> = vec![];
    let mut disable: Vec<String> = vec![];
    let mut files: Vec<String> = vec![];
    let mut list = false;
    let mut remove: Vec<String> = vec![];
    let mut args = std::env::args().skip(1);
    while let Some(a) = args.next() {
        match a.as_str() {
            "--profile" => profile = args.next().expect("--profile value"),
            "--enable" => enable.extend(args.next().unwrap().split(',').map(String::from)),
            "--disable" => disable.extend(args.next().unwrap().split(',').map(String::from)),
            "--list" => list = true,
            // Delete a file if it exists (used by the build step to clear a stale install).
            "--remove" => remove.push(args.next().expect("--remove path")),
            "--hashes" => {
                for n in ALL.iter().chain(["sol_alloc_free_"].iter()) {
                    println!("{:08x} {}", ebpf::hash_symbol_name(n.as_bytes()), n);
                }
                return;
            }
            _ => files.push(a),
        }
    }
    for f in &remove {
        match std::fs::remove_file(f) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => { eprintln!("--remove {f}: {e}"); std::process::exit(2) }
        }
    }
    if files.is_empty() && !remove.is_empty() { return; }
    let mut active: BTreeSet<String> = ALL.iter().map(|s| s.to_string()).collect();
    if profile == "testnet" {
        for n in TESTNET_INACTIVE { active.remove(*n); }
    }
    for n in &enable { active.insert(n.clone()); }
    for n in &disable { active.remove(n); }

    let config = Config {
        reject_broken_elfs: true,
        enabled_sbpf_versions: SBPFVersion::V3..=SBPFVersion::V3,
        reject_unregistered_static_syscalls: true,
        optimize_rodata: false,
        aligned_memory_mapping: false,
        enable_symbol_and_section_labels: false,
        ..Config::default()
    };
    let mut loader = BuiltinProgram::<TestContextObject>::new_loader(config);
    for n in &active { loader.register_definition::<Stub>(n).unwrap(); }
    let loader = Arc::new(loader);

    let mut bad = 0;
    for f in &files {
        let bytes = std::fs::read(f).unwrap_or_else(|e| { eprintln!("{f}: {e}"); std::process::exit(2) });
        let res = check_no_writable_data(&bytes)
            .and_then(|_| Executable::<TestContextObject>::from_elf(&bytes, loader.clone()).map_err(|e| format!("load: {e:?}")))
            .and_then(|ex| {
                ex.verify::<RequisiteVerifier>().map_err(|e| format!("verify: {e:?}"))?;
                if ex.get_sbpf_version() != SBPFVersion::V3 {
                    return Err(format!("version {:?}, testnet requires V3", ex.get_sbpf_version()));
                }
                // Independently report every static syscall + reject any not active.
                let text = ex.get_text_bytes().1;
                let mut used = BTreeSet::new();
                let mut pc = 0;
                while (pc + 1) * 8 <= text.len() {
                    let i = ebpf::get_insn(text, pc);
                    if i.opc == ebpf::LD_DW_IMM { pc += 2; continue; }
                    // `call -1` (src=1, imm=-1) targets itself: an UNRESOLVED symbol. v3 loads no
                    // relocations, so any libcall the compiler left external (memcpy/memset/...)
                    // or an `extern fn` syscall ends up here and recurses until the call-depth limit.
                    if i.opc == ebpf::CALL_IMM && i.src == 1 && i.imm == -1 {
                        return Err(format!("unresolved external call at insn {pc} (call -1): an extern symbol was not resolved; v3 does no relocation"));
                    }
                    if i.opc == ebpf::CALL_IMM && i.src == 0 {
                        let h = i.imm as u32;
                        let name = ALL.iter().find(|n| ebpf::hash_symbol_name(n.as_bytes()) == h)
                            .map(|s| s.to_string()).unwrap_or(format!("UNKNOWN_{h:08x}"));
                        if !active.contains(&name) {
                            return Err(format!("syscall {name} (0x{h:08x}) at insn {pc} not active under profile {profile}"));
                        }
                        used.insert(name);
                    }
                    pc += 1;
                }
                Ok((ex.get_text_bytes().1.len() / 8, used))
            });
        match res {
            Ok((n, used)) => {
                println!("PASS {f}: sBPF v3, {n} insns, {} syscalls", used.len());
                if list { for u in &used { println!("  syscall {u}"); } }
            }
            Err(e) => { println!("FAIL {f}: {e}"); bad += 1; }
        }
    }
    if files.is_empty() { eprintln!("no input files"); std::process::exit(2); }
    std::process::exit(if bad == 0 { 0 } else { 1 });
}
