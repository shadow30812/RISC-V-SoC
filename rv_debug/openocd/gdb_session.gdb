# gdb_session.gdb -- Phase 5/6 scripted GDB session on the FFT firmware (scripts/run_soc_session.py --gdb).
# Each check prints "CHECK PASS|FAIL <name>"; the runner collects them.
set pagination off
set confirm off
set remotetimeout 600
printf "connected, pc=%#x\n", $pc

# --- software breakpoint at a function, backtrace, registers
break fft_push_frame
continue
if $pc == fft_push_frame
  printf "CHECK PASS gdb_break_function\n"
else
  printf "CHECK FAIL gdb_break_function pc=%#x\n", $pc
end
bt
info registers a0 a1 sp ra
set $ret = $ra
finish
if $pc == $ret
  printf "CHECK PASS gdb_finish_returns_to_caller\n"
else
  printf "CHECK FAIL gdb_finish pc=%#x ra=%#x\n", $pc, $ret
end
delete

# --- instruction steps and a source-line step
set $p0 = $pc
stepi
stepi
stepi
if $pc != $p0
  printf "CHECK PASS gdb_stepi\n"
else
  printf "CHECK FAIL gdb_stepi\n"
end
x/3i $pc
next
info line *$pc

# --- hardware watchpoint (store trigger) on a global the driver writes
set $old = fft_push_cycles
watch fft_push_cycles
continue
if fft_push_cycles != $old
  printf "CHECK PASS gdb_hw_watchpoint value %u -> %u\n", $old, fft_push_cycles
else
  printf "CHECK FAIL gdb_hw_watchpoint\n"
end
delete

# --- hardware breakpoint
hbreak fft_pop_frame
continue
if $pc == fft_pop_frame
  printf "CHECK PASS gdb_hbreak\n"
else
  printf "CHECK FAIL gdb_hbreak pc=%#x\n", $pc
end
delete

# --- register and memory writes
set $t6 = 0x5a5aa5a5
if $t6 == 0x5a5aa5a5
  printf "CHECK PASS gdb_register_write\n"
else
  printf "CHECK FAIL gdb_register_write\n"
end
set var fft_pop_cycles = 0x1234
if fft_pop_cycles == 0x1234
  printf "CHECK PASS gdb_memory_write\n"
else
  printf "CHECK FAIL gdb_memory_write\n"
end

# --- reset, clobber the image, load it again over JTAG, verify, run to the end
monitor reset halt
maintenance flush register-cache
if $pc == 0
  printf "CHECK PASS gdb_reset_halt_at_0\n"
else
  printf "CHECK FAIL gdb_reset_halt pc=%#x\n", $pc
end
set {int}0 = 0
set {int}0x10000 = 0
load
compare-sections
if *(int*)0 != 0
  printf "CHECK PASS gdb_load_restored_text\n"
else
  printf "CHECK FAIL gdb_load\n"
end
# the reloaded program runs from the reset vector to its end: the final "j ." of crt0.S's _exit, after
# _exit has written the program's result to the TEST register
break crt0.S:49
continue
if (unsigned)$pc > (unsigned)&_exit && (unsigned)$pc < (unsigned)&_exit + 0x40
  printf "CHECK PASS gdb_reloaded_program_reaches_exit\n"
else
  printf "CHECK FAIL gdb_reloaded_program pc=%#x\n", $pc
end
delete
monitor shutdown
