#pragma once
// Finds the iPhone on the local network without mDNS: probes every host of each active IPv4 /24
// for the phone app's listening port (5586). Only used when USB and Bonjour found nothing.
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>
#include <string>
#include <vector>
#include <cstdint>

inline std::string ScanLanForPhone(uint16_t port) {
    ULONG sz = 0;
    GetAdaptersAddresses(AF_INET, GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER, nullptr, nullptr, &sz);
    std::vector<uint8_t> buf(sz);
    auto* addrs = (IP_ADAPTER_ADDRESSES*)buf.data();
    if (GetAdaptersAddresses(AF_INET, GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER, nullptr, addrs, &sz) != NO_ERROR)
        return "";

    for (auto* a = addrs; a; a = a->Next) {
        if (a->OperStatus != IfOperStatusUp || a->IfType == IF_TYPE_SOFTWARE_LOOPBACK) continue;
        for (auto* u = a->FirstUnicastAddress; u; u = u->Next) {
            auto* sin = (sockaddr_in*)u->Address.lpSockaddr;
            uint32_t ip = ntohl(sin->sin_addr.S_un.S_addr);
            if ((ip >> 24) == 169 || (ip >> 24) == 127) continue;
            uint32_t base = ip & 0xFFFFFF00u;
            for (uint32_t start = 1; start < 255; start += 60) {
                std::vector<SOCKET> socks;
                std::vector<uint32_t> hosts;
                fd_set wr; FD_ZERO(&wr);
                for (uint32_t h = start; h < start + 60 && h < 255; ++h) {
                    uint32_t target = base | h;
                    if (target == ip) continue;
                    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
                    if (s == INVALID_SOCKET) continue;
                    u_long nb = 1; ioctlsocket(s, FIONBIO, &nb);
                    sockaddr_in t{}; t.sin_family = AF_INET; t.sin_port = htons(port); t.sin_addr.S_un.S_addr = htonl(target);
                    connect(s, (sockaddr*)&t, sizeof(t));   // returns WSAEWOULDBLOCK
                    FD_SET(s, &wr);
                    socks.push_back(s); hosts.push_back(target);
                }
                timeval tv{ 0, 350000 };
                std::string found;
                if (!socks.empty() && select(0, nullptr, &wr, nullptr, &tv) > 0) {
                    for (size_t i = 0; i < socks.size() && found.empty(); ++i) {
                        if (!FD_ISSET(socks[i], &wr)) continue;
                        int err = 1; int len = sizeof(err);
                        getsockopt(socks[i], SOL_SOCKET, SO_ERROR, (char*)&err, &len);
                        if (err == 0) {
                            in_addr ia; ia.S_un.S_addr = htonl(hosts[i]);
                            char txt[INET_ADDRSTRLEN] = {};
                            inet_ntop(AF_INET, &ia, txt, sizeof(txt));
                            found = txt;
                        }
                    }
                }
                for (SOCKET s : socks) closesocket(s);
                if (!found.empty()) return found;
            }
        }
    }
    return "";
}
