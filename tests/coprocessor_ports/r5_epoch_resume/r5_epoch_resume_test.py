#!/usr/bin/env python3
"""Unicorn (Cortex-R5) test of provider_transport_r5_resume.S.

A load of the provider window takes a synchronous external abort exactly as the R5 does when the
provider answers SLVERR (DFSR 0x1008, DFAR = the address): the test stops at the faulting load,
enters abort mode as the core does (SPSR_abt = CPSR, lr_abt = PC + 8, DFSR/DFAR in CP15, PC at the
data abort vector), and runs on. cyt_provider_r5_data_abort must resume only an SLVERR read of
the provider window on cyt_provider_r5_load32's load, with the function returning 0 in the
interrupted mode; every other abort must reach the fallback with r0, r1, lr_abt and SPSR_abt
intact.

Usage: r5_epoch_resume_test.py ELF   (ELF: harness.S + provider_transport_r5_resume.S, linked at 0)
"""
import sys

from elftools.elf.elffile import ELFFile
from unicorn import Uc, UcError, UC_ARCH_ARM, UC_MODE_ARM, UC_HOOK_CODE
from unicorn import arm_const as A

PROVIDER = 0x80010000
DATA = 0x00020000
MODE_SVC, MODE_ABT = 0x13, 0x17


def load(path):
    with open(path, "rb") as f:
        elf = ELFFile(f)
        symbols = {s.name: s["st_value"] for s in elf.get_section_by_name(".symtab").iter_symbols()}
        image = bytearray(0x4000)
        for seg in elf.iter_segments():
            if seg["p_type"] == "PT_LOAD":
                data = seg.data()
                image[seg["p_paddr"]:seg["p_paddr"] + len(data)] = data
    return symbols, bytes(image)


def cp15(uc, crn, value=None):
    reg = (15, 0, 0, crn, 0, 0, 0)
    if value is None:
        return uc.reg_read(A.UC_ARM_REG_CP_REG, reg)
    uc.reg_write(A.UC_ARM_REG_CP_REG, reg + (value,))


def run(symbols, image, *, entry, address, dfsr=0x1008, mapped=False, spsr_thumb=False):
    uc = Uc(UC_ARCH_ARM, UC_MODE_ARM)
    uc.ctl_set_cpu_model(A.UC_CPU_ARM_CORTEX_R5)
    uc.mem_map(0, 0x10000)
    uc.mem_write(0, image)
    uc.mem_map(DATA, 0x10000)
    uc.mem_write(DATA, (0x5A5A5A5A).to_bytes(4, "little"))
    if mapped:
        uc.mmio_map(PROVIDER, 0x10000, lambda u, off, size, d: 0x40F, None, lambda *a: None, None)
    ends = {symbols["test_done"]: "done", symbols["test_trapped"]: "trapped"}
    stopped = []

    def hook(u, addr, size, user):
        if addr in ends:
            stopped.append(ends[addr]); u.emu_stop()
    uc.hook_add(UC_HOOK_CODE, hook)
    cpsr0 = (uc.reg_read(A.UC_ARM_REG_CPSR) & ~0x3F) | MODE_SVC | 0xC0
    uc.reg_write(A.UC_ARM_REG_CPSR, cpsr0)
    uc.reg_write(A.UC_ARM_REG_SP, DATA + 0x8000)
    uc.reg_write(A.UC_ARM_REG_R0, address)
    uc.reg_write(A.UC_ARM_REG_R1, DATA)
    uc.reg_write(A.UC_ARM_REG_LR, 0xBADBAD)  # svc lr: must survive the abort round trip
    aborted = None
    try:
        uc.emu_start(symbols[entry], 0, count=200)
    except UcError:
        pc = uc.reg_read(A.UC_ARM_REG_PC)
        aborted = pc
        cpsr = uc.reg_read(A.UC_ARM_REG_CPSR)
        spsr = cpsr | (0x20 if spsr_thumb else 0)
        uc.reg_write(A.UC_ARM_REG_CPSR, (cpsr & ~0x3F) | MODE_ABT | 0x1C0)
        uc.reg_write(A.UC_ARM_REG_SPSR, spsr)
        uc.reg_write(A.UC_ARM_REG_LR, pc + 8)
        cp15(uc, 5, dfsr)
        cp15(uc, 6, address)
        uc.emu_start(0x10, 0, count=200)
    state = {
        "end": stopped[-1] if stopped else None, "aborted_at": aborted,
        "r0": uc.reg_read(A.UC_ARM_REG_R0), "r1": uc.reg_read(A.UC_ARM_REG_R1),
        "mode": uc.reg_read(A.UC_ARM_REG_CPSR) & 0x1F, "lr": uc.reg_read(A.UC_ARM_REG_LR),
        "spsr": uc.reg_read(A.UC_ARM_REG_SPSR) if (uc.reg_read(A.UC_ARM_REG_CPSR) & 0x1F) == MODE_ABT else None,
        "value": int.from_bytes(uc.mem_read(DATA, 4), "little"), "cpsr0": cpsr0,
    }
    return state


def main():
    symbols, image = load(sys.argv[1])
    access = symbols["cyt_provider_r5_load32_access"]
    fails = []

    def check(name, cond, state):
        print(f"{'PASS' if cond else 'FAIL'} {name}: {state}")
        if not cond:
            fails.append(name)

    s = run(symbols, image, entry="test_call", address=PROVIDER + 0x10, mapped=True)
    check("plain read returns 1 and the value", s["end"] == "done" and s["aborted_at"] is None
          and s["r0"] == 1 and s["value"] == 0x40F and s["mode"] == MODE_SVC, s)
    s = run(symbols, image, entry="test_call", address=PROVIDER + 0x10)
    check("SLVERR on +0x10 resumes: returns 0 in SVC mode, value untouched, svc lr intact",
          s["aborted_at"] == access and s["end"] == "done" and s["r0"] == 0 and s["mode"] == MODE_SVC
          and s["value"] == 0x5A5A5A5A and s["lr"] == symbols["test_done"], s)
    for name, kw in [
        ("DECERR read traps", dict(entry="test_call", address=PROVIDER + 0x158, dfsr=0x0008)),
        ("SLVERR on a write syndrome traps", dict(entry="test_call", address=PROVIDER + 0x10, dfsr=0x1808)),
        ("asynchronous external abort traps", dict(entry="test_call", address=PROVIDER + 0x10, dfsr=0x1406)),
        ("SLVERR outside the provider window traps", dict(entry="test_call", address=0x80020010)),
        ("SLVERR below the provider window traps", dict(entry="test_call", address=0x8000FFFC)),
        ("SLVERR on another provider load traps", dict(entry="test_other_load", address=PROVIDER + 0x10)),
        ("SLVERR from Thumb state traps", dict(entry="test_call", address=PROVIDER + 0x10, spsr_thumb=True)),
    ]:
        s = run(symbols, image, **kw)
        check(name, s["end"] == "trapped" and s["mode"] == MODE_ABT and s["r0"] == kw["address"]
              and s["r1"] == DATA and s["lr"] == s["aborted_at"] + 8
              and (s["spsr"] & 0x1F) == MODE_SVC, s)
    print("r5_epoch_resume_test:", "FAIL " + ", ".join(fails) if fails else "PASS")
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
