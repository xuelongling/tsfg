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
    set(LLVM_MAIN_SRC_DIR "${LLVM_BUILD_MAIN_SRC_DIR}")
  endif()
  set(LLVM_BINARY_DIR "${TSFG_MLIR_SDK_DIR}")
  list(APPEND CMAKE_MODULE_PATH "${LLVM_BINARY_DIR}/lib/cmake/llvm")
  include(AddLLVM)
  separate_arguments(_tsfg_sdk_definitions NATIVE_COMMAND "${LLVM_DEFINITIONS}")
  add_definitions(${_tsfg_sdk_definitions} -DLLVM_BUILD_STATIC -D_HAS_EXCEPTIONS=0 -D_SILENCE_NONFLOATING_COMPLEX_DEPRECATION_WARNING)
  set(LLVM_RUNTIME_OUTPUT_INTDIR "${CMAKE_BINARY_DIR}/bin")
  set(LLVM_LIBRARY_OUTPUT_INTDIR "${CMAKE_BINARY_DIR}/lib")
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
  ${LLVM_MAIN_SRC_DIR}/../mlir/include
  ${LLVM_BINARY_DIR}/tools/mlir/include)

read_tsfg_core_sources(common _tsfg_core_common)
read_tsfg_core_sources(native _tsfg_core_entry)

set(_tsfg_core_libraries
  MLIRIR MLIRParser MLIRFuncDialect MLIRControlFlowDialect
  MLIRArithDialect MLIRSCFDialect MLIRMemRefDialect
  MLIRSCFToControlFlow MLIRArithToLLVM MLIRMemRefToLLVM MLIRFuncToLLVM
  MLIRControlFlowToLLVM MLIRReconcileUnrealizedCasts MLIRLLVMDialect
  MLIRTargetLLVMIRExport MLIRBuiltinToLLVMIRTranslation
  MLIRLLVMToLLVMIRTranslation LLVMAsmParser LLVMCore)

add_library(tsfg-core-common OBJECT ${_tsfg_core_common})
target_include_directories(tsfg-core-common
  PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}"
  PRIVATE "${CMAKE_CURRENT_SOURCE_DIR}/unified"
          "${CMAKE_CURRENT_SOURCE_DIR}/unified/aot"
          "${CMAKE_CURRENT_SOURCE_DIR}/unified/bytecode"
          "${CMAKE_CURRENT_SOURCE_DIR}/unified/spirv")
target_link_libraries(tsfg-core-common PUBLIC ${_tsfg_core_libraries})

add_llvm_executable(tsfg-core-ir PARTIAL_SOURCES_INTENDED ${_tsfg_core_entry})
target_link_libraries(tsfg-core-ir PRIVATE tsfg-core-common
  MLIRLLVMCommonConversion MLIRLLVMIRTransforms MLIRTransforms MLIRPass
  MLIRSPIRVDialect MLIRSPIRVSerialization MLIRSPIRVBinaryUtils
  LLVMObject LLVMTarget LLVMMC LLVMAnalysis LLVMScalarOpts LLVMInstCombine LLVMTransformUtils
  LLVMX86CodeGen LLVMX86Desc LLVMX86Info LLVMX86Disassembler LLVMX86AsmParser)
