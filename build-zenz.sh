#!/bin/zsh
# 変換モデルを動かす llama.cpp を .build/zenz に作る。build-app.sh から呼ばれる。
set -eu
cd -- "${0:A:h}"
commit=f5e6915c28f10330885fcb9243a93ae98d3115ab
target=${1:?対象のmacOSを指定する}
root=.build/zenz
source=$root/llama.cpp-$commit
mkdir -p $root

build=$root/build-macos$target
if [[ ! -f $build/default.metallib ]]; then
    if [[ ! -d $source ]]; then
        curl -fL "https://github.com/ggml-org/llama.cpp/archive/$commit.tar.gz" -o $root/llama.tar.gz
        tar -xzf $root/llama.tar.gz -C $root
    fi
    # 付けないと、作ったMacのフォルダ名がアプリに残る。
    paths=-ffile-prefix-map=$PWD/=
    # GGML_NATIVEを切らないと、作ったMacのCPUにしかない命令が入る。
    cmake -S $source -B $build -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DCMAKE_OSX_DEPLOYMENT_TARGET=$target \
        -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TESTS=OFF -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_SERVER=OFF \
        -DGGML_NATIVE=OFF -DGGML_BLAS=OFF -DGGML_OPENMP=OFF \
        -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=OFF \
        -DCMAKE_C_FLAGS=$paths -DCMAKE_OBJC_FLAGS=$paths -DCMAKE_CXX_FLAGS="$paths -DGGML_SCHED_MAX_SPLIT_INPUTS=8"
    # モデルの重みはQ5_KとQ6_K、注意機構の1ヘッドは64次元。ほかの形式と次元のGPUプログラムは使われない。
    perl -ni -e 'print unless /^template \[\[host_name\("kernel_[a-z_]*?(q[1-4]_|q5_[01]|q8_|iq\d|bf16|\w+_dk(?!64_)\d)/' $build/bin/kernels/*.metal
    MACOSX_DEPLOYMENT_TARGET=$target cmake --build $build --target llama ggml-metal-lib -j $(sysctl -n hw.perflevel0.physicalcpu)
    # 実行時にGPUプログラムをコンパイルすると約60MBのメモリが残る。事前にコンパイルし、このモデルが使う種類だけを入れる。
    kernels=(fa_aux fa_f16 fa_vec_f16 fa_tensor mul_mv mul_mv_mma mul_mm quantize softmax norm unary binbcast reduce misc)
    xcrun metallib $build/bin/$^kernels.air -o $build/default.metallib
fi
