import { PaddleOCR } from "@paddleocr/paddleocr-js";
import MarkdownIt from "markdown-it";

const $ = id => document.getElementById(id);
const markdown = new MarkdownIt({ breaks: true, html: false }).disable(["link", "image", "autolink"]);
const names = { quick: "PP-OCRv6 Small", fine: "PaddleOCR-VL-1.8" };
const pages = {};
let english = false;
let current;
let raw = false;
let copying;
let downloadIndex;
const t = (zh, en) => english ? en : zh;
const label = id => id === "quick" ? t("快速识别", "Quick") : t("精细识别", "Detailed");

function notifyHost(message) {
    if (window.chrome?.webview) window.chrome.webview.postMessage(message);
    else window.webkit?.messageHandlers.ocr.postMessage(message);
}

function status(message, busy = false) {
    $("status").textContent = message;
    $("status").classList.toggle("busy", busy);
}

function add(parent, tag, text = "", className = "") {
    const element = document.createElement(tag);
    element.textContent = text;
    element.className = className;
    parent.append(element);
    return element;
}

function button(parent, text, click, style) {
    const element = add(parent, "button", text, style);
    element.onclick = click;
    return element;
}

function modelCard(id, installed, partial) {
    const quick = id === "quick";
    const card = add($("models"), "div", "", "model");
    const heading = add(card, "div", "", "row");
    add(heading, "h2", label(id));
    add(heading, "small", names[id] + (quick ? " · 31 MB" : " · 1.82 GB"));
    const missing = partial ? t("文件不完整", "Incomplete") : t("未安装", "Not installed");
    add(heading, "small", installed ? t("已安装", "Installed") : missing, installed ? "ready" : "");
    add(card, "p", quick ? t("截图后优先使用，适合日常取字。", "Runs first for everyday screenshots.")
        : t("小字或密集段落可用原图重新识别，耗时较长。", "Try the original image again for small or dense text. Takes longer."));
    const actions = add(card, "div", "", "row");
    const send = action => notifyHost({ action, group: id });
    if (!installed) button(actions, t("下载模型", "Download"), () => send("download"), "primary");
    button(actions, t("导入文件…", "Import files…"), () => send("import"));
    if (installed || partial) {
        button(actions, t("移除", "Remove"), () => {
            actions.replaceChildren();
            add(actions, "span", t("移除本机模型文件？", "Remove local model files?"));
            button(actions, t("取消", "Cancel"), () => actions.replaceChildren(...original));
            button(actions, t("确认移除", "Remove"), () => send("remove"), "danger");
        }, "danger");
        const original = [...actions.children];
    }
    const manual = add(card, "details");
    const site = quick ? t("百度飞桨", "PaddlePaddle") : t("魔搭社区", "ModelScope");
    add(manual, "summary", t("手动下载 · ", "Manual download · ") + site);
    add(manual, "p", quick ? t("下载两个 .tar 文件后一起导入，无需解压。", "Import both .tar files without unpacking.")
        : t("下载两个 .gguf 文件后一起导入。", "Download and import both .gguf files together."));
    const links = quick ? [["det.tar", t("文字检测", "Detection")], ["rec.tar", t("文字识别", "Recognition")]]
        : [["vl", t("语言模型", "Language model")], ["vision", t("视觉编码器", "Vision projector")]];
    for (const [asset, text] of links) button(manual, text, () => notifyHost({ action: "source", asset }));
}

window.ocrProgress = (group, step, index) => {
    downloadIndex = index;
    for (const control of $("models").querySelectorAll("button")) control.disabled = true;
    status(label(group) + " · " + (step === "download"
        ? t("正在下载并校验文件 ", "Downloading and verifying file ") + index + "/2"
        : t("正在处理模型文件…", "Processing model files…")), true);
};

window.ocrPercent = (index, percent) => {
    if (index !== downloadIndex) return;
    $("percent")?.remove();
    add($("status"), "span", "  ·  " + percent + "%").id = "percent";
};

window.ocrState = (useEnglish, capture, quick, fine, png, error, present = []) => {
    downloadIndex = undefined;
    english = useEnglish;
    document.documentElement.lang = t("zh-CN", "en");
    $("models").replaceChildren();
    if (!capture || (!quick && !fine) || error) {
        $("title").textContent = t("OCR 模型", "OCR models");
        $("models").hidden = false;
        status(error || (capture ? t("安装任一模型后，自动识别本次截图。", "Install either model to read this screenshot.")
            : t("模型按需下载，截图仅在本机处理。", "Models are optional. Screenshots stay on this device.")));
        modelCard("quick", quick, present.includes("quick"));
        modelCard("fine", fine, present.includes("fine"));
        return;
    }
    $("models").hidden = true;
    document.body.classList.add("capture");
    document.querySelector(".heading").hidden = true;
    document.querySelector("footer").prepend($("status"));
    $("actions").hidden = $("paper").hidden = $("versions").hidden = false;
    $("versions").setAttribute("aria-label", t("识别方式", "Recognition mode"));
    for (const id of Object.keys(names)) {
        const installed = id === "quick" ? quick : fine;
        const tab = button($("versions"), label(id), () => select(id));
        tab.setAttribute("role", "tab");
        tab.setAttribute("aria-controls", "result");
        tab.id = id;
        tab.title = names[id];
        tab.disabled = !installed;
        if (!installed) {
            add(tab, "span", t("未安装", "Not installed"));
            tab.title += t(" · 请在设置 → 截图 → OCR 模型中安装", " · Install in Settings → Screenshot → OCR models");
        }
        pages[id] = { tab, source: "", scroll: 0 };
    }
    $("result").setAttribute("role", "tabpanel");
    select(quick ? "quick" : "fine");
    if (quick) runQuick(png);
};

function select(id) {
    if (current) pages[current].scroll = $("viewport").scrollTop;
    current = id;
    for (const [key, page] of Object.entries(pages)) page.tab.setAttribute("aria-selected", key === id);
    $("result").setAttribute("aria-labelledby", id);
    if (id === "fine" && !pages.fine.source && !pages.fine.pending) {
        pages.fine.pending = true;
        pages.fine.error = "";
        notifyHost({ action: "recognize" });
    }
    render();
}

$("versions").onkeydown = event => {
    if (!["ArrowLeft", "ArrowRight"].includes(event.key)) return;
    const other = pages[current === "quick" ? "fine" : "quick"];
    if (other && !other.tab.disabled) { other.tab.focus(); other.tab.click(); }
};

function render() {
    const page = pages[current];
    const text = page.source;
    $("count").textContent = text ? [...text].length + t(" 个字符", " characters") : "";
    $("format").disabled = $("copy").disabled = !text;
    $("format").setAttribute("aria-pressed", raw);
    $("format").textContent = raw ? t("返回预览", "Preview") : t("查看源码", "View source");
    $("copy").textContent = t("复制 Markdown", "Copy Markdown");
    $("result").classList.toggle("raw", raw);
    if (raw) $("result").textContent = text;
    else $("result").innerHTML = markdown.render(text);
    $("viewport").scrollTop = page.scroll;
    if (page.error) status(page.error);
    else if (!text) status(t("正在本机识别…", "Recognizing locally…"), true);
    else if (current === "quick" && pages.fine.pending)
        status(t("精细识别中，可先复制快速结果。", "Detailed recognition running. Quick results are ready."), true);
    else status(names[current]);
    if (text && !page.sized) {
        page.sized = true;
        const height = window.innerHeight - $("viewport").clientHeight + $("result").offsetHeight;
        notifyHost({ action: "fit", height });
    }
}

function finish(id, text, error) {
    Object.assign(pages[id], { source: text.trim(), pending: false, error: error || (text.trim() ? "" : t("没有识别到文字", "No text recognized")) });
    if (current === id) render();
    else if (id === "fine" && pages.quick.source) {
        status(text.trim() ? t("精细识别已完成，切换标签查看。", "Detailed result ready. Switch tabs to view.")
            : t("精细识别未成功，可切换标签重试。", "Detailed recognition failed. Select Detailed to retry."));
    }
}

window.ocrFineResult = (text, error) => finish("fine", text, error);
$("format").onclick = () => { raw = !raw; render(); };
$("copy").onclick = () => {
    copying = current;
    notifyHost({ action: "copy", text: pages[current].source });
};
window.ocrCopyResult = success => {
    if (copying === current) status(success ? t("已复制 Markdown", "Markdown copied") : t("无法写入剪贴板", "Could not write to clipboard"));
};

async function runQuick(png) {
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
        const bytes = Uint8Array.from(atob(png), character => character.charCodeAt(0));
        const [page] = await engine.predict(new Blob([bytes], { type: "image/png" }), {
            textDetLimitSideLen: 1280,
            textDetLimitType: "min",
            textDetMaxSideLimit: 2560,
        });
        finish("quick", page.items.map(line => line.text.trim()).filter(Boolean).join("\n"));
    } catch (error) {
        finish("quick", "", error.message ?? String(error));
    } finally {
        await engine?.dispose();
    }
}
notifyHost({ action: "ready" });
