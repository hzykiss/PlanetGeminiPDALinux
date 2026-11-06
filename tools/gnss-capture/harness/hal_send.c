#include <sys/socket.h>
#include <sys/un.h>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>
#include <errno.h>
#include <unistd.h>
/* 用法: hal_send <name> <len:110|108> cmd...  （抽象 socket，sun_path[0]=0） */
int main(int argc, char **argv)
{
    if (argc < 4) { fprintf(stderr, "usage: %s NAME {110|108} CMD...\n", argv[0]); return 2; }
    struct sockaddr_un a;
    memset(&a, 0, sizeof a);
    a.sun_family = AF_UNIX;
    size_t nl = strlen(argv[1]);
    if (nl + 1 > sizeof a.sun_path) { fprintf(stderr, "name too long\n"); return 2; }
    memcpy(a.sun_path + 1, argv[1], nl);
    int len = atoi(argv[2]);
    int fd = socket(AF_UNIX, SOCK_DGRAM, 0);
    if (fd < 0) { perror("socket"); return 1; }
    for (int i = 3; i < argc; i++) {
        unsigned int msg[2] = { 1u, (unsigned)strtoul(argv[i], NULL, 0) };
        ssize_t n = sendto(fd, msg, sizeof msg, 0, (struct sockaddr *)&a, (socklen_t)len);
        printf("cmd 0x%02x len=%d -> %zd %s\n", msg[1], len, n, n < 0 ? strerror(errno) : "ok");
        fflush(stdout);
    }
    close(fd);
    return 0;
}
