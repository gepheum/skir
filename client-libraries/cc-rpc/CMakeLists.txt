cmake_minimum_required(VERSION 3.20)
project(skir-rpc
  DESCRIPTION "C++17 HTTP/2 + HTTP/1.1 streaming RPC server and client for SkirRPC (alternative to gRPC)"
  HOMEPAGE_URL "https://skir.build/docs/skirrpc"
  LANGUAGES CXX
)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# ============================================================================
# Dependencies
# ============================================================================

if(NOT TARGET skir)
  if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/../cc/CMakeLists.txt")
    add_subdirectory(
      "${CMAKE_CURRENT_SOURCE_DIR}/../cc"
      "${CMAKE_CURRENT_BINARY_DIR}/skir-client"
    )
  else()
    include(FetchContent)
    FetchContent_Declare(
      skir_client
      GIT_REPOSITORY https://github.com/gepheum/skir-cc-client.git
      GIT_TAG main
    )
    FetchContent_MakeAvailable(skir_client)
  endif()
endif()

find_package(Threads REQUIRED)
find_package(ZLIB REQUIRED)

# OpenSSL (with macOS Homebrew fallback hints if OPENSSL_ROOT_DIR is unset)
if(APPLE AND NOT DEFINED OPENSSL_ROOT_DIR)
  if(EXISTS "/opt/homebrew/opt/openssl@3")
    set(OPENSSL_ROOT_DIR "/opt/homebrew/opt/openssl@3")
  elseif(EXISTS "/opt/homebrew/opt/openssl@4")
    set(OPENSSL_ROOT_DIR "/opt/homebrew/opt/openssl@4")
  elseif(EXISTS "/usr/local/opt/openssl@3")
    set(OPENSSL_ROOT_DIR "/usr/local/opt/openssl@3")
  elseif(EXISTS "/usr/local/opt/openssl@4")
    set(OPENSSL_ROOT_DIR "/usr/local/opt/openssl@4")
  endif()
endif()
find_package(OpenSSL REQUIRED)

# libnghttp2 (PkgConfig primary, find_path/find_library fallback for Homebrew/Linux)
find_package(PkgConfig QUIET)
if(PkgConfig_FOUND)
  pkg_check_modules(NGHTTP2 QUIET IMPORTED_TARGET libnghttp2)
endif()

if(TARGET PkgConfig::NGHTTP2)
  set(SKIR_RPC_NGHTTP2_TARGET PkgConfig::NGHTTP2)
else()
  find_path(NGHTTP2_INCLUDE_DIR
    NAMES nghttp2/nghttp2.h
    HINTS
      /opt/homebrew/opt/libnghttp2/include
      /opt/homebrew/opt/nghttp2/include
      /usr/local/opt/libnghttp2/include
      /usr/local/opt/nghttp2/include
      /opt/homebrew/include
      /usr/local/include
      /usr/include
  )
  find_library(NGHTTP2_LIBRARY
    NAMES nghttp2
    HINTS
      /opt/homebrew/opt/libnghttp2/lib
      /opt/homebrew/opt/nghttp2/lib
      /usr/local/opt/libnghttp2/lib
      /usr/local/opt/nghttp2/lib
      /opt/homebrew/lib
      /usr/local/lib
      /usr/lib
  )
  if(NOT NGHTTP2_INCLUDE_DIR OR NOT NGHTTP2_LIBRARY)
    message(FATAL_ERROR "libnghttp2 not found. Install nghttp2 (e.g. 'brew install nghttp2' or 'apt-get install libnghttp2-dev').")
  endif()
  add_library(skir_rpc_nghttp2_imported UNKNOWN IMPORTED)
  set_target_properties(skir_rpc_nghttp2_imported PROPERTIES
    IMPORTED_LOCATION "${NGHTTP2_LIBRARY}"
    INTERFACE_INCLUDE_DIRECTORIES "${NGHTTP2_INCLUDE_DIR}"
  )
  set(SKIR_RPC_NGHTTP2_TARGET skir_rpc_nghttp2_imported)
endif()

# ============================================================================
# Main skir_rpc library
# ============================================================================

add_library(skir_rpc
  include/skir_rpc.h
  src/framing.cc
  src/tls.cc
  src/server.cc
  src/client.cc
)

target_include_directories(skir_rpc
  PUBLIC
    $<BUILD_INTERFACE:${CMAKE_CURRENT_SOURCE_DIR}/include>
    $<INSTALL_INTERFACE:include>
  PRIVATE
    ${CMAKE_CURRENT_SOURCE_DIR}/src
)

target_link_libraries(skir_rpc
  PUBLIC
    skir
  PRIVATE
    ${SKIR_RPC_NGHTTP2_TARGET}
    OpenSSL::SSL
    OpenSSL::Crypto
    ZLIB::ZLIB
    Threads::Threads
)

# ============================================================================
# Tests
# ============================================================================

option(SKIR_RPC_BUILD_TESTS "Build skir-rpc test suites" ON)
if(SKIR_RPC_BUILD_TESTS AND TARGET skir_testing)
  enable_testing()

  if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/tests/framing.test.cc")
    add_executable(skir_rpc_framing_test tests/framing.test.cc)
    target_link_libraries(skir_rpc_framing_test PRIVATE
      skir_rpc
      skir_testing
      GTest::gtest_main
    )
    add_test(NAME skir_rpc_framing_test COMMAND skir_rpc_framing_test)
  endif()

  if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/tests/rpc_e2e.test.cc")
    add_executable(skir_rpc_e2e_test tests/rpc_e2e.test.cc)
    target_link_libraries(skir_rpc_e2e_test PRIVATE
      skir_rpc
      skir_testing
      OpenSSL::SSL
      OpenSSL::Crypto
      GTest::gtest_main
    )
    add_test(NAME skir_rpc_e2e_test COMMAND skir_rpc_e2e_test)
  endif()

  if(EXISTS "${CMAKE_CURRENT_SOURCE_DIR}/tests/interop.test.cc")
    add_executable(skir_rpc_interop_test tests/interop.test.cc)
    target_compile_definitions(skir_rpc_interop_test PRIVATE
      SKIR_REPO_ROOT="${CMAKE_CURRENT_SOURCE_DIR}/../.."
    )
    target_link_libraries(skir_rpc_interop_test PRIVATE
      skir_rpc
      skir_testing
      GTest::gtest_main
    )
    add_test(NAME skir_rpc_interop_test COMMAND skir_rpc_interop_test)
  endif()
endif()
