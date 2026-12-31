# Marrow.vst3: clap-wrapper's VST3 shim with Marrow.clap built into Contents/PlugIns, so both run the same binary.
# clap-wrapper v0.17.0 and the VST3 SDK v3.8.0_build_66 (both MIT) come from SOURCES, so a build needs no network.
cmake_minimum_required(VERSION 3.21)
set(CMAKE_OSX_ARCHITECTURES arm64 CACHE STRING "")
set(CMAKE_OSX_DEPLOYMENT_TARGET 15.0 CACHE STRING "")
project(marrow_vst3 LANGUAGES C CXX OBJC OBJCXX)
set(CMAKE_CXX_STANDARD 17)
set(SOURCES "$ENV{HOME}/.cache/clap-vst3" CACHE PATH "holds clap-wrapper and vst3sdk")
set(CLAP_SDK_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../third_party/clap" CACHE PATH "")
set(VST3_SDK_ROOT "${SOURCES}/vst3sdk" CACHE PATH "")
set(CLAP_WRAPPER_DOWNLOAD_DEPENDENCIES OFF CACHE BOOL "" FORCE)
set(CLAP_WRAPPER_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(CLAP_WRAPPER_COPY_AFTER_BUILD OFF CACHE BOOL "" FORCE)
add_subdirectory(${SOURCES}/clap-wrapper clap-wrapper EXCLUDE_FROM_ALL)
add_library(Marrow_vst3 MODULE)
target_add_vst3_wrapper(TARGET Marrow_vst3
  OUTPUT_NAME Marrow
  BUNDLE_IDENTIFIER com.maahir.marrow.vst3
  BUNDLE_VERSION 1.0.0
  MACOS_EMBEDDED_CLAP_LOCATION ${CLAP})
set_target_properties(Marrow_vst3 PROPERTIES LIBRARY_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/..)
