// rbb_main.cpp -- OpenOCD remote_bitbang server around a Verilator model (rv_debug benches).
//
// The model's top has the ports clk, ext_rst_n, tck, tms, tdi, trst_n, tdo. TOP_CLASS / TOP_HEADER name it.
// Protocol (OpenOCD doc/manual/jtag/drivers/remote_bitbang.txt): '0'..'7' set tck/tms/tdi (bits 2/1/0),
// 'R' read TDO ('0'/'1'), 'r'..'u' set trst/srst (bit 1 trst, bit 0 srst; 1 = asserted), 'B'/'b' blink,
// 'Q' quit. clk_cpu runs CPU_PER_EDGE cycles after every pin change, and IDLE_CYCLES cycles whenever
// OpenOCD sends nothing, so the hart keeps running between scans.
//
// Usage: sim [--port N] [--cpu-per-edge K] [--idle-cycles M] [--max-cycles C]
// On exit it prints "RBB_STATS commands=.. tck_rising=.. clk_cycles=.." for the scripts.
#include TOP_HEADER
#include "verilated.h"
#include <arpa/inet.h>
#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <string>
#include <sys/socket.h>
#include <unistd.h>

static TOP_CLASS* top;
static unsigned long long clk_cycles = 0;

static void tick_cpu(int n) {
    for (int i = 0; i < n; i++) {
        top->clk = 1; top->eval();
        top->clk = 0; top->eval();
        clk_cycles++;
    }
}

int main(int argc, char** argv) {
    Verilated::commandArgs(argc, argv);
    int port = 9823, cpu_per_edge = 2, idle_cycles = 64;
    unsigned long long max_cycles = 0;
    for (int i = 1; i + 1 < argc; i++) {
        std::string a = argv[i];
        if (a == "--port") port = atoi(argv[++i]);
        else if (a == "--cpu-per-edge") cpu_per_edge = atoi(argv[++i]);
        else if (a == "--idle-cycles") idle_cycles = atoi(argv[++i]);
        else if (a == "--max-cycles") max_cycles = strtoull(argv[++i], nullptr, 0);
    }
    top = new TOP_CLASS;
    top->clk = 0; top->tck = 0; top->tms = 1; top->tdi = 0; top->trst_n = 1; top->ext_rst_n = 0;
    top->eval();
    tick_cpu(8);
    top->ext_rst_n = 1; top->eval();
    tick_cpu(8);

    int s = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    sockaddr_in a{}; a.sin_family = AF_INET; a.sin_port = htons(port); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(s, (sockaddr*)&a, sizeof a) || listen(s, 1)) { perror("bind"); return 1; }
    printf("RBB listening on %d\n", port); fflush(stdout);
    int c = accept(s, nullptr, nullptr);
    setsockopt(c, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    unsigned long long cmds = 0, tck_rise = 0;
    int last_tck = 0;
    char buf[8192], out[8192];
    bool quit = false;
    while (!quit && !Verilated::gotFinish()) {
        pollfd p{c, POLLIN, 0};
        int pr = poll(&p, 1, 0);
        if (pr == 0) {                       // nothing from OpenOCD: let the SoC run
            tick_cpu(idle_cycles);
            if (max_cycles && clk_cycles > max_cycles) break;
            continue;
        }
        ssize_t n = read(c, buf, sizeof buf);
        if (n <= 0) break;
        int no = 0;
        for (ssize_t i = 0; i < n; i++) {
            char ch = buf[i];
            cmds++;
            if (ch >= '0' && ch <= '7') {
                int v = ch - '0';
                top->tck = (v >> 2) & 1; top->tms = (v >> 1) & 1; top->tdi = v & 1;
                top->eval();
                if (top->tck && !last_tck) tck_rise++;
                last_tck = top->tck;
                tick_cpu(cpu_per_edge);
            } else if (ch == 'R') {
                out[no++] = top->tdo ? '1' : '0';
                if (no == (int)sizeof out) { if (write(c, out, no) != no) quit = true; no = 0; }
            } else if (ch >= 'r' && ch <= 'u') {
                int v = ch - 'r';
                top->trst_n = !((v >> 1) & 1);
                top->ext_rst_n = !(v & 1);
                top->eval();
                tick_cpu(cpu_per_edge);
            } else if (ch == 'Q') { quit = true; break; }
        }
        if (no && write(c, out, no) != no) break;
    }
    printf("RBB_STATS commands=%llu tck_rising=%llu clk_cycles=%llu\n", cmds, tck_rise, clk_cycles);
    fflush(stdout);
    close(c); close(s);
    top->final();
    delete top;
    return 0;
}
