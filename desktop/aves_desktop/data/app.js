(() => {
  "use strict";

  const $ = (id) => document.getElementById(id);
  const state = {
    app: null,
    model: null,
    settings: {},
    libraries: [],
    activeLibraryId: null,
    overview: null,
    images: [],
    page: 1,
    hasMore: false,
    totalImages: 0,
    filters: { character: null, q: "", status: "all", sort: "mtime" },
    selected: new Set(),
    detail: null,
    job: null,
    watchingJob: false,
    jobPollTimer: null,
    modelPollTimer: null,
    characterSearch: "",
    characterLabels: new Map(),
    pages: new Map(),
    loadSeq: 0,
    loadingImages: false,
    confirmResolver: null,
    inputResolver: null,
    toastTimers: new WeakMap(),
  };

  const JOB_ACTIVE = new Set(["running", "stopping"]);
  const ICONS = {
    edit: '<svg class="icon"><use href="#i-edit"/></svg>',
    trash: '<svg class="icon"><use href="#i-trash"/></svg>',
    check: '<svg class="icon"><use href="#i-check"/></svg>',
    user: '<svg class="icon"><use href="#i-user"/></svg>',
  };

  function escapeHtml(value) {
    return String(value ?? "")
      .replaceAll("&", "&amp;")
      .replaceAll("<", "&lt;")
      .replaceAll(">", "&gt;")
      .replaceAll('"', "&quot;")
      .replaceAll("'", "&#39;");
  }

  function fmtNumber(value) {
    const n = Number(value || 0);
    return n.toLocaleString("zh-CN");
  }

  function fmtBytes(value) {
    const n = Number(value || 0);
    if (n >= 1024 * 1024 * 1024) return `${(n / 1024 ** 3).toFixed(2)} GB`;
    if (n >= 1024 * 1024) return `${(n / 1024 ** 2).toFixed(1)} MB`;
    if (n >= 1024) return `${(n / 1024).toFixed(1)} KB`;
    return `${n} B`;
  }

  function fmtDuration(seconds) {
    const value = Math.max(0, Math.round(Number(seconds || 0)));
    if (value < 60) return `${value} 秒`;
    const min = Math.floor(value / 60);
    const sec = value % 60;
    if (min < 60) return `${min} 分 ${sec} 秒`;
    return `${Math.floor(min / 60)} 小时 ${min % 60} 分`;
  }

  function fmtDate(timestamp) {
    if (!timestamp) return "未知";
    try {
      return new Date(Number(timestamp) * 1000).toLocaleString("zh-CN", { hour12: false });
    } catch (_) {
      return "未知";
    }
  }

  function toneClass(name) {
    const text = String(name || "");
    let hash = 0;
    for (let i = 0; i < text.length; i += 1) hash = (hash * 31 + text.charCodeAt(i)) >>> 0;
    return `tone-${hash % 6}`;
  }

  function language() {
    return state.settings.display_language === "en" ? "en" : "zh";
  }

  function labelOf(tag) {
    if (!tag) return "";
    return language() === "zh" ? (tag.name_zh || tag.name || "") : (tag.name || tag.name_zh || "");
  }

  function alternateOf(tag) {
    if (!tag) return "";
    const shown = labelOf(tag);
    const other = language() === "zh" ? tag.name : tag.name_zh;
    return other && other !== shown ? other : "";
  }

  function characterLabel(name, nameZh = null) {
    if (language() === "en") return name;
    return nameZh || state.characterLabels.get(name) || name;
  }

  function rememberCharacters(tags, groups = null) {
    const list = tags || [];
    for (const tag of list) {
      if (tag && tag.name && tag.name_zh && !state.characterLabels.has(tag.name)) {
        state.characterLabels.set(tag.name, tag.name_zh);
      }
    }
    if (groups) {
      rememberCharacters(groups.characters);
      rememberCharacters(groups.review_characters);
    }
  }

  function activeJob() {
    return Boolean(state.job && JOB_ACTIVE.has(state.job.state));
  }

  function show(el) { if (el) el.classList.remove("hidden"); }
  function hide(el) { if (el) el.classList.add("hidden"); }

  async function api(path, options = {}) {
    const method = (options.method || "GET").toUpperCase();
    const headers = {};
    if (method !== "GET") headers["X-Aves-Client"] = "desktop";
    let body;
    if (options.body !== undefined) {
      headers["Content-Type"] = "application/json";
      body = JSON.stringify(options.body);
    }
    let response;
    try {
      response = await fetch(path, { method, headers, body, credentials: "same-origin" });
    } catch (_) {
      throw new Error("本机服务没有响应，请确认 Aves AI Desktop 仍在运行");
    }
    let payload = null;
    try { payload = await response.json(); } catch (_) { payload = null; }
    if (!response.ok || !payload || payload.ok === false) {
      throw new Error((payload && payload.error) || `请求失败（${response.status}）`);
    }
    return payload;
  }

  function debounce(fn, wait = 250) {
    let timer = null;
    return (...args) => {
      clearTimeout(timer);
      timer = setTimeout(() => fn(...args), wait);
    };
  }

  function showToast(message, type = "success", duration = 3600) {
    const container = $("toast-container");
    const item = document.createElement("div");
    item.className = `toast ${type === "error" ? "error" : ""}`;
    item.textContent = message;
    container.appendChild(item);
    const timer = setTimeout(() => item.remove(), duration);
    state.toastTimers.set(item, timer);
  }

  function setLoading(visible, text = "正在处理…") {
    $("loading-text").textContent = text;
    if (visible) show($("loading-overlay")); else hide($("loading-overlay"));
  }

  function openModal(id) {
    const layer = $(id);
    if (!layer) return;
    layer.classList.remove("hidden");
    document.body.style.overflow = "hidden";
  }

  function closeModal(id) {
    const layer = $(id);
    if (!layer) return;
    layer.classList.add("hidden");
    if (id === "detail-modal") state.detail = null;
    if (!document.querySelector(".modal-layer:not(.hidden)")) document.body.style.overflow = "";
  }

  function closeTopModal() {
    const layers = [...document.querySelectorAll(".modal-layer:not(.hidden)")];
    if (!layers.length) return;
    const top = layers[layers.length - 1];
    if (top.id === "confirm-modal") resolveConfirm(false);
    else if (top.id === "input-modal") resolveInput(null);
    else closeModal(top.id);
  }

  function resolveConfirm(value) {
    const resolve = state.confirmResolver;
    state.confirmResolver = null;
    closeModal("confirm-modal");
    if (resolve) resolve(Boolean(value));
  }

  function askConfirm({ title, message, confirmText = "确认", danger = true }) {
    return new Promise((resolve) => {
      state.confirmResolver = resolve;
      $("confirm-title").textContent = title;
      $("confirm-message").textContent = message;
      $("confirm-ok").textContent = confirmText;
      $("confirm-ok").className = danger ? "btn btn-danger" : "btn btn-primary";
      openModal("confirm-modal");
    });
  }

  function resolveInput(value) {
    const resolve = state.inputResolver;
    state.inputResolver = null;
    closeModal("input-modal");
    if (resolve) resolve(value);
  }

  function askInput({ title, help = "", placeholder = "", value = "", confirmText = "保存" }) {
    return new Promise((resolve) => {
      state.inputResolver = resolve;
      $("input-modal-title").textContent = title;
      $("input-modal-help").textContent = help;
      $("input-modal-field").placeholder = placeholder;
      $("input-modal-field").value = value;
      $("input-modal-save").textContent = confirmText;
      openModal("input-modal");
      setTimeout(() => { $("input-modal-field").focus(); $("input-modal-field").select(); }, 30);
    });
  }

  function applyBootstrap(data) {
    state.app = data.app;
    state.model = data.model;
    state.settings = data.settings || {};
    state.libraries = data.libraries || [];
    state.activeLibraryId = data.active_library_id ?? null;
    state.overview = data.overview || null;
    if (data.job) state.job = data.job;
    state.characterLabels = new Map();
    for (const item of (state.overview?.top_characters || [])) {
      if (item.name_zh) state.characterLabels.set(item.name, item.name_zh);
    }
    for (const image of state.images) rememberCharacters(null, image.tags);
    if (state.detail) rememberCharacters(null, state.detail.tags);
    renderAllMeta();
  }

  function renderAllMeta() {
    renderLanguageToggle();
    renderHero();
    renderLibraries();
    renderCharacters();
    renderModel();
    renderSettingsForm();
    renderJob();
    updateSelectionBar();
    renderFilterState();
  }

  function renderLanguageToggle() {
    const lang = language();
    document.querySelectorAll("#lang-toggle [data-lang]").forEach((item) => {
      item.classList.toggle("active", item.dataset.lang === lang);
    });
  }

  function renderHero() {
    const overview = state.overview;
    const library = overview?.library;
    $("stat-total").textContent = fmtNumber(overview?.total || 0);
    $("stat-tagged").textContent = fmtNumber(overview?.tagged || 0);
    $("stat-characters").textContent = fmtNumber(overview?.character_count || 0);
    $("stat-model").textContent = state.model?.installed ? "已就绪" : (state.model?.downloading ? "下载中" : "未安装");
    $("hero-subtitle").textContent = library
      ? `当前图库：${library.name} · ${library.path}。所有分类与搜索都在这台电脑本机完成。`
      : "把电脑里的图库打开，Aves AI 会在本机识别人物并按角色归类，不上传、不改原图。";
    const jobBusy = activeJob();
    const canStart = Boolean(state.activeLibraryId && state.model?.installed && !jobBusy);
    $("start-job-btn").disabled = !canStart;
    $("start-job-btn").title = !state.activeLibraryId
      ? "请先选择美图文件夹"
      : !state.model?.installed
        ? "请先在设置中安装本机模型"
        : jobBusy ? "已有识别任务正在运行" : "在本机开始识别人物分类";
    if (jobBusy) {
      $("start-job-btn").querySelector("span").textContent = "识别中…";
    } else {
      $("start-job-btn").querySelector("span").textContent = "开始识别";
    }
  }

  function renderLibraries() {
    const container = $("library-list");
    if (!state.libraries.length) {
      container.innerHTML = '<p class="helper">还没有打开图库文件夹。</p>';
    } else {
      container.innerHTML = state.libraries.map((library) => `
        <button class="library-item ${Number(library.id) === Number(state.activeLibraryId) ? "active" : ""}" data-library-id="${library.id}" type="button" title="${escapeHtml(library.path)}">
          <span class="library-icon"><svg class="icon"><use href="#i-folder"/></svg></span>
          <span class="library-copy"><strong>${escapeHtml(library.name)}</strong><small>${fmtNumber(library.image_count)} 张 · ${fmtNumber(library.tagged_count)} 已分类</small></span>
        </button>
      `).join("");
    }
    if (state.activeLibraryId) show($("library-actions")); else hide($("library-actions"));
  }

  function renderCharacters() {
    const overview = state.overview;
    const characters = overview?.top_characters || [];
    $("character-count-badge").textContent = fmtNumber(overview?.character_count || 0);
    const needle = state.characterSearch.trim().toLowerCase();
    const filtered = characters.filter((item) => {
      if (!needle) return true;
      const shown = characterLabel(item.name, item.name_zh);
      return `${item.name} ${item.name_zh || ""} ${shown}`.toLowerCase().includes(needle);
    });
    const rows = [];
    if (!needle) {
      const active = !state.filters.character;
      rows.push(`
        <button class="character-row ${active ? "active" : ""}" data-character="" type="button">
          <span class="character-avatar"><svg class="icon"><use href="#i-image"/></svg></span>
          <span class="character-copy"><strong>全部图片</strong><small>显示当前图库的全部美图</small></span>
          <span class="character-count">${fmtNumber(overview?.total || 0)}</span>
        </button>
      `);
    }
    for (const item of filtered) {
      const shown = characterLabel(item.name, item.name_zh);
      const sub = language() === "zh" ? item.name : (item.name_zh || "角色");
      const avatar = item.sample_image_id
        ? `<img src="/api/thumb/${item.sample_image_id}" alt="" loading="lazy" />`
        : '<svg class="icon"><use href="#i-user"/></svg>';
      rows.push(`
        <button class="character-row ${state.filters.character === item.name ? "active" : ""}" data-character="${escapeHtml(item.name)}" type="button">
          <span class="character-avatar">${avatar}</span>
          <span class="character-copy"><strong>${escapeHtml(shown)}</strong><small>${escapeHtml(sub)}</small></span>
          <span class="character-count">${fmtNumber(item.count)}</span>
        </button>
      `);
    }
    $("character-list").innerHTML = rows.join("") || '<p class="helper">没有找到匹配的角色。</p>';
  }

  function renderModel() {
    const model = state.model || {};
    const downloading = Boolean(model.downloading || model.progress?.state === "downloading");
    const installed = Boolean(model.installed);
    const progress = model.progress || {};
    const percent = Math.max(0, Math.min(100, Number(progress.percent || (installed ? 100 : 0))));
    $("model-card-title").textContent = installed ? "本机模型已就绪" : (downloading ? `模型下载中 ${percent.toFixed(0)}%` : "需要安装本机模型");
    $("model-card-desc").textContent = installed
      ? `${fmtNumber(model.tag_count)} 个标签 · 本机离线可用`
      : (downloading ? (progress.message || "正在准备模型…") : "首次使用需下载约 106 MB 手机同款模型");
    $("model-dot").className = `status-dot ${installed ? "ready" : (progress.state === "error" ? "error" : "")}`;

    $("settings-model-dot").className = `status-dot ${installed ? "ready" : (progress.state === "error" ? "error" : "")}`;
    $("settings-model-title").textContent = installed
      ? "WD14 ConvNeXt v3 QUInt8 已安装"
      : (downloading ? "正在下载电脑端模型" : "尚未安装本机模型");
    $("settings-model-detail").textContent = installed
      ? `${fmtNumber(model.tag_count)} 个标签 · ${model.input_size || 256}px · ${model.backend || "CPU"} ×${model.threads || state.settings.max_threads || 8} 线程`
      : (downloading ? (progress.message || "连接模型源…") : "安装一次后，即可完全断网识别二次元美图");
    const installButton = $("install-model-btn");
    installButton.disabled = downloading;
    if (installed) hide(installButton); else show(installButton);
    installButton.querySelector("span").textContent = downloading ? "正在下载模型…" : "下载本机模型（约 106 MB）";
    if (downloading) {
      show($("model-progress-wrap"));
      $("model-progress-bar").style.width = `${percent}%`;
      $("model-progress-text").textContent = `${percent.toFixed(0)}% · ${progress.message || "正在下载…"}`;
    } else if (progress.state === "error") {
      show($("model-progress-wrap"));
      $("model-progress-bar").style.width = "0%";
      $("model-progress-text").textContent = progress.error || progress.message || "模型下载失败";
    } else {
      hide($("model-progress-wrap"));
    }
  }

  function renderSettingsForm() {
    const settings = state.settings || {};
    const cpu = Math.max(1, Number(state.app?.cpu_count || 8));
    $("setting-batch-size").value = String(settings.batch_size || 8);
    const threads = $("setting-threads");
    threads.max = String(cpu);
    threads.value = String(settings.max_threads || Math.min(8, cpu));
    $("setting-char-threshold").value = String(settings.character_threshold ?? 0.7);
    $("char-threshold-output").textContent = Number(settings.character_threshold ?? 0.7).toFixed(2);
    $("setting-general-threshold").value = String(settings.general_threshold ?? 0.35);
    $("general-threshold-output").textContent = Number(settings.general_threshold ?? 0.35).toFixed(2);
    $("setting-max-chars").value = String(settings.max_characters || 3);
    $("setting-skip-tagged").checked = settings.skip_tagged !== false;
    $("setting-only-chars").checked = settings.only_characters === true;
    $("settings-data-path").textContent = state.app?.data_dir ? `本机数据目录：${state.app.data_dir}` : "";
    $("clear-library-ai-btn").disabled = !state.activeLibraryId;
  }

  function renderFilterState() {
    const chip = $("active-character-chip");
    if (state.filters.character) {
      show(chip);
      const top = (state.overview?.top_characters || []).find((item) => item.name === state.filters.character);
      $("active-character-name").textContent = characterLabel(state.filters.character, top?.name_zh);
    } else hide(chip);
    document.querySelectorAll("#status-filter [data-status]").forEach((button) => {
      button.classList.toggle("active", button.dataset.status === state.filters.status);
    });
    $("sort-select").value = state.filters.sort;
  }

  function indexCharacterLabelsFromImages() {
    for (const image of state.images) {
      rememberCharacters(null, image.tags);
    }
  }

  async function loadImages(reset = false) {
    if (!state.activeLibraryId) {
      state.images = [];
      state.totalImages = 0;
      state.hasMore = false;
      state.page = 1;
      renderGallery();
      return;
    }
    if (!reset && (state.loadingImages || !state.hasMore)) return;
    const pageToLoad = reset ? 1 : state.page + 1;
    const seq = ++state.loadSeq;
    state.loadingImages = true;
    if (reset) {
      state.images = [];
      state.page = 1;
      state.selected.clear();
      updateSelectionBar();
      renderGalleryStatus(true);
    }
    const params = new URLSearchParams({
      library_id: String(state.activeLibraryId),
      page: String(pageToLoad),
      limit: "48",
      status: state.filters.status,
      sort: state.filters.sort,
    });
    if (state.filters.character) params.set("character", state.filters.character);
    if (state.filters.q) params.set("q", state.filters.q);
    try {
      const data = await api(`/api/images?${params.toString()}`);
      if (seq !== state.loadSeq) return;
      if (reset) state.images = data.items || [];
      else state.images.push(...(data.items || []));
      state.page = pageToLoad;
      state.totalImages = Number(data.total || 0);
      state.hasMore = Boolean(data.has_more);
      indexCharacterLabelsFromImages();
      renderCharacters();
      renderGallery();
      updateSelectionBar();
    } catch (error) {
      if (seq === state.loadSeq) showToast(error.message, "error");
    } finally {
      if (seq === state.loadSeq) {
        state.loadingImages = false;
        renderGalleryStatus(false);
      }
    }
  }

  function renderGalleryStatus(loading = false) {
    const status = $("gallery-status");
    if (!state.activeLibraryId) {
      status.textContent = "";
      return;
    }
    if (loading) {
      status.textContent = "正在读取图库…";
      return;
    }
    const parts = [`当前显示 ${fmtNumber(state.totalImages)} 张美图`];
    if (state.filters.character) {
      const top = (state.overview?.top_characters || []).find((item) => item.name === state.filters.character);
      parts.push(`人物：${characterLabel(state.filters.character, top?.name_zh)}`);
    }
    if (state.filters.q) parts.push(`搜索：“${state.filters.q}”`);
    if (state.filters.status === "tagged") parts.push("仅已分类");
    if (state.filters.status === "untagged") parts.push("仅未分类");
    if (state.overview?.failed) parts.push(`${state.overview.failed} 张读取异常`);
    status.textContent = parts.join(" · ");
  }

  function cardCharacterHtml(image) {
    const chars = image.tags?.characters || [];
    const review = image.tags?.review_characters || [];
    if (chars.length) {
      const pills = chars.slice(0, 2).map((tag) => (
        `<span class="char-pill ${toneClass(tag.name)}" title="${escapeHtml(alternateOf(tag))}">${escapeHtml(labelOf(tag))}</span>`
      ));
      if (chars.length > 2) pills.push(`<span class="char-pill tone-5">+${chars.length - 2}</span>`);
      return pills.join("");
    }
    if (review.length) return '<span class="char-pill tone-2">待确认人物</span>';
    if (image.error) return '<span class="char-pill tone-3">读取失败</span>';
    if (image.tagged) return '<span class="char-pill tone-5">未识别到人物</span>';
    return '<span class="char-pill tone-5">待识别</span>';
  }

  function cardHtml(image) {
    const selected = state.selected.has(image.id);
    const chars = image.tags?.characters || [];
    const review = image.tags?.review_characters || [];
    const extraCount = (image.tags?.series?.length || 0) + (image.tags?.rating?.length || 0) + (image.tags?.general?.length || 0);
    const version = Math.floor(Number(image.mtime || 0));
    let footLeft;
    if (image.error) footLeft = `<span class="tag-count card-failed" title="${escapeHtml(image.error)}">识别失败</span>`;
    else if (!image.tagged) footLeft = '<span class="tag-count card-pending">尚未识别</span>';
    else if (chars.length) {
      footLeft = `<span class="tag-count">${extraCount > 0 ? `+${extraCount} 个标签` : (chars.length > 1 ? `${chars.length} 位人物` : "人物分类")}</span>`;
    } else if (review.length) footLeft = '<span class="tag-count card-pending">有待确认人物</span>';
    else footLeft = '<span class="tag-count">未识别到人物</span>';
    const badge = image.needs_review ? '<span class="card-badge review">待确认</span>' : "";
    const footRight = image.tagged ? `<span>${fmtNumber(Math.round(Number(image.elapsed_ms || 0)))} ms</span>` : "<span>待识别</span>";
    return `
      <article class="image-card ${selected ? "selected" : ""}" data-image-id="${image.id}">
        <div class="card-media" data-action="open" title="查看人物分类与标签">
          <img src="/api/thumb/${image.id}?v=${version}" alt="${escapeHtml(image.name)}" loading="lazy" />
          <button class="select-toggle" type="button" data-action="select" aria-label="选择这张图片" aria-pressed="${selected}">${ICONS.check}</button>
          ${badge}
        </div>
        <div class="card-body">
          <p class="card-name" title="${escapeHtml(image.name)}">${escapeHtml(image.name)}</p>
          <div class="card-characters">${cardCharacterHtml(image)}</div>
          <div class="card-foot">${footLeft}${footRight}</div>
        </div>
      </article>
    `;
  }

  function renderEmptyState() {
    const empty = $("gallery-empty");
    if (state.images.length > 0) {
      hide(empty);
      return;
    }
    show(empty);
    const button = $("empty-open-btn");
    if (!state.activeLibraryId) {
      $("empty-title").textContent = "把电脑里的二次元美图整理成角色图库";
      $("empty-text").textContent = "选择一个美图文件夹，Aves AI 会在本机识别人物并按角色分类。不会上传，也不会修改原图。";
      button.classList.remove("hidden");
      button.innerHTML = '<svg class="icon"><use href="#i-folder"/></svg>选择美图文件夹';
      return;
    }
    const filtered = Boolean(state.filters.q || state.filters.character || state.filters.status !== "all");
    if (filtered) {
      $("empty-title").textContent = "没有找到匹配的美图";
      $("empty-text").textContent = "可以清除角色筛选、换一个搜索关键词，或切换分类状态再试试。";
    } else if (state.overview && state.overview.total === 0) {
      $("empty-title").textContent = "这个文件夹里还没有支持的图片";
      $("empty-text").textContent = "支持 JPG、PNG、WebP、BMP、GIF、TIFF 和 AVIF。放入图片后点击左侧“重新扫描”。";
    } else {
      $("empty-title").textContent = "图库暂时是空的";
      $("empty-text").textContent = "点击左侧“重新扫描”刷新文件夹内容。";
    }
    button.classList.add("hidden");
  }

  function renderGallery() {
    const gallery = $("gallery");
    gallery.innerHTML = state.images.map(cardHtml).join("");
    renderEmptyState();
    const loadMore = $("load-more-btn");
    if (state.hasMore && state.images.length) {
      loadMore.classList.remove("hidden");
      loadMore.textContent = `加载更多（还有 ${fmtNumber(Math.max(0, state.totalImages - state.images.length))} 张）`;
    } else {
      loadMore.classList.add("hidden");
    }
  }

  function updateSelectionBar() {
    const count = state.selected.size;
    $("selection-count").textContent = fmtNumber(count);
    if (count > 0) show($("selection-bar")); else hide($("selection-bar"));
  }

  function toggleSelect(imageId) {
    const id = Number(imageId);
    if (state.selected.has(id)) state.selected.delete(id); else state.selected.add(id);
    const card = document.querySelector(`.image-card[data-image-id="${id}"]`);
    if (card) {
      const selected = state.selected.has(id);
      card.classList.toggle("selected", selected);
      const toggle = card.querySelector(".select-toggle");
      if (toggle) toggle.setAttribute("aria-pressed", String(selected));
    }
    updateSelectionBar();
  }

  function clearSelection() {
    state.selected.clear();
    renderGallery();
    updateSelectionBar();
  }

  function replaceGalleryImage(detail) {
    const index = state.images.findIndex((item) => Number(item.id) === Number(detail.id));
    if (index >= 0) {
      state.images[index] = { ...state.images[index], ...detail };
      renderGallery();
      updateSelectionBar();
    }
  }

  function tagPillHtml(tag, { promote = false, taxonomy = false, rating = false } = {}) {
    const isReview = tag.kind === "review_character";
    const classes = ["tag-pill"];
    if (isReview) classes.push("review");
    else if (taxonomy || tag.kind === "series") classes.push("taxonomy");
    else if (rating || tag.kind === "rating") classes.push("rating");
    else classes.push(toneClass(tag.name));
    if (tag.source === "manual") classes.push("manual");
    const shown = labelOf(tag);
    const alt = alternateOf(tag);
    const score = tag.score != null
      ? `<span class="tag-score">${Math.round(Number(tag.score) * 100)}%</span>`
      : (tag.source === "manual" ? '<span class="tag-score">手动</span>' : "");
    const actions = [];
    if (promote && isReview) {
      actions.push(`<button class="tag-action" type="button" data-detail-action="promote" data-tag-id="${tag.id}" title="确认为人物" aria-label="确认为人物">${ICONS.check}</button>`);
    }
    actions.push(`<button class="tag-action" type="button" data-detail-action="edit" data-tag-id="${tag.id}" title="修改标签" aria-label="修改标签">${ICONS.edit}</button>`);
    actions.push(`<button class="tag-action" type="button" data-detail-action="delete" data-tag-id="${tag.id}" title="删除标签" aria-label="删除标签">${ICONS.trash}</button>`);
    return `
      <span class="${classes.join(" ")}" title="${escapeHtml(alt)}">
        <span class="tag-name">${escapeHtml(shown)}</span>${score}
        <span class="tag-actions">${actions.join("")}</span>
      </span>
    `;
  }

  async function openDetail(imageId) {
    try {
      const data = await api(`/api/image/${Number(imageId)}`);
      state.detail = data.image;
      rememberCharacters(null, state.detail.tags);
      $("detail-manual-input").value = "";
      renderDetail();
      openModal("detail-modal");
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  function renderDetail() {
    const detail = state.detail;
    if (!detail) return;
    const groups = detail.tags || {};
    const characters = groups.characters || [];
    const review = groups.review_characters || [];
    const series = groups.series || [];
    const ratings = groups.rating || [];
    const general = groups.general || [];
    const allTags = [...characters, ...review, ...series, ...ratings, ...general];
    const version = Math.floor(Number(detail.mtime || 0));
    $("detail-preview").src = `/api/preview/${detail.id}?v=${version}`;
    $("detail-preview").alt = detail.name || "图片预览";
    $("detail-name").textContent = detail.name || "";
    $("detail-path").textContent = detail.path || "";
    $("detail-title").textContent = (detail.name || "图片详情").replace(/\.[^.]+$/, "");

    const meta = [];
    if (detail.width && detail.height) meta.push(`${detail.width} × ${detail.height}`);
    meta.push(fmtBytes(detail.size));
    meta.push(`修改于 ${fmtDate(detail.mtime)}`);
    if (detail.tagged_at) meta.push(`识别于 ${fmtDate(detail.tagged_at)}`);
    if (detail.elapsed_ms) meta.push(`本机耗时 ${Math.round(Number(detail.elapsed_ms))} ms`);
    if (detail.error) meta.push(`错误：${detail.error}`);
    $("detail-meta").innerHTML = meta.map((text) => `<span class="meta-pill">${escapeHtml(text)}</span>`).join("");

    const hasAi = allTags.some((tag) => tag.source === "ai");
    $("detail-clear-ai-btn").disabled = !hasAi;
    $("detail-clear-ai-btn").title = hasAi ? "删除这张图片的全部 AI 分类，保留手动标签" : "当前没有 AI 分类可清理";

    $("detail-characters").innerHTML = characters.length
      ? characters.map((tag) => tagPillHtml(tag)).join("")
      : '<span class="tag-empty">未识别到明确人物，可以在下方手动添加角色。</span>';
    $("detail-review-count").textContent = review.length ? `${review.length} 个候选，可确认或删除` : "";
    $("detail-review").innerHTML = review.map((tag) => tagPillHtml(tag, { promote: true })).join("");
    if (review.length) show($("detail-review-wrap")); else hide($("detail-review-wrap"));

    const taxonomyTags = [...series, ...ratings];
    $("detail-taxonomy").innerHTML = taxonomyTags.length
      ? taxonomyTags.map((tag) => tagPillHtml(tag, { taxonomy: tag.kind === "series", rating: tag.kind === "rating" })).join("")
      : '<span class="tag-empty">没有作品或分级信息</span>';
    $("detail-general-count").textContent = `${general.length} 个`;
    $("detail-general").innerHTML = general.length
      ? general.map((tag) => tagPillHtml(tag)).join("")
      : '<span class="tag-empty">没有保存普通标签</span>';
  }

  async function refreshOverviewOnly() {
    const data = await api(`/api/bootstrap?library_id=${state.activeLibraryId || ""}`);
    applyBootstrap(data);
  }

  async function refreshDetailMutation(image) {
    state.detail = image;
    rememberCharacters(null, image.tags);
    renderDetail();
    replaceGalleryImage(image);
    await refreshOverviewOnly();
  }

  function resetFilters() {
    state.filters = { character: null, q: "", status: "all", sort: "mtime" };
    state.selected.clear();
    $("search-input").value = "";
    renderFilterState();
    updateSelectionBar();
  }

  function openLibraryModal() {
    $("library-path-input").value = state.overview?.library?.path || "";
    openModal("library-modal");
    setTimeout(() => { $("library-path-input").focus(); $("library-path-input").select(); }, 30);
  }

  async function activateLibrary(libraryId) {
    if (Number(libraryId) === Number(state.activeLibraryId)) return;
    try {
      const data = await api("/api/library/activate", { method: "POST", body: { library_id: Number(libraryId) } });
      state.images = [];
      resetFilters();
      applyBootstrap(data);
      await loadImages(true);
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  let folderPickerBusy = false;

  async function chooseFolderAndOpen() {
    if (folderPickerBusy) return;
    const button = $("browse-folder-btn");
    const originalMarkup = button.innerHTML;
    folderPickerBusy = true;
    button.disabled = true;
    button.textContent = "请选择文件夹…";
    showToast("已打开系统文件夹选择窗口；如果没看到，请查看任务栏或按 Alt+Tab", "success", 3200);
    try {
      const data = await api("/api/dialog/choose-folder", { method: "POST", body: {} });
      if (data.path) {
        $("library-path-input").value = data.path;
        await openLibraryFromInput();
      }
    } catch (error) {
      showToast(error.message, "error");
    } finally {
      folderPickerBusy = false;
      button.disabled = false;
      button.innerHTML = originalMarkup;
    }
  }

  async function openLibraryFromInput() {
    const path = $("library-path-input").value.trim();
    if (!path) {
      showToast("请先填写或浏览选择一个美图文件夹", "error");
      $("library-path-input").focus();
      return;
    }
    closeModal("library-modal");
    setLoading(true, "正在扫描美图文件夹…");
    try {
      const data = await api("/api/library/open", { method: "POST", body: { path } });
      state.images = [];
      state.detail = null;
      resetFilters();
      applyBootstrap(data);
      await loadImages(true);
      const name = data.overview?.library?.name || "当前图库";
      showToast(`已打开「${name}」，找到 ${fmtNumber(data.scan?.total || 0)} 张美图`, "success", 4500);
    } catch (error) {
      showToast(error.message, "error", 5000);
      openModal("library-modal");
    } finally {
      setLoading(false);
    }
  }

  async function rescanLibrary() {
    if (!state.activeLibraryId) return;
    setLoading(true, "正在重新扫描文件夹…");
    try {
      const data = await api("/api/library/scan", { method: "POST", body: { library_id: state.activeLibraryId } });
      state.images = [];
      resetFilters();
      applyBootstrap(data);
      await loadImages(true);
      const scan = data.scan || {};
      showToast(`扫描完成：新增 ${scan.added || 0} 张，移除 ${scan.removed || 0} 张，更新 ${scan.changed || 0} 张`);
    } catch (error) {
      showToast(error.message, "error", 5000);
    } finally {
      setLoading(false);
    }
  }

  async function deleteActiveLibrary() {
    if (!state.activeLibraryId) return;
    const name = state.overview?.library?.name || "当前图库";
    const ok = await askConfirm({
      title: "移除这个图库？",
      message: `只会从 Aves AI 中移除「${name}」的索引、缓存和分类记录，不会删除电脑里的任何图片文件。`,
      confirmText: "移除图库",
      danger: true,
    });
    if (!ok) return;
    try {
      const data = await api("/api/library/delete", { method: "POST", body: { library_id: state.activeLibraryId } });
      state.images = [];
      state.detail = null;
      resetFilters();
      applyBootstrap(data);
      if (data.active_library_id) await loadImages(true); else renderGallery();
      showToast("已移除图库，原图片文件未受影响");
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  async function saveSettings(partial) {
    const status = $("settings-save-status");
    status.textContent = "保存中…";
    status.classList.add("saving");
    try {
      const data = await api("/api/settings", { method: "PUT", body: partial });
      state.settings = data.settings;
      renderHero();
      renderModel();
      status.textContent = "已保存";
      status.classList.remove("saving");
      return true;
    } catch (error) {
      status.textContent = "保存失败";
      status.classList.remove("saving");
      showToast(error.message, "error");
      return false;
    }
  }

  async function installModel() {
    try {
      const data = await api("/api/model/install", { method: "POST", body: {} });
      state.model = data.model;
      renderModel();
      renderHero();
      showToast("开始下载本机模型，下载完成后可完全离线识别");
      startModelPolling();
    } catch (error) {
      showToast(error.message, "error", 5000);
    }
  }

  async function pollModelOnce() {
    try {
      const data = await api("/api/model/status");
      const wasReady = Boolean(state.model?.installed);
      state.model = data.model;
      renderModel();
      renderHero();
      const stillDownloading = Boolean(state.model.downloading || state.model.progress?.state === "downloading");
      if (state.model.installed && !wasReady) {
        stopModelPolling();
        showToast("本机模型已就绪，现在可以开始识别人物分类");
        renderSettingsForm();
      } else if (!stillDownloading && state.model.progress?.state === "error") {
        stopModelPolling();
        showToast(state.model.progress.error || "模型下载失败", "error", 6000);
      } else if (!stillDownloading) {
        stopModelPolling();
      }
    } catch (error) {
      showToast(error.message, "error");
      stopModelPolling();
    }
  }

  function startModelPolling() {
    if (state.modelPollTimer) return;
    state.modelPollTimer = setInterval(pollModelOnce, 650);
    pollModelOnce();
  }

  function stopModelPolling() {
    if (state.modelPollTimer) clearInterval(state.modelPollTimer);
    state.modelPollTimer = null;
  }

  async function startJob() {
    if (activeJob()) return;
    if (!state.activeLibraryId) {
      showToast("请先打开一个二次元美图文件夹", "error");
      openLibraryModal();
      return;
    }
    if (!state.model?.installed) {
      showToast("请先安装本机模型，安装一次后即可离线使用", "error");
      openModal("settings-modal");
      return;
    }
    try {
      const data = await api("/api/job/start", {
        method: "POST",
        body: { library_id: state.activeLibraryId },
      });
      state.job = data.job;
      state.settings = data.settings;
      state.watchingJob = true;
      renderJob();
      renderHero();
      startJobPolling();
      showToast(state.job.total ? `开始识别 ${fmtNumber(state.job.total)} 张美图` : "没有需要识别的图片");
    } catch (error) {
      showToast(error.message, "error", 5000);
    }
  }

  async function stopJob() {
    if (!activeJob()) return;
    try {
      const data = await api("/api/job/stop", { method: "POST", body: {} });
      state.job = data.job;
      renderJob();
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  async function pollJobOnce() {
    try {
      const data = await api("/api/job");
      state.job = data.job;
      renderJob();
      if (!activeJob() && state.watchingJob) {
        state.watchingJob = false;
        stopJobPolling();
        const job = state.job || {};
        if (job.state === "done") showToast(job.message || "人物分类完成", "success", 4500);
        else if (job.state === "cancelled") showToast(job.message || "已停止识别，保留已完成的结果", "success", 4500);
        else if (job.state === "error") showToast(job.error || job.message || "识别任务失败", "error", 6000);
        await refreshAfterJob();
      }
    } catch (error) {
      console.warn("job poll failed", error);
    }
  }

  function startJobPolling() {
    if (state.jobPollTimer) return;
    state.jobPollTimer = setInterval(pollJobOnce, 600);
  }

  function stopJobPolling() {
    if (state.jobPollTimer) clearInterval(state.jobPollTimer);
    state.jobPollTimer = null;
  }

  function renderJob() {
    const dock = $("job-dock");
    if (!activeJob()) {
      hide(dock);
      return;
    }
    show(dock);
    const job = state.job || {};
    const total = Number(job.total || 0);
    const done = Number(job.done || 0);
    const percent = total > 0 ? Math.min(100, Math.round((done / total) * 100)) : 0;
    const stopping = job.state === "stopping";
    $("job-title").textContent = stopping ? "正在停止，保存当前批次…" : "正在识别人物分类";
    $("job-percent").textContent = `${percent}%`;
    $("job-progress-bar").style.width = `${percent}%`;
    const stats = [`已完成 ${fmtNumber(done)} / ${fmtNumber(total)}`];
    if (Number(job.speed) > 0) stats.push(`${Number(job.speed).toFixed(1)} 张/秒`);
    if (Number(job.eta) > 0) stats.push(`预计还需 ${fmtDuration(job.eta)}`);
    if (Number(job.failed) > 0) stats.push(`失败 ${fmtNumber(job.failed)}`);
    $("job-stats").textContent = stats.join(" · ");
    $("job-current").textContent = job.current_file ? `正在处理：${job.current_file}` : (job.message || "");
    const stopButton = $("job-stop-btn");
    stopButton.disabled = stopping;
    stopButton.innerHTML = `<svg class="icon"><use href="#i-stop"/></svg>${stopping ? "停止中" : "停止"}`;
  }

  async function refreshAfterJob() {
    try {
      const data = await api(`/api/bootstrap?library_id=${state.activeLibraryId || ""}`);
      applyBootstrap(data);
      await loadImages(true);
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  function findDetailTag(tagId) {
    if (!state.detail) return null;
    const groups = state.detail.tags || {};
    return [...(groups.characters || []), ...(groups.review_characters || []), ...(groups.series || []), ...(groups.rating || []), ...(groups.general || [])]
      .find((tag) => Number(tag.id) === Number(tagId)) || null;
  }

  async function editDetailTag(tag) {
    let initial;
    if (tag.kind === "character" || tag.kind === "review_character") initial = `角色|${labelOf(tag)}`;
    else if (tag.kind === "series") initial = `作品|${labelOf(tag)}`;
    else if (tag.kind === "rating") initial = `分级|${tag.name}`;
    else initial = labelOf(tag);
    const value = await askInput({
      title: "修改这张图片的标签",
      help: "修改只影响当前图片。角色可输入中文或英文；不改原图文件。",
      placeholder: "角色|初音未来；可爱；twintails",
      value: initial,
      confirmText: "保存修改",
    });
    if (value === null) return;
    try {
      const data = await api(`/api/tags/${tag.id}`, { method: "PUT", body: { value } });
      await refreshDetailMutation(data.image);
      showToast("标签已修改");
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  async function deleteDetailTag(tag) {
    const ok = await askConfirm({
      title: "删除这个标签？",
      message: `将从当前图片删除“${labelOf(tag)}”。不会修改原图，也不会影响其他图片。`,
      confirmText: "删除标签",
      danger: true,
    });
    if (!ok) return;
    try {
      const data = await api(`/api/tags/${tag.id}`, { method: "DELETE" });
      await refreshDetailMutation(data.image);
      showToast("已删除标签");
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  async function handleDetailAction(event) {
    const button = event.target.closest("[data-detail-action]");
    if (!button || !state.detail) return;
    const action = button.dataset.detailAction;
    const tagId = Number(button.dataset.tagId);
    const tag = findDetailTag(tagId);
    if (!tag) return;
    if (action === "promote") {
      try {
        const data = await api(`/api/tags/review/${tagId}/promote`, { method: "POST", body: {} });
        await refreshDetailMutation(data.image);
        showToast(`已确认人物分类：${labelOf(tag)}`);
      } catch (error) {
        showToast(error.message, "error");
      }
    } else if (action === "edit") {
      await editDetailTag(tag);
    } else if (action === "delete") {
      await deleteDetailTag(tag);
    }
  }

  async function clearDetailAi() {
    if (!state.detail) return;
    const ok = await askConfirm({
      title: "清空这张图片的 AI 分类？",
      message: "会删除当前图片的 AI 人物、作品、分级和普通标签，手动补充的标签会保留；之后可重新识别。",
      confirmText: "清空 AI 分类",
      danger: true,
    });
    if (!ok) return;
    try {
      const data = await api(`/api/image/${state.detail.id}/ai-tags`, { method: "DELETE" });
      await refreshDetailMutation(data.image);
      showToast("已清空当前图片的 AI 分类，手动标签已保留");
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  async function addDetailManual() {
    if (!state.detail) return;
    const raw = $("detail-manual-input").value.trim();
    if (!raw) { showToast("请先输入至少一个标签", "error"); return; }
    try {
      const result = await api("/api/tags/add", { method: "POST", body: { image_ids: [state.detail.id], tags: raw } });
      const data = await api(`/api/image/${state.detail.id}`);
      await refreshDetailMutation(data.image);
      $("detail-manual-input").value = "";
      showToast(`已给这张图片添加 ${result.tags_added} 个标签`);
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  function openBulkModal() {
    if (!state.selected.size) return;
    $("bulk-count").textContent = fmtNumber(state.selected.size);
    $("bulk-tag-input").value = "";
    openModal("bulk-modal");
    setTimeout(() => $("bulk-tag-input").focus(), 30);
  }

  async function submitBulkTags() {
    const raw = $("bulk-tag-input").value.trim();
    if (!raw) { showToast("请先输入至少一个标签", "error"); return; }
    const ids = [...state.selected];
    if (!ids.length) return;
    try {
      const result = await api("/api/tags/add", { method: "POST", body: { image_ids: ids, tags: raw } });
      closeModal("bulk-modal");
      state.selected.clear();
      await refreshOverviewOnly();
      await loadImages(true);
      showToast(`已给 ${fmtNumber(result.images)} 张图片添加 ${fmtNumber(result.tags_added)} 个标签`);
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  async function toggleLanguage() {
    const next = language() === "zh" ? "en" : "zh";
    const ok = await saveSettings({ display_language: next });
    if (!ok) return;
    renderLanguageToggle();
    renderCharacters();
    renderGallery();
    renderFilterState();
    if (state.detail) renderDetail();
    showToast(next === "zh" ? "角色与标签已切换为中文显示" : "Character labels switched to English");
  }

  async function clearLibraryAiTags() {
    if (!state.activeLibraryId) {
      showToast("请先打开图库", "error");
      return;
    }
    const ok = await askConfirm({
      title: "清空当前图库的全部 AI 分类？",
      message: "会删除图库中所有图片的 AI 人物、作品、分级和普通标签，手动标签会保留。原图和数据库索引不受影响。",
      confirmText: "清空全部 AI 分类",
      danger: true,
    });
    if (!ok) return;
    try {
      const data = await api("/api/library/clear-ai", {
        method: "POST",
        body: { library_id: state.activeLibraryId, confirm: true },
      });
      closeModal("detail-modal");
      closeModal("settings-modal");
      applyBootstrap(data);
      await loadImages(true);
      showToast(`已清空 ${fmtNumber(data.deleted || 0)} 个 AI 标签，手动标签已保留`);
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  async function quitApp() {
    const ok = await askConfirm({
      title: "退出 Aves AI Desktop？",
      message: "退出后本机服务会停止。图库、分类结果与缓存都已自动保存，下次打开可以继续使用。",
      confirmText: "退出程序",
      danger: false,
    });
    if (!ok) return;
    try {
      await api("/api/shutdown", { method: "POST", body: {} });
      document.body.innerHTML = '<main style="min-height:100vh;display:grid;place-items:center;text-align:center;font-family:Microsoft YaHei UI,sans-serif;background:#f6f4fb;color:#17152b"><div><div style="font-size:34px;font-weight:900;letter-spacing:-.04em">Aves AI Desktop 已退出</div><p style="color:#70718f;margin-top:12px">现在可以直接关闭这个页面。</p></div></main>';
      window.close();
    } catch (error) {
      showToast(error.message, "error");
    }
  }

  function openSettings() {
    renderSettingsForm();
    $("settings-save-status").textContent = "自动保存";
    $("settings-save-status").classList.remove("saving");
    openModal("settings-modal");
  }

  function bindEvents() {
    $("open-library-btn").addEventListener("click", openLibraryModal);
    $("add-library-small").addEventListener("click", openLibraryModal);
    $("empty-open-btn").addEventListener("click", openLibraryModal);
    $("settings-btn").addEventListener("click", openSettings);
    $("model-settings-btn").addEventListener("click", openSettings);
    $("start-job-btn").addEventListener("click", startJob);
    $("lang-toggle").addEventListener("click", toggleLanguage);
    $("quit-btn").addEventListener("click", quitApp);

    $("browse-folder-btn").addEventListener("click", chooseFolderAndOpen);
    $("open-library-submit").addEventListener("click", openLibraryFromInput);
    $("library-path-input").addEventListener("keydown", (event) => {
      if (event.key === "Enter") openLibraryFromInput();
    });

    $("library-list").addEventListener("click", (event) => {
      const item = event.target.closest("[data-library-id]");
      if (item) activateLibrary(Number(item.dataset.libraryId));
    });
    $("rescan-btn").addEventListener("click", rescanLibrary);
    $("delete-library-btn").addEventListener("click", deleteActiveLibrary);

    $("sidebar-character-search").addEventListener("input", (event) => {
      state.characterSearch = event.target.value;
      renderCharacters();
    });
    $("character-list").addEventListener("click", (event) => {
      const row = event.target.closest("[data-character]");
      if (!row) return;
      const character = row.dataset.character || null;
      state.filters.character = character;
      state.selected.clear();
      renderCharacters();
      renderFilterState();
      updateSelectionBar();
      loadImages(true);
    });

    const searchHandler = debounce(() => {
      const value = $("search-input").value.trim();
      if (value === state.filters.q) return;
      state.filters.q = value;
      state.selected.clear();
      renderFilterState();
      updateSelectionBar();
      loadImages(true);
    }, 280);
    $("search-input").addEventListener("input", searchHandler);
    $("clear-character-btn").addEventListener("click", () => {
      state.filters.character = null;
      state.selected.clear();
      renderCharacters();
      renderFilterState();
      updateSelectionBar();
      loadImages(true);
    });
    $("status-filter").addEventListener("click", (event) => {
      const button = event.target.closest("[data-status]");
      if (!button) return;
      state.filters.status = button.dataset.status || "all";
      state.selected.clear();
      renderFilterState();
      updateSelectionBar();
      loadImages(true);
    });
    $("sort-select").addEventListener("change", (event) => {
      state.filters.sort = event.target.value;
      state.selected.clear();
      updateSelectionBar();
      loadImages(true);
    });

    $("gallery").addEventListener("click", (event) => {
      const actionEl = event.target.closest("[data-action]");
      if (!actionEl) return;
      const card = actionEl.closest("[data-image-id]");
      if (!card) return;
      const imageId = Number(card.dataset.imageId);
      if (actionEl.dataset.action === "select") toggleSelect(imageId);
      else openDetail(imageId);
    });
    $("gallery").addEventListener("error", (event) => {
      if (event.target && event.target.tagName === "IMG") {
        event.target.style.opacity = "0";
        if (event.target.parentElement) event.target.parentElement.style.background = "linear-gradient(135deg,#e7e1f5,#f8e4ed)";
      }
    }, true);
    $("load-more-btn").addEventListener("click", () => loadImages(false));
    $("clear-selection-btn").addEventListener("click", clearSelection);
    $("bulk-tag-btn").addEventListener("click", openBulkModal);
    $("bulk-tag-submit").addEventListener("click", submitBulkTags);
    $("bulk-tag-input").addEventListener("keydown", (event) => {
      if (event.key === "Enter") submitBulkTags();
    });

    $("setting-char-threshold").addEventListener("input", (event) => {
      $("char-threshold-output").textContent = Number(event.target.value).toFixed(2);
    });
    $("setting-char-threshold").addEventListener("change", (event) => {
      saveSettings({ character_threshold: Number(event.target.value) });
    });
    $("setting-general-threshold").addEventListener("input", (event) => {
      $("general-threshold-output").textContent = Number(event.target.value).toFixed(2);
    });
    $("setting-general-threshold").addEventListener("change", (event) => {
      saveSettings({ general_threshold: Number(event.target.value) });
    });
    $("setting-batch-size").addEventListener("change", (event) => {
      saveSettings({ batch_size: Number(event.target.value) });
    });
    $("setting-threads").addEventListener("change", (event) => {
      const cpu = Math.max(1, Number(state.app?.cpu_count || 8));
      const value = Math.max(1, Math.min(cpu, Number(event.target.value) || 1));
      event.target.value = String(value);
      saveSettings({ max_threads: value });
    });
    $("setting-max-chars").addEventListener("change", (event) => {
      saveSettings({ max_characters: Number(event.target.value) });
    });
    $("setting-skip-tagged").addEventListener("change", (event) => {
      saveSettings({ skip_tagged: event.target.checked });
    });
    $("setting-only-chars").addEventListener("change", (event) => {
      saveSettings({ only_characters: event.target.checked });
    });
    $("install-model-btn").addEventListener("click", installModel);
    $("clear-library-ai-btn").addEventListener("click", clearLibraryAiTags);

    $("detail-modal").addEventListener("click", handleDetailAction);
    $("detail-reveal-btn").addEventListener("click", async () => {
      if (!state.detail) return;
      try {
        await api("/api/open-folder", { method: "POST", body: { image_id: state.detail.id } });
      } catch (error) {
        showToast(error.message, "error");
      }
    });
    $("detail-clear-ai-btn").addEventListener("click", clearDetailAi);
    $("detail-manual-add").addEventListener("click", addDetailManual);
    $("detail-manual-input").addEventListener("keydown", (event) => {
      if (event.key === "Enter") addDetailManual();
    });

    $("input-modal-save").addEventListener("click", () => {
      const value = $("input-modal-field").value.trim();
      if (!value) {
        showToast("标签名不能为空", "error");
        $("input-modal-field").focus();
        return;
      }
      resolveInput(value);
    });
    $("input-modal-field").addEventListener("keydown", (event) => {
      if (event.key === "Enter") {
        event.preventDefault();
        $("input-modal-save").click();
      }
    });
    $("confirm-ok").addEventListener("click", () => resolveConfirm(true));
    $("confirm-cancel").addEventListener("click", () => resolveConfirm(false));

    document.querySelectorAll("[data-close]").forEach((button) => {
      button.addEventListener("click", () => {
        const id = button.dataset.close;
        if (id === "confirm-modal") resolveConfirm(false);
        else if (id === "input-modal") resolveInput(null);
        else closeModal(id);
      });
    });
    document.querySelectorAll(".modal-layer").forEach((layer) => {
      layer.addEventListener("mousedown", (event) => {
        if (event.target !== layer) return;
        if (layer.id === "confirm-modal") resolveConfirm(false);
        else if (layer.id === "input-modal") resolveInput(null);
        else closeModal(layer.id);
      });
    });
    document.addEventListener("keydown", (event) => {
      if (event.key === "Escape") closeTopModal();
    });
  }

  async function init() {
    bindEvents();
    try {
      const data = await api("/api/bootstrap");
      applyBootstrap(data);
      if (state.activeLibraryId) await loadImages(true);
      else renderGallery();
      if (state.model?.downloading || state.model?.progress?.state === "downloading") {
        startModelPolling();
      }
      if (activeJob()) {
        state.watchingJob = true;
        renderJob();
        startJobPolling();
      } else {
        renderJob();
      }
    } catch (error) {
      showToast(error.message || "无法连接本机服务，请重新启动 Aves AI Desktop", "error", 7000);
    }
  }

  init();
})();
