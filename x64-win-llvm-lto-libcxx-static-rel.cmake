set(VCPKG_TARGET_ARCHITECTURE x64)
set(VCPKG_CRT_LINKAGE static)
set(VCPKG_LIBRARY_LINKAGE static)
#set(VCPKG_BUILD_TYPE release)

# --- USAGI: Configure Probe ---
# We must pass this as a flag so it survives the process jump to CMake.
list(APPEND VCPKG_CMAKE_CONFIGURE_OPTIONS "-DUSAGI_PROBE_CONFIG=Release")

## Toolchain setup
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/x64-win-llvm/x64-win-llvm.toolchain.cmake")
set(VCPKG_LOAD_VCVARS_ENV ON)

if(DEFINED VCPKG_PLATFORM_TOOLSET)
    set(VCPKG_PLATFORM_TOOLSET ClangCL)
endif()

# We must allow LLVM variables to pass through so extract-clang-args.vcxproj can see them.
# Added LLVM_INSTALL_DIR since your Clang.props uses it.
set(VCPKG_ENV_PASSTHROUGH_UNTRACKED "LLVMInstallDir;LLVMToolsVersion;LLVM_INSTALL_DIR;LIBCXX_INSTALL_DIR")

set(VCPKG_QT_TARGET_MKSPEC win32-clang-msvc) # For Qt5

## Policy settings
# Essential for custom ABI/libc++ builds to pass validation
set(VCPKG_POLICY_SKIP_ARCHITECTURE_CHECK enabled)
set(VCPKG_POLICY_SKIP_DUMPBIN_CHECKS enabled)

list(APPEND VCPKG_CMAKE_CONFIGURE_OPTIONS
      "-DCMAKE_TRY_COMPILE_CONFIGURATION=Release"
    )

include("${CMAKE_CURRENT_LIST_DIR}/x64-win-llvm/extra_setup.cmake")
include("${CMAKE_CURRENT_LIST_DIR}/x64-win-llvm/port_specialization.cmake")
