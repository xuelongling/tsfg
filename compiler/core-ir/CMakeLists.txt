# SPDX-License-Identifier: MIT
cmake_minimum_required(VERSION 3.20)
project(tsfg-core-ir LANGUAGES C CXX)

file(READ "${CMAKE_CURRENT_SOURCE_DIR}/sources.json" _tsfg_core_manifest)
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/sources.json")
function(read_tsfg_core_sources role output)
  string(JSON _tsfg_count LENGTH "${_tsfg_core_manifest}" ${role} sources)
  math(EXPR _tsfg_last "${_tsfg_count} - 1")
  set(_tsfg_sources)
  foreach(_tsfg_index RANGE ${_tsfg_last})
    string(JSON _tsfg_source GET "${_tsfg_core_manifest}" ${role} sources ${_tsfg_index})
    list(APPEND _tsfg_sources "${_tsfg_source}")
  endforeach()
  set(${output} "${_tsfg_sources}" PARENT_SCOPE)
endfunction()

if(TSFG_VERIFIED_SOURCE_SDK)
  find_package(LLVM REQUIRED CONFIG PATHS
    "${TSFG_VERIFIED_SOURCE_SDK}/build/lib/cmake/llvm" NO_DEFAULT_PATH)
  find_package(MLIR REQUIRED CONFIG PATHS
    "${TSFG_VERIFIED_SOURCE_SDK}/build/lib/cmake/mlir" NO_DEFAULT_PATH)
  set(LLVM_MAIN_SRC_DIR "${TSFG_VERIFIED_SOURCE_SDK}/source/llvm")
  set(LLVM_BINARY_DIR "${TSFG_VERIFIED_SOURCE_SDK}/build")
  list(APPEND CMAKE_MODULE_PATH "${LLVM_BINARY_DIR}/lib/cmake/llvm")
  include(AddLLVM)
  separate_arguments(_tsfg_sdk_definitions NATIVE_COMMAND "${LLVM_DEFINITIONS}")
  add_definitions(${_tsfg_sdk_definitions} -DLLVM_BUILD_STATIC -D_HAS_EXCEPTIONS=0 -D_SILENCE_NONFLOATING_COMPLEX_DEPRECATION_WARNING)
  set(LLVM_RUNTIME_OUTPUT_INTDIR "${CMAKE_BINARY_DIR}/bin")
  set(LLVM_LIBRARY_OUTPUT_INTDIR "${CMAKE_BINARY_DIR}/lib")
elseif(TSFG_MLIR_SDK_DIR)
  find_package(LLVM REQUIRED CONFIG PATHS
    "${TSFG_MLIR_SDK_DIR}/lib/cmake/llvm" NO_DEFAULT_PATH)
  find_package(MLIR REQUIRED CONFIG PATHS
    "${TSFG_MLIR_SDK_DIR}/lib/cmake/mlir" NO_DEFAULT_PATH)
  if(NOT LLVM_MAIN_SRC_DIR)
    if(LLVM_BUILD_MAIN_SRC_DIR)
      set(LLVM_MAIN_SRC_DIR "${LLVM_BUILD_MAIN_SRC_DIR}")
    else()
      set(LLVM_MAIN_SRC_DIR "${TSFG_MLIR_SDK_DIR}")
    endif()
  endif()
  set(LLVM_BINARY_DIR "${TSFG_MLIR_SDK_DIR}")
  list(APPEND CMAKE_MODULE_PATH "${LLVM_BINARY_DIR}/lib/cmake/llvm")
  include(AddLLVM)
  separate_arguments(_tsfg_sdk_definitions NATIVE_COMMAND "${LLVM_DEFINITIONS}")
  add_definitions(${_tsfg_sdk_definitions} -DLLVM_BUILD_STATIC -D_HAS_EXCEPTIONS=0 -D_SILENCE_NONFLOATING_COMPLEX_DEPRECATION_WARNING)
  set(LLVM_RUNTIME_OUTPUT_INTDIR "${CMAKE_BINARY_DIR}/bin")
  set(LLVM_LIBRARY_OUTPUT_INTDIR "${CMAKE_BINARY_DIR}/lib")
  if(UNIX AND NOT APPLE AND TARGET zstd::libzstd_shared)
    get_target_property(_tsfg_zstd_shared zstd::libzstd_shared IMPORTED_LOCATION)
    if(_tsfg_zstd_shared)
      if(NOT TARGET zstd::libzstd_static)
        add_library(zstd::libzstd_static UNKNOWN IMPORTED)
      endif()
      set_target_properties(zstd::libzstd_static PROPERTIES IMPORTED_LOCATION "${_tsfg_zstd_shared}")
    endif()
  endif()
endif()

if(NOT LLVM_MAIN_SRC_DIR OR NOT LLVM_BINARY_DIR)
  message(FATAL_ERROR "tsfg Core IR requires the admitted LLVM/MLIR source build")
endif()

if(WIN32 AND MSVC)
  if(NOT TARGET LLVMSupport)
    message(FATAL_ERROR "tsfg import policy requires the admitted LLVMSupport target")
  endif()
  set(_tsfg_link_wrapper "$<$<OR:$<LINK_LANG_AND_ID:C,IntelLLVM>,$<LINK_LANG_AND_ID:CXX,IntelLLVM>,$<LINK_LANG_AND_ID:Fortran,IntelLLVM>>:-Qoption,link,>")
  set(_tsfg_delay_load "$<$<NOT:$<LINK_LANGUAGE:Swift>>:delayimp;${_tsfg_link_wrapper}-delayload:shell32.dll;${_tsfg_link_wrapper}-delayload:ole32.dll>")
  if(TSFG_VERIFIED_SOURCE_SDK OR TSFG_MLIR_SDK_DIR)
    get_target_property(_tsfg_imported LLVMSupport IMPORTED)
    get_target_property(_tsfg_interface LLVMSupport INTERFACE_LINK_LIBRARIES)
    if(NOT _tsfg_imported OR NOT _tsfg_interface STREQUAL "psapi;shell32;ole32;uuid;advapi32;ws2_32;ntdll;LLVMDemangle")
      message(FATAL_ERROR "tsfg SDK import policy found an unrecognized export")
    endif()
    file(WRITE "${CMAKE_BINARY_DIR}/tsfg-core-ir-import-policy.txt"
      "SDK ordinary-imports=${_tsfg_interface}\n")
  else()
    foreach(_tsfg_property LINK_LIBRARIES INTERFACE_LINK_LIBRARIES)
      get_target_property(_tsfg_original LLVMSupport ${_tsfg_property})
      string(FIND "${_tsfg_original}" "${_tsfg_delay_load}" _tsfg_position)
      if(_tsfg_position EQUAL -1)
        message(FATAL_ERROR "tsfg import policy found an unrecognized ${_tsfg_property}")
      endif()
      string(REPLACE "${_tsfg_delay_load}" "" _tsfg_remaining "${_tsfg_original}")
      string(FIND "${_tsfg_remaining}" "delayimp" _tsfg_residual_library)
      string(FIND "${_tsfg_remaining}" "-delayload:" _tsfg_residual_flag)
      if(NOT _tsfg_residual_library EQUAL -1 OR NOT _tsfg_residual_flag EQUAL -1)
        message(FATAL_ERROR "tsfg import policy found additional delay-load requirements")
      endif()
      foreach(_tsfg_import shell32 ole32)
        list(FIND _tsfg_remaining "${_tsfg_import}" _tsfg_import_position)
        if(_tsfg_import_position EQUAL -1)
          message(FATAL_ERROR "tsfg import policy lost the ordinary ${_tsfg_import} import")
        endif()
      endforeach()
      set_property(TARGET LLVMSupport PROPERTY ${_tsfg_property} "${_tsfg_remaining}")
      file(APPEND "${LLVM_BINARY_DIR}/tsfg-core-ir-import-policy.txt"
        "${_tsfg_property}\noriginal=${_tsfg_original}\nordinary-imports=${_tsfg_remaining}\n")
    endforeach()
  endif()
endif()

set(CMAKE_CXX_STANDARD 17)
include_directories(${LLVM_INCLUDE_DIRS}
  ${MLIR_INCLUDE_DIRS}
  ${LLVM_MAIN_SRC_DIR}/../mlir/include
  ${LLVM_BINARY_DIR}/tools/mlir/include)

read_tsfg_core_sources(common _tsfg_core_common)
read_tsfg_core_sources(cabi _tsfg_core_cabi)
read_tsfg_core_sources(native _tsfg_core_entry)

set(_tsfg_core_libraries
  MLIRIR MLIRParser MLIRFuncDialect MLIRControlFlowDialect
  MLIRArithDialect MLIRSCFDialect MLIRMemRefDialect
  MLIRSCFToControlFlow MLIRArithToLLVM MLIRMemRefToLLVM MLIRFuncToLLVM
  MLIRControlFlowToLLVM MLIRReconcileUnrealizedCasts MLIRLLVMDialect
  MLIRTargetLLVMIRExport MLIRBuiltinToLLVMIRTranslation
  MLIRLLVMToLLVMIRTranslation LLVMAsmParser LLVMCore)

set(_tsfg_core_backend_libraries
  MLIRLLVMCommonConversion MLIRLLVMIRTransforms MLIRTransforms MLIRPass
  MLIRSPIRVDialect MLIRSPIRVSerialization MLIRSPIRVBinaryUtils
  LLVMObject LLVMTarget LLVMMC LLVMAnalysis LLVMScalarOpts LLVMInstCombine LLVMTransformUtils
  LLVMX86CodeGen LLVMX86Desc LLVMX86Info LLVMX86Disassembler LLVMX86AsmParser)

set(_tsfg_has_wasm_target FALSE)
if(TARGET LLVMWebAssemblyCodeGen AND TARGET LLVMWebAssemblyDesc AND
   TARGET LLVMWebAssemblyInfo AND TARGET LLVMWebAssemblyDisassembler AND
   TARGET LLVMWebAssemblyAsmParser)
  list(APPEND _tsfg_core_backend_libraries
    LLVMWebAssemblyCodeGen LLVMWebAssemblyDesc LLVMWebAssemblyInfo
    LLVMWebAssemblyDisassembler LLVMWebAssemblyAsmParser)
  set(_tsfg_has_wasm_target TRUE)
endif()

set(_tsfg_has_aarch64_target FALSE)
if(TARGET LLVMAArch64CodeGen AND TARGET LLVMAArch64Desc AND
   TARGET LLVMAArch64Info AND TARGET LLVMAArch64Disassembler AND
   TARGET LLVMAArch64AsmParser)
  list(APPEND _tsfg_core_backend_libraries
    LLVMAArch64CodeGen LLVMAArch64Desc LLVMAArch64Info
    LLVMAArch64Disassembler LLVMAArch64AsmParser)
  if(TARGET LLVMAArch64Utils)
    list(APPEND _tsfg_core_backend_libraries LLVMAArch64Utils)
  endif()
  set(_tsfg_has_aarch64_target TRUE)
endif()

add_library(tsfg-core-common OBJECT ${_tsfg_core_common})
set_target_properties(tsfg-core-common PROPERTIES POSITION_INDEPENDENT_CODE ON)
if(_tsfg_has_wasm_target)
  target_compile_definitions(tsfg-core-common PUBLIC TSFG_HAS_LLVM_WASM_TARGET=1)
endif()
if(_tsfg_has_aarch64_target)
  target_compile_definitions(tsfg-core-common PUBLIC TSFG_HAS_LLVM_AARCH64_TARGET=1)
endif()
if(UNIX)
  target_compile_options(tsfg-core-common PRIVATE -fno-exceptions -ffunction-sections -fdata-sections)
  if(NOT LLVM_ENABLE_RTTI)
    target_compile_options(tsfg-core-common PRIVATE -fno-rtti)
  endif()
endif()
target_include_directories(tsfg-core-common
  PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}"
         "${CMAKE_CURRENT_SOURCE_DIR}/../../include"
  PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/unified"
          "${CMAKE_CURRENT_SOURCE_DIR}/unified/aot"
          "${CMAKE_CURRENT_SOURCE_DIR}/unified/binhir"
          "${CMAKE_CURRENT_SOURCE_DIR}/unified/bytecode"
          "${CMAKE_CURRENT_SOURCE_DIR}/unified/spirv"
          "${CMAKE_CURRENT_SOURCE_DIR}/c-abi")
target_link_libraries(tsfg-core-common PUBLIC ${_tsfg_core_libraries})

add_library(tsfg_core_ir SHARED ${_tsfg_core_cabi})
target_compile_definitions(tsfg_core_ir PRIVATE TSFG_CORE_IR_BUILD_DLL)
if(_tsfg_has_wasm_target)
  target_compile_definitions(tsfg_core_ir PRIVATE TSFG_HAS_LLVM_WASM_TARGET=1)
endif()
if(_tsfg_has_aarch64_target)
  target_compile_definitions(tsfg_core_ir PRIVATE TSFG_HAS_LLVM_AARCH64_TARGET=1)
endif()
if(UNIX)
  target_compile_options(tsfg_core_ir PRIVATE -fno-exceptions -ffunction-sections -fdata-sections)
  if(NOT LLVM_ENABLE_RTTI)
    target_compile_options(tsfg_core_ir PRIVATE -fno-rtti)
  endif()
  if(NOT APPLE)
    target_link_options(tsfg_core_ir PRIVATE -Wl,--gc-sections -Wl,--exclude-libs,ALL -Wl,--no-undefined)
  endif()
endif()
target_include_directories(tsfg_core_ir PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/../../include")
target_link_libraries(tsfg_core_ir PRIVATE tsfg-core-common ${_tsfg_core_backend_libraries})
set_target_properties(tsfg_core_ir PROPERTIES
  RUNTIME_OUTPUT_DIRECTORY "${LLVM_RUNTIME_OUTPUT_INTDIR}"
  LIBRARY_OUTPUT_DIRECTORY "${LLVM_LIBRARY_OUTPUT_INTDIR}"
  ARCHIVE_OUTPUT_DIRECTORY "${LLVM_LIBRARY_OUTPUT_INTDIR}"
  CXX_VISIBILITY_PRESET hidden
  VISIBILITY_INLINES_HIDDEN ON)

add_library(tsfg_core_ir_static STATIC ${_tsfg_core_cabi} $<TARGET_OBJECTS:tsfg-core-common>)
target_compile_definitions(tsfg_core_ir_static PUBLIC TSFG_CORE_IR_STATIC)
if(_tsfg_has_wasm_target)
  target_compile_definitions(tsfg_core_ir_static PUBLIC TSFG_HAS_LLVM_WASM_TARGET=1)
endif()
if(_tsfg_has_aarch64_target)
  target_compile_definitions(tsfg_core_ir_static PUBLIC TSFG_HAS_LLVM_AARCH64_TARGET=1)
endif()
if(UNIX)
  target_compile_options(tsfg_core_ir_static PRIVATE -fno-exceptions -ffunction-sections -fdata-sections)
  if(NOT LLVM_ENABLE_RTTI)
    target_compile_options(tsfg_core_ir_static PRIVATE -fno-rtti)
  endif()
endif()
target_include_directories(tsfg_core_ir_static
  PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/../../include"
  PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}")
target_link_libraries(tsfg_core_ir_static PUBLIC ${_tsfg_core_libraries} ${_tsfg_core_backend_libraries})
set_target_properties(tsfg_core_ir_static PROPERTIES
  ARCHIVE_OUTPUT_DIRECTORY "${LLVM_LIBRARY_OUTPUT_INTDIR}")

add_llvm_executable(tsfg-core-ir PARTIAL_SOURCES_INTENDED ${_tsfg_core_entry})
if(_tsfg_has_wasm_target)
  target_compile_definitions(tsfg-core-ir PRIVATE TSFG_HAS_LLVM_WASM_TARGET=1)
endif()
if(_tsfg_has_aarch64_target)
  target_compile_definitions(tsfg-core-ir PRIVATE TSFG_HAS_LLVM_AARCH64_TARGET=1)
endif()
target_link_libraries(tsfg-core-ir PRIVATE tsfg-core-common ${_tsfg_core_backend_libraries})
