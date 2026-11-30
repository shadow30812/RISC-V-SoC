"""riscv-tests/debug target: rv_fft_soc v2.3 (EN_DEBUG) in Verilator, OpenOCD over remote_bitbang.

Run from third_party/riscv-tests/debug (rv_debug/scripts/run_debug_suite.py does it):
    ./gdbserver.py --gdb <riscv-none-elf-gdb> --server_cmd <openocd> <this file> [test]
create() starts tb_soc built by rv_fft_soc/scripts/soclib.py (SOC_CORE=v2m_sdram_dbg) with a one-word "j ."
image and +jtag_rbb on a free port; every test then loads its own program with GDB's `load` through system
bus access. Hart facts: RV32IM_Zicsr (misa 0x40001100), M-mode only, 2 mcontrol triggers, no program buffer.
"""
import os
import pathlib
import socket
import subprocess
import tempfile
import time

import targets
import testlib

HERE = pathlib.Path(__file__).resolve().parent
TMP = HERE.parents[2]
SOC = TMP / "rv_fft_soc"
SIM = pathlib.Path(os.environ.get("RVSOC_SIM", ""))


class RvSocHart(targets.Hart):
    xlen = 32
    misa = 0x40001100
    ram = 0x00010000                     # data RAM (debugger view): memory tests write here
    ram_size = 16 * 1024
    bad_address = 0x20000000             # nothing decodes it: system bus access answers sberror 2
    instruction_hardware_breakpoint_count = 2
    reset_vectors = [0]
    link_script_path = "rvsoc32.lds"
    progbufsize = 0


class RvSocSim:
    def __init__(self):
        s = socket.socket()
        s.bind(("127.0.0.1", 0))
        self.port = s.getsockname()[1]
        s.close()
        self.logfile = tempfile.NamedTemporaryFile(prefix="rvsoc_", suffix=".log", delete=False)
        self.lognames = [self.logfile.name]
        hexf = HERE / "spin.hex"
        if not hexf.exists():
            hexf.write_text("0000006f\n")
        cpus = os.environ.get("DBG_CPUS") or f"0-{min(os.cpu_count() or 1, 12) - 1}"   # as scripts/dbglib.py
        cmd = ["nice", "-n", "19", "taskset", "-c", cpus, str(SIM), f"+hex={hexf}", f"+jtag_rbb={self.port}",
               "+t_cpu=8000", "+max_cycles=2000000000"]
        self.process = subprocess.Popen(cmd, stdout=self.logfile, stderr=subprocess.STDOUT, cwd=SOC)
        t0 = time.time()
        while "RBB listening" not in open(self.logfile.name).read():
            if self.process.poll() is not None or time.time() - t0 > 60:
                raise testlib.TestLibError("rv_fft_soc simulation did not start")
            time.sleep(0.1)
        os.environ["REMOTE_BITBANG_HOST"] = "127.0.0.1"
        os.environ["REMOTE_BITBANG_PORT"] = str(self.port)

    def __del__(self):
        try:
            self.process.kill()
            self.process.wait()
        except OSError:
            pass


class rvsoc32(targets.Target):
    harts = [RvSocHart()]
    openocd_config_path = "rvsoc.cfg"
    timeout_sec = 300
    server_timeout_sec = 600
    supports_clint_mtime = True
    clint_addr = 0x80060000              # axil_clint (rv_fft_soc memory_map.md section 10)
    support_hasel = False
    # the xPack OpenOCD 0.12 build has no `riscv memory_sample` / `repeat_read` (riscv-openocd fork only)
    support_memory_sampling = False
    support_mcontrol6 = False            # the triggers are mcontrol (type 2)
    support_manual_hwbp = True
    test_semihosting = False
    implements_page_virtual_memory = False
    support_icount = False
    support_itrigger = False
    support_etrigger = False
    support_unavailable_control = False
    invalid_memory_returns_zero = False

    def create(self):
        return RvSocSim()
