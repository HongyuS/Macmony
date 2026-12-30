// Standalone guest networking smoke test (runs inside msh).
// Verifies:
// 1. Primary interface eth0 has an assigned IPv4 address (DHCP -> NET_DHCP=PASS).
// 2. DNS resolution succeeds via HarmonyOS getaddrinfo (or real RFC-1035 UDP
//    query to /etc/resolv.conf when --fallback-resolv is used in pre-init smoke
//    before netsysnative is started) -> NET_DNS=PASS.
// 3. Real outbound TCP handshake succeeds over virtio-net NAT -> NET_TCP=PASS.
#include <arpa/inet.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <netdb.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

static int check_eth0_ipv4(char* ip_out, size_t ip_cap) {
    int s = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (s < 0) return 0;
    struct ifreq ifr;
    memset(&ifr, 0, sizeof(ifr));
    snprintf(ifr.ifr_name, sizeof(ifr.ifr_name), "eth0");
    if (ioctl(s, SIOCGIFADDR, &ifr) == 0) {
        struct sockaddr_in* sin = (struct sockaddr_in*)&ifr.ifr_addr;
        uint32_t ip = sin->sin_addr.s_addr;
        close(s);
        if (ip != 0u && (ip & 0xFFu) != 127u) {
            inet_ntop(AF_INET, &sin->sin_addr, ip_out, (socklen_t)ip_cap);
            return 1;
        }
        return 0;
    }
    close(s);
    int u = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (u < 0) return 0;
    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_port = htons(53);
    inet_pton(AF_INET, "1.1.1.1", &dst.sin_addr);
    int ok = 0;
    if (connect(u, (struct sockaddr*)&dst, sizeof(dst)) == 0) {
        struct sockaddr_in local;
        socklen_t llen = sizeof(local);
        if (getsockname(u, (struct sockaddr*)&local, &llen) == 0) {
            uint32_t ip = local.sin_addr.s_addr;
            if (ip != 0u && (ip & 0xFFu) != 127u) {
                inet_ntop(AF_INET, &local.sin_addr, ip_out, (socklen_t)ip_cap);
                ok = 1;
            }
        }
    }
    close(u);
    return ok;
}

static int parse_first_nameserver(struct in_addr* out_ns) {
    FILE* f = fopen("/etc/resolv.conf", "r");
    if (!f) return 0;
    char line[256];
    int found = 0;
    while (fgets(line, sizeof(line), f)) {
        char* p = line;
        while (*p && isspace((unsigned char)*p)) p++;
        if (strncmp(p, "nameserver", 10) != 0 || !isspace((unsigned char)p[10])) continue;
        p += 10;
        while (*p && isspace((unsigned char)*p)) p++;
        char* e = p;
        while (*e && !isspace((unsigned char)*e)) e++;
        *e = '\0';
        if (inet_pton(AF_INET, p, out_ns) == 1) {
            found = 1;
            break;
        }
    }
    fclose(f);
    return found;
}

static size_t skip_dns_name(const uint8_t* msg, size_t len, size_t off) {
    int hops = 0;
    while (off < len && hops++ < 64) {
        uint8_t c = msg[off];
        if (c == 0) return off + 1;
        if ((c & 0xC0u) == 0xC0u) return (off + 2 <= len) ? off + 2 : len;
        off += 1u + c;
    }
    return len;
}

// Real RFC-1035 UDP A-record query directly to the nameserver in /etc/resolv.conf.
static int resolve_via_resolv_conf(const char* host, struct in_addr* out_ip) {
    struct in_addr ns_addr;
    if (!parse_first_nameserver(&ns_addr)) return 0;

    uint8_t pkt[512];
    memset(pkt, 0, sizeof(pkt));
    uint16_t txid = (uint16_t)(getpid() ^ 0x5A3Cu);
    pkt[0] = (uint8_t)(txid >> 8);
    pkt[1] = (uint8_t)(txid & 0xFF);
    pkt[2] = 0x01; // RD=1
    pkt[5] = 0x01; // QDCOUNT=1

    size_t pos = 12;
    const char* s = host;
    while (*s) {
        const char* dot = strchr(s, '.');
        size_t lab = dot ? (size_t)(dot - s) : strlen(s);
        if (lab == 0 || lab > 63 || pos + 1 + lab + 5 > sizeof(pkt)) return 0;
        pkt[pos++] = (uint8_t)lab;
        memcpy(pkt + pos, s, lab);
        pos += lab;
        if (!dot) break;
        s = dot + 1;
    }
    pkt[pos++] = 0;
    pkt[pos++] = 0; pkt[pos++] = 1; // QTYPE = A
    pkt[pos++] = 0; pkt[pos++] = 1; // QCLASS = IN

    int fd = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
    if (fd < 0) return 0;

    struct sockaddr_in ns;
    memset(&ns, 0, sizeof(ns));
    ns.sin_family = AF_INET;
    ns.sin_port = htons(53);
    ns.sin_addr = ns_addr;

    if (sendto(fd, pkt, pos, 0, (struct sockaddr*)&ns, sizeof(ns)) != (ssize_t)pos) {
        close(fd);
        return 0;
    }

    struct pollfd pfd = { fd, POLLIN, 0 };
    if (poll(&pfd, 1, 4000) <= 0 || !(pfd.revents & POLLIN)) {
        close(fd);
        return 0;
    }

    uint8_t resp[512];
    ssize_t rlen = recv(fd, resp, sizeof(resp), 0);
    close(fd);
    if (rlen < 12) return 0;
    if (resp[0] != pkt[0] || resp[1] != pkt[1]) return 0;
    if ((resp[3] & 0x0Fu) != 0u) return 0; // RCODE != NOERROR

    uint16_t qdcount = (uint16_t)((resp[4] << 8) | resp[5]);
    uint16_t ancount = (uint16_t)((resp[6] << 8) | resp[7]);
    size_t off = 12;
    for (uint16_t i = 0; i < qdcount && off < (size_t)rlen; ++i) {
        off = skip_dns_name(resp, (size_t)rlen, off);
        off += 4;
    }
    for (uint16_t i = 0; i < ancount && off + 10 <= (size_t)rlen; ++i) {
        off = skip_dns_name(resp, (size_t)rlen, off);
        if (off + 10 > (size_t)rlen) break;
        uint16_t rtype = (uint16_t)((resp[off] << 8) | resp[off + 1]);
        uint16_t rclass = (uint16_t)((resp[off + 2] << 8) | resp[off + 3]);
        uint16_t rdlen = (uint16_t)((resp[off + 8] << 8) | resp[off + 9]);
        off += 10;
        if (off + rdlen > (size_t)rlen) break;
        if (rtype == 1u && rclass == 1u && rdlen == 4u) {
            memcpy(&out_ip->s_addr, resp + off, 4);
            return 1;
        }
        off += rdlen;
    }
    return 0;
}

static int tcp_connect_ipv4_timeout(struct in_addr ip, uint16_t port, int timeout_ms) {
    int s = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
    if (s < 0) return -1;
    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_port = htons(port);
    dst.sin_addr = ip;

    int rc = connect(s, (struct sockaddr*)&dst, sizeof(dst));
    if (rc == 0) {
        close(s);
        return 0;
    }
    if (errno != EINPROGRESS) {
        close(s);
        return -1;
    }
    struct pollfd pfd = { s, POLLOUT, 0 };
    int pr = poll(&pfd, 1, timeout_ms);
    if (pr <= 0) {
        close(s);
        return -1;
    }
    int so_err = 0;
    socklen_t len = sizeof(so_err);
    if (getsockopt(s, SOL_SOCKET, SO_ERROR, &so_err, &len) != 0 || so_err != 0) {
        close(s);
        return -1;
    }
    close(s);
    return 0;
}

int main(int argc, char** argv) {
    const char* host = "example.com";
    const char* port_str = "443";
    int fallback_resolv = 0;
    for (int i = 1; i < argc; ++i) {
        if (!strcmp(argv[i], "--host") && i + 1 < argc) host = argv[++i];
        else if (!strcmp(argv[i], "--port") && i + 1 < argc) port_str = argv[++i];
        else if (!strcmp(argv[i], "--fallback-resolv")) fallback_resolv = 1;
    }
    uint16_t port = (uint16_t)strtoul(port_str, NULL, 10);
    if (port == 0) port = 443;

    char ip_str[64] = {0};
    int dhcp_ok = check_eth0_ipv4(ip_str, sizeof(ip_str));
    printf("NET_DHCP=%s ip=%s\n", dhcp_ok ? "PASS" : "FAIL", dhcp_ok ? ip_str : "none");
    fflush(stdout);

    struct in_addr resolved_ips[8];
    int n_ips = 0;
    const char* dns_via = "getaddrinfo";

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo* res = NULL;
    int gai = getaddrinfo(host, port_str, &hints, &res);
    if (gai == 0 && res) {
        for (const struct addrinfo* ai = res; ai && n_ips < 8; ai = ai->ai_next) {
            const struct sockaddr_in* sin = (const struct sockaddr_in*)ai->ai_addr;
            resolved_ips[n_ips++] = sin->sin_addr;
        }
        freeaddrinfo(res);
    } else if (fallback_resolv && resolve_via_resolv_conf(host, &resolved_ips[0])) {
        n_ips = 1;
        dns_via = "resolv.conf_udp53";
    }

    if (n_ips == 0) {
        printf("NET_DNS=FAIL host=%s err=%s\n", host, gai_strerror(gai));
        printf("NET_TCP=FAIL reason=dns_failed\n");
        fflush(stdout);
        return 1;
    }

    char resolved[64] = {0};
    inet_ntop(AF_INET, &resolved_ips[0], resolved, sizeof(resolved));
    printf("NET_DNS=PASS host=%s resolved=%s via=%s\n", host, resolved, dns_via);
    fflush(stdout);

    int tcp_ok = 0;
    for (int i = 0; i < n_ips; ++i) {
        if (tcp_connect_ipv4_timeout(resolved_ips[i], port, 5000) == 0) {
            tcp_ok = 1;
            break;
        }
    }

    printf("NET_TCP=%s target=%s:%u\n", tcp_ok ? "PASS" : "FAIL", host, (unsigned)port);
    fflush(stdout);
    return (dhcp_ok && tcp_ok) ? 0 : 1;
}
