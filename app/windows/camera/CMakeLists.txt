cmake_minimum_required(VERSION 3.14)
project(antasync_camera LANGUAGES CXX)

# A library of its own, because the app has to start on editions of Windows that lack Media Foundation.
add_library(antasync_camera SHARED "camera.cpp")
apply_standard_settings(antasync_camera)
target_compile_definitions(antasync_camera PRIVATE "NOMINMAX")
target_link_libraries(antasync_camera PRIVATE mf mfplat mfreadwrite mfuuid ole32)
