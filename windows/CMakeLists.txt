cmake_minimum_required(VERSION 3.20)
project(CloudeCam CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
# Static CRT: the DLL is loaded by the Windows Frame Server, so avoid VC++ redist dependencies.
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded")
add_compile_definitions(UNICODE _UNICODE WIN32_LEAN_AND_MEAN NOMINMAX _WIN32_WINNT=0x0A00)

add_library(cloudecam_vcam SHARED vcam/vcam_source.cpp vcam/vcam.def)
target_include_directories(cloudecam_vcam PRIVATE src)
target_link_libraries(cloudecam_vcam PRIVATE mfplat mfuuid ws2_32 advapi32 ole32 uuid winmm)

add_executable(CloudeCam WIN32 src/main.cpp src/app.manifest)
target_include_directories(CloudeCam PRIVATE src)
target_link_libraries(CloudeCam PRIVATE comctl32 uxtheme dwmapi mf mfplat mfuuid mfsensorgroup wmcodecdspuuid d3d11 dxgi
                      ws2_32 ole32 shell32 user32 gdi32 advapi32 uuid dnsapi iphlpapi)
