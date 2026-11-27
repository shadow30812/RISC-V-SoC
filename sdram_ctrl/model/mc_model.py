#!/usr/bin/env python3
"""mc_model: cycle-level performance model of the sdram_ctrl memory controller (Project 7, Phase 1).

It models what decides performance: the AXI front end (splitting bursts into column bursts, queue
space, the read reorder buffer returning data in acceptance order, posted writes), the scheduler
(FCFS or FR-FCFS, the age cap, write-drain watermarks, the read-after-write hold), the page policy
(open, closed, adaptive), refresh with postponement, the address mapping, and every device timing
rule of the chosen timing set. It is a performance reference, not a correctness reference: the UVM
scoreboard and timing checker are the correctness references. Its numbers are predictions that the
RTL study (Phase 11) compares with hardware counters.

Units: one step = one controller clock (clk_cpu, 8 ns at 125 MHz) for the SDR timing sets. The DDR3
set is model-only and runs in DRAM clocks (see TIMING["ddr3_1600"]).

Command rules (SDR, from the Micron 256Mb SDR datasheet, Rev. W 05/15; docs/design.md 5.2 lists each
with its page). The controller never truncates a burst, so:
    ACT  -> RD/WR same bank    >= tRCD           ACT -> ACT same bank   >= tRC
    ACT  -> ACT other bank     >= tRRD           ACT -> PRE             >= tRAS
    PRE  -> ACT                >= tRP            REF -> any             >= tRFC
    RD   -> RD (any bank)      >= BL             WR  -> WR              >= BL
    RD   -> WR                 >= CL + BL + 1    (bus turnaround: one idle DQ cycle)
    WR   -> RD                 >= BL             (tCDL = 1 after the last data-in)
    RD   -> PRE same bank      >= BL             (PRE CL-1 cycles before the last data, x = CL - 1)
    WR   -> PRE same bank      >= BL - 1 + tWR
    RD/WR with auto-precharge: the bank precharges at the earliest legal PRE time; A10 is only used when
    that time already meets ACT + tRAS (SDR), so its next ACT waits that + tRP.
    REF needs every bank precharged (tRP met). LMR is not modelled (it happens at initialisation).
"""

import bisect
import math
from dataclasses import dataclass, field

# ------------------------------------------------------------------------------------- timing sets


def cyc(ns, tck):
    """Datasheet rule (Bank/Row Activation): divide by the clock period and round up."""
    return math.ceil(ns / tck - 1e-9)


def sdr_set(name, tck, cl, trcd, trp, tras, trc, trrd, twr, trfc, note):
    return {"name": name, "kind": "sdr", "tck_ns": tck, "CL": cl, "tRCD": cyc(trcd, tck), "tRP": cyc(trp, tck),
            "tRAS": cyc(tras, tck), "tRAS_max": int(120000 / tck), "tRC": cyc(trc, tck), "tRRD": cyc(trrd, tck),
            "tWR": cyc(twr, tck), "tRFC": cyc(trfc, tck), "tMRD": 2, "tREFI": int(64e6 / 8192 / tck),
            "banks": 4, "TA": 1, "note": note}


TIMING = {
    # MT48LC16M16A2-6A (the current revision G part): Table 12. At tCK = 8 ns, CL = 2 needs
    # tCK(2) >= 10 ns, so CL = 3. tWR (precharge mode) 12 ns.
    "sdr_6a": sdr_set("sdr_6a", 8.0, 3, 18, 18, 42, 60, 12, 12, 60,
                      "MT48LC16M16A2-6A, 125 MHz, CL 3 (Micron 256Mb SDR Rev. W, Table 12)"),
    # -7E: tCK(2) >= 7.5 ns, so CL = 2 is legal at 125 MHz. tWR 14 ns, tRFC 66 ns.
    "sdr_7e": sdr_set("sdr_7e", 8.0, 2, 15, 15, 37, 60, 14, 14, 66,
                      "MT48LC16M16A2-7E, 125 MHz, CL 2 (Micron 256Mb SDR Rev. W, Table 12)"),
    # Model-only DDR3-1600K (11-11-11), x16, 4 Gb class, in DRAM clocks (tCK 1.25 ns). Values are the
    # JEDEC DDR3-1600 speed-bin minima as commonly published; this set is labelled model-only in every
    # output and answers only "does the policy ranking survive DDR-style timing".
    "ddr3_1600": {"name": "ddr3_1600", "kind": "ddr3", "tck_ns": 1.25, "CL": 11, "CWL": 8, "tRCD": 11, "tRP": 11,
                  "tRAS": 28, "tRAS_max": 7020, "tRC": 39, "tRRD": 5, "tFAW": 32, "tWTR": 6, "tRTP": 6, "tWR": 12,
                  "tRFC": 208, "tMRD": 4, "tREFI": 6240, "tCCD": 4, "banks": 8, "TA": 2,
                  "note": "DDR3-1600K x16, MODEL ONLY (DRAM clocks; traffic times scaled by 6.4)"},
}

# ------------------------------------------------------------------------------------- configuration


@dataclass
class Config:
    timing: str = "sdr_6a"
    dq: int = 16                  # DQ width: 16 (one device) or 32 (two devices side by side)
    bl: int = 8                   # programmed burst length (device beats per column command)
    sched: str = "frfcfs"         # "fcfs" | "frfcfs"
    page: str = "open"            # "open" | "closed" | "adaptive"
    page_timeout: int = 16        # adaptive: close a row after this many idle cycles
    amap: str = "rbc"             # "rbc" row-bank-col | "brc" bank-row-col | "xor" rbc with bank ^= row
    rq: int = 16                  # read queue depth (column bursts)
    wq: int = 16                  # write queue depth (column bursts)
    wm_hi: int = 12               # write drain starts at this write-queue occupancy
    wm_lo: int = 4                # ... and stops at this one
    age_max: int = 256            # FR-FCFS: a request older than this wins regardless
    ref_postpone: int = 8         # refresh credits that pending traffic may postpone
    rob_bytes: int = 2048         # read reorder buffer (space for a whole burst is reserved per AR)
    wbuf_bytes: int = 2048        # write data buffer
    cmd_lat: int = 1              # scheduler decision -> command on the pins (IOB register)
    cap_lat: int = 2              # last data on DQ -> data in the reorder buffer (IOB capture + write)
    refresh: bool = True
    # B of a posted write: False (the policy study): two cycles after its last W beat; True (the RTL,
    # design.md 3.3, found in Phase 11): also not before every column burst of the write is in the write
    # queue, the condition that makes the read-after-write check complete
    b_after_queued: bool = False
    # write splitting: False (the policy study): a write's column bursts enter the write queue from its AW
    # acceptance, overlapping the W beats (each becomes issuable once its data is in); True (the RTL,
    # sdram_front.sv, found in Phase 11): the splitter starts on a write only after its last W beat is in
    split_after_wlast: bool = False

    def label(self):
        return (f"{self.timing} x{self.dq} BL{self.bl} {self.sched} {self.page} {self.amap} "
                f"q{self.rq}/{self.wq} wm{self.wm_hi}/{self.wm_lo}")


# ------------------------------------------------------------------------------------- address map


class AddrMap:
    """Byte address -> (bank, row, col). MT48LC16M16A2: 4 banks, 8192 rows, 512 columns of DQ bits."""

    def __init__(self, cfg, banks):
        self.kind = cfg.amap
        self.byte_bits = (cfg.dq // 8).bit_length() - 1      # 1 for x16, 2 for x32
        self.col_bits = 9
        self.bank_bits = (banks - 1).bit_length()
        self.row_bits = 13
        self.size = 1 << (self.byte_bits + self.col_bits + self.bank_bits + self.row_bits)

    def __call__(self, addr):
        a = (addr % self.size) >> self.byte_bits
        col = a & ((1 << self.col_bits) - 1)
        a >>= self.col_bits
        if self.kind == "brc":
            row = a & ((1 << self.row_bits) - 1)
            bank = a >> self.row_bits
        else:
            bank = a & ((1 << self.bank_bits) - 1)
            row = a >> self.bank_bits
            if self.kind == "xor":
                bank ^= row & ((1 << self.bank_bits) - 1)
        return bank, row, col


# ------------------------------------------------------------------------------------- requests


@dataclass
class Req:
    """One AXI burst (or one CPU single-beat access)."""
    idx: int
    t: int                        # recorded issue cycle (timed replay) or 0 (saturate)
    dir: str                      # "R" | "W"
    addr: int
    beats: int                    # 32-bit beats
    src: str = "dma"              # "dma" | "cpu" | "syn"
    done0: int = 0                # recorded completion (elastic replay)
    deps: int = 0                 # number of earlier-completing requests (elastic replay)
    # filled by the simulation
    acc: int = -1                 # AR / AW accepted
    first: int = -1               # first R beat (reads) / B (writes)
    done: int = -1                # last R beat (reads) / B (writes)
    chunks: list = field(default_factory=list)


@dataclass
class Chunk:
    """One column burst: an aligned block of BL device beats in one row."""
    req: Req
    dir: str
    bank: int
    row: int
    col: int                      # block-aligned start column
    lo: int                       # byte range of the request this chunk carries (for RAW / WAW checks)
    hi: int
    nbytes: int                   # bytes of the request inside this chunk
    born: int = 0                 # entered the queue
    ready: int = 0                # write: all its data in the buffer
    issued: int = -1              # column command cycle
    data_at: int = -1             # read: data in the reorder buffer
    kind: str = ""                # "hit" | "empty" | "conflict" (row state when first serviced)


# ------------------------------------------------------------------------------------- the model


class Bank:
    __slots__ = ("row", "act_ok", "rw_ok", "pre_ok", "t_act", "last_use", "hits_since_act", "close_asap")

    def __init__(self):
        self.row = None
        self.act_ok = 0
        self.rw_ok = 0
        self.pre_ok = 0
        self.t_act = -10 ** 9
        self.last_use = 0
        self.hits_since_act = 0
        self.close_asap = False          # closed page: A10 was refused (tRAS), close when legal


class Model:
    def __init__(self, cfg: Config, reqs, cpu=None, replay="timed", time_scale=1.0, max_cycles=5_000_000,
                 log_cmds=False):
        self.cfg = cfg
        self.T = TIMING[cfg.timing]
        self.ddr = self.T["kind"] == "ddr3"
        self.map = AddrMap(cfg, self.T["banks"])
        self.banks = [Bank() for _ in range(self.T["banks"])]
        # data cycles per column command: SDR one per device beat; DDR two beats per clock
        self.bl_c = cfg.bl if not self.ddr else max(1, cfg.bl // 2)
        if self.ddr and cfg.bl != 8:
            raise ValueError("the DDR3 set models BL8 only")
        self.bytes_per_chunk = cfg.bl * cfg.dq // 8
        self.bytes_per_cycle = cfg.dq // 8 * (2 if self.ddr else 1)
        self.reqs = reqs
        self.replay = replay
        self.scale = time_scale
        self.cpu = cpu                      # CpuGen or None
        self.max_cycles = max_cycles
        self.log_cmds = log_cmds
        self.cmds = []                      # (cycle, cmd, bank, row, col, ap)
        # state
        self.now = 0
        self.rq, self.wq = [], []           # chunks waiting
        self.split_r, self.split_w = [], [] # accepted requests whose chunks are not all queued
        self.rob_used = 0
        self.wbuf_used = 0
        self.rob_order = []                 # accepted reads in acceptance order (R returns in this order)
        self.r_next_beat_free = 0           # R channel: next cycle a beat can be sent
        self.w_arrive_free = 0              # W channel: next cycle a beat can arrive
        self.drain = False
        self.rd_ok = 0
        self.wr_ok = 0
        self.act_any_ok = 0
        self.faw = []
        self.ref_busy_until = 0
        self.ref_credit_t = self.T["tREFI"]
        self.ref_owed = 0
        self.ref_forcing = False
        self.last_dir = None
        self.c = {k: 0 for k in ("ACT", "PRE", "PREA", "RD", "WR", "RDA", "WRA", "REF", "hit", "empty", "conflict",
                                 "turnaround", "raw_holds", "age_esc", "ref_forced", "ref_postponed_max",
                                 "data_cycles", "useful_bytes", "reads", "writes")}
        self.max_owed = 0
        # elastic replay bookkeeping
        self.pending = sorted(reqs, key=lambda r: r.t)
        self.by_done0 = sorted(reqs, key=lambda r: r.done0)
        self.done0_list = [r.done0 for r in self.by_done0]
        self.n_done_in_order = 0            # prefix of by_done0 that has completed in the model
        self.max_slip = 0                   # max(done - done0) over that prefix
        self.next_issue = {"R": 0, "W": 0}
        self.completed = 0
        self.dma_left = len(reqs)
        self.b_pending = []                 # writes whose B is scheduled (posted)
        # AXI beats per controller cycle: 1 for SDR (same clock); for the model-only DDR3 set the AXI
        # side still runs at 125 MHz, i.e. one beat every time_scale DRAM clocks
        self.beat_period = max(1, round(time_scale))

    # ---------------------------------------------------------------- front end
    def split(self, r):
        lo, hi = r.addr, r.addr + 4 * r.beats
        out = []
        a = lo
        while a < hi:
            blk = (a // self.bytes_per_chunk) * self.bytes_per_chunk
            end = min(hi, blk + self.bytes_per_chunk)
            bank, row, col = self.map(blk)
            out.append(Chunk(r, r.dir, bank, row, col, a, end, end - a))
            a = end
        return out

    def can_issue_req(self, r):
        if self.now < self.next_issue[r.dir]:
            return False
        if self.replay == "saturate" or r.src == "cpu":
            return True
        # elastic: every request that completed (in the recording) before this one was issued must
        # have completed here too; the largest slip of those completions delays this issue.
        if self.n_done_in_order < r.deps:
            return False
        return self.now >= int(r.t * self.scale) + self.max_slip

    def accept(self):
        """At most one AR and one AW per cycle, in recorded order per direction (CPU requests first)."""
        for d in ("R", "W"):
            r = next((q for q in self.pending if q.dir == d), None)
            if r is None or not self.can_issue_req(r):
                continue
            nb = 4 * r.beats
            if d == "R":
                if self.rob_used + nb > self.cfg.rob_bytes:
                    continue
                self.rob_used += nb
                self.rob_order.append(r)
                self.split_r.append(r)
            else:
                if self.wbuf_used + nb > self.cfg.wbuf_bytes:
                    continue
                self.wbuf_used += nb
                start = max(self.now + 1, self.w_arrive_free)
                r.w_start = start
                r.w_last = start + (r.beats - 1) * self.beat_period
                self.w_arrive_free = r.w_last + self.beat_period
                r.first = r.done = r.w_last + 2          # posted: B once the last beat is in the buffer
                self.b_pending.append(r)
                self.split_w.append(r)
            r.acc = self.now
            r.chunks = self.split(r)
            r.chunk_i = 0
            self.pending.remove(r)
            self.next_issue[d] = self.now + self.beat_period if r.src != "cpu" else self.now + 1

    def feed_queues(self):
        """The splitter moves one column burst per direction per cycle into its queue."""
        for lst, q, depth in ((self.split_r, self.rq, self.cfg.rq), (self.split_w, self.wq, self.cfg.wq)):
            if lst and len(q) < depth:
                r = lst[0]
                if r.dir == "W" and self.cfg.split_after_wlast and self.now <= r.w_last:
                    continue                       # the RTL splits a write once its last beat is buffered
                ch = r.chunks[r.chunk_i]
                ch.born = self.now
                if ch.dir == "W":
                    last_word = (ch.hi - r.addr - 1) // 4
                    ch.ready = r.w_start + last_word * self.beat_period + 1
                q.append(ch)
                r.chunk_i += 1
                if r.chunk_i == len(r.chunks):
                    lst.pop(0)
        # write responses that are due
        while self.b_pending and self.b_pending[0].done <= self.now:
            if self.cfg.b_after_queued and self.b_pending[0].chunk_i < len(self.b_pending[0].chunks):
                break                              # a column burst of the oldest write is not queued yet
            r = self.b_pending.pop(0)
            if self.cfg.b_after_queued:
                r.first = r.done = self.now
            self.c["writes"] += 1
            self.finish(r)

    def finish(self, r):
        self.completed += 1
        if r.src != "cpu":
            self.dma_left -= 1
        if self.replay == "saturate" or r.src == "cpu":
            return
        r.finished = True
        # advance the prefix of requests (in recorded completion order) that have completed here
        while self.n_done_in_order < len(self.by_done0) and getattr(self.by_done0[self.n_done_in_order],
                                                                      "finished", False):
            q = self.by_done0[self.n_done_in_order]
            self.max_slip = max(self.max_slip, q.done - int(q.done0 * self.scale))
            self.n_done_in_order += 1

    def return_reads(self):
        """R beats leave in acceptance order, one per beat period, each once the column burst(s)
        holding its 4 bytes are in the reorder buffer. A request is settled once all its data is in."""
        while self.rob_order:
            r = self.rob_order[0]
            if r.chunk_i < len(r.chunks) or any(ch.data_at < 0 for ch in r.chunks):
                return
            t = max(self.r_next_beat_free, r.acc + 1)
            first = None
            k = 0
            for b in range(r.beats):
                lo = r.addr + 4 * b
                while r.chunks[k].hi <= lo:
                    k += 1
                ready = r.chunks[k].data_at
                j = k
                while r.chunks[j].hi < lo + 4:          # a beat split over two column bursts (x16 BL1)
                    j += 1
                    ready = max(ready, r.chunks[j].data_at)
                t = max(t, ready)
                if first is None:
                    first = t
                t += self.beat_period
            r.first = first
            r.done = t - self.beat_period
            self.r_next_beat_free = t
            self.rob_used -= 4 * r.beats
            self.rob_order.pop(0)
            self.c["reads"] += 1
            self.finish(r)

    # ---------------------------------------------------------------- refresh
    def refresh_tick(self):
        if not self.cfg.refresh:
            return
        if self.now >= self.ref_credit_t:
            self.ref_owed += 1
            self.ref_credit_t += self.T["tREFI"]
            self.max_owed = max(self.max_owed, self.ref_owed)
        if self.ref_owed > self.cfg.ref_postpone and not self.ref_forcing:
            self.ref_forcing = True
            self.c["ref_forced"] += 1

    def want_refresh(self):
        """True when refresh should take the command bus now (forced, or owed and nothing to do)."""
        if self.ref_owed == 0:
            return False
        return self.ref_forcing or (not self.rq and not self.wq and not self.split_r and not self.split_w)

    def do_refresh_step(self):
        """Close every bank (PRECHARGE ALL), then AUTO REFRESH. Returns True if a command was issued."""
        n = self.now
        if n < self.ref_busy_until:
            return False
        open_banks = [b for b in self.banks if b.row is not None]
        if open_banks:
            if all(n >= b.pre_ok for b in open_banks):
                for b in open_banks:
                    b.row = None
                    b.act_ok = max(b.act_ok, n + self.T["tRP"])
                self.cmd("PREA", -1, 0, 0)
                return True
            return False
        if all(n >= b.act_ok for b in self.banks):
            for b in self.banks:
                b.act_ok = n + self.T["tRFC"]
            self.ref_busy_until = n + self.T["tRFC"]
            self.ref_owed -= 1
            if self.ref_owed <= self.cfg.ref_postpone // 2:     # a forced episode pays back half the debt
                self.ref_forcing = False
            if self.ref_owed == 0:
                self.ref_forcing = False
            self.cmd("REF", -1, 0, 0)
            return True
        return False

    # ---------------------------------------------------------------- command legality and issue
    def cmd(self, name, bank, row, col):
        self.c[name] += 1
        if self.log_cmds:
            self.cmds.append((self.now, name, bank, row, col))

    def act_legal(self, b):
        n = self.now
        bk = self.banks[b]
        if bk.row is not None or n < bk.act_ok or n < self.act_any_ok or n < self.ref_busy_until:
            return False
        if self.ddr and len(self.faw) == 4 and n < self.faw[0] + self.T["tFAW"]:
            return False
        return True

    def pre_legal(self, b):
        bk = self.banks[b]
        return bk.row is not None and self.now >= bk.pre_ok

    def col_legal(self, ch):
        bk = self.banks[ch.bank]
        n = self.now
        if bk.row != ch.row or n < bk.rw_ok:
            return False
        return n >= (self.rd_ok if ch.dir == "R" else self.wr_ok)

    def issue_act(self, b, row):
        n, T, bk = self.now, self.T, self.banks[b]
        bk.row = row
        bk.t_act = n
        bk.rw_ok = n + T["tRCD"]
        bk.pre_ok = max(bk.pre_ok, n + T["tRAS"])
        bk.act_ok = n + T["tRC"]
        bk.hits_since_act = 0
        self.act_any_ok = n + T["tRRD"]
        if self.ddr:
            self.faw = (self.faw + [n])[-4:]
        self.cmd("ACT", b, row, 0)

    def issue_pre(self, b):
        n, bk = self.now, self.banks[b]
        bk.row = None
        bk.close_asap = False
        bk.act_ok = max(bk.act_ok, n + self.T["tRP"])
        self.cmd("PRE", b, 0, 0)

    def issue_col(self, ch, ap):
        n, T, bk, cl, blc = self.now, self.T, self.banks[ch.bank], self.T["CL"], self.bl_c
        ch.issued = n
        if ch.dir == "R":
            if self.ddr:
                self.rd_ok = n + T["tCCD"]
                self.wr_ok = max(self.wr_ok, n + cl + blc + T["TA"] - T["CWL"])
                pre_at = n + T["tRTP"]
                data_end = n + cl + blc - 1
            else:
                self.rd_ok = n + blc
                self.wr_ok = max(self.wr_ok, n + cl + blc + T["TA"])
                pre_at = n + blc
                data_end = n + cl + blc - 1
            ch.data_at = data_end + self.cfg.cmd_lat + self.cfg.cap_lat
            if self.last_dir == "W":
                self.c["turnaround"] += 1
            self.last_dir = "R"
        else:
            if self.ddr:
                self.wr_ok = n + T["tCCD"]
                self.rd_ok = max(self.rd_ok, n + T["CWL"] + blc + T["tWTR"])
                pre_at = n + T["CWL"] + blc + T["tWR"]
            else:
                self.wr_ok = n + blc
                self.rd_ok = max(self.rd_ok, n + blc)
                pre_at = n + blc - 1 + T["tWR"]
            if self.last_dir == "R":
                self.c["turnaround"] += 1
            self.last_dir = "W"
            self.wbuf_used -= ch.nbytes
        bk.pre_ok = max(bk.pre_ok, pre_at)
        bk.last_use = n
        self.c["data_cycles"] += blc
        self.c["useful_bytes"] += ch.hi - ch.lo
        if ap:
            p = max(pre_at, bk.t_act + T["tRAS"])
            bk.row = None
            bk.act_ok = max(bk.act_ok, p + T["tRP"])
            self.cmd("RDA" if ch.dir == "R" else "WRA", ch.bank, ch.row, ch.col)
        else:
            self.cmd("RD" if ch.dir == "R" else "WR", ch.bank, ch.row, ch.col)
        (self.rq if ch.dir == "R" else self.wq).remove(ch)

    # ---------------------------------------------------------------- scheduler
    def blocked(self, ch):
        """Ordering contract (docs/design.md): a read overlapping a queued older write waits for it
        (read-after-write); two writes to overlapping bytes stay in order (write-after-write)."""
        if ch.dir == "R":
            for w in self.wq:
                if w.lo < ch.hi and ch.lo < w.hi:
                    return "raw"
            for w in self.split_w:        # accepted but not yet split: its bytes are in flight too
                if w.addr < ch.hi and ch.lo < w.addr + 4 * w.beats:
                    return "raw"
        else:
            for w in self.wq:
                if w is ch:
                    break
                if w.lo < ch.hi and ch.lo < w.hi:
                    return "waw"
        return None

    def next_cmd(self, ch):
        """The command this chunk needs next: ("COL"|"ACT"|"PRE", legal now)."""
        bk = self.banks[ch.bank]
        if bk.row == ch.row:
            return "COL", self.col_legal(ch)
        if bk.row is None:
            return "ACT", self.act_legal(ch.bank)
        return "PRE", self.pre_legal(ch.bank)

    def classify(self, ch, need):
        if not ch.kind:
            ch.kind = {"COL": "hit", "ACT": "empty", "PRE": "conflict"}[need]
            self.c[ch.kind] += 1

    def other_hit_pending(self, ch):
        for q in (self.rq, self.wq):
            for o in q:
                if o is not ch and o.bank == ch.bank and o.row == ch.row:
                    return True
        return False

    def schedule(self):
        n = self.now
        cfg = self.cfg
        if n < self.ref_busy_until:
            return
        if self.want_refresh():
            if self.do_refresh_step():
                return
            if self.ref_forcing:
                return                   # forced: hold the scheduler until the refresh is issued
        # tRAS max (120 us): a row must not stay open longer. Refresh closes every row at least every
        # (REF_POSTPONE + 1) x tREFI cycles, which is shorter for REF_POSTPONE <= 14; this guard keeps the
        # rule even without refresh (the model's no-refresh reference run).
        for i, bk in enumerate(self.banks):
            if bk.row is not None and n - bk.t_act >= self.T["tRAS_max"] - 64 and self.pre_legal(i):
                self.issue_pre(i)
                return
        if len(self.wq) >= cfg.wm_hi:    # write drain hysteresis
            self.drain = True
        elif len(self.wq) <= cfg.wm_lo:
            self.drain = False
        ready_w = [c for c in self.wq if c.ready <= n]
        chosen = self.pick_fcfs(ready_w) if cfg.sched == "fcfs" else self.pick_frfcfs(ready_w)
        if chosen is None:
            self.adaptive_close()
            return
        ch, need = chosen
        self.classify(ch, need)
        if need == "ACT":
            self.issue_act(ch.bank, ch.row)
        elif need == "PRE":
            self.issue_pre(ch.bank)
        else:
            want = cfg.page == "closed" and not self.other_hit_pending(ch)
            ap = want and self.ap_legal(ch)
            if want and not ap:
                self.banks[ch.bank].close_asap = True
            self.issue_col(ch, ap)

    def pick_fcfs(self, ready_w):
        """FCFS: one queue in arrival order; only the oldest column burst may issue a command (a write
        whose data has not all arrived makes it wait). Reads and writes are not separated, so the
        read-after-write hold never triggers: the overlapping write is always older."""
        allq = self.rq + self.wq
        if not allq:
            return None
        ch = min(allq, key=lambda c: c.born)
        if ch.dir == "W" and ch.ready > self.now:
            return None
        if self.blocked(ch):
            self.c["raw_holds"] += 1
            return None
        need, ok = self.next_cmd(ch)
        return (ch, need) if ok else None

    def pick_frfcfs(self, ready_w):
        """FR-FCFS: overdue requests first (age cap), then row hits, then the oldest, within the class
        being served: reads, unless draining writes (watermarks) or no read can be served (none queued,
        or every queued read held by the read-after-write check)."""
        n, cfg = self.now, self.cfg
        overdue = sorted((c for c in self.rq + ready_w if n - c.born > cfg.age_max), key=lambda c: c.born)
        reads = sorted(self.rq, key=lambda c: c.born)
        writes = sorted(ready_w, key=lambda c: c.born)
        if self.drain:
            classes = [writes, reads]
        else:
            classes = [reads, writes]
        live_over = [c for c in overdue if not self.blocked(c)]
        for ch in live_over:
            need, ok = self.next_cmd(ch)
            if ok:
                self.c["age_esc"] += 1
                return ch, need
        if live_over:
            return None                  # an overdue request waits for timing: nothing may overtake it
        raw_held = False
        for k, cls in enumerate(classes):
            if not cls:
                continue
            if k == 1 and not self.drain and not raw_held and reads:
                break                    # reads are queued and not held: do not switch to writes
            live = [c for c in cls if not self.blocked(c)]
            raw_held = len(live) < len(cls) and cls is reads
            if raw_held and not live:
                self.c["raw_holds"] += 1
            hits = [c for c in live if self.banks[c.bank].row == c.row]
            for ch in hits + live:
                need, ok = self.next_cmd(ch)
                if not ok:
                    continue
                if need == "PRE":
                    # never close a row that still has a serviceable queued hit
                    row = self.banks[ch.bank].row
                    if any(o.bank == ch.bank and o.row == row for o in live):
                        continue
                return ch, need
            if live:
                return None              # the class has work waiting for timing: keep the bus for it
        return None

    def ap_legal(self, ch):
        """SDR: auto-precharge starts at the earliest legal PRECHARGE time (data sheet p. 69) and the data
        sheet does not say the device waits for tRAS, so A10 is used only if that time already meets
        ACT + tRAS. DDR3 devices hold the precharge until tRAS internally."""
        if self.ddr:
            return True
        n, T, bk = self.now, self.T, self.banks[ch.bank]
        pre_at = n + self.bl_c if ch.dir == "R" else n + self.bl_c - 1 + T["tWR"]
        return pre_at >= bk.t_act + T["tRAS"]

    def adaptive_close(self):
        """Adaptive page: with the command bus free, close a row idle for PAGE_TIMEOUT cycles and with
        no queued hit."""
        for i, bk in enumerate(self.banks):
            if bk.close_asap and bk.row is not None and self.pre_legal(i):
                bk.close_asap = False
                if not any(o.bank == i and o.row == bk.row for o in self.rq + self.wq):
                    self.issue_pre(i)
                    return
        if self.cfg.page != "adaptive":
            return
        for i, bk in enumerate(self.banks):
            if bk.row is not None and self.now - bk.last_use >= self.cfg.page_timeout and self.pre_legal(i):
                if not any(o.bank == i and o.row == bk.row for o in self.rq + self.wq):
                    self.issue_pre(i)
                    return

    # ---------------------------------------------------------------- run
    def busy(self):
        return self.pending or self.rq or self.wq or self.split_r or self.split_w or self.rob_order or \
            self.b_pending or (self.cpu is not None and not self.cpu.finished(self))

    def run(self):
        if self.replay == "timed":
            # deps: how many requests completed (in the recording) before this one was issued
            for r in self.reqs:
                r.deps = bisect.bisect_right(self.done0_list, r.t - 1)
        t0 = int(min(r.t for r in self.reqs) * self.scale) if (self.reqs and self.replay == "timed") else 0
        self.now = t0
        self.ref_credit_t = t0 + self.T["tREFI"]
        while self.busy():
            if self.now - t0 > self.max_cycles:
                raise RuntimeError(f"model did not finish in {self.max_cycles} cycles ({self.cfg.label()})")
            if self.cpu is not None:
                self.cpu.tick(self)
            self.refresh_tick()
            self.accept()
            self.feed_queues()
            self.schedule()
            self.return_reads()
            self.now += 1
        self.t_start, self.t_end = t0, self.now
        return self.metrics()

    def metrics(self):
        span = max(1, self.t_end - self.t_start)
        done = [r for r in self.reqs]
        if self.cpu is not None:
            done += self.cpu.reqs
        lat = sorted(r.first - r.acc for r in done if r.dir == "R")
        lat_dma = sorted(r.first - r.acc for r in self.reqs if r.dir == "R")
        lat_cpu = sorted(r.first - r.acc for r in (self.cpu.reqs if self.cpu else []) if r.dir == "R")

        def pct(v, p):
            return v[min(len(v) - 1, int(math.ceil(p / 100 * len(v))) - 1)] if v else None

        cols = self.c["RD"] + self.c["WR"] + self.c["RDA"] + self.c["WRA"]
        m = {
            "config": self.cfg.label(), "cycles": span, "requests": len(done),
            "useful_bytes": self.c["useful_bytes"],
            "efficiency": self.c["useful_bytes"] / (span * self.bytes_per_cycle),
            "dq_busy": self.c["data_cycles"] / span,
            "mb_s": self.c["useful_bytes"] / (span * self.T["tck_ns"] * 1e-9) / 1e6,
            "row_hit": self.c["hit"] / max(1, cols), "row_empty": self.c["empty"] / max(1, cols),
            "row_conflict": self.c["conflict"] / max(1, cols),
            "lat_mean": sum(lat) / len(lat) if lat else None, "lat_p99": pct(lat, 99),
            "lat_max": lat[-1] if lat else None,
            "dma_lat_p99": pct(lat_dma, 99), "cpu_lat_mean": sum(lat_cpu) / len(lat_cpu) if lat_cpu else None,
            "cpu_lat_p99": pct(lat_cpu, 99), "cpu_lat_max": lat_cpu[-1] if lat_cpu else None,
            "cpu_reqs": len(self.cpu.reqs) if self.cpu else 0,
            "refresh_share": self.c["REF"] * self.T["tRFC"] / span, "max_ref_owed": self.max_owed,
            "turnarounds_per_kb": self.c["turnaround"] / max(1, self.c["useful_bytes"] / 1024),
            "act_per_kb": self.c["ACT"] / max(1, self.c["useful_bytes"] / 1024),
            "counts": dict(self.c),
        }
        return m


# ------------------------------------------------------------------------------------- traffic


def load_trace(path, read_base=None, write_base=None):
    """model/traces/*.trace -> list of Req. Reads and writes are moved to their own SDRAM bases
    (placement); None keeps the recorded data-RAM offsets."""
    reqs = []
    for ln in open(path):
        if ln.startswith("#") or not ln.strip():
            continue
        t, d, _id, a, beats, done = ln.split()
        reqs.append(Req(len(reqs), int(t), d, int(a, 16), int(beats), "dma", done0=int(done)))
    lo = {d: min((r.addr for r in reqs if r.dir == d), default=0) for d in "RW"}
    for r in reqs:
        base = read_base if r.dir == "R" else write_base
        if base is not None:
            r.addr = base + (r.addr - lo[r.dir])
    return reqs


class CpuGen:
    """The CPU through axil2axi4: one single-beat access at a time (in-order core, uncached window),
    a think time between them, uniform or local addresses in [base, base + span)."""

    def __init__(self, think, base, span, write_frac=0.3, locality=0.0, seed=1, n_max=None):
        import random
        self.rng = random.Random(seed)
        self.think, self.base, self.span = think, base, span
        self.write_frac, self.locality = write_frac, locality
        self.reqs = []
        self.cur = None
        self.next_t = None
        self.hot = base
        self.n_max = n_max                  # CPU-only runs: stop after this many accesses

    def finished(self, model):
        """With a DMA trace the CPU issues while the trace runs; alone, it stops after n_max accesses."""
        return self.cur is None and self.stopped(model)

    def stopped(self, model):
        return len(self.reqs) >= self.n_max if self.n_max is not None else model.dma_left == 0

    def tick(self, model):
        if self.cur is not None:
            r = self.cur
            if r.done >= 0 and model.now > r.done:
                self.cur = None
                self.next_t = model.now + self.rng.randint(self.think // 2, self.think * 3 // 2)
            return
        if self.stopped(model):
            return
        if self.next_t is None:
            self.next_t = model.now + self.rng.randint(0, self.think)
        if model.now < self.next_t:
            return
        if self.rng.random() < self.locality:
            a = self.hot + 4 * self.rng.randrange(256)                 # within a 1 KB window
        else:
            a = self.base + 4 * self.rng.randrange(self.span // 4)
            self.hot = (a // 1024) * 1024
        d = "W" if self.rng.random() < self.write_frac else "R"
        r = Req(-1, model.now, d, a, 1, "cpu")
        self.reqs.append(r)
        model.pending.insert(0, r)
        self.cur = r


def synthetic(kind, dq, n=256, beats=16, seed=1):
    """Stress patterns (saturate replay): row thrash in one bank, bank-parallel streams, 2^k strides."""
    import random
    rng = random.Random(seed)
    row_bytes = 512 * dq // 8
    reqs = []
    if kind == "thrash":            # alternate two rows of bank 0 under row-bank-column
        for i in range(n):
            reqs.append(Req(i, 0, "R", (i % 2) * 4 * row_bytes * 8 + (i // 2 % 16) * 64, beats, "syn"))
    elif kind == "bankpar":         # four sequential read streams, one per quarter of the device
        quarter = 512 * 4 * 8192 * dq // 8 // 4
        for i in range(n):
            s = i % 4
            reqs.append(Req(i, 0, "R", s * quarter + (i // 4) * beats * 4, beats, "syn"))
    elif kind == "stride":          # 4 KB strides: the power-of-two pattern bank XOR is meant for
        for i in range(n):
            reqs.append(Req(i, 0, "R" if i % 2 == 0 else "W", (i * 4096) % (1 << 24), beats, "syn"))
    elif kind == "random":
        for i in range(n):
            reqs.append(Req(i, 0, "R" if rng.random() < 0.7 else "W", 4 * rng.randrange(1 << 22), 1, "syn"))
    return reqs
