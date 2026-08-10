# -*- coding: utf-8 -*-
"""Parse sim/wave.vcd, extract commit stream (pc, cycle) + estat IS bits.
Signals: '3'=cyc, '%'=dbg_wb_valid(dut), 'B'=dbg_wb_pc(dut), '%#'=estat.
"""
import sys

VCD = "sim/wave.vcd"

def parse():
    # find timestamp/values section
    with open(VCD, "r", encoding="utf-8", errors="replace") as f:
        lines = f.read().split("\n")

    # signal->current value placeholder
    cur = {}
    # stat for estat signal id
    time = 0   # in 1ps ticks
    # We track cyc as integer; but integer signals change over time.
    vals = {}   # id -> last assigned value (str)
    commits = []   # (cyc, pc)
    estat_events = []  # (cyc, estat)

    # We'll decode per time-block. Build map id str vs value.
    in_vals = False
    for ln in lines:
        ln = ln.strip()
        if not in_vals:
            if ln == "$enddefinitions":
                in_vals = True
            continue
        if not ln:
            continue
        if ln.startswith("#"):
            time = int(ln[1:])
            continue
        if ln.startswith("$dumpvars"):
            continue
        if ln.startswith("$end"):
            continue
        # value changes
        # binary/scalar: v<id>  or v<id> spaces for vectors
        # Split id from value
        idchars = []
        i = 0
        # find where id ends (after value)
        # value is either single char (scalar, '0'/'1'/'x'/'z') then id,
        # or `<bits>` binary then id
        if ln[0] in "01xzXZ":
            # scalar
            v = ln[0]
            id = ln[1:]
            # id may have trailing spaces
            id = id.split()[0] if id.split() else id
            vals[id] = v
        elif ln[0] == "b":
            # vector binary
            part = ln[1:]
            bits, id = part.split(" ", 1)
            id = id.split()[0]
            vals[id] = bits
        # map to cycle: sim-time 1 tick = 1ps; posedge every 5000 ticks (period 10ns)
        # Each posedge increments cyc by 1. We can locate cyc by value-id '3'.
        if '3' in vals:
            try:
                cyc = int(vals['3'], 2)
            except ValueError:
                cyc = -1
            if cyc >= 0:
                # capture commits on posedge: track valid & pc
                vname = '%'
                pnc = 'B'
                vv = vals.get(vname)
                pp = vals.get(pnc)
                if vv in ("1","b1") and pp:
                    pc = int(pp, 2) if pp.startswith('b') else int(pp)
                    if not commits or commits[-1] != (cyc, pc):
                        commits.append((cyc, pc))
                if '%#' in vals:
                    es = vals.get('%#')
                    ev = int(es, 2) if es.startswith('b') else 0
                    estat_events.append((cyc, ev))
    return commits, estat_events

c, e = parse()
print("total commits (unique cyc,pc):", len(c))
# print ISR-range commits
isr_lo, isr_hi = 0x2000, 0x2060
entries = []
last_was_isr = False
for cyc, pc in c:
    in_isr = isr_lo <= pc < isr_hi
    if in_isr and not last_was_isr:
        entries.append(cyc)
    last_was_isr = in_isr
print("ISR entry cycles:", entries)
print("ISR count:", len(entries))
