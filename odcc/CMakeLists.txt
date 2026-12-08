set(ODCC_LIBS clangFrontendTool clangFrontend clangDriver clangCodeGen clangSerialization clangParse clangSema clangAST clangLex clangBasic clangEdit lldMachO lldCommon
  LLVMAArch64CodeGen LLVMAArch64AsmParser LLVMAArch64Desc LLVMAArch64Info LLVMAArch64Utils LLVMSupport LLVMOption LLVMBitReader LLVMBitWriter LLVMLTO)
add_library(odcc_obj OBJECT odcc.cpp)
target_include_directories(odcc_obj PRIVATE ${CMAKE_CURRENT_SOURCE_DIR} ${LLVM_MAIN_SRC_DIR}/../lld/include)
target_link_libraries(odcc_obj PRIVATE ${ODCC_LIBS})
add_library(odcc SHARED $<TARGET_OBJECTS:odcc_obj>)
target_link_libraries(odcc PRIVATE ${ODCC_LIBS})
add_executable(odcc-test test_main.cpp $<TARGET_OBJECTS:odcc_obj>)
target_link_libraries(odcc-test PRIVATE ${ODCC_LIBS})
