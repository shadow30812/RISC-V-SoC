// rbb_dpi.c -- OpenOCD remote_bitbang server as DPI-C functions, for SystemVerilog benches that keep their
// own clocks (rv_fft_soc tb/tb_soc.sv with +jtag_rbb=<port>). The bench calls rbb_step() in a loop:
//   return -1     nothing from OpenOCD yet (the bench lets simulated time pass)
//          0..7   set tck / tms / tdi (bits 2 / 1 / 0); the bench applies them and waits one half TCK period
//          16..19 set trst / srst (bit 1 / bit 0, 1 = asserted)
//          99     OpenOCD quit (or closed the connection)
// 'R' (read TDO) is answered inside rbb_step with the tdo value the bench passes in, which is the pin
// value after the previous command and the time the bench let pass since. 'B' / 'b' are ignored.
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#ifdef __cplusplus
extern "C" {
#endif

static int conn = -1;
static unsigned char buf[16384];
static int head = 0, tail = 0;
static long long commands = 0;

int rbb_open(int port) {
    int s = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a;
    memset(&a, 0, sizeof a);
    a.sin_family = AF_INET;
    a.sin_port = htons(port);
    a.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (bind(s, (struct sockaddr*)&a, sizeof a) || listen(s, 1)) { perror("rbb bind"); return -1; }
    printf("RBB listening on %d\n", port);
    fflush(stdout);
    conn = accept(s, NULL, NULL);
    close(s);
    setsockopt(conn, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
    printf("RBB client connected\n");
    fflush(stdout);
    return 0;
}

static int fill(int wait_ms) {
    if (head < tail) return 1;
    struct pollfd p = {conn, POLLIN, 0};
    if (poll(&p, 1, wait_ms) <= 0) return 0;
    ssize_t n = read(conn, buf, sizeof buf);
    if (n <= 0) return -1;
    head = 0;
    tail = (int)n;
    return 1;
}

int rbb_step(int tdo) {
    if (conn < 0) return 99;
    for (;;) {
        int f = fill(0);
        if (f < 0) return 99;
        if (f == 0) return -1;
        unsigned char c = buf[head++];
        commands++;
        if (c >= '0' && c <= '7') return c - '0';
        if (c >= 'r' && c <= 'u') return 16 + (c - 'r');
        if (c == 'R') {
            char o = tdo ? '1' : '0';
            if (write(conn, &o, 1) != 1) return 99;
            continue;
        }
        if (c == 'Q') return 99;
        // 'B', 'b' and anything else: ignored
    }
}

long long rbb_commands(void) { return commands; }

#ifdef __cplusplus
}
#endif
