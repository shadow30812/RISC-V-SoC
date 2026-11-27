// sdram_part: the device's timing, from the Micron 256Mb SDR data sheet (256Mb_sdr.pdf Rev. W 05/15,
// Table 12 "Electrical Characteristics and Recommended AC Operating Conditions" and Table 13 "AC
// Functional Characteristics"), in nanoseconds or clocks as the data sheet gives them. Written for
// the checker from the data sheet only; converted to cycles with the data sheet's rule (p. 51):
// divide by tCK and round up.
class sdram_part extends uvm_object;
    string grade = "-6A";
    real tRCD = 18, tRP = 18, tRAS = 42, tRAS_MAX = 120000, tRC = 60, tRRD = 12, tWR = 12, tRFC = 60;
    real tREF_MS = 64;           // 8192 refreshes per 64 ms
    int  tMRD_CK = 2;            // Table 13 (clocks)
    int  tCDL_CK = 1;            // last data-in to new READ/WRITE (Table 13)
    real tCK2_MIN = 10, tCK3_MIN = 6;   // minimum clock period for CL 2 and CL 3
    real INIT_US = 100;          // power-up wait (p. 44)
    int  ROWS = 8192, COLS = 512, BANKS = 4;

    `uvm_object_utils(sdram_part)
    function new(string name = "sdram_part");
        super.new(name);
    endfunction

    function void set_grade(string g);
        grade = g;
        case (g)
            "-6A": begin tRCD = 18; tRP = 18; tRAS = 42; tRC = 60; tRRD = 12; tWR = 12; tRFC = 60; tCK2_MIN = 10; tCK3_MIN = 6; end
            "-7E": begin tRCD = 15; tRP = 15; tRAS = 37; tRC = 60; tRRD = 14; tWR = 14; tRFC = 66; tCK2_MIN = 7.5; tCK3_MIN = 7; end
            "-75": begin tRCD = 20; tRP = 20; tRAS = 44; tRC = 66; tRRD = 15; tWR = 15; tRFC = 66; tCK2_MIN = 10; tCK3_MIN = 7.5; end
            default: `uvm_fatal("PART", {"unknown speed grade ", g})
        endcase
    endfunction

    // ns -> clock cycles, rounded up (data sheet p. 51); exact multiples are not rounded up
    static function int cyc(real ns, real tck);
        return int'($ceil(ns / tck - 1e-6));
    endfunction
endclass
