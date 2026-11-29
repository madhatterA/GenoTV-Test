cmake_minimum_required(VERSION 3.18)
project(vp_crash_capture C)
add_library(vp_crash_capture SHARED crash_jni.c)

target_compile_options(vp_crash_capture PRIVATE "-ffile-prefix-map=${CMAKE_SOURCE_DIR}=." "-fdebug-prefix-map=${CMAKE_SOURCE_DIR}=.")
