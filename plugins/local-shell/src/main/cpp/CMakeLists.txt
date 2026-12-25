# 本地 Shell 独立插件的 JNI：开 PTY、限制在插件自身沙箱工作目录内 fork + exec 系统 /system/bin/sh、改窗口尺寸、按进程组回收。
cmake_minimum_required(VERSION 3.22)
project(localshellpty C)
add_library(localshellpty SHARED localshellpty.c)
target_compile_options(localshellpty PRIVATE -Wall -Wextra -Werror -O2)
# 16 KiB 页设备（Android 15+）要求 LOAD 段 16 KiB 对齐。
target_link_options(localshellpty PRIVATE -Wl,-z,max-page-size=16384)
target_link_libraries(localshellpty log)
