// tb_rbb.cpp -- OpenOCD remote_bitbang server driving jtag_tap_min in Verilator (tool qualification).
#include "Vjtag_tap_min.h"
#include <arpa/inet.h>
#include <cstdio>
#include <cstdlib>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>
int main(int argc, char** argv) {
    int port = argc > 1 ? atoi(argv[1]) : 9823;
    Vjtag_tap_min t; t.trst_n = 0; t.tck = 0; t.eval(); t.trst_n = 1; t.eval();
    int s = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    sockaddr_in a{}; a.sin_family = AF_INET; a.sin_port = htons(port); a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(s, (sockaddr*)&a, sizeof a) || listen(s, 1)) { perror("bind"); return 1; }
    printf("listening on %d\n", port); fflush(stdout);
    int c = accept(s, nullptr, nullptr); long cmds = 0; char ch;
    while (read(c, &ch, 1) == 1) {
        cmds++;
        if (ch >= '0' && ch <= '7') { int v = ch - '0'; t.tck = (v >> 2) & 1; t.tms = (v >> 1) & 1; t.tdi = v & 1; t.eval(); }
        else if (ch == 'R') { char o = t.tdo ? '1' : '0'; if (write(c, &o, 1) != 1) break; }
        else if (ch >= 'r' && ch <= 'u') { t.trst_n = !((ch - 'r') >> 1); t.eval(); }
        else if (ch == 'Q') break;
    }
    printf("client closed after %ld commands\n", cmds); close(c); close(s); return 0;
}
