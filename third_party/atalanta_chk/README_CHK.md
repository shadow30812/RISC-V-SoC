Diagnosis build: original parameter.h, sim.cpp with the bound check of ../atalanta_big (dft_flow findings T10).

- Added later: the same bound check at the third place the packet counter advances, in test generation
  (`sim.cpp`, after `fill_patterns`). The first diagnosis run (`dft_flow/runs/kf/atpg_chk_diagnosis`) had only the
  two checks in the fault simulation, and crashed without either firing.
