import { PaddleOCR } from "@paddleocr/paddleocr-js";
import MarkdownIt from "markdown-it";

const status = document.querySelector("#status");
const result = document.querySelector("#result");
const copy = document.querySelector("#copy");
const models = document.querySelector("#models");
const download = document.querySelector("#download");
const importFiles = document.querySelector("#import");
const detSource = document.querySelector("#det-source");
const recSource = document.querySelector("#rec-source");
const markdown = new MarkdownIt({ breaks: true, html: false }).disable(["link", "image", "autolink"]);
let english = false;
let source = "";

const t = (zh, en) => english ? en : zh;
function notifyHost(message) {
    if (window.chrome?.webview) window.chrome.webview.postMessage(message);
    else window.webkit?.messageHandlers.ocr.postMessage(message);
}

function localize(useEnglish) {
    english = useEnglish;
    document.documentElement.lang = t("zh-CN", "en");
    copy.textContent = t("复制 Markdown", "Copy Markdown");
}

window.ocrModelState = (state, useEnglish, detail = "") => {
    localize(useEnglish);
    models.hidden = false;
    copy.hidden = true;
    const busy = state === "downloading" || state === "importing";
    download.hidden = state === "installed";
    download.disabled = importFiles.disabled = busy;
    download.textContent = t("下载模型", "Download models");
    importFiles.textContent = t("导入模型文件…", "Import model files…");
    detSource.textContent = t("下载文字检测文件", "Download detection file");
    recSource.textContent = t("下载文字识别文件", "Download recognition file");
    document.querySelector("#model-description").textContent = t(
        "PP-OCRv6 Small · 约 31 MB。应用内下载优先使用百度飞桨国内源。",
        "PP-OCRv6 Small · about 31 MB. In-app downloads try the Baidu PaddlePaddle server first.");
    document.querySelector("#manual-description").textContent = t(
        "也可以在浏览器中下载两个 .tar 文件，然后导入。请保留压缩包。",
        "You can also download both .tar files in your browser and import them as archives.");
    const labels = {
        missing: t("请先安装 OCR 模型", "Install OCR models to continue"),
        installed: t("OCR 模型已安装", "OCR models installed"),
        downloading: t("正在下载并校验模型…", "Downloading and verifying models…"),
        importing: t("正在校验模型文件…", "Verifying model files…"),
        failed: t("未能安装模型", "Could not install models"),
    };
    status.textContent = labels[state];
    result.textContent = detail;
};

download.addEventListener("click", () => notifyHost({ action: "download" }));
importFiles.addEventListener("click", () => notifyHost({ action: "import" }));
detSource.addEventListener("click", () => notifyHost({ action: "source", asset: "det.tar" }));
recSource.addEventListener("click", () => notifyHost({ action: "source", asset: "rec.tar" }));
copy.addEventListener("click", () => notifyHost({ action: "copy", text: source }));
window.ocrCopyResult = success => {
    status.textContent = success ? t("已复制 Markdown", "Markdown copied") : t("无法写入剪贴板", "Could not write to the clipboard");
};

window.runScreenshotOCR = async (png, useEnglish) => {
    localize(useEnglish);
    models.hidden = true;
    copy.hidden = false;
    copy.disabled = true;
    result.textContent = "";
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
