# Sourced by package-aiyoumovie-windows.sh. The CPU build is self-contained on Windows.
whisper_version=1.8.6
whisper_commit=23ee03506a91ac3d3f0071b40e66a430eebdfa1d
whisper_source="whisper.cpp-v$whisper_version-source.tar.gz"
whisper_source_sha=c8b0de473e9ec47a74bdf6104425c709261beeada8d6d7c1fec7432be701d032
whisper_model=ggml-base-q5_1.bin
whisper_model_commit=f281eb45af861ab5e5297d23694b7d46e090c02c
whisper_model_sha=422f1ae452ade6f30a004d7e5c6a43195e4433bc370bf23fac9cc591f01a8898
zig_version=0.15.2
zig_archive="zig-aarch64-macos-$zig_version.tar.xz"
zig_sha=3cc2bab367e185cdfb27501c4b30b1b0653c28d9f73df8dc91488e66ece5fa6b
speech_patch="$repo/scripts/package-aiyoumovie-windows-speech.patch"

compile_windows_speech() {
    local source="$1" build="$2" cmake="$3" zig="$4"
    local mode
    export AIYOUMOVIE_ZIG="$zig"
    export ZIG_GLOBAL_CACHE_DIR="$cache/zig-global"
    mkdir -p "$build/toolchain"
    for mode in cc c++ ar ranlib; do
        if [[ "$mode" = cc || "$mode" = c++ ]]; then
            printf '#!/bin/sh\nexec "$AIYOUMOVIE_ZIG" %s -target x86_64-windows-gnu -mcpu=x86_64 "$@"\n' "$mode" > "$build/toolchain/$mode"
        else
            printf '#!/bin/sh\nexec "$AIYOUMOVIE_ZIG" %s "$@"\n' "$mode" > "$build/toolchain/$mode"
        fi
        chmod +x "$build/toolchain/$mode"
    done

    "$cmake" -S "$source" -B "$build/output" -DCMAKE_SYSTEM_NAME=Windows -DCMAKE_SYSTEM_PROCESSOR=x86_64 \
        -DCMAKE_C_COMPILER="$build/toolchain/cc" -DCMAKE_CXX_COMPILER="$build/toolchain/c++" \
        -DCMAKE_AR="$build/toolchain/ar" -DCMAKE_RANLIB="$build/toolchain/ranlib" \
        -DCMAKE_BUILD_TYPE=Release -DCMAKE_CXX_STANDARD=17 -DCMAKE_EXE_LINKER_FLAGS=-static \
        -DBUILD_SHARED_LIBS=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
        -DWHISPER_ALL_WARNINGS=OFF -DGGML_OPENMP=OFF -DGGML_NATIVE=OFF -DGGML_SSE42=OFF \
        -DGGML_AVX=OFF -DGGML_AVX2=OFF -DGGML_F16C=OFF -DGGML_FMA=OFF -DGGML_BMI2=OFF
    "$cmake" --build "$build/output" --target whisper-cli --parallel 8
}

prepare_speech() {
    local engine_key cmake zig bottle
    download 'WhisperModel-LICENSE.txt' b5d65a59060e68c4ff940e1eddfa6f94b2d68fdf58ed7f4dd57721c997e35e9d \
        'https://raw.githubusercontent.com/openai/whisper/31243bad24cc746f07d4c8bfdd2d974872cb1803/LICENSE'

    engine_key="$(shasum -a 256 "$speech_patch" "$repo/scripts/package-aiyoumovie-windows-speech.sh" | cut -d ' ' -f 1 | shasum -a 256 | cut -d ' ' -f 1)"
    speech_engine="$cache/whisper-win-x64/$engine_key"
    if [[ -s "$speech_engine/whisper-cli.exe" && -s "$speech_engine/whisper-cli.sha256" ]] &&
        verify_sha "$(cat "$speech_engine/whisper-cli.sha256")" "$speech_engine/whisper-cli.exe"; then
        return
    fi

    if [[ "$(uname -s)-$(uname -m)" != Darwin-arm64 ]]; then
        echo 'Preparing the Windows speech engine from source requires the macOS ARM64 build host.' >&2
        exit 1
    fi
    download "$whisper_source" "$whisper_source_sha" \
        "https://codeload.github.com/ggml-org/whisper.cpp/tar.gz/$whisper_commit"
    download "$zig_archive" "$zig_sha" "https://ziglang.org/download/$zig_version/$zig_archive"
    zig="$cache/${zig_archive%.tar.xz}/zig"
    if [[ ! -x "$zig" ]]; then tar -xf "$cache/$zig_archive" -C "$cache"; fi
    cmake="${CMAKE_BIN:-}"
    if [[ -z "$cmake" ]]; then cmake="$(command -v cmake || true)"; fi
    if [[ -z "$cmake" ]]; then
        cmake="$cache/cmake/4.5.1/bin/cmake"
        if [[ ! -x "$cmake" ]]; then
            command -v brew >/dev/null
            HOMEBREW_NO_AUTO_UPDATE=1 brew fetch --force-bottle cmake
            bottle="$(HOMEBREW_NO_AUTO_UPDATE=1 brew --cache cmake)"
            verify_sha 75374193e7da7edf9aa4b7792aca1a3c8c95b35bd8def890b6bfd50e9ac68918 "$bottle"
            tar -xzf "$bottle" -C "$cache"
        fi
    fi

    mkdir -p "$(dirname "$speech_engine")"
    (
        build="$(mktemp -d "$cache/.speech-build.XXXXXX")"
        trap 'python3 -c "import shutil,sys; shutil.rmtree(sys.argv[1])" "$build"' EXIT
        mkdir -p "$build/source" "$build/ready"
        tar -xzf "$cache/$whisper_source" -C "$build/source" --strip-components=1
        patch -s -d "$build/source" -p1 < "$speech_patch"
        compile_windows_speech "$build/source" "$build" "$cmake" "$zig"
        cp "$build/output/bin/whisper-cli.exe" "$build/ready/"
        cp "$build/source/LICENSE" "$build/ready/WhisperCpp-LICENSE.txt"
        cp "$(dirname "$zig")/lib/libcxx/LICENSE.TXT" "$build/ready/Libcxx-LICENSE.txt"
        cp "$(dirname "$zig")/lib/libcxxabi/LICENSE.TXT" "$build/ready/Libcxxabi-LICENSE.txt"
        cp "$(dirname "$zig")/lib/libc/mingw/COPYING" "$build/ready/MinGW-LICENSE.txt"
        cp "$(dirname "$zig")/LICENSE" "$build/ready/Zig-LICENSE.txt"
        shasum -a 256 "$build/ready/whisper-cli.exe" | cut -d ' ' -f 1 > "$build/ready/whisper-cli.sha256"
        mkdir -p "$speech_engine"
        cp "$build/ready/"* "$speech_engine/"
    )
}
