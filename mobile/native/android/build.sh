#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)"
python3 "$root/../mp3/verify_source.py"
export GIT_CEILING_DIRECTORIES="$root/build/sources"
if [[ "${1:-}" != "--skip-fetch" ]]; then python3 "$root/fetch.py"; fi
if [[ "${1:-}" == "--fetch-only" ]]; then exit 0; fi
sdk="${ANDROID_HOME:-/opt/homebrew/share/android-commandlinetools}"
ndk="$sdk/ndk/27.1.12297006"
cmake="$sdk/cmake/3.22.1/bin/cmake"
ninja="$sdk/cmake/3.22.1/bin/ninja"
[[ -f "$ndk/build/cmake/android.toolchain.cmake" ]] || { echo 'Install Android NDK 27.1.12297006' >&2; exit 1; }
toolchains=("$ndk/toolchains/llvm/prebuilt/"*)
toolchain="${toolchains[0]}"
omni_commit="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["omnivoice.cpp"]["source"]["commit"])' "$root/../pins.json")"
# omnivoice.cpp assumes x86-style SMT and uses half the logical cores. Phones
# list each big and little core separately, so use all of them on arm64.
python3 - "$root/build/sources/omnivoice.cpp-$omni_commit/src/backend.h" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text()
old = """static int backend_cpu_n_threads(void) {
    int n = (int) std::thread::hardware_concurrency() / 2;
    return n > 0 ? n : 1;
}"""
new = """static int backend_cpu_n_threads(void) {
#if defined(__aarch64__)
    int n = (int) std::thread::hardware_concurrency();
#else
    int n = (int) std::thread::hardware_concurrency() / 2;
#endif
    return n > 0 ? n : 1;
}"""
if old not in text:
    raise SystemExit('omnivoice.cpp backend thread heuristic changed')
path.write_text(text.replace(old, new))
PY
# gguf-weights.h zeroes GGUFModel in gf_close(). On POSIX that sets fd to 0
# instead of -1, so a second gf_close() (pipeline free after load) closes fd 0.
# When another owner has since taken fd 0, Android's fdsan aborts the app.
python3 - "$root/build/sources/omnivoice.cpp-$omni_commit/src/gguf-weights.h" <<'PY'
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text()
if 'gf->fd = -1;' not in text:
    close_old = """    if (gf->fd >= 0) {
        close(gf->fd);
    }
#endif
    *gf = {};
}"""
    close_new = """    if (gf->fd >= 0) {
        close(gf->fd);
    }
#endif
    *gf = {};
#ifndef _WIN32
    gf->fd = -1;  // zeroing the struct must not make fd 0 look open
#endif
}"""
    load_old = "static bool gf_load(GGUFModel * gf, const char * path) {\n    *gf = {};"
    load_new = "static bool gf_load(GGUFModel * gf, const char * path) {\n    *gf = {};\n#ifndef _WIN32\n    gf->fd = -1;\n#endif"
    mmap_old = """    if (gf->mapping == MAP_FAILED) {
        close(gf->fd);
        gf->mapping = NULL;"""
    mmap_new = """    if (gf->mapping == MAP_FAILED) {
        close(gf->fd);
        gf->fd = -1;
        gf->mapping = NULL;"""
    for old, new in ((close_old, close_new), (load_old, load_new), (mmap_old, mmap_new)):
        if old not in text:
            raise SystemExit('omnivoice.cpp GGUF model lifetime changed')
        text = text.replace(old, new)
    path.write_text(text)
PY
llama_commit="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["llama.cpp"]["source"]["commit"])' "$root/../pins.json")"
for abi in arm64-v8a x86_64; do
    common=(-G Ninja -DCMAKE_MAKE_PROGRAM="$ninja" -DCMAKE_TOOLCHAIN_FILE="$ndk/build/cmake/android.toolchain.cmake" -DANDROID_ABI="$abi" -DANDROID_PLATFORM=android-29 -DANDROID_STL=c++_shared -DCMAKE_BUILD_TYPE=Release -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF -DGGML_LLAMAFILE=OFF -DGGML_CPU_KLEIDIAI=OFF -DCMAKE_SHARED_LINKER_FLAGS=-Wl,-z,max-page-size=16384)
    "$cmake" -S "$root/build/sources/omnivoice.cpp-$omni_commit" -B "$root/build/omni-$abi" "${common[@]}" -DOMNIVOICE_SHARED=OFF -DGGML_METAL=OFF -DGGML_BLAS=OFF
    "$cmake" --build "$root/build/omni-$abi" --target omnivoice-core -j 2
    "$cmake" -S "$root/build/sources/llama.cpp-$llama_commit" -B "$root/build/llama-$abi" "${common[@]}" -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_SERVER=OFF -DLLAMA_CURL=OFF -DLLAMA_BUILD_COMMIT="$llama_commit" -DLLAMA_BUILD_NUMBER=11716 -DGGML_METAL=OFF -DGGML_BLAS=OFF
    "$cmake" --build "$root/build/llama-$abi" --target llama -j 2
    "$cmake" -S "$root" -B "$root/build/jni-$abi" "${common[@]}" -DOMNI_SOURCE="$root/build/sources/omnivoice.cpp-$omni_commit" -DLLAMA_SOURCE="$root/build/sources/llama.cpp-$llama_commit" -DRUNTIME_ABI="$abi"
    "$cmake" --build "$root/build/jni-$abi" -j 2
    mkdir -p "$root/build/jniLibs/$abi"
    cp "$root/build/jni-$abi/"libvs_*.so "$root/build/jniLibs/$abi/"
    cp "$toolchain/sysroot/usr/lib/$([[ "$abi" == arm64-v8a ]] && echo aarch64-linux-android || echo x86_64-linux-android)/libc++_shared.so" "$root/build/jniLibs/$abi/"
done

# Legal texts are checked in as app assets; retire copies from earlier builds.
rm -f "$root/build/assets/licenses/omnivoice-MIT.txt" "$root/build/assets/licenses/omnivoice-ggml-MIT.txt" "$root/build/assets/licenses/llama-MIT.txt"
mkdir -p "$root/build/assets"
python3 "$root/verify-notices.py"

python3 "$root/verify.py" "$ndk"
