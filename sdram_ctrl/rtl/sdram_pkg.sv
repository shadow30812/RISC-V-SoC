// sdram_pkg: types and constants shared by the sdram_ctrl RTL.
//
// Timing defaults: MT48LC16M16A2-6A at 125 MHz (tCK 8 ns), Micron 256Mb SDR data sheet
// 256Mb_sdr.pdf Rev. W 05/15, Table 12 / 13, converted with the data sheet's rule (p. 51: divide by
// tCK and round up). The same values are the reset values in rdl/sdram_ctrl.rdl and the model's
// TIMING["sdr_6a"] (docs/policy_study.md section 2).
`default_nettype none

package sdram_pkg;

    // command on the SDRAM pins: {CS#, RAS#, CAS#, WE#} (data sheet Table 14)
    typedef enum logic [3:0] {
        CMD_NOP  = 4'b0111,
        CMD_ACT  = 4'b0011,
        CMD_RD   = 4'b0101,
        CMD_WR   = 4'b0100,
        CMD_PRE  = 4'b0010,     // A10 = 1: PRECHARGE ALL
        CMD_REF  = 4'b0001,
        CMD_LMR  = 4'b0000
    } cmd_e;

    typedef struct packed {
        cmd_e        cmd;
        logic [1:0]  ba;
        logic [12:0] a;
    } sd_cmd_t;

    // device timing in clk cycles (TIMING0..2 registers)
    typedef struct packed {
        logic [3:0]  trcd;
        logic [3:0]  trp;
        logic [4:0]  tras;
        logic [4:0]  trc;
        logic [3:0]  trrd;
        logic [3:0]  twr;
        logic [3:0]  tmrd;
        logic [5:0]  trfc;
        logic [15:0] trefi;
    } timing_t;

    localparam timing_t TIMING_6A_125 = '{trcd: 4'd3, trp: 4'd3, tras: 5'd6, trc: 5'd8, trrd: 4'd2, twr: 4'd2,
                                          tmrd: 4'd2, trfc: 6'd8, trefi: 16'd976};
    // the -7E part at 125 MHz (Table 12: tRCD / tRP 15, tRAS 37, tRC 60, tRRD / tWR 14, tRFC 66 ns), which
    // allows CL 2 at 8 ns; used as TIMING_RST when that part is fitted
    localparam timing_t TIMING_7E_125 = '{trcd: 4'd2, trp: 4'd2, tras: 5'd5, trc: 5'd8, trrd: 4'd2, twr: 4'd2,
                                          tmrd: 4'd2, trfc: 6'd9, trefi: 16'd976};

    // mode register contents (MODE register): CAS latency and burst length code (beats = 1 << bl_code)
    typedef struct packed {
        logic [1:0] cl;         // 2 or 3 (0 and 1 act as 3)
        logic [1:0] bl_code;    // 0: 1, 1: 2, 2: 4, 3: 8
    } mode_t;

    // the LOAD MODE REGISTER op-code (data sheet p. 47): BL M[2:0], sequential M3 = 0, CL M[6:4],
    // standard operation M[8:7] = 0, burst writes M9 = 0, M[12:10] = 0
    function automatic logic [12:0] lmr_opcode(mode_t m);
        logic [1:0] cl = (m.cl == 2'd2) ? 2'd2 : 2'd3;
        return {3'b000, 1'b0, 2'b00, 1'b0, cl, 1'b0, 1'b0, m.bl_code};
    endfunction

    function automatic logic [3:0] cl_cycles(logic [1:0] cl);
        return (cl == 2'd2) ? 4'd2 : 4'd3;
    endfunction

    function automatic logic [3:0] bl_beats(logic [1:0] bl_code);
        return 4'd1 << bl_code;
    endfunction

    // scheduler policy (CONTROL / POLICY / ADDR_MAP registers)
    typedef struct packed {
        logic       frfcfs;
        logic [1:0] page;           // 0 open, 1 closed, 2 adaptive
        logic [9:0] age_max;
        logic [4:0] wm_hi;
        logic [4:0] wm_lo;
        logic [7:0] page_timeout;
        logic [3:0] ref_postpone;   // 15 acts as 14
        logic [1:0] amap;           // 0 row-bank-col, 1 bank-row-col, 2 bank XOR
    } policy_t;

endpackage

`default_nettype wire
