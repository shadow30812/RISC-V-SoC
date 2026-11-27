# tools_env.sh -- tool paths for the EE Core portfolio projects.
# Source it (". ../tools_env.sh") before running Makefiles or scripts.
# Paths are APPENDED so the system Verilator 5.030 / Icarus 13 stay first
# (those are the versions recorded in the results); oss-cad-suite supplies
# yosys + slang, sby, z3/cvc5 and yosys-smtbmc; Vivado supplies the FPGA flow;
# riscv-none-elf-gcc builds RV32I firmware and riscv-tests.
OSS_CAD_BIN=${OSS_CAD_BIN:-~/eda/oss-cad-suite/bin}
VIVADO_BIN=${VIVADO_BIN:-~/Vivado/2026.1/Vivado/bin}
# xPack GNU RISC-V embedded GCC 15.2.0-1 (riscv-none-elf-*), installed in tmp/toolchains
_TMP_DIR=$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)
RISCV_BIN=${RISCV_BIN:-$_TMP_DIR/toolchains/xpack-riscv-none-elf-gcc-15.2.0-1/bin}
case ":$PATH:" in *":$OSS_CAD_BIN:"*) ;; *) PATH="$PATH:$OSS_CAD_BIN" ;; esac
case ":$PATH:" in *":$VIVADO_BIN:"*) ;; *) PATH="$PATH:$VIVADO_BIN" ;; esac
case ":$PATH:" in *":$RISCV_BIN:"*) ;; *) PATH="$PATH:$RISCV_BIN" ;; esac
export PATH
# Sky130 HD standard cells, typical corner (read-only; optional ASIC flow)
SKY130_LIB=${SKY130_LIB:-~/eda/open_pdks/sky130/sky130A/libs.ref/sky130_fd_sc_hd/lib/sky130_fd_sc_hd__tt_025C_1v80.lib}
export SKY130_LIB
# OpenROAD (place and route: asic_flow, dft_flow); the cell Verilog models are found beside SKY130_LIB
OPENROAD_BIN=${OPENROAD_BIN:-~/eda/install/OpenROAD/bin/openroad}
export OPENROAD_BIN
