# SPDX-License-Identifier: LicenseRef-AGPL-3.0-only-OpenSSL
# Builds chiaki-ng's library and our bridge with the same compiler settings,
# on iOS (from scripts/build-ios.sh) and on Linux (for the tests).
cmake_minimum_required(VERSION 3.16)
project(beastplay_core C CXX)

set(CHIAKI_SOURCE_DIR "" CACHE PATH "chiaki-ng checkout with submodules")
if(NOT EXISTS "${CHIAKI_SOURCE_DIR}/CMakeLists.txt")
	message(FATAL_ERROR "Set -DCHIAKI_SOURCE_DIR to a chiaki-ng checkout")
endif()

foreach(opt GUI CLI TESTS STEAM_SHORTCUT)
	set(CHIAKI_ENABLE_${opt} OFF CACHE BOOL "" FORCE)
endforeach()
foreach(opt FFMPEG_DECODER PI_DECODER STEAMDECK_NATIVE SETSU SPEEX)
	set(CHIAKI_ENABLE_${opt} OFF CACHE STRING "" FORCE)
endforeach()
set(CHIAKI_USE_SYSTEM_CURL OFF CACHE STRING "" FORCE)
set(CHIAKI_USE_SYSTEM_NANOPB OFF CACHE STRING "" FORCE)
set(CHIAKI_USE_SYSTEM_JERASURE OFF CACHE STRING "" FORCE)
# iOS has no system json-c or miniupnpc, so chiaki fetches them. Hosts can use their own.
option(BP_FETCH_DEPS "Let chiaki-ng download json-c and miniupnpc" ON)
set(CHIAKI_LIB_JSONC_EXTERNAL_PROJECT ${BP_FETCH_DEPS} CACHE BOOL "" FORCE)
set(CHIAKI_LIB_MINIUPNPC_EXTERNAL_PROJECT ${BP_FETCH_DEPS} CACHE BOOL "" FORCE)

# chiaki-ng calls pkg_search_module for libevent without loading PkgConfig in that
# directory when json-c and miniupnpc are fetched, so load it here for every subdirectory.
find_package(PkgConfig REQUIRED)

add_subdirectory("${CHIAKI_SOURCE_DIR}" chiaki)

add_library(beastcore STATIC bp_bridge.c bp_annexb.c bp_ring.c)
target_include_directories(beastcore PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}")
target_compile_options(beastcore PRIVATE -Wall -Wextra -Werror)
target_link_libraries(beastcore PUBLIC chiaki-lib)

option(BP_BUILD_TESTS "Build the host tests" OFF)
if(BP_BUILD_TESTS)
	add_executable(test_core tests/test_core.c)
	target_link_libraries(test_core beastcore)
endif()
