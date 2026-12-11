cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
# CEF 沙箱要求 runner 是同名 DLL，由厂商 bootstrap.exe（也叫 eNode.exe）加载后进入 RunWinMain。
add_library(${BINARY_NAME} SHARED
  "flutter_window.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "smtc_control.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# 这里的注释是 UTF-8，而构建机默认代码页是 936；不加 /utf-8 的话 MSVC 报 C4819，
# 而 apply_standard_settings 把警告当错误，整个 runner 就编不过。
target_compile_options(${BINARY_NAME} PRIVATE "/utf-8")

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib")
# WM_GETOBJECT 子类化拦截（绕开 Flutter 无障碍命中测试崩溃）用 Comctl32 的
# SetWindowSubclass/DefSubclassProc。
target_link_libraries(${BINARY_NAME} PRIVATE "comctl32.lib")
# SMTC（点歌插播控制外部播放器）：RoGetActivationFactory / WindowsGetStringRawBuffer。
target_link_libraries(${BINARY_NAME} PRIVATE "runtimeobject.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")
# SMTC（点歌插播）用 Flutter 生成的 C++/WinRT 投影：<winrt/Windows.Media.Control.h>。
# flutter_assemble 先于本目标生成该目录（见下方 add_dependencies）。
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_BINARY_DIR}/include")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)
