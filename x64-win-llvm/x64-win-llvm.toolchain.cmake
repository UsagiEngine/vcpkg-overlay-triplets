include_guard(GLOBAL)

function(usagi_message LEVEL MSG)
  # 1. Standard logging (so it still appears in the log file for debugging)
  message(${LEVEL} "${MSG}")

  # 2. Force Console Output (The "Break Glass" Method)
  if(WIN32)
    # We must escape quotes to prevent cmd.exe syntax errors
    string(REPLACE "\"" "\\\"" ESCAPED_MSG "${MSG}")

    # We spawn a cmd process to echo directly to the CON device.
    # >CON forces it to the console buffer, bypassing Vcpkg's stdout/stderr pipes.
    execute_process(
        COMMAND cmd /c "echo [USAGI:${LEVEL}] ${ESCAPED_MSG}>CON"
        OUTPUT_QUIET ERROR_QUIET
    )
  endif()
endfunction()

# --- USAGI PROBE LOGIC (STRICT MODE) ---
if(DEFINED USAGI_PROBE_CONFIG)
  usagi_message(STATUS "Usagi: STRICT PROBE MODE ACTIVE. Target Config: ${USAGI_PROBE_CONFIG}")

  # 1. Location: Find MSBuild (Failure here is FATAL)
  find_program(MSBUILD_EXE NAMES "msbuild" "msbuild.exe" PATHS ENV PATH)
  if(NOT MSBUILD_EXE)
    find_program(VSWHERE_EXE NAMES "vswhere" "vswhere.exe" PATHS "${CMAKE_PROGRAM_PATH}" "C:/Program Files (x86)/Microsoft Visual Studio/Installer")
    if(VSWHERE_EXE)
        execute_process(COMMAND "${VSWHERE_EXE}" -latest -requires Microsoft.Component.MSBuild -find MSBuild/Current/Bin/MSBuild.exe OUTPUT_VARIABLE MSBUILD_EXE OUTPUT_STRIP_TRAILING_WHITESPACE)
    endif()
  endif()

  if(NOT MSBUILD_EXE)
     usagi_message(FATAL_ERROR "Usagi: Probe failed. MSBuild executable not found.")
  endif()

  # 2. Resolution: Find the Project Path via Directory.Build.props Shim
  # We use the dummy props file in this folder to jump up to the repo root.
  set(_SHIM_FILE "${CMAKE_CURRENT_LIST_DIR}/Directory.Build.props")
  if(NOT EXISTS "${_SHIM_FILE}")
     usagi_message(FATAL_ERROR "Usagi: Probe failed. Shim file '${_SHIM_FILE}' is missing.\nPlease create a Directory.Build.props in this folder that imports the repo root.")
  endif()

  execute_process(
      COMMAND "${MSBUILD_EXE}" "${_SHIM_FILE}" "-getProperty:UsagiBuild_ConfigProjectPath" "-nologo"
      OUTPUT_VARIABLE USAGI_EXTRACT_PROJ_PATH
      OUTPUT_STRIP_TRAILING_WHITESPACE
      RESULT_VARIABLE _GET_PROP_RES
  )

  if(NOT _GET_PROP_RES EQUAL 0 OR USAGI_EXTRACT_PROJ_PATH STREQUAL "")
      usagi_message(FATAL_ERROR "Usagi: Failed to resolve $(UsagiBuild_ConfigProjectPath). MSBuild exited with ${_GET_PROP_RES}.")
  endif()

  string(STRIP "${USAGI_EXTRACT_PROJ_PATH}" USAGI_EXTRACT_PROJ_PATH)
  if(NOT EXISTS "${USAGI_EXTRACT_PROJ_PATH}")
      usagi_message(FATAL_ERROR "Usagi: Resolved project path does not exist:\n  ${USAGI_EXTRACT_PROJ_PATH}")
  endif()

  # 3. Execution: Run the Probe
  usagi_message(STATUS "Usagi: Probing '${USAGI_EXTRACT_PROJ_PATH}'...")
  set(_PROBE_CMD "${MSBUILD_EXE}" "${USAGI_EXTRACT_PROJ_PATH}" "/t:ProbeClangArgs" "/p:Configuration=${USAGI_PROBE_CONFIG}" "/p:Platform=x64" "/nologo" "/v:m")

  execute_process(COMMAND ${_PROBE_CMD} OUTPUT_VARIABLE _PROBE_OUT RESULT_VARIABLE _PROBE_RES OUTPUT_STRIP_TRAILING_WHITESPACE)

  # 4. Validation & Parsing
  if(NOT _PROBE_RES EQUAL 0)
    usagi_message(FATAL_ERROR "Usagi: MSBuild execution failed (Exit Code ${_PROBE_RES}).\nOutput:\n${_PROBE_OUT}")
  endif()

  string(REPLACE "\n" ";" _PROBE_LINES "${_PROBE_OUT}")
  set(_FOUND_DATA FALSE)

  foreach(_LINE ${_PROBE_LINES})
    if("${_LINE}" MATCHES "USAGI_PROBE:([^=]+)=(.*)")
      set(USAGI_${CMAKE_MATCH_1} "${CMAKE_MATCH_2}")
      set(_FOUND_DATA TRUE)
    endif()
  endforeach()

  # --- Path Normalization ---
  # Convert Windows backslashes (\) to CMake forward slashes (/)
  # This prevents "Invalid character escape" errors in generated files.
  if(DEFINED USAGI_CLANG_CL)
    file(TO_CMAKE_PATH "${USAGI_CLANG_CL}" USAGI_CLANG_CL)
  endif()
  if(DEFINED USAGI_LLVM_LIB)
    file(TO_CMAKE_PATH "${USAGI_LLVM_LIB}" USAGI_LLVM_LIB)
  endif()
  if(DEFINED USAGI_LLD_LINK)
    file(TO_CMAKE_PATH "${USAGI_LLD_LINK}" USAGI_LLD_LINK)
  endif()
  # -------------------------------

  if(NOT _FOUND_DATA)
    usagi_message(FATAL_ERROR "Usagi: Probe returned no recognized data.\nOutput:\n${_PROBE_OUT}")
  endif()

  # 5. Strict Data Checks
  string(STRIP "${USAGI_FLAGS_OPTS}" _CHECK_OPTS)
  string(STRIP "${USAGI_LINK_LIBS}" _CHECK_LIBS)

  if("${_CHECK_OPTS}" STREQUAL "")
      usagi_message(FATAL_ERROR "Usagi: PROBE FAILED. 'Usagi_ClangArgs' is empty. Ensure <Usagi_CppEnableLibCxx> is active in the target project.")
  endif()

  # 6. Formatting & Activation
  if(DEFINED USAGI_FLAGS_DEFS)
      string(REPLACE ";" " /D" USAGI_FLAGS_DEFS " /D${USAGI_FLAGS_DEFS}")
  endif()

  if(DEFINED USAGI_FLAGS_INCS)
      string(REPLACE ";" "\" -I\"" USAGI_FLAGS_INCS " -I\"${USAGI_FLAGS_INCS}\"")
  endif()

  # Format Linker Directories: Prepends /LIBPATH: to each path
  if(DEFINED USAGI_LINK_DIRS)
      # Handle the semicolon list -> space separated flags
      string(REPLACE ";" "\" /LIBPATH:\"" USAGI_LINK_DIRS " /LIBPATH:\"${USAGI_LINK_DIRS}\"")
  endif()

  # Normalize whitespace
  string(REGEX REPLACE "[\r\n]+" " " USAGI_FLAGS_OPTS "${USAGI_FLAGS_OPTS}")

  # --- Compatibility ---
  # Some libraries trigger enum conversion warnings in clang-cl.
  set(USAGI_CLANG_CXX_COMPATIBILITY_FLAGS "-Wno-enum-conversion -Wno-deprecated-declarations")

  # Force include <exception> because strict libc++ doesn't implicitly include it
  # We check CMAKE_SOURCE_DIR because it consistently contains the port name in Vcpkg builds.
  if(CMAKE_SOURCE_DIR MATCHES ".*/imgui-node-editor/.*")
      usagi_message(STATUS "Usagi: Detected 'imgui-node-editor'. Forcing <exception> include.")
      string(APPEND USAGI_CLANG_CXX_COMPATIBILITY_FLAGS " /FI\"exception\"")
  endif()

  set(USAGI_FULL_CXX_FLAGS "${USAGI_FLAGS_OPTS} ${USAGI_FLAGS_DEFS} ${USAGI_FLAGS_INCS} ${USAGI_FLAGS_EXTRAS} ${USAGI_CLANG_CXX_COMPATIBILITY_FLAGS}")

  # --- Filter flags for C compiler ---
  # As per user request: For C compilation, we only use PreprocessorDefinitions and Includes.
  # We explicitly discard USAGI_FLAGS_OPTS which contains C++-specific flags
  # (like -std=c++26, -freflection, -stdlib=libc++, etc.) extracted from Clang.props.
  set(USAGI_FULL_C_FLAGS "${USAGI_FLAGS_DEFS} ${USAGI_FLAGS_INCS}")

  set(USAGI_FULL_LINK_FLAGS "${USAGI_LINK_LIBS} ${USAGI_LINK_DIRS}")

  set(USAGI_OVERRIDE_ACTIVE ON)
  usagi_message(STATUS "Usagi: Probe SUCCESS. Overrides Active.")
  usagi_message(STATUS "  > Clang: ${USAGI_CLANG_CL}")
  usagi_message(STATUS "  > Flags: ${USAGI_FULL_CXX_FLAGS}")
  usagi_message(STATUS "  > Libs:  ${USAGI_FULL_LINK_FLAGS}")
endif()

option(VCPKG_USE_COMPILER_FOR_LINKAGE "Invoke the compiler for linking instead of the linker" OFF)
option(VCPKG_USE_LTO "Enable full LTO for release builds" OFF)
option(VCPKG_USE_SANITIZERS "Enable sanitizers for release builds" OFF)

if(VCPKG_USE_COMPILER_FOR_LINKAGE)
  set(CMAKE_USER_MAKE_RULES_OVERRIDE "${CMAKE_CURRENT_LIST_DIR}/Platform/Clang-CL-override.cmake")
  set(CMAKE_USER_MAKE_RULES_OVERRIDE_C "${CMAKE_CURRENT_LIST_DIR}/Platform/Clang-CL-C.cmake")
  set(CMAKE_USER_MAKE_RULES_OVERRIDE_CXX "${CMAKE_CURRENT_LIST_DIR}/Platform/Clang-CL-CXX.cmake")
endif()

function(get_vcpkg_triplet_variables)
  include("${CMAKE_CURRENT_LIST_DIR}/../${VCPKG_TARGET_TRIPLET}.cmake")
  # Be carefull here you don't want to pull in all variables from the triplet!
  # Port is not defined!
  set(VCPKG_CRT_LINKAGE "${VCPKG_CRT_LINKAGE}" PARENT_SCOPE) # This is also forwarded by vcpkg itself
endfunction()

get_vcpkg_triplet_variables()

set(CMAKE_MSVC_DEBUG_INFORMATION_FORMAT "Embedded")

# Set C standard.
set(CMAKE_C_STANDARD 11 CACHE STRING "")
set(CMAKE_C_STANDARD_REQUIRED ON CACHE STRING "")
set(CMAKE_C_EXTENSIONS ON CACHE STRING "")
set(std_c_flags "-std:c11 -D__STDC__=1 -Wno-implicit-function-declaration") #/Zc:__STDC__
# -Wno-implicit-function-declaration because a lot of libraries don't #include <io.h>
# for read/open/access and clang 16 made that an error instead of a warning.

# Set C++ standard.
#set(CMAKE_CXX_STANDARD 17 CACHE STRING "")
#set(CMAKE_CXX_STANDARD_REQUIRED ON CACHE STRING "")
#set(CMAKE_CXX_EXTENSIONS OFF CACHE STRING "")
# set(std_cxx_flags "/permissive- -std:c++20 /Zc:__cplusplus")
#set(std_cxx_flags "/permissive- -std:c++17 /Zc:__cplusplus -Wno-register")

# Set Windows definitions:
set(windows_defs "/DWIN32")
if(VCPKG_TARGET_ARCHITECTURE STREQUAL x64)
  string(APPEND windows_defs " /D_WIN64")
endif()
string(APPEND windows_defs " /D_WIN32_WINNT=0x0A00 /DWINVER=0x0A00") # tweak for targeted windows
string(APPEND windows_defs " /D_CRT_SECURE_NO_DEPRECATE /D_CRT_SECURE_NO_WARNINGS /D_CRT_NONSTDC_NO_DEPRECATE")
string(APPEND windows_defs " /D_ATL_SECURE_NO_DEPRECATE /D_SCL_SECURE_NO_WARNINGS")
string(APPEND windows_defs " /D_CRT_INTERNAL_NONSTDC_NAMES /D_CRT_DECLARE_NONSTDC_NAMES") # due to -D__STDC__=1 required for e.g. _fopen -> fopen and other not underscored functions/defines
string(APPEND windows_defs " /D_FORCENAMELESSUNION") # Due to -D__STDC__ to access tagVARIANT members (ffmpeg)
string(APPEND windows_defs " /D_CRT_STDIO_ISO_WIDE_SPECIFIERS") # libc++ has this value=1

# Try to ignore /WX and -werror; A lot of ports mess up the compiler detection and add wrong flags!
set(ignore_werror "/WX-")
cmake_language(DEFER CALL add_compile_options "/WX-") # make sure the flag is added at the end!

# general architecture flags
set(arch_flags "-mcrc32 -msse4.2 -maes -mpclmul")
# -mcrc32 for libpq
# -mrtm for tbb (will break qtdeclarative since it cannot run the executables in CI)
# -msse4.2 for everything which normally cl can use. (Otherwise strict sse2 only.)
# -maes -mpclmul mbedtls
if(VCPKG_TARGET_ARCHITECTURE STREQUAL x86)
  string(APPEND arch_flags " -m32 --target=i686-pc-windows-msvc")
endif()
# /Za unknown

# Set runtime library.
set(CMAKE_MSVC_RUNTIME_LIBRARY "MultiThreaded$<$<CONFIG:Debug>:Debug>$<$<STREQUAL:${VCPKG_CRT_LINKAGE},dynamic>:DLL>" CACHE STRING "")
if(VCPKG_CRT_LINKAGE STREQUAL "dynamic")
  set(VCPKG_CRT_FLAG "/MD")
elseif(VCPKG_CRT_LINKAGE STREQUAL "static")
  set(VCPKG_CRT_FLAG "/MT")
else()
  message(FATAL_ERROR "Invalid VCPKG_CRT_LINKAGE: \"${VCPKG_CRT_LINKAGE}\".")
endif()
set(VCPKG_DBG_FLAG "/Z7 /Brepro") # clang-cl only supports /Z7

# Set charset flag.
set(CHARSET_FLAG "/utf-8")
if(DEFINED VCPKG_SET_CHARSET_FLAG AND NOT VCPKG_SET_CHARSET_FLAG)
  set(CHARSET_FLAG "")
endif()

set(CMAKE_CL_NOLOGO "/nologo" CACHE STRING "")

# Set compiler.
if(USAGI_OVERRIDE_ACTIVE AND DEFINED USAGI_CLANG_CL)
  set(CLANG-CL_EXECUTBALE "${USAGI_CLANG_CL}")
else()
  find_program(CLANG-CL_EXECUTBALE NAMES "clang-cl" "clang-cl.exe" PATHS ENV LLVMInstallDir PATH_SUFFIXES "bin" NO_DEFAULT_PATH)
  find_program(CLANG-CL_EXECUTBALE NAMES "clang-cl" "clang-cl.exe" PATHS ENV LLVMInstallDir PATH_SUFFIXES "bin" )
endif()

if(NOT CLANG-CL_EXECUTBALE)
  message(SEND_ERROR "clang-cl was not found!")
endif()

if(DEFINED USAGI_LLVM_BIN_DIR)
  set(LLVM_BIN_DIR "${USAGI_LLVM_BIN_DIR}")
else()
  get_filename_component(LLVM_BIN_DIR "${CLANG-CL_EXECUTBALE}" DIRECTORY)
endif()

list(INSERT CMAKE_PROGRAM_PATH 0 "${LLVM_BIN_DIR}")

set(CMAKE_C_COMPILER "${CLANG-CL_EXECUTBALE}" CACHE STRING "")
set(CMAKE_CXX_COMPILER "${CLANG-CL_EXECUTBALE}" CACHE STRING "")

if(USAGI_OVERRIDE_ACTIVE)
   set(CMAKE_AR "${USAGI_LLVM_LIB}" CACHE STRING "")
   set(CMAKE_LINKER "${USAGI_LLD_LINK}" CACHE STRING "")
else()
   set(CMAKE_AR "${LLVM_BIN_DIR}/llvm-lib.exe" CACHE STRING "")
   set(CMAKE_LINKER "${LLVM_BIN_DIR}/lld-link.exe" CACHE STRING "")
endif()

#set(CMAKE_AR "${LLVM_BIN_DIR}/llvm-ar.exe" CACHE STRING "")
#set(CMAKE_RANLIB "${LLVM_BIN_DIR}/llvm-ranlib.exe" CACHE STRING "")
#set(CMAKE_LINKER "${CLANG-CL_EXECUTBALE}" CACHE STRING "")
#set(CMAKE_LINKER "link.exe" CACHE STRING "" FORCE)
set(CMAKE_ASM_MASM_COMPILER "ml64.exe" CACHE STRING "")
#set(CMAKE_RC_COMPILER "${LLVM_BIN_DIR}/llvm-rc.exe" CACHE STRING "" FORCE)
set(CMAKE_RC_COMPILER "rc.exe" CACHE STRING "")
set(CMAKE_MT "mt.exe" CACHE STRING "")


### CUDA section nvcc

if(NOT CUDA_C_COMPILER)
  # Due to nvcc error   : 'cudafe++' died with status 0xC0000409 |  clang-cl cannot currently be used to compile cu files.
  # The CUDA frontend probably has problems parsing preprocessed files from clang-cl
  find_program(CL_COMPILER NAMES cl)
  set(CUDA_C_COMPILER "${CL_COMPILER}")
endif()

string(APPEND CMAKE_CUDA_FLAGS " --keep --use-local-env --allow-unsupported-compiler -ccbin \"${CUDA_C_COMPILER}\"")

### CUDA section clang (requires cmake changes)

###

# Set compiler flags.
#set(CLANG_FLAGS "/clang:-fasm -fmacro-backtrace-limit=0") #/clang:-fopenmp-simd -openmp

set(CLANG_C_LTO_FLAGS "-fuse-ld=lld-link")
set(CLANG_CXX_LTO_FLAGS "-fuse-ld=lld-link")
if(VCPKG_USE_LTO)
  set(CLANG_C_LTO_FLAGS "-flto -fuse-ld=lld-link")
  set(CLANG_CXX_LTO_FLAGS "-flto -fuse-ld=lld-link -fwhole-program-vtables")
endif()

#https://devblogs.microsoft.com/cppblog/asan-for-windows-x64-and-debug-build-support/
#dynamic CRT case is not allowed to have /wholearchive!
set(sanitizer_path "")
set(sanitizer_libs "")
set(sanitizer_libs_exe "")
set(sanitizer_libs_dll "")
message(STATUS "VCPKG_USE_COMPILER_FOR_LINKAGE:${VCPKG_USE_COMPILER_FOR_LINKAGE}")
if(VCPKG_USE_SANITIZERS)
    set(sanitizers "alignment,null")
    if(VCPKG_USE_LTO)
      string(APPEND sanitizers ",cfi")
    else()
      string(APPEND sanitizers ",address") # lld-link: error: /alternatename: conflicts: __sanitizer_on_print=__sanitizer_on_print__def
    endif()
    if(VCPKG_CRT_LINKAGE STREQUAL "static")
      string(APPEND sanitizers ",undefined")
    endif()
    string(APPEND CLANG_FLAGS_RELEASE "-fsanitize=${sanitizers} /Oy- /GF-")
    if(NOT DEFINED ENV{LLVMToolsVersion})
      file(GLOB clang_ver_path LIST_DIRECTORIES true "${LLVM_BIN_DIR}/../lib/clang/*")
    else()
      set(clang_ver_path "${LLVM_BIN_DIR}/../lib/clang/$ENV{LLVMToolsVersion}")
    endif()
    #set(ENV{PATH} "$ENV{PATH};${clang_ver_path}/lib/windows")

    if(NOT VCPKG_USE_COMPILER_FOR_LINKAGE)
      #set(ENV{LINK} "$ENV{LINK} /LIBPATH:\"${clang_ver_path}/lib/windows\"")
      #set(sanitizer_path "/LIBPATH:\\\\\"${clang_ver_path}/lib/windows\\\\\"" )
      if(VCPKG_CRT_LINKAGE STREQUAL "dynamic")
        set(sanitizer_libs_exe "-include:__asan_seh_interceptor clang_rt.asan_dynamic-x86_64.lib clang_rt.asan_dynamic_runtime_thunk-x86_64.lib /wholearchive:clang_rt.asan_dynamic_runtime_thunk-x86_64.lib")
        set(sanitizer_libs_dll "${sanitizer_libs_exe}")
      else()
        set(sanitizer_libs "clang_rt.ubsan_standalone-x86_64.lib clang_rt.ubsan_standalone_cxx-x86_64.lib")
        set(sanitizer_libs_exe "${sanitizer_libs} /wholearchive:clang_rt.asan-x86_64.lib /wholearchive:clang_rt.asan_cxx-x86_64.lib")
        set(sanitizer_libs_dll "clang_rt.asan_dll_thunk-x86_64.lib")
      endif()
      unset(clang_ver_path)
    endif()
    unset(sanitizers)
endif()

set(CMAKE_C_FLAGS "${CMAKE_CL_NOLOGO} ${windows_defs} ${arch_flags} ${VCPKG_C_FLAGS} ${CLANG_FLAGS} ${CHARSET_FLAG} ${std_c_flags} ${ignore_werror}" CACHE STRING "")
set(CMAKE_C_FLAGS_DEBUG "/Od /Ob0 /GS /RTC1 /FC ${VCPKG_C_FLAGS_DEBUG} ${VCPKG_CRT_FLAG}d ${VCPKG_DBG_FLAG} /D_DEBUG" CACHE STRING "")
set(CMAKE_C_FLAGS_RELEASE "/O2 /Oi ${CLANG_FLAGS_RELEASE} ${VCPKG_C_FLAGS_RELEASE} ${VCPKG_CRT_FLAG} ${CLANG_C_LTO_FLAGS} ${VCPKG_DBG_FLAG} /DNDEBUG" CACHE STRING "")
set(CMAKE_C_FLAGS_MINSIZEREL "/O1 /Oi /Ob1 /GS- ${CLANG_FLAGS_RELEASE} ${VCPKG_C_FLAGS_RELEASE} ${VCPKG_CRT_FLAG} ${CLANG_C_LTO_FLAGS} /DNDEBUG" CACHE STRING "")
set(CMAKE_C_FLAGS_RELWITHDEBINFO "/O2 /Oi /Ob1 /GS- ${CLANG_FLAGS_RELEASE} ${VCPKG_C_FLAGS_RELEASE} ${VCPKG_CRT_FLAG} ${CLANG_C_LTO_FLAGS} ${VCPKG_DBG_FLAG} /DNDEBUG" CACHE STRING "")

set(CMAKE_CXX_FLAGS "${CMAKE_CL_NOLOGO} /EHsc /GR ${windows_defs} ${arch_flags} ${VCPKG_CXX_FLAGS} ${CLANG_FLAGS} ${CHARSET_FLAG} ${std_cxx_flags} ${ignore_werror}" CACHE STRING "")
set(CMAKE_CXX_FLAGS_DEBUG "${CMAKE_C_FLAGS_DEBUG} /FC ${VCPKG_CXX_FLAGS_DEBUG}" CACHE STRING "")
set(CMAKE_CXX_FLAGS_RELEASE "${CMAKE_C_FLAGS_RELEASE} ${VCPKG_CXX_FLAGS_RELEASE} ${CLANG_CXX_LTO_FLAGS}" CACHE STRING "")
set(CMAKE_CXX_FLAGS_MINSIZEREL "${CMAKE_C_FLAGS_MINSIZEREL} ${VCPKG_CXX_FLAGS_RELEASE} ${CLANG_CXX_LTO_FLAGS}" CACHE STRING "")
set(CMAKE_CXX_FLAGS_RELWITHDEBINFO "${CMAKE_C_FLAGS_RELWITHDEBINFO} ${VCPKG_CXX_FLAGS_RELEASE} ${CLANG_CXX_LTO_FLAGS}" CACHE STRING "")

# --- USAGI: APPLY STRICT OVERRIDES ---
if(USAGI_OVERRIDE_ACTIVE)
  message(STATUS "Usagi: Applying Flag Overrides to CMake Configuration...")

  if(USAGI_PROBE_CONFIG MATCHES "Debug")
      set(CMAKE_CXX_FLAGS_DEBUG "${USAGI_FULL_CXX_FLAGS} ${VCPKG_CXX_FLAGS_DEBUG}" CACHE STRING "" FORCE)
      set(CMAKE_C_FLAGS_DEBUG   "${USAGI_FULL_C_FLAGS} ${VCPKG_C_FLAGS_DEBUG}"   CACHE STRING "" FORCE)
      set(CMAKE_EXE_LINKER_FLAGS_DEBUG "${USAGI_FULL_LINK_FLAGS}" CACHE STRING "" FORCE)
      # Static Libs should remain clean (just nologo/machine defaults)
      # set(CMAKE_STATIC_LINKER_FLAGS_DEBUG "" CACHE STRING "" FORCE)
  else()
      set(CMAKE_CXX_FLAGS_RELEASE "${USAGI_FULL_CXX_FLAGS} ${VCPKG_CXX_FLAGS_RELEASE}" CACHE STRING "" FORCE)
      set(CMAKE_C_FLAGS_RELEASE   "${USAGI_FULL_C_FLAGS} ${VCPKG_C_FLAGS_RELEASE}"   CACHE STRING "" FORCE)
      set(CMAKE_EXE_LINKER_FLAGS_RELEASE "${USAGI_FULL_LINK_FLAGS}" CACHE STRING "" FORCE)
      set(CMAKE_STATIC_LINKER_FLAGS_RELEASE "${USAGI_FULL_LINK_FLAGS}" CACHE STRING "" FORCE)

      # Usually map Release settings to RelWithDebInfo unless specific probe info exists
      set(CMAKE_CXX_FLAGS_RELWITHDEBINFO "${USAGI_FULL_CXX_FLAGS} ${VCPKG_CXX_FLAGS_RELEASE}" CACHE STRING "" FORCE)
  endif()
endif()
# -------------------------------------

# Remove duplicated whitespaces
foreach(flag_suf IN ITEMS ";_DEBUG;_RELEASE;_MINSIZEREL;_RELWITHDEBINFO")
    string(REGEX REPLACE " +" " " CMAKE_C_FLAGS${flag} "${CMAKE_C_FLAGS${flag}}")
    string(REGEX REPLACE " +" " " CMAKE_CXX_FLAGS${flag} "${CMAKE_CXX_FLAGS${flag}}")
endforeach()
unset(flag_suf)

# Set linker flags.
foreach(linker IN ITEMS "SHARED" "MODULE" "EXE")
  set(CMAKE_${linker}_LINKER_FLAGS_INIT "${CMAKE_CL_NOLOGO} /INCREMENTAL:NO /Brepro ${VCPKG_LINKER_FLAGS}" CACHE STRING "")
  set(CMAKE_${linker}_LINKER_FLAGS "${CMAKE_CL_NOLOGO} /INCREMENTAL:NO /Brepro ${VCPKG_LINKER_FLAGS}" CACHE STRING "")
  set(CMAKE_${linker}_LINKER_FLAGS_DEBUG "/DEBUG:FULL ${VCPKG_LINKER_FLAGS_DEBUG}" CACHE STRING "")
  set(CMAKE_${linker}_LINKER_FLAGS_RELEASE "/DEBUG /OPT:REF /OPT:ICF ${VCPKG_LINKER_FLAGS_RELEASE} ${sanitizer_path} ${sanitizer_libs}" CACHE STRING "")
  set(CMAKE_${linker}_LINKER_FLAGS_MINSIZEREL "/DEBUG /OPT:REF /OPT:ICF ${sanitizer_path} ${sanitizer_libs}" CACHE STRING "")
  set(CMAKE_${linker}_LINKER_FLAGS_RELWITHDEBINFO "/DEBUG:FULL /OPT:REF /OPT:ICF ${sanitizer_path} ${sanitizer_libs}" CACHE STRING "")
endforeach()
unset(sanitizer_path)
unset(sanitizer_libs)

if(VCPKG_USE_SANITIZERS)
  set(CMAKE_EXE_LINKER_FLAGS_RELEASE "${CMAKE_EXE_LINKER_FLAGS_RELEASE} ${sanitizer_libs_exe}" CACHE STRING "" FORCE)
  set(CMAKE_EXE_LINKER_FLAGS_MINSIZEREL "${CMAKE_EXE_LINKER_FLAGS_MINSIZEREL} ${sanitizer_libs_exe}" CACHE STRING "" FORCE)
  set(CMAKE_EXE_LINKER_FLAGS_RELWITHDEBINFO "${CMAKE_EXE_LINKER_FLAGS_RELWITHDEBINFO} ${sanitizer_libs_exe}" CACHE STRING "" FORCE)
  set(CMAKE_SHARED_LINKER_FLAGS_RELEASE "${CMAKE_SHARED_LINKER_FLAGS_RELEASE} ${sanitizer_libs_dll}" CACHE STRING "" FORCE)
  set(CMAKE_SHARED_LINKER_FLAGS_MINSIZEREL "${CMAKE_SHARED_LINKER_FLAGS_MINSIZEREL} ${sanitizer_libs_dll}" CACHE STRING "" FORCE)
  set(CMAKE_SHARED_LINKER_FLAGS_RELWITHDEBINFO "${CMAKE_SHARED_LINKER_FLAGS_RELWITHDEBINFO} ${sanitizer_libs_dll}" CACHE STRING "" FORCE)
  set(CMAKE_MODULE_LINKER_FLAGS_RELEASE "${CMAKE_MODULE_LINKER_FLAGS_RELEASE} ${sanitizer_libs_dll}" CACHE STRING "" FORCE)
  set(CMAKE_MODULE_LINKER_FLAGS_MINSIZEREL "${CMAKE_MODULE_LINKER_FLAGS_MINSIZEREL} ${sanitizer_libs_dll}" CACHE STRING "" FORCE)
  set(CMAKE_MODULE_LINKER_FLAGS_RELWITHDEBINFO "${CMAKE_MODULE_LINKER_FLAGS_RELWITHDEBINFO} ${sanitizer_libs_dll}" CACHE STRING "" FORCE)
endif()
unset(sanitizer_libs_dll)
unset(sanitizer_libs_exe)

foreach(lang IN ITEMS C CXX)
  foreach(linker IN ITEMS "SHARED" "MODULE" "EXE")
    set(CMAKE_${lang}_${linker}_LINKER_FLAGS "${CMAKE_${linker}_LINKER_FLAGS}" CACHE STRING "")
    set(CMAKE_${lang}_${linker}_LINKER_FLAGS_DEBUG "${CMAKE_${linker}_LINKER_FLAGS_DEBUG}" CACHE STRING "")
    set(CMAKE_${lang}_${linker}_LINKER_FLAGS_RELEASE "${CMAKE_${linker}_LINKER_FLAGS_RELEASE}" CACHE STRING "")
    set(CMAKE_${lang}_${linker}_LINKER_FLAGS_MINSIZEREL "${CMAKE_${linker}_LINKER_FLAGS_MINSIZEREL}" CACHE STRING "")
    set(CMAKE_${lang}_${linker}_LINKER_FLAGS_RELWITHDEBINFO "${CMAKE_${linker}_LINKER_FLAGS_RELWITHDEBINFO}" CACHE STRING "")
  endforeach()
endforeach()
unset(linker)
unset(lang)

# Set assembler flags.
set(CMAKE_ASM_MASM_FLAGS_INIT "${CMAKE_CL_NOLOGO}")

# Set resource compiler flags.
set(CMAKE_RC_FLAGS_INIT "-c65001 ${windows_defs}")
set(CMAKE_RC_FLAGS_DEBUG_INIT "-D_DEBUG")

# Setup try_compile correctly. Requires all variables required by the toolchain.
list(APPEND CMAKE_TRY_COMPILE_PLATFORM_VARIABLES VCPKG_CRT_LINKAGE
                                                 VCPKG_C_FLAGS VCPKG_CXX_FLAGS
                                                 VCPKG_C_FLAGS_DEBUG VCPKG_CXX_FLAGS_DEBUG
                                                 VCPKG_C_FLAGS_RELEASE VCPKG_CXX_FLAGS_RELEASE
                                                 VCPKG_LINKER_FLAGS VCPKG_LINKER_FLAGS_RELEASE VCPKG_LINKER_FLAGS_DEBUG
                                                 VCPKG_SET_CHARSET_FLAG
                                                 VCPKG_USE_SANITIZERS
                                                 VCPKG_USE_LTO
                                                 )
macro(toolchain_set_cmake_policy_new)
if(POLICY ${ARGN})
    cmake_policy(SET ${ARGN} NEW)
endif()
endmacro()
# Setup policies
toolchain_set_cmake_policy_new(CMP0137)
toolchain_set_cmake_policy_new(CMP0128)
toolchain_set_cmake_policy_new(CMP0126)
toolchain_set_cmake_policy_new(CMP0117)
toolchain_set_cmake_policy_new(CMP0092)
toolchain_set_cmake_policy_new(CMP0091)
toolchain_set_cmake_policy_new(CMP0012)
unset(toolchain_set_cmake_policy_new)

# Remove variables which are not needed anymore
unset(CHARSET_FLAG)
unset(CLANG_FLAGS)
unset(CLANG_C_LTO_FLAGS)
unset(CLANG_CXX_LTO_FLAGS)
unset(windows_defs)
unset(std_c_flags)
unset(ignore_werror)
unset(arch_flags)
unset(VCPKG_DBG_FLAG)
unset(VCPKG_CRT_FLAG)
