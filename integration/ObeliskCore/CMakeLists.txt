cmake_minimum_required(VERSION 3.20)
project(ObeliskCore LANGUAGES C CXX OBJC)

# Packaging experiment using an existing Obelisk iOS source/build pair. This
# does not rebuild or patch FEX and does not select an app runtime yet.
set(OBELISK_IOS_DIR "" CACHE PATH "Obelisk repository ios directory")
set(OBELISK_BUILD_DIR "" CACHE PATH "Matching Obelisk iOS build directory")
set(OBELISK_VOILE_DIR "" CACHE PATH "Matching patched voile checkout")
set(OBELISK_DISPLAY_DIR "" CACHE PATH "Obelisk iOS WSD sources with keyboard and scroll support")
set(OBELISK_WSD_PROTOCOL_DIR "${OBELISK_VOILE_DIR}/wsd" CACHE PATH "Matching WSD protocol headers")
foreach(var OBELISK_IOS_DIR OBELISK_BUILD_DIR OBELISK_VOILE_DIR OBELISK_DISPLAY_DIR OBELISK_WSD_PROTOCOL_DIR)
  if(NOT IS_DIRECTORY "${${var}}")
    message(FATAL_ERROR "Set ${var} to an existing directory")
  endif()
endforeach()

set(FEX_BUILD "${OBELISK_BUILD_DIR}/fex-ios" CACHE PATH "FEX iOS build directory (libFEXCore.a, generated headers)")
set(FEX_SRC "${OBELISK_VOILE_DIR}/fex" CACHE PATH "Patched FEX sources matching FEX_BUILD")
set(OBELISK_FEXDARWIN_LIB "${OBELISK_BUILD_DIR}/fexdarwin-ios/libfexdarwin_ios.a" CACHE FILEPATH "fexdarwin iOS archive")
set(OBELISK_LKD_LIB "${OBELISK_BUILD_DIR}/lkd-ios/lib/liblkd.a" CACHE FILEPATH "LKD iOS archive")
# Rendering (ABI 3): Neptune vtest server and its Mesa/virgl archives (ios/ObeliskHello/render).
# Empty = a build without rendering; md_obelisk_render_start then returns -ENOTSUP.
set(OBELISK_INPUT_DIR "${OBELISK_IOS_DIR}/ObeliskHello/App" CACHE PATH "Obelisk input server sources")
set(OBELISK_RENDER_DIR "" CACHE PATH "obh-rendu-build directory (neptune-ios, prefix-ios)")
foreach(lib OBELISK_FEXDARWIN_LIB OBELISK_LKD_LIB)
  if(NOT EXISTS "${${lib}}")
    message(FATAL_ERROR "Set ${lib} to an existing iOS archive")
  endif()
endforeach()
configure_file(Info.plist.in ObeliskCore-Info.plist @ONLY)
add_library(ObeliskCore SHARED
  ObeliskCore.cpp
  DisplayBridge.m
  "${OBELISK_DISPLAY_DIR}/WsdServer.m"
  "${OBELISK_IOS_DIR}/ObeliskHello/App/Engine.cpp"
  "${OBELISK_IOS_DIR}/ObeliskHello/App/NeptuneServer.c"
  "${OBELISK_INPUT_DIR}/GamepadInput.m"
  "${OBELISK_IOS_DIR}/ObeliskHello/App/MetalCounters.m"
  "${OBELISK_IOS_DIR}/FexHello/App/CodeArena.c")
set_target_properties(ObeliskCore PROPERTIES
  FRAMEWORK TRUE FRAMEWORK_VERSION A
  MACOSX_FRAMEWORK_INFO_PLIST "${CMAKE_CURRENT_BINARY_DIR}/ObeliskCore-Info.plist"
  MACOSX_FRAMEWORK_IDENTIFIER com.obelisk.integration.core
  PUBLIC_HEADER ObeliskCore.h
  CXX_STANDARD 20 CXX_STANDARD_REQUIRED TRUE
  C_VISIBILITY_PRESET hidden CXX_VISIBILITY_PRESET hidden
  VISIBILITY_INLINES_HIDDEN TRUE)
target_include_directories(ObeliskCore PRIVATE
  "${OBELISK_INPUT_DIR}" "${OBELISK_DISPLAY_DIR}" "${OBELISK_WSD_PROTOCOL_DIR}" "${OBELISK_VOILE_DIR}/input"
  "${OBELISK_IOS_DIR}/ObeliskHello/App"
  "${OBELISK_IOS_DIR}/FexHello/App"
  "${FEX_SRC}/FEXCore/include" "${FEX_BUILD}/include"
  "${FEX_BUILD}/generated" "${FEX_SRC}/External/fmt/include"
  "${FEX_SRC}/External/unordered_dense/include" "${FEX_SRC}/FEXHeaderUtils")
target_compile_definitions(ObeliskCore PRIVATE
  ARCHITECTURE_arm64=1 FEX_DARWIN=1 FEX_DISABLE_TELEMETRY=1
  FEX_IOS=1 JIT_ARM64 LKD_MONO_PROCESS=1
  FEX_HAS_PRESERVE_ALL_ATTR=1 FEXCORE_HAS_PRESERVE_ALL_ATTR=1
  "FEX_PRESERVE_ALL_ATTR=__attribute__((preserve_all))"
  "FEXCORE_PRESERVE_ALL_ATTR=__attribute__((preserve_all))")
target_compile_options(ObeliskCore PRIVATE "$<$<COMPILE_LANGUAGE:CXX>:-fno-exceptions>" "$<$<COMPILE_LANGUAGE:OBJC>:-fobjc-arc>")
target_link_libraries(ObeliskCore PRIVATE
  "-framework Foundation" "-framework UIKit" "-framework Metal" "-framework QuartzCore"
  "-framework AudioToolbox" "-framework AVFoundation" "-framework GameController"
  "${OBELISK_FEXDARWIN_LIB}"
  "${FEX_BUILD}/FEXCore/Source/libFEXCore.a"
  "${FEX_BUILD}/FEXCore/Source/libFEXCore_Base.a"
  "${FEX_BUILD}/FEXCore/Source/libJemallocDummy.a"
  "${FEX_BUILD}/External/fmt/libfmt.a"
  "${FEX_BUILD}/External/xxhash/cmake_unofficial/libxxhash.a"
  "${FEX_BUILD}/External/cephes/libcephes_128bit.a"
  "${FEX_BUILD}/External/SoftFloat-3e/libsoftfloat_3e.a")
target_link_options(ObeliskCore PRIVATE
  "LINKER:-force_load,${OBELISK_LKD_LIB}"
  # Crash reporting reads the main app's Mach-O header. Permit only this one
  # host import; keep every other unresolved reference a link error.
  "LINKER:-U,__mh_execute_header"
  "LINKER:-exported_symbols_list,${CMAKE_CURRENT_SOURCE_DIR}/exports.txt")

if(OBELISK_RENDER_DIR)
  set(NPT "${OBELISK_RENDER_DIR}/neptune-ios")
  target_compile_definitions(ObeliskCore PRIVATE OBH_WITH_NEPTUNE=1)
  target_link_libraries(ObeliskCore PRIVATE
    "${NPT}/vtest/virgl_test_server.p/meson-generated_.._.._src_gallium_u_format_table.c.o"
    "${NPT}/vtest/libvtest.a" "${NPT}/src/libvirglrenderer.a" "${NPT}/src/libvirgl.a"
    "${NPT}/src/gallium/libgallium.a" "${NPT}/src/mesa/libmesa.a"
    "${OBELISK_RENDER_DIR}/prefix-ios/lib/libepoxy.a")
endif()
