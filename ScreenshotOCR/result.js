import MarkdownIt from "markdown-it";

const $ = id => document.getElementById(id);
const markdown = new MarkdownIt({ breaks: true, html: false }).disable(["link", "image", "autolink"]);
const names = { quick: "", fine: "PaddleOCR-VL-1.8" };
const pages = {};
let english = false;
let current;
let raw = false;
let copying;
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

function modelCard(id, paths, external, busy, errors) {
    const quick = id === "quick";
    const card = add($("models"), "div", "", "model");
    const heading = add(card, "div", "", "row");
    add(heading, "h2", quick ? t("快速识别备用模型", "Quick recognition fallback") : label(id));
    add(heading, "small", quick ? "PP-OCRv6 Small · 31 MB" : names[id] + " · 1.82 GB");
    const files = quick ? [["det.tar", t("文字检测", "Detection")], ["rec.tar", t("文字识别", "Recognition")]]
        : [["vl", t("语言模型", "Language model")], ["vision", t("视觉编码器", "Vision projector")]];
    for (const [asset, text] of files) {
        const file = add(card, "div", "", "file");
        file.id = asset;
        const row = add(file, "div", "", "row");
        const send = action => notifyHost({ action, asset });
        const linked = external.includes(asset);
        const path = paths[asset];
        add(row, "strong", text);
        const state = add(row, "small", path ? (linked ? t("本地文件", "Local file") : t("已安装", "Installed"))
            : t("未安装", "Missing"), path ? "ready" : "");
        state.title = path || "";
        if (path) {
            const remove = button(row, linked ? t("取消关联", "Unlink") : t("移除", "Remove"), () => {
                if (linked) return send("unlink");
                remove.hidden = true;
                const confirm = add(file, "div", "", "row");
                add(confirm, "span", t("删除应用下载的文件？", "Delete the downloaded file?"));
                button(confirm, t("取消", "Cancel"), () => { confirm.remove(); remove.hidden = false; });
                button(confirm, t("确认删除", "Delete"), () => send("remove"), "danger");
            }, "link");
        }
        button(row, t("选择…", "Choose…"), () => send("choose"));
        button(row, t("下载", "Download"), () => send("download"), "download");
        const progress = add(file, "progress");
        progress.max = 100;
        progress.hidden = true;
        progress.setAttribute("aria-label", text);
        if (errors[asset]) add(file, "div", errors[asset], "danger");
        if (asset in busy) window.ocrProgress(asset, busy[asset]);
    }
    const manual = add(card, "details");
    const site = quick ? t("百度飞桨", "PaddlePaddle") : t("魔搭社区", "ModelScope");
    add(manual, "summary", t("手动下载 · ", "Manual download · ") + site);
    add(manual, "p", quick ? t("下载两个 .tar 文件，无需解压，逐行选择。", "Choose each .tar file without unpacking.")
        : t("下载两个 .gguf 文件后逐行选择。", "Download both .gguf files and choose each on its row."));
    for (const [asset, text] of files) button(manual, text, () => notifyHost({ action: "source", asset }));
}

window.ocrProgress = (asset, percent) => {
    const file = $(asset);
    if (!file) return;
    file.querySelectorAll("button").forEach(control => control.disabled = true);
    file.querySelector(".danger")?.remove();
    const state = file.querySelector("small");
    state.className = "";
    state.textContent = percent < 0 || percent === 100 ? t("校验中…", "Verifying…")
        : percent === 0 ? t("正在连接…", "Connecting…") : t("下载中", "Downloading");
    const bar = file.querySelector("progress");
    bar.hidden = false;
    if (percent <= 0) bar.removeAttribute("value");
    else bar.value = percent;
    if (percent >= 0) file.querySelector(".download").textContent = percent + "%";
};

window.ocrState = (useEnglish, capture, system, fine, paths, external, busy, errors) => {
    names.quick = system;
    english = useEnglish;
    document.documentElement.lang = t("zh-CN", "en");
    $("models").replaceChildren();
    if (!capture) {
        $("title").textContent = t("OCR 模型", "OCR models");
        $("models").hidden = false;
        status(t("快速识别默认使用 " + system + "，无需下载飞桨模型。系统不可用时才使用备用模型。",
            "Quick uses " + system + " by default. The optional fallback runs only if system OCR is unavailable."));
        modelCard("fine", paths, external, busy, errors);
        modelCard("quick", paths, external, busy, errors);
        add($("models"), "p", t("每个可选模型需要两个文件。「选择」直接使用原文件，请保留原路径。",
            "Each optional model needs both files. Keep chosen files in place."));
        return;
    }
    $("models").hidden = true;
    document.body.classList.add("capture");
    document.querySelector(".heading").hidden = true;
    document.querySelector("footer").prepend($("status"));
    $("actions").hidden = $("paper").hidden = $("versions").hidden = false;
    $("versions").setAttribute("aria-label", t("识别方式", "Recognition mode"));
    for (const id of Object.keys(names)) {
        const installed = id === "quick" || fine;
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
    select("quick");
};

function select(id) {
    if (current) pages[current].scroll = $("viewport").scrollTop;
    current = id;
    for (const [key, page] of Object.entries(pages)) page.tab.setAttribute("aria-selected", key === id);
    $("result").setAttribute("aria-labelledby", id);
    if (id === "fine" && !pages.fine.source && !pages.fine.pending) {
        pages.fine.pending = true;
        pages.fine.backend = "";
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
    else if (!text) status(t("正在本机识别…", "Recognizing locally…") +
        (page.backend ? " · " + page.backend : ""), true);
    else if (current === "quick" && pages.fine.pending)
        status(t("精细识别中，可先复制快速结果。", "Detailed recognition running. Quick results are ready."), true);
    else status(names[current] + (page.backend ? " · " + page.backend : ""));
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

window.ocrFineBackend = backend => {
    pages.fine.backend = backend;
    if (current === "fine") render();
};
window.ocrFineResult = (text, error) => finish("fine", text, error);
$("format").onclick = () => { raw = !raw; render(); };
$("copy").onclick = () => {
    copying = current;
    notifyHost({ action: "copy", text: pages[current].source });
};
window.ocrCopyResult = success => {
    if (copying === current) status(success ? t("已复制 Markdown", "Markdown copied") : t("无法写入剪贴板", "Could not write to clipboard"));
};

window.ocrSystemResult = (text, unavailable, png) => {
    if (!unavailable) return finish("quick", text);
    if (png) {
        names.quick = pages.quick.tab.title = "PP-OCRv6 Small";
        if (current === "quick") status(t("系统识别不可用，正在使用备用模型…", "System OCR unavailable. Using fallback…"), true);
        runFallback(png);
        return;
    }
    const hint = names.quick === "Windows OCR"
        ? t("请检查 Windows OCR 语言包，或在截图设置中下载备用模型。", "Check Windows OCR language packs or install the fallback in Screenshot settings.")
        : t("请在截图设置中下载备用模型。", "Install the fallback in Screenshot settings.");
    finish("quick", "", names.quick + t(" 不可用。", " unavailable. ") + hint);
};

async function runFallback(png) {
    let engine;
    try {
        const { PaddleOCR } = await import("@paddleocr/paddleocr-js");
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
