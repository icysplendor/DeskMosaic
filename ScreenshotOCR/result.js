import { PaddleOCR } from "@paddleocr/paddleocr-js";
import MarkdownIt from "markdown-it";

const status = document.querySelector("#status");
const result = document.querySelector("#result");
const copy = document.querySelector("#copy");
const markdown = new MarkdownIt({ breaks: true, html: false }).disable(["link", "image", "autolink"]);
let english = false;
let source = "";

const t = (zh, en) => english ? en : zh;
function notifyHost(message) {
    if (window.chrome?.webview) window.chrome.webview.postMessage(message);
    else window.webkit?.messageHandlers.ocr.postMessage(message);
}

copy.addEventListener("click", () => notifyHost({ action: "copy", text: source }));
window.ocrCopyResult = success => {
    status.textContent = success ? t("已复制 Markdown", "Markdown copied") : t("无法写入剪贴板", "Could not write to the clipboard");
};

window.runScreenshotOCR = async (png, useEnglish) => {
    english = useEnglish;
    document.documentElement.lang = t("zh-CN", "en");
    copy.textContent = t("复制 Markdown", "Copy Markdown");
    status.textContent = t("正在加载 OCR 模型…", "Loading OCR models…");
    let engine;
    try {
        engine = await PaddleOCR.create({
            worker: true,
            textDetectionModelName: "PP-OCRv6_small_det",
            textRecognitionModelName: "PP-OCRv6_small_rec",
            textDetectionModelAsset: { url: new URL("./det.tar", location.href).href },
            textRecognitionModelAsset: { url: new URL("./rec.tar", location.href).href },
            ortOptions: { backend: "wasm", numThreads: 1, wasmPaths: new URL("./wasm/", location.href).href },
        });
        status.textContent = t("正在识别…", "Recognizing text…");
        const bytes = Uint8Array.from(atob(png), character => character.charCodeAt(0));
        const [page] = await engine.predict(new Blob([bytes], { type: "image/png" }), {
            textDetLimitSideLen: 1280,
            textDetLimitType: "min",
            textDetMaxSideLimit: 2560,
        });
        // The SDK returns lines in reading order. Keep their breaks for copying.
        source = page.items.map(line => line.text.trim()).filter(Boolean).join("\n");
        result.innerHTML = markdown.render(source);
        copy.disabled = !source;
        status.textContent = source ? "PP-OCRv6 Small" : t("没有识别到文字", "No text recognized");
    } catch (error) {
        status.textContent = t("OCR 识别失败", "OCR failed");
        result.textContent = error.message ?? String(error);
    } finally {
        await engine?.dispose();
    }
};
notifyHost({ action: "ready" });
