cmake_minimum_required(VERSION 3.14)
project(flutter_neutts LANGUAGES C)

# Downloads the prebuilt libneutts.so from this repo's GitHub Release at
# configure time, verifies SHA256 against the release SHA256SUMS and
# bundles it with the app. Fails loudly on any download/verify error.
file(READ "${CMAKE_CURRENT_SOURCE_DIR}/../prebuilt_version.txt" _version)
string(STRIP "${_version}" _version)
# Pick the prebuilt matching the target architecture.
if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(ARM64|aarch64|arm64)$")
  set(_arch "arm64")
elseif(CMAKE_SYSTEM_PROCESSOR MATCHES "^(AMD64|x86_64|x64)$")
  set(_arch "x64")
else()
  message(FATAL_ERROR
    "flutter_neutts: unsupported linux architecture '${CMAKE_SYSTEM_PROCESSOR}' "
    "(prebuilt libraries exist for x64 and arm64)")
endif()
set(_asset "flutter_neutts-${_version}-linux-${_arch}.tar.gz")
set(_base "https://github.com/aiyakuaile/flutter_neutts/releases/download/v${_version}")
set(_dir "${CMAKE_CURRENT_BINARY_DIR}/prebuilt-${_arch}")
set(_dll "${_dir}/libneutts.so")

if(NOT EXISTS "${_dll}")
  file(MAKE_DIRECTORY "${_dir}")
  message(STATUS "flutter_neutts: downloading ${_asset}")
  file(DOWNLOAD "${_base}/${_asset}" "${_dir}/${_asset}"
       STATUS _status TLS_VERIFY ON)
  list(GET _status 0 _code)
  if(NOT _code EQUAL 0)
    list(GET _status 1 _msg)
    message(FATAL_ERROR
      "flutter_neutts: failed to download ${_base}/${_asset}: ${_msg}. "
      "Check network access and that release v${_version} exists.")
  endif()
  file(DOWNLOAD "${_base}/SHA256SUMS" "${_dir}/SHA256SUMS"
       STATUS _status TLS_VERIFY ON)
  list(GET _status 0 _code)
  if(NOT _code EQUAL 0)
    message(FATAL_ERROR "flutter_neutts: failed to download SHA256SUMS")
  endif()
  file(STRINGS "${_dir}/SHA256SUMS" _lines)
  set(_expected "")
  foreach(_line IN LISTS _lines)
    if(_line MATCHES "^([0-9a-fA-F]+) +\\*?${_asset}$")
      set(_expected "${CMAKE_MATCH_1}")
    endif()
  endforeach()
  if(_expected STREQUAL "")
    message(FATAL_ERROR "flutter_neutts: ${_asset} not listed in SHA256SUMS")
  endif()
  file(SHA256 "${_dir}/${_asset}" _actual)
  string(TOLOWER "${_expected}" _expected)
  if(NOT _actual STREQUAL _expected)
    file(REMOVE "${_dir}/${_asset}")
    message(FATAL_ERROR
      "flutter_neutts: SHA256 mismatch for ${_asset} "
      "(expected ${_expected}, got ${_actual})")
  endif()
  file(ARCHIVE_EXTRACT INPUT "${_dir}/${_asset}" DESTINATION "${_dir}")
endif()

if(NOT EXISTS "${_dll}")
  message(FATAL_ERROR "flutter_neutts: libneutts.so missing after extracting ${_asset}")
endif()

set(flutter_neutts_bundled_libraries "${_dll}" PARENT_SCOPE)

# Ship the text front-end data beside the executable.
if(NOT EXISTS "${_dir}/neutts-data")
  message(FATAL_ERROR "flutter_neutts: neutts-data missing after extracting ${_asset}")
endif()
# Ship beside the executable. CMAKE_INSTALL_PREFIX is only set to
# the bundle dir after plugins are configured (and is a generator
# expression on Windows), so address the executable's directory
# directly instead of capturing the prefix.
if(DEFINED BINARY_NAME)
  install(DIRECTORY "${_dir}/neutts-data"
          DESTINATION "$<TARGET_FILE_DIR:${BINARY_NAME}>")
else()
  install(DIRECTORY "${_dir}/neutts-data" DESTINATION ".")
endif()
