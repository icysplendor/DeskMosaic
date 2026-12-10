#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
output="${1:-$root/build/screenshot-ocr}"
cache="${2:-$root/build/screenshot-ocr-downloads}"
mkdir -p "$output" "$cache"
output="$(cd "$output" && pwd)"
cache="$(cd "$cache" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

cp "$root/ScreenshotOCR/"{package.json,package-lock.json,index.html,result.js,result.css} "$work/"
cd "$work"
npm ci --no-audit --no-fund
mkdir -p resources/wasm resources/licenses
cp index.html result.css resources/
# Inference uses the official prebundled Worker, which already includes OpenCV.
printf 'export default null;\n' > opencv-worker-only.js
node_modules/.bin/esbuild result.js --bundle --minify --format=esm --splitting \
    --alias:@techstark/opencv-js=./opencv-worker-only.js \
    --outdir=resources --entry-names=result --chunk-names=chunk-[hash]
# Keep the SDK's relative worker path when esbuild bundles its entry point.
mkdir -p resources/assets
cp node_modules/@paddleocr/paddleocr-js/dist/assets/worker-entry-*.js resources/assets/
cp node_modules/onnxruntime-web/dist/ort-wasm-simd-threaded.jsep.{mjs,wasm} resources/wasm/
# Capture production package licenses, including transitive bundled libraries.
find node_modules -type f \( -iname 'license' -o -iname 'license.*' -o -iname 'notice' \) |
    while IFS= read -r license; do
        name="${license#node_modules/}"
        cp "$license" "resources/licenses/${name//\//-}"
    done
sed -n '1,32p' node_modules/clipper-lib/clipper.js > resources/licenses/clipper-lib-notice.txt

check_hash() {
    local hash="$1" file="$2" actual
    [[ -f "$file" ]] || return 1
    if command -v sha256sum >/dev/null; then
        actual="$(sha256sum "$file")"
    else
        actual="$(shasum -a 256 "$file")"
    fi
    [[ "${actual%% *}" == "$hash" ]]
}

fetch_checked() {
    local url="$1" filename="$2" hash="$3"
    local cached="$cache/$filename"
    if ! check_hash "$hash" "$cached"; then
        curl --fail --location --retry 1 --connect-timeout 10 --max-time 90 "$url" -o "$work/$filename" || return 1
        if ! check_hash "$hash" "$work/$filename"; then
            printf 'Checksum mismatch for %s\n' "$url" >&2
            return 1
        fi
        mv "$work/$filename" "$cached"
    fi
}

fetch_model() {
    local part="$1" archive_hash="$2" onnx_hash="$3" config_hash="$4"
    local model="PP-OCRv6_small_${part}_onnx"
    local archive="$part.tar"
    local hf="https://huggingface.co/PaddlePaddle/$model/resolve/main"
    local bos=https://paddle-model-ecology.bj.bcebos.com/paddlex/official_inference_model/paddle3.0.0
    if check_hash "$archive_hash" "$cache/$archive"; then
        cp "$cache/$archive" "resources/$archive"
    # GitHub's runners can be denied by the Paddle BOS endpoint. The official
    # Hugging Face export contains the same model and config as the BOS tarball.
    elif fetch_checked "$hf/inference.onnx?download=true" "$part-inference.onnx" "$onnx_hash" &&
         fetch_checked "$hf/inference.yml?download=true" "$part-inference.yml" "$config_hash"; then
        mkdir "$work/$model"
        cp "$cache/$part-inference.onnx" "$work/$model/inference.onnx"
        cp "$cache/$part-inference.yml" "$work/$model/inference.yml"
        COPYFILE_DISABLE=1 tar -cf "$work/resources/$archive" -C "$work/$model" inference.onnx inference.yml
    else
        fetch_checked "$bos/${model}_infer.tar" "$archive" "$archive_hash"
        cp "$cache/$archive" "resources/$archive"
    fi
}

fetch_model det d218f6fbf0f1c23d2161bd6ac7f5eaa6104fa89955c09290497e31008e2618e4 \
    d73e0058b7a8086bbd57f3d10b8bcd4ff95363f67e06e2762b5e814fe9c9410e \
    193f435274bf9f0b5f71a929bbfbcf148282df7e633b34e7c373e8f44741b516
fetch_model rec d267ab077a44a0eedb1ea8f8c542d263f211de8e9d7a029bf9fcfff7e5a88fb1 \
    5435fd747c9e0efe15a96d0b378d5bd157e9492ed8fd80edf08f30d02fa24634 \
    ab078671bb49f06228eadccd34f1bb501e157f7a047095ffb943ba81512c77d1
paddle=https://raw.githubusercontent.com/PaddlePaddle/PaddleOCR/0006f7874c334ce9c0f497d8b6cce9cdc0b7363d
ort=https://raw.githubusercontent.com/microsoft/onnxruntime/v1.24.3
fetch_checked "$paddle/LICENSE" paddleocr-LICENSE.txt 3840c5c0c61c294264d2dd77b8777be6ddd90121ef4e0e64abcd22edea581d6e
fetch_checked "$ort/LICENSE" onnxruntime-LICENSE.txt 2f07c72751aed99790b8a4869cf2311df85a860b22ded05fa22803587a48922c
fetch_checked "$ort/ThirdPartyNotices.txt" onnxruntime-ThirdPartyNotices.txt 0e07b95f3a8d6230037707c5c4a2b554d12c4cb67369669ac255635528ffcee2
cp "$cache/paddleocr-LICENSE.txt" "$cache/onnxruntime-LICENSE.txt" "$cache/onnxruntime-ThirdPartyNotices.txt" resources/licenses/
cp -R resources/. "$output/"
