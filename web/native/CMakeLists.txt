# NeuTTS Mini 1 runtime compiled to WebAssembly. Driven by
# tool/build_web.sh with the Emscripten toolchain; NEUTTS_SRC points at a
# clone of neuphonic/neutts (pinned commit, with submodule).
#
# Build twice: multi-threaded (neutts-web-mt, needs COOP/COEP in the
# browser) and single-threaded (neutts-web, fallback). The workarounds
# below follow the community neutts-voice-demo engine build; no upstream
# source patches are needed.
cmake_minimum_required(VERSION 3.20)
project(neutts_web LANGUAGES C CXX)

option(NEUTTS_WEB_SINGLE "Single-threaded build (no pthreads)" OFF)
set(NEUTTS_SRC "" CACHE PATH "clone of github.com/neuphonic/neutts")
if(NOT EXISTS "${NEUTTS_SRC}/runtime/CMakeLists.txt")
    message(FATAL_ERROR "Set NEUTTS_SRC to a clone of https://github.com/neuphonic/neutts")
endif()

# Every object must agree on threads, SIMD and the exception model.
add_compile_options(-msimd128 -fwasm-exceptions)
add_link_options(-fwasm-exceptions)
if(NOT NEUTTS_WEB_SINGLE)
    add_compile_options(-pthread)
    add_link_options(-pthread)
endif()

set(NEUTTS_CLI OFF CACHE BOOL "" FORCE)
set(NEUTTS_JAPANESE OFF CACHE BOOL "" FORCE)  # 107 MB dictionary: too much for web
set(NEUTTS_CHINESE ON CACHE BOOL "" FORCE)    # zh_g2p data embeds into /data
set(NEUTTS_TELEMETRY_DEFAULT "-1" CACHE STRING "" FORCE)
set(NEUTTS_TELEMETRY_URL "" CACHE STRING "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)

add_subdirectory("${NEUTTS_SRC}/runtime" neutts EXCLUDE_FROM_ALL)

# icupkg trims ICU data during the build; it runs in Node on the real FS.
if(TARGET neutts_icupkg)
    target_link_options(neutts_icupkg PRIVATE -sNODERAWFS=1 -sEXIT_RUNTIME=1
        -sALLOW_MEMORY_GROWTH=1 -sINITIAL_MEMORY=134217728
        -sENVIRONMENT=node,worker)
endif()

# Upstream embeds ICU data with an assembler directive WASM lacks;
# #embed does the same.
file(WRITE "${CMAKE_BINARY_DIR}/neutts/icu/data.c"
    "_Alignas(16) const unsigned char icudt78_dat[] = {\n#embed \"${CMAKE_BINARY_DIR}/neutts/icu/icudt78l.dat\"\n};\n")

# Emscripten's C++ library no longer pulls <vector> in transitively.
foreach(target neutts neutts_norm_base neutts_norm_num2words
        neutts_norm_frontend neutts_norm_light neutts_norm_english
        neutts_norm_french neutts_norm_german neutts_norm_spanish
        neutts_norm_portuguese neutts_norm_korean neutts_norm_chinese)
    if(TARGET ${target})
        target_compile_options(${target} PRIVATE "SHELL:-include vector")
    endif()
endforeach()

# Fast inner loops are written for ARM/AVX2; Emscripten maps them to
# WASM SIMD. Without this the engine is many times slower than realtime.
if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/wasm_compat.h")
    set(_compat "SHELL:$<$<COMPILE_LANGUAGE:CXX>:-include ${CMAKE_CURRENT_SOURCE_DIR}/wasm_compat.h>")
endif()
target_compile_options(neutts_engine PRIVATE -mavx2 -D__F16C__=1 ${_compat})

if(NEUTTS_WEB_SINGLE)
    set(_name neutts-web)
else()
    set(_name neutts-web-mt)
endif()

add_executable(${_name} neutts_web.cpp)
set_target_properties(${_name} PROPERTIES CXX_STANDARD 20 SUFFIX ".mjs")
target_link_libraries(${_name} PRIVATE neutts)
if(NEUTTS_WEB_SINGLE)
    target_compile_definitions(${_name} PRIVATE NEUTTS_WEB_SINGLE)
endif()
target_link_options(${_name} PRIVATE
    -O3 -Wl,--gc-sections
    -sMODULARIZE=1 -sEXPORT_ES6=1 -sEXPORT_NAME=createNeuTTS
    -sENVIRONMENT=web,worker
    -sINITIAL_MEMORY=268435456 -sALLOW_MEMORY_GROWTH=1
    -sMAXIMUM_MEMORY=1073741824
    -sSTACK_SIZE=2097152
    -sFORCE_FILESYSTEM=1 -sINVOKE_RUN=0 -sEXIT_RUNTIME=0
    -sEXPORTED_FUNCTIONS=_malloc,_free,_nw_version,_nw_last_error,_nw_supports,_nw_open,_nw_voice,_nw_voice_close,_nw_speak,_nw_speak_words,_nw_clone,_nw_stop,_nw_close
    -sEXPORTED_RUNTIME_METHODS=FS,HEAPF32,HEAPU8,UTF8ToString,stringToNewUTF8
    "SHELL:--embed-file \"${CMAKE_BINARY_DIR}/neutts-data@/data\"")
if(NOT NEUTTS_WEB_SINGLE)
    target_link_options(${_name} PRIVATE
        -sDEFAULT_PTHREAD_STACK_SIZE=2097152
        -sPTHREAD_POOL_SIZE=Module.poolSize -sPTHREAD_POOL_SIZE_STRICT=0)
endif()
