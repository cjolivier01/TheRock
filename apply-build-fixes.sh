#!/usr/bin/env bash
set -euo pipefail

# Apply the local build fixes to a fresh checkout at the same source revisions.
# Set SKIP_APT=1 to skip installing linux-libc-dev:i386.

if [[ ! -f Makefile || ! -f cmake/therock_subproject.cmake ]]; then
  echo "Run this script from the top level of a TheRock checkout." >&2
  exit 1
fi

for repo in rocm-systems rocm-libraries; do
  if ! git -C "$repo" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "Missing initialized submodule: $repo" >&2
    exit 1
  fi
done

if [[ "${SKIP_APT:-0}" != 1 ]] && command -v dpkg-query >/dev/null && command -v apt-get >/dev/null; then
  if ! dpkg-query -W -f='${Status}' linux-libc-dev:i386 2>/dev/null | grep -q 'install ok installed'; then
    sudo apt-get install -y linux-libc-dev:i386
  fi
fi

apply_patch() {
  local repo="$1"
  local patch
  patch="$(cat)"
  git -C "$repo" apply --check <<<"$patch"
  git -C "$repo" apply <<<"$patch"
}

apply_patch . <<'THEROCK_TOP_PATCH'
diff --git a/cmake/therock_subproject.cmake b/cmake/therock_subproject.cmake
index c9cf6828b..774102a4b 100644
--- a/cmake/therock_subproject.cmake
+++ b/cmake/therock_subproject.cmake
@@ -2160,6 +2160,18 @@ function(_therock_cmake_subproject_setup_toolchain
     string(APPEND _toolchain_contents "string(APPEND CMAKE_CXX_FLAGS_INIT \" --hip-path=@_hip_dist_dir@\")\n")
     string(APPEND _toolchain_contents "string(APPEND CMAKE_CXX_FLAGS_INIT \" --hip-device-lib-path=@_amd_llvm_device_lib_path@\")\n")
     string(APPEND _toolchain_contents "set(CMAKE_HIP_COMPILER \"@AMD_LLVM_CXX_COMPILER@\")\n")
+    # Clang adds ROCm's implicit include directory with -idirafter, allowing
+    # distribution-installed HIP headers to shadow the selected SDK. Prepend
+    # this SDK as a system include without duplicating it on reconfigure.
+    string(APPEND _toolchain_contents "set(_therock_hip_sdk_include \"-isystem@_hip_dist_dir@/include\")\n")
+    string(APPEND _toolchain_contents "string(FIND \" \${CMAKE_HIP_FLAGS} \" \" \${_therock_hip_sdk_include} \" _therock_hip_sdk_include_index)\n")
+    string(APPEND _toolchain_contents "if(_therock_hip_sdk_include_index EQUAL -1)\n")
+    string(APPEND _toolchain_contents "  string(PREPEND CMAKE_HIP_FLAGS \"\${_therock_hip_sdk_include} \")\n")
+    string(APPEND _toolchain_contents "endif()\n")
+    string(APPEND _toolchain_contents "string(FIND \" \${CMAKE_CXX_FLAGS} \" \" \${_therock_hip_sdk_include} \" _therock_cxx_sdk_include_index)\n")
+    string(APPEND _toolchain_contents "if(_therock_cxx_sdk_include_index EQUAL -1)\n")
+    string(APPEND _toolchain_contents "  string(PREPEND CMAKE_CXX_FLAGS \"\${_therock_hip_sdk_include} \")\n")
+    string(APPEND _toolchain_contents "endif()\n")
     if(CMAKE_HIP_COMPILER_LAUNCHER)
       string(APPEND _toolchain_contents "set(CMAKE_HIP_COMPILER_LAUNCHER \"@CMAKE_HIP_COMPILER_LAUNCHER@\")\n")
     endif()
diff --git a/emulation/CMakeLists.txt b/emulation/CMakeLists.txt
index 6bfd6c6fe..97f55a653 100644
--- a/emulation/CMakeLists.txt
+++ b/emulation/CMakeLists.txt
@@ -7,6 +7,17 @@ set(THEROCK_ROCJITSU_TEST_JOBS "1" CACHE STRING
   "Number of parallel jobs for rocJITsu tests")
 
 if(THEROCK_ENABLE_ROCJITSU)
+  # Full builds test against the matching in-tree SDK. Standalone emulation
+  # builds retain their explicitly selected or preinstalled ROCm SDK.
+  set(_rocjitsu_test_cmake_args)
+  set(_rocjitsu_test_extra_depends)
+  if(THEROCK_BUILD_TESTING AND TARGET hip-clr)
+    list(APPEND _rocjitsu_test_cmake_args
+      "-DROCM_PATH=${THEROCK_BINARY_DIR}/core/clr/dist")
+    list(APPEND _rocjitsu_test_extra_depends
+      "${THEROCK_BINARY_DIR}/core/clr/stamp/stage.stamp")
+  endif()
+
   ##############################################################################
   # rocjitsu
   #
@@ -26,6 +37,9 @@ if(THEROCK_ENABLE_ROCJITSU)
     CMAKE_ARGS
       -DBUILD_TESTING=${THEROCK_BUILD_TESTING}
       -DRJ_INSTALL_MINIDEBUGINFO=ON
+      ${_rocjitsu_test_cmake_args}
+    EXTRA_DEPENDS
+      ${_rocjitsu_test_extra_depends}
     INSTALL_RPATH_DIRS
       lib
   )
diff --git a/profiler/CMakeLists.txt b/profiler/CMakeLists.txt
index 053352586..4d28e662a 100644
--- a/profiler/CMakeLists.txt
+++ b/profiler/CMakeLists.txt
@@ -552,6 +552,20 @@ if(THEROCK_ENABLE_ROCPROFSYS)
       string(REPLACE ";" "\\;" _ROCPROFSYS_GFX_TARGETS_ESCAPED "${_ROCPROFSYS_GFX_TARGETS}")
     endif()
 
+    set(_ROCPROFSYS_DISABLED_EXAMPLES "lulesh\\;openmp-target\\;causal")
+    if(NOT THEROCK_ENABLE_RUNTIME_FORTRAN)
+      string(APPEND _ROCPROFSYS_DISABLED_EXAMPLES "\\;hpc")
+    endif()
+
+    set(_rocprofsys_examples_rccl_args)
+    set(_rocprofsys_examples_rccl_depends)
+    if(THEROCK_ENABLE_RCCL)
+      list(APPEND _rocprofsys_examples_rccl_args
+        "-Drccl_DIR=${THEROCK_BINARY_DIR}/comm-libs/rccl/dist/lib/cmake/rccl")
+      list(APPEND _rocprofsys_examples_rccl_depends
+        "${THEROCK_BINARY_DIR}/comm-libs/rccl/stamp/stage.stamp")
+    endif()
+
     therock_cmake_subproject_declare(rocprofiler-systems-examples
       USE_TEST_AMDGPU_TARGETS
       EXTERNAL_SOURCE_DIR "${THEROCK_ROCM_SYSTEMS_SOURCE_DIR}/projects/rocprofiler-systems/examples"
@@ -559,7 +573,10 @@ if(THEROCK_ENABLE_ROCPROFSYS)
       BACKGROUND_BUILD
       CMAKE_ARGS
         -DROCPROFSYS_GFX_TARGETS="${_ROCPROFSYS_GFX_TARGETS_ESCAPED}"
-        -DROCPROFSYS_DISABLE_EXAMPLES="lulesh\\;openmp-target\\;causal"
+        -DROCPROFSYS_DISABLE_EXAMPLES="${_ROCPROFSYS_DISABLED_EXAMPLES}"
+        ${_rocprofsys_examples_rccl_args}
+      EXTRA_DEPENDS
+        ${_rocprofsys_examples_rccl_depends}
       COMPILER_TOOLCHAIN
         amd-hip
       INSTALL_RPATH_DIRS
THEROCK_TOP_PATCH

apply_patch rocm-systems <<'THEROCK_SYSTEMS_PATCH'
diff --git a/projects/aqlprofile/test/integration/CMakeLists.txt b/projects/aqlprofile/test/integration/CMakeLists.txt
index 0eb5a927ce6..43043263f53 100644
--- a/projects/aqlprofile/test/integration/CMakeLists.txt
+++ b/projects/aqlprofile/test/integration/CMakeLists.txt
@@ -61,7 +61,7 @@ target_link_options(intercept PRIVATE -Wl,--version-script=${CMAKE_CURRENT_SOURC
 target_compile_definitions(intercept PUBLIC AMD_INTERNAL_BUILD)
 add_executable(testv2)
 target_sources(testv2 PRIVATE main.cpp workload.cpp counter.cpp agent.cpp)
-target_include_directories(testv2 PRIVATE ${CMAKE_CURRENT_SOURCE_DIR} ${CMAKE_SOURCE_DIR}/src/core/include/ ${HSA_RUNTIME_INC_PATH} /opt/rocm/include)
+target_include_directories(testv2 PRIVATE ${CMAKE_CURRENT_SOURCE_DIR} ${CMAKE_SOURCE_DIR}/src/core/include/ ${HSA_RUNTIME_INC_PATH})
 target_link_libraries(testv2 PRIVATE hsa-runtime64::hsa-runtime64 ${AQLPROFILE_TARGET})
 target_compile_definitions(testv2 PUBLIC AMD_INTERNAL_BUILD)
 
diff --git a/projects/hip/docs/doxygen-input/sync.txt b/projects/hip/docs/doxygen-input/sync.txt
index 4341418358c..ffd09b5d3d8 100644
--- a/projects/hip/docs/doxygen-input/sync.txt
+++ b/projects/hip/docs/doxygen-input/sync.txt
@@ -22,7 +22,7 @@
  * # Stream synchronization
 
 
-### Blocking
+## Blocking
 
 The term "blocking" has two meanings in HIP.
 
@@ -31,7 +31,7 @@ These can either use an active where the host CPU spin-waits on the synchronizat
 when the wait completes.  The second technique is referred to as "blocking" (ie hipDeviceBlockingSync, hipEventBlockingSync) while the first is referred 
 to as "active".  Active can be appropriate for short tasks where latency is critical, but comes at the expense of a CPU core dedicated to monitoring the event.
 
- ### HIP_LAUNCH_BLOCKING (also can use CUDA_LAUNCH_BLOCKING)
+ ## HIP_LAUNCH_BLOCKING (also can use CUDA_LAUNCH_BLOCKING)
 
     - The following commands become host-synchronous and will not return until the requested command has completed:
 
diff --git a/projects/hip/include/hip/hiprtc.h b/projects/hip/include/hip/hiprtc.h
index 8c1f9fde23a..d3516122340 100644
--- a/projects/hip/include/hip/hiprtc.h
+++ b/projects/hip/include/hip/hiprtc.h
@@ -58,8 +58,9 @@ typedef enum hiprtcResult {
 #define HIPRTC_JIT_MAX_REGISTERS                                                                   \
   hipJitOptionMaxRegisters  ///< CUDA Only Maximum registers may be used in a
                             ///< thread, passed to compiler
+/** CUDA Only Number of thread per block. */
 #define HIPRTC_JIT_THREADS_PER_BLOCK                                                               \
-  hipJitOptionThreadsPerBlock                      ///< CUDA Only Number of thread per block
+  hipJitOptionThreadsPerBlock
 #define HIPRTC_JIT_WALL_TIME hipJitOptionWallTime  ///< CUDA Only Value for total wall clock time
 #define HIPRTC_JIT_INFO_LOG_BUFFER                                                                 \
   hipJitOptionInfoLogBuffer  ///< CUDA Only Pointer to the buffer with
@@ -82,11 +83,13 @@ typedef enum hiprtcResult {
                                               ///< which is the default
 #define HIPRTC_JIT_TARGET hipJitOptionTarget  ///< CUDA Only JIT target
 #define HIPRTC_JIT_FALLBACK_STRATEGY hipJitOptionFallbackStrategy  ///< CUDA Only Fallback strategy
+/** CUDA Only Generate debug information. */
 #define HIPRTC_JIT_GENERATE_DEBUG_INFO                                                             \
-  hipJitOptionGenerateDebugInfo                        ///< CUDA Only Generate debug information
+  hipJitOptionGenerateDebugInfo
 #define HIPRTC_JIT_LOG_VERBOSE hipJitOptionLogVerbose  ///< CUDA Only Generate log verbose
+/** CUDA Only Generate line number information. */
 #define HIPRTC_JIT_GENERATE_LINE_INFO                                                              \
-  hipJitOptionGenerateLineInfo                       ///< CUDA Only Generate line number information
+  hipJitOptionGenerateLineInfo
 #define HIPRTC_JIT_CACHE_MODE hipJitOptionCacheMode  ///< CUDA Only Set cache mode
 #define HIPRTC_JIT_NEW_SM3X_OPT hipJitOptionSm3xOpt  ///< @deprecated CUDA Only New SM3X option.
 #define HIPRTC_JIT_FAST_COMPILE hipJitOptionFastCompile  ///< CUDA Only Set fast compile
@@ -96,8 +99,9 @@ typedef enum hiprtcResult {
 #define HIPRTC_JIT_GLOBAL_SYMBOL_ADDRESS                                                           \
   hipJitOptionGlobalSymbolAddresses  ///< CUDA Only Array of host addresses to be
                                      ///< relocated to the device
+/** CUDA Only Number of symbol count. */
 #define HIPRTC_JIT_GLOBAL_SYMBOL_COUNT                                                             \
-  hipJitOptionGlobalSymbolCount  ///< CUDA Only Number of symbol count.
+  hipJitOptionGlobalSymbolCount
 #define HIPRTC_JIT_LTO                                                                             \
   hipJitOptionLto  ///< @deprecated CUDA Only Enable link-time
                    ///< optimization for device code
@@ -143,18 +147,23 @@ typedef enum hiprtcResult {
 #define HIPRTC_JIT_INPUT_CUBIN hipJitInputCubin          ///< Cuda only Input Cubin
 #define HIPRTC_JIT_INPUT_PTX hipJitInputPtx              ///< Cuda only Input PTX
 #define HIPRTC_JIT_INPUT_FATBINARY hipJitInputFatBinary  ///< Cuda Only Input FAT Binary
+/** Cuda Only Host Object with embedded device code. */
 #define HIPRTC_JIT_INPUT_OBJECT                                                                    \
-  hipJitInputObject  ///< Cuda Only Host Object with embedded device code
+  hipJitInputObject
+/** Cuda Only Archive of Host Objects with embedded device code. */
 #define HIPRTC_JIT_INPUT_LIBRARY                                                                   \
-  hipJitInputLibrary  ///< Cuda Only Archive of Host Objects with embedded device code
+  hipJitInputLibrary
 #define HIPRTC_JIT_INPUT_NVVM                                                                      \
   hipJitInputNvvm  ///< @deprecated CUDA only High Level intermediate code for LTO
+/** Count of Legacy Input Types. */
 #define HIPRTC_JIT_NUM_LEGACY_INPUT_TYPES                                                          \
-  hipJitNumLegacyInputTypes  ///< Count of Legacy Input Types
+  hipJitNumLegacyInputTypes
+/** HIP Only LLVM Bitcode or IR assembly. */
 #define HIPRTC_JIT_INPUT_LLVM_BITCODE                                                              \
-  hipJitInputLLVMBitcode  ///< HIP Only LLVM Bitcode or IR assembly
+  hipJitInputLLVMBitcode
+/** HIP Only LLVM Clang Bundled Code. */
 #define HIPRTC_JIT_INPUT_LLVM_BUNDLED_BITCODE                                                      \
-  hipJitInputLLVMBundledBitcode  ///< HIP Only LLVM Clang Bundled Code
+  hipJitInputLLVMBundledBitcode
 #define HIPRTC_JIT_INPUT_LLVM_ARCHIVES_OF_BUNDLED_BITCODE                                          \
   hipJitInputLLVMArchivesOfBundledBitcode               ///< HIP Only LLVM
                                                         ///< Archives of
diff --git a/projects/rocprofiler-sdk/source/lib/rocprofiler-sdk/kernel_replay/CMakeLists.txt b/projects/rocprofiler-sdk/source/lib/rocprofiler-sdk/kernel_replay/CMakeLists.txt
index ed824156af3..da31a6f66dc 100644
--- a/projects/rocprofiler-sdk/source/lib/rocprofiler-sdk/kernel_replay/CMakeLists.txt
+++ b/projects/rocprofiler-sdk/source/lib/rocprofiler-sdk/kernel_replay/CMakeLists.txt
@@ -36,9 +36,16 @@ find_program(
     PATHS ${ROCM_PATH} ENV ROCM_PATH /opt/rocm
     PATH_SUFFIXES bin llvm/bin REQUIRED)
 
+find_path(
+    kernel_replay_hip_include_dir
+    NAMES hip/hip_runtime.h
+    HINTS ${ROCM_PATH} ENV ROCM_PATH /opt/rocm
+    PATH_SUFFIXES include REQUIRED)
+
 # The GPUs this compiler can build the blit kernels for. Generic targets need code object
 # version 6, and gfx6 and gfx7 lack the cross-lane permutes the kernels use.
-set(kernel_replay_blit_flags -mcode-object-version=5 -O3)
+set(kernel_replay_blit_flags -mcode-object-version=5 -O3
+    "-isystem${kernel_replay_hip_include_dir}")
 execute_process(
     COMMAND ${kernel_replay_hipcc} --target=amdgcn-amd-amdhsa --print-supported-cpus
     OUTPUT_VARIABLE kernel_replay_blit_cpus
diff --git a/projects/rocprofiler-sdk/source/lib/tests/codeobj/CMakeLists.txt b/projects/rocprofiler-sdk/source/lib/tests/codeobj/CMakeLists.txt
index aea796713fb..7659fce8d0f 100644
--- a/projects/rocprofiler-sdk/source/lib/tests/codeobj/CMakeLists.txt
+++ b/projects/rocprofiler-sdk/source/lib/tests/codeobj/CMakeLists.txt
@@ -36,6 +36,12 @@ find_program(
     PATHS ${ROCM_PATH} ENV ROCM_PATH /opt/rocm
     PATH_SUFFIXES bin llvm/bin NO_CACHE)
 
+find_path(
+    CODEOBJ_HIP_INCLUDE_DIR
+    NAMES hip/hip_runtime.h
+    HINTS ${ROCM_PATH} ENV ROCM_PATH /opt/rocm
+    PATH_SUFFIXES include REQUIRED)
+
 # The arch only matters for compilation, not execution -- the test only parses DWARF debug
 # info from the resulting ELF.  Any valid arch works here.
 set(_SYNCKERNEL_ARCH "gfx90a")
@@ -46,7 +52,8 @@ set(_SYNCKERNEL_BIN "${CMAKE_CURRENT_BINARY_DIR}/syncthreads_kernel.bin")
 add_custom_command(
     OUTPUT "${_SYNCKERNEL_BIN}"
     COMMAND
-        ${CODEOBJ_AMDCLANGPP} -x hip -ggdb --offload-arch=${_SYNCKERNEL_ARCH}
+        ${CODEOBJ_AMDCLANGPP} -x hip -isystem${CODEOBJ_HIP_INCLUDE_DIR} -ggdb
+        --offload-arch=${_SYNCKERNEL_ARCH}
         --offload-device-only -c -fno-gpu-rdc -o "${_SYNCKERNEL_BUNDLE}"
         "${_SYNCKERNEL_SRC}"
     COMMAND
diff --git a/projects/rocr-debug-agent/test/CMakeLists.txt b/projects/rocr-debug-agent/test/CMakeLists.txt
index 041d76d0935..38cd88a77cb 100644
--- a/projects/rocr-debug-agent/test/CMakeLists.txt
+++ b/projects/rocr-debug-agent/test/CMakeLists.txt
@@ -138,6 +138,7 @@ endif()
 set(HIP_FLAGS
     -x
     hip
+    -isystem${CMAKE_HIP_COMPILER_ROCM_ROOT}/include
     ${OFFLOAD_ARGS}
     -O3
     --cuda-device-only
diff --git a/projects/rocshmem/cmake/DeviceBitcode.cmake b/projects/rocshmem/cmake/DeviceBitcode.cmake
index 869c6f27576..e44f35ed48e 100644
--- a/projects/rocshmem/cmake/DeviceBitcode.cmake
+++ b/projects/rocshmem/cmake/DeviceBitcode.cmake
@@ -28,6 +28,12 @@ if(NOT LLVM_CLANG OR NOT LLVM_LINK OR NOT LLVM_OPT)
   return()
 endif()
 
+find_path(
+  BITCODE_HIP_INCLUDE_DIR hip/hip_runtime.h
+  PATHS ${ROCM_PATH} ${THEROCK_TOOLCHAIN_ROOT}
+  PATH_SUFFIXES include
+  NO_DEFAULT_PATH REQUIRED)
+
 # Strip feature suffixes (gfx942:sramecc+:xnack- → gfx942) and deduplicate.
 function(strip_arch_features targets_list out_var)
   set(_result "")
@@ -94,6 +100,7 @@ set(BITCODE_COMPILE_FLAGS_BASE
     -O3
     -fgpu-rdc
     -Xclang -mcode-object-version=none
+    -isystem${BITCODE_HIP_INCLUDE_DIR}
     -I${CMAKE_CURRENT_SOURCE_DIR}/include/rocshmem
     -I${CMAKE_CURRENT_SOURCE_DIR}/include
     -I${CMAKE_CURRENT_SOURCE_DIR}/src
@@ -125,7 +132,7 @@ endif()
 
 # Include paths alone, for other device-only compiles (e.g. test mocks).
 set(BITCODE_INCLUDE_FLAGS ${BITCODE_COMPILE_FLAGS_BASE})
-list(FILTER BITCODE_INCLUDE_FLAGS INCLUDE REGEX "^-I")
+list(FILTER BITCODE_INCLUDE_FLAGS INCLUDE REGEX "^(-I|-isystem)")
 
 # Core device sources (backend_bc.cpp is host-only; backend_bc_device.cpp provides
 # the device-side create_ctx/destroy_ctx dispatchers)
THEROCK_SYSTEMS_PATCH

apply_patch rocm-libraries <<'THEROCK_LIBRARIES_PATCH'
diff --git a/dnn-providers/hip-kernel-provider/descriptor-packaging/python/hkp_pack/hip_compile.py b/dnn-providers/hip-kernel-provider/descriptor-packaging/python/hkp_pack/hip_compile.py
index 6094beead75..b4246d208b4 100644
--- a/dnn-providers/hip-kernel-provider/descriptor-packaging/python/hkp_pack/hip_compile.py
+++ b/dnn-providers/hip-kernel-provider/descriptor-packaging/python/hkp_pack/hip_compile.py
@@ -84,6 +84,8 @@ def _hip_compile_command(
     toolchain = []
     if hip_path:
         toolchain.append(f"--hip-path={hip_path}")
+        if (Path(hip_path) / "include" / "hip" / "hip_runtime.h").is_file():
+            toolchain.append(f"-isystem{hip_path}/include")
     if device_lib_path:
         toolchain.append(f"--hip-device-lib-path={device_lib_path}")
     cmd = [compiler, *options[:4], *toolchain, *options[4:]]
diff --git a/projects/hipblaslt/device-library/matrix-transform/CMakeLists.txt b/projects/hipblaslt/device-library/matrix-transform/CMakeLists.txt
index b04733bf9a1..49e52aee6de 100644
--- a/projects/hipblaslt/device-library/matrix-transform/CMakeLists.txt
+++ b/projects/hipblaslt/device-library/matrix-transform/CMakeLists.txt
@@ -30,6 +30,11 @@ string(REGEX MATCHALL "gfx[a-z0-9]+(-[a-z0-9]+)*" archs "${GPU_TARGETS}")
 list(REMOVE_DUPLICATES archs)
 
 set(matrix_transform_cpp "${CMAKE_CURRENT_SOURCE_DIR}/matrix_transform.cpp")
+find_path(
+    matrix_transform_hip_include_dir hip/hip_runtime.h
+    PATHS ${ROCM_PATH} ${THEROCK_TOOLCHAIN_ROOT}
+    PATH_SUFFIXES include
+    NO_DEFAULT_PATH REQUIRED)
 
 # clang derives the HIP compilation-unit ID (and the __hip_cuid_<hash> symbol
 # it emits) from the input path and the full command line, including -o, so
@@ -42,7 +47,7 @@ foreach(arch IN LISTS archs)
     tensilelite_offload_target(offload_arch "${arch}")
     set(output_library "${CMAKE_CURRENT_BINARY_DIR}/hipblasltTransform_${arch}.hsaco")
     add_custom_command(
-        COMMAND ${CMAKE_CXX_COMPILER} -x hip ${matrix_transform_cpp} -cuid=${matrix_transform_cuid} --offload-arch=${offload_arch} -c --offload-device-only -Xoffload-linker --build-id=sha1 -O3 -DNDEBUG -o ${output_library}
+        COMMAND ${CMAKE_CXX_COMPILER} -x hip -isystem${matrix_transform_hip_include_dir} ${matrix_transform_cpp} -cuid=${matrix_transform_cuid} --offload-arch=${offload_arch} -c --offload-device-only -Xoffload-linker --build-id=sha1 -O3 -DNDEBUG -o ${output_library}
         OUTPUT ${output_library}
         COMMENT "Building hipblasltTransform_${arch}.hsaco"
     )
diff --git a/projects/hipblaslt/tensilelite/tensilelite/Toolchain/Component.py b/projects/hipblaslt/tensilelite/tensilelite/Toolchain/Component.py
index b0cd8d7aef8..f385a00ea17 100644
--- a/projects/hipblaslt/tensilelite/tensilelite/Toolchain/Component.py
+++ b/projects/hipblaslt/tensilelite/tensilelite/Toolchain/Component.py
@@ -396,6 +396,9 @@ class Compiler(Component):
             "-Xoffload-linker", f"--build-id={build_id_kind}",
             "-std=c++20",
         ]
+        rocm_include = Path(compiler_path).resolve().parents[3] / "include"
+        if (rocm_include / "hip" / "hip_runtime.h").is_file():
+            self.default_args.append(f"-isystem{rocm_include}")
 
         if asan_build:
             self.default_args.extend(["-fsanitize=address", "-shared-libasan", "-fuse-ld=lld"])
diff --git a/shared/tensile/Tensile/BuildCommands/SourceCommands.py b/shared/tensile/Tensile/BuildCommands/SourceCommands.py
index 23a9859d4b8..7ea586671a9 100644
--- a/shared/tensile/Tensile/BuildCommands/SourceCommands.py
+++ b/shared/tensile/Tensile/BuildCommands/SourceCommands.py
@@ -101,6 +101,9 @@ def _compileSourceObjectFile(
         else ["--cuda-device-only", "-x", "hip", "-O3"]
     )
     hipFlags += ["-I", outputPath]
+    rocm_include = Path(cxxCompiler).resolve().parents[3] / "include"
+    if (rocm_include / "hip" / "hip_runtime.h").is_file():
+        hipFlags += [f"-isystem{rocm_include}"]
 
     if len(compilerVer) >= 2 and (
         compilerVer[0] > 5 or (compilerVer[0] == 5 and compilerVer[1] > 2)
THEROCK_LIBRARIES_PATCH

cat > bld <<'THEROCK_BLD_SCRIPT'
#!/usr/bin/env bash
set -euo pipefail

PREFIX="${PREFIX:-${ROCM_PATH:-$HOME/.local/rocm}}"
exec make -C "$(dirname -- "${BASH_SOURCE[0]}")" AMDGPU_FAMILIES='gfx1200;gfx1103' PREFIX="$PREFIX" "$@"
THEROCK_BLD_SCRIPT

chmod +x bld
bash -n bld
git diff --check
git -C rocm-systems diff --check
git -C rocm-libraries diff --check

echo 'Applied TheRock build fixes.'
