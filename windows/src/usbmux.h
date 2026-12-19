#pragma once
// Minimal usbmuxd client (Apple Devices / iTunes service on 127.0.0.1:27015).
#include <winsock2.h>
#include <ws2tcpip.h>
#include <string>
#include <vector>
#include <cstdint>

namespace usbmux {

inline SOCKET OpenDaemon() {
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) return s;
    sockaddr_in a{};
    a.sin_family = AF_INET;
    a.sin_port = htons(27015);
    inet_pton(AF_INET, "127.0.0.1", &a.sin_addr);
    if (connect(s, (sockaddr*)&a, sizeof(a)) != 0) { closesocket(s); return INVALID_SOCKET; }
    return s;
}

inline bool DaemonReachable() {
    SOCKET s = OpenDaemon();
    if (s == INVALID_SOCKET) return false;
    closesocket(s);
    return true;
}

inline bool RecvAll(SOCKET s, void* buf, int len) {
    char* p = (char*)buf;
    while (len > 0) {
        int n = recv(s, p, len, 0);
        if (n <= 0) return false;
        p += n; len -= n;
    }
    return true;
}

inline bool Request(SOCKET s, const std::string& body, std::string& reply) {
    static uint32_t tag = 1;
    std::string xml =
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?><!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" "
        "\"http://www.apple.com/DTDs/PropertyList-1.0.dtd\"><plist version=\"1.0\"><dict>" + body +
        "<key>ClientVersionString</key><string>cloudecam</string><key>ProgName</key><string>cloudecam</string>"
        "</dict></plist>";
    uint32_t hdr[4] = { (uint32_t)(16 + xml.size()), 1, 8, tag++ };
    if (send(s, (const char*)hdr, 16, 0) != 16) return false;
    if (send(s, xml.data(), (int)xml.size(), 0) != (int)xml.size()) return false;
    uint32_t rh[4];
    if (!RecvAll(s, rh, 16)) return false;
    if (rh[0] < 16 || rh[0] > 1 << 20) return false;
    reply.assign(rh[0] - 16, '\0');
    return reply.empty() || RecvAll(s, reply.data(), (int)reply.size());
}

inline std::vector<int> ListDevices() {
    std::vector<int> ids;
    SOCKET s = OpenDaemon();
    if (s == INVALID_SOCKET) return ids;
    std::string reply;
    if (Request(s, "<key>MessageType</key><string>ListDevices</string>", reply)) {
        const std::string key = "<key>DeviceID</key>";
        size_t pos = 0;
        while ((pos = reply.find(key, pos)) != std::string::npos) {
            pos += key.size();
            size_t i = reply.find("<integer>", pos);
            if (i == std::string::npos) break;
            ids.push_back(atoi(reply.c_str() + i + 9));
        }
    }
    closesocket(s);
    return ids;
}

// On success the returned socket is a raw tunnel to the device's TCP port.
inline SOCKET Connect(int deviceId, uint16_t port) {
    SOCKET s = OpenDaemon();
    if (s == INVALID_SOCKET) return s;
    std::string body = "<key>MessageType</key><string>Connect</string><key>DeviceID</key><integer>" +
                       std::to_string(deviceId) + "</integer><key>PortNumber</key><integer>" +
                       std::to_string((int)htons(port)) + "</integer>";
    std::string reply;
    if (Request(s, body, reply)) {
        size_t k = reply.find("<key>Number</key>");
        if (k != std::string::npos) {
            size_t i = reply.find("<integer>", k);
            if (i != std::string::npos && atoi(reply.c_str() + i + 9) == 0) return s;
        }
    }
    closesocket(s);
    return INVALID_SOCKET;
}

}  // namespace usbmux
