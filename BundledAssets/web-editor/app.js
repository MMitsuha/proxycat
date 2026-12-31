(() => {
  // MARK: - Localization

  // Match the native app when opened from a Chinese-language browser.
  const chinese = /^zh(?:-Hans|-CN|-SG|$)/i.test(navigator.language);
  const labels = {
    "Web Editor": "网页编辑器",
    "Connect to ProxyCat": "连接到 ProxyCat",
    "In ProxyCat, open": "在 ProxyCat 中打开",
    "Settings → Web Editor": "设置 → 网页编辑器",
    ". Open the copied link directly, or use": "。直接打开复制的链接，或点按",
    "Copy Token": "复制令牌",
    "and paste it below.": "并粘贴到下方。",
    "Access token": "访问令牌",
    "Open editor": "打开编辑器",
    "Keep ProxyCat open on your device and use a trusted local network.": "请保持设备上的 ProxyCat 在前台打开，并使用可信的局域网。",
    "Keep ProxyCat open on your device. Use a trusted local network.": "请保持设备上的 ProxyCat 在前台打开，并使用可信的局域网。",
    "Profiles": "配置",
    "Refresh profiles": "刷新配置",
    "New profile": "新建配置",
    "Profile workspace": "配置工作区",
    "Profile editor": "配置编辑器",
    "Profile name": "配置名称",
    "Delete": "删除",
    "Save": "保存",
    "Activate": "启用",
    "Reapply": "重新应用",
    "Connected": "已连接",
    "Connecting…": "连接中…",
    "Disconnected": "已断开",
    "Token required": "需要令牌",
    "Unsaved changes": "未保存的更改",
    "The next update will overwrite your local changes to this profile.": "下次更新会覆盖你对该配置的本地修改。",
    "Changes are validated by meow-rs on save.": "保存时由 meow-rs 校验配置。",
    "The access token is invalid or expired.": "访问令牌无效或已过期。",
    "Could not reach ProxyCat. Keep the app open and try again.": "无法连接 ProxyCat。请保持应用在前台打开，然后重试。",
    "Local": "本地",
    "Remote": "订阅",
    "Selected · ": "当前 · ",
    "No profiles yet": "暂无配置",
    "Select a profile": "选择配置",
    "Create a profile to start editing YAML.": "新建配置后即可编辑 YAML。",
    "Choose a profile from the list to edit its YAML.": "请从列表中选择要编辑的配置。",
    "Discard unsaved changes?": "放弃未保存的更改？",
    "New Profile": "新建配置",
    "Profile saved.": "配置已保存。",
    "Profile selected, but the tunnel could not reload. Reapply or reconnect the VPN.": "已选择配置，隧道重载失败。请重新应用或重连 VPN。",
    "Profile applied to the running VPN.": "配置已应用到当前 VPN。",
    "Profile selected. Tunnel reload pending.": "已选择配置，等待隧道重载。",
    "Profile selected for the next VPN connection.": "已选择配置，下次连接 VPN 时生效。",
    "Profile deleted.": "配置已删除。",
  };
  const localize = (text) => chinese && Object.hasOwn(labels, text) ? labels[text] : text;

  function confirmDeleteMessage(name) {
    return chinese ? "删除配置“" + name + "”？" : 'Delete profile "' + name + '"?';
  }

  function applyStaticLocalization() {
    if (!chinese) return;
    document.documentElement.lang = "zh-Hans";
    document.title = "ProxyCat 网页编辑器";
    const walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT);
    while (walker.nextNode()) {
      const node = walker.currentNode;
      const text = node.nodeValue.trim();
      if (Object.hasOwn(labels, text)) node.nodeValue = node.nodeValue.replace(text, labels[text]);
    }
    for (const element of document.querySelectorAll("[aria-label], [title]")) {
      for (const attr of ["aria-label", "title"]) {
        if (element.hasAttribute(attr)) element.setAttribute(attr, localize(element.getAttribute(attr)));
      }
    }
  }

  // MARK: - DOM & state

  const $ = (id) => document.getElementById(id);
  const connection = $("connection");
  const loginView = $("loginView");
  const loginForm = $("loginForm");
  const tokenInput = $("tokenInput");
  const workspace = $("workspace");
  const profileList = $("profileList");
  const emptyState = $("emptyState");
  const editor = $("editor");
  const nameInput = $("nameInput");
  const yamlInput = $("yamlInput");
  const lineNumbers = $("lineNumbers");
  const dirtyIndicator = $("dirtyIndicator");
  const refreshBtn = $("refreshBtn");
  const newBtn = $("newBtn");
  const saveBtn = $("saveBtn");
  const activateBtn = $("activateBtn");
  const deleteBtn = $("deleteBtn");
  const tokenKey = "proxycat-web-token";

  let token = "";
  let profiles = [];
  let current = null;
  let dirty = false;
  let busy = false;
  let lineCount = 1;

  // MARK: - UI state & feedback

  function setConnection(state, text) {
    connection.dataset.state = state;
    $("statusText").textContent = localize(text);
  }

  function setFeedback(output, message = "", isError = false) {
    output.classList.toggle("is-error", isError);
    output.hidden = !message;
    output.textContent = localize(message);
  }

  function showFeedback(message, isError) {
    setFeedback($(editor.hidden ? "workspaceFeedback" : "feedback"), message, isError);
  }

  function rememberToken(value) {
    try {
      if (value) sessionStorage.setItem(tokenKey, value);
      else sessionStorage.removeItem(tokenKey);
    } catch { /* The editor also works with storage disabled. */ }
  }

  function showLogin(message = "") {
    workspace.hidden = true;
    loginView.hidden = false;
    loginForm.hidden = false;
    setFeedback($("loginError"), message, true);
  }

  function updateEditorActions() {
    saveBtn.disabled = busy || !nameInput.value.trim() || !yamlInput.value.trim();
    activateBtn.disabled = busy || !current || dirty;
  }

  function profileSummary(id) {
    return profiles.find((profile) => profile.id === id);
  }

  function setBusy(value) {
    busy = value;
    const isActive = profileSummary(current?.id)?.isActive;
    nameInput.readOnly = yamlInput.readOnly = tokenInput.readOnly = busy;
    newBtn.disabled = refreshBtn.disabled = $("tokenBtn").disabled = busy;
    activateBtn.textContent = localize(isActive ? "Reapply" : "Activate");
    deleteBtn.disabled = busy || !current;
    for (const row of profileList.querySelectorAll("button")) {
      row.setAttribute("aria-disabled", String(busy));
    }
    updateEditorActions();
  }

  // MARK: - API transport

  async function run(action) {
    if (busy) return;
    setBusy(true);
    setFeedback($("feedback"));
    setFeedback($("workspaceFeedback"));
    setFeedback($("loginError"));
    try {
      await action();
    } catch (error) {
      if (error.status === 401) {
        rememberToken("");
        token = "";
        tokenInput.value = "";
        setConnection("locked", "Token required");
        showLogin("The access token is invalid or expired.");
        tokenInput.focus();
      } else if (workspace.hidden) {
        tokenInput.value = token;
        showLogin(error.message);
      } else {
        showFeedback(error.message, true);
      }
    } finally {
      setBusy(false);
    }
  }

  async function api(path, options = {}) {
    const headers = new Headers(options.headers);
    headers.set("Authorization", "Bearer " + token);

    let response;
    try {
      response = await fetch(path, { ...options, headers });
    } catch {
      setConnection("disconnected", "Disconnected");
      throw new Error("Could not reach ProxyCat. Keep the app open and try again.");
    }

    if (!response.ok) {
      const body = await response.json().catch(() => null);
      const error = new Error(body?.error || "Request failed (HTTP " + response.status + ").");
      error.status = response.status;
      throw error;
    }

    setConnection("connected", "Connected");
    return response.status === 204 ? null : response.json();
  }

  function profilePath(id) {
    return "/api/profiles/" + encodeURIComponent(id);
  }

  // MARK: - Profile list & editor rendering

  function span(className, text = "") {
    const element = document.createElement("span");
    element.className = className;
    element.textContent = text;
    return element;
  }

  function selectProfile(event) {
    const id = event.currentTarget.dataset.profileId;
    if (busy || id === current?.id || !canDiscard()) return;
    run(() => openProfile(id));
  }

  function renderProfiles() {
    const focusedId = profileList.contains(document.activeElement)
      ? document.activeElement.dataset.profileId
      : null;
    let focusedRow = null;
    const items = profiles.map((profile) => {
      const item = document.createElement("li");
      const row = document.createElement("button");
      row.type = "button";
      row.className = "profile-row";
      row.dataset.profileId = profile.id;
      row.setAttribute("aria-disabled", String(busy));
      if (profile.id === current?.id) row.setAttribute("aria-current", "true");
      if (profile.id === focusedId) focusedRow = row;
      row.addEventListener("click", selectProfile);

      const icon = span("icon-file");
      icon.setAttribute("aria-hidden", "true");
      const label = span("profile-label");
      const source = localize(profile.hasRemote ? "Remote" : "Local");
      label.append(
        span("profile-name", profile.name),
        span("profile-meta", profile.isActive ? localize("Selected · ") + source : source),
      );
      row.append(icon, label);
      item.append(row);
      return item;
    });

    profileList.replaceChildren(...items);
    focusedRow?.focus({ preventScroll: true });
  }

  function syncLineNumbers() {
    if (!yamlInput.clientHeight) return;
    const style = getComputedStyle(yamlInput);
    const lineHeight = parseFloat(style.lineHeight);
    const padding = parseFloat(style.paddingTop);
    const first = Math.floor(Math.max(0, yamlInput.scrollTop - padding) / lineHeight);
    const visible = Math.min(lineCount - first, Math.ceil(yamlInput.clientHeight / lineHeight) + 1);
    const numbers = [];
    for (let i = 0; i < visible; i += 1) numbers.push(first + i + 1);
    lineNumbers.textContent = numbers.join("\n");
    // Render just the visible rows so large profiles do not create a second full editor.
    lineNumbers.style.transform = "translateY(" + (first * lineHeight - yamlInput.scrollTop) + "px)";
  }

  function updateLineCount() {
    const yaml = yamlInput.value;
    lineCount = 1;
    for (let i = yaml.indexOf("\n"); i !== -1; i = yaml.indexOf("\n", i + 1)) {
      lineCount += 1;
    }
    syncLineNumbers();
  }

  function updateDirtyState() {
    dirty = !editor.hidden && (
      !current || nameInput.value !== current.name || yamlInput.value !== current.yaml
    );
    dirtyIndicator.hidden = !dirty;
    updateEditorActions();
  }

  function setDocument(profile, draft = null) {
    const detail = profile || draft;
    const isRemote = profileSummary(profile?.id)?.hasRemote;
    $("remoteUpdateWarning").hidden = !isRemote;
    yamlInput.setAttribute("aria-describedby", isRemote ? "remoteUpdateWarning hint" : "hint");
    editor.hidden = !detail;
    emptyState.hidden = Boolean(detail);
    nameInput.value = detail?.name || "";
    yamlInput.value = detail?.yaml || "";
    current = profile && { ...profile, yaml: yamlInput.value };

    yamlInput.scrollTop = 0;
    yamlInput.scrollLeft = 0;
    updateLineCount();
    updateDirtyState();
    renderProfiles();
  }

  function showEmpty() {
    const noProfiles = profiles.length === 0;
    $("emptyTitle").textContent = localize(noProfiles ? "No profiles yet" : "Select a profile");
    $("emptyText").textContent = localize(noProfiles
      ? "Create a profile to start editing YAML."
      : "Choose a profile from the list to edit its YAML.");
    setDocument(null);
  }

  function canDiscard() {
    return !dirty || window.confirm(localize("Discard unsaved changes?"));
  }

  function updateProfileSummary(summary) {
    const previous = profiles.findIndex((profile) => profile.id === summary.id);
    if (summary.isActive) {
      profiles = profiles.map((profile) => profile.isActive ? { ...profile, isActive: false } : profile);
    }
    if (previous === -1) profiles.push(summary);
    else profiles[previous] = summary;
  }

  // MARK: - Profile workflows

  async function openProfile(id) {
    setDocument(await api(profilePath(id)));
  }

  async function openPreferredProfile() {
    const wanted = profileSummary(current?.id)
      || profiles.find((profile) => profile.isActive)
      || profiles[0];
    if (wanted) await openProfile(wanted.id);
    else showEmpty();
  }

  async function refreshProfiles() {
    profiles = await api("/api/profiles");
    renderProfiles();
    await openPreferredProfile();
  }

  async function connect(value) {
    if (!value) return;
    await run(async () => {
      token = value;
      setConnection("connecting", "Connecting…");
      profiles = await api("/api/profiles");
      rememberToken(token);
      tokenInput.value = "";
      loginView.hidden = true;
      workspace.hidden = false;
      renderProfiles();
      if (!dirty) await openPreferredProfile();
    });
  }

  // MARK: - Event wiring

  newBtn.addEventListener("click", () => {
    if (!canDiscard()) return;
    run(async () => {
      const { yaml } = await api("/api/default-profile");
      setDocument(null, { name: localize("New Profile"), yaml });
      nameInput.focus();
      nameInput.select();
    });
  });

  refreshBtn.addEventListener("click", () => {
    if (canDiscard()) run(refreshProfiles);
  });

  editor.addEventListener("submit", (event) => {
    event.preventDefault();
    if (saveBtn.disabled) return;
    run(async () => {
      const name = nameInput.value.trim();
      const yaml = yamlInput.value;
      const summary = await api(current ? profilePath(current.id) : "/api/profiles", {
        method: current ? "PUT" : "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ name, yaml, revision: current?.revision }),
      });

      updateProfileSummary(summary);
      current = { id: summary.id, name: summary.name, yaml, revision: summary.revision };
      nameInput.value = current.name;
      updateDirtyState();
      renderProfiles();
      showFeedback("Profile saved.");
    });
  });

  activateBtn.addEventListener("click", () => {
    if (!current || activateBtn.disabled) return;
    run(async () => {
      const active = await api(profilePath(current.id) + "/activate", { method: "POST" });
      updateProfileSummary(active);
      renderProfiles();
      if (active.application === "failed") {
        showFeedback("Profile selected, but the tunnel could not reload. Reapply or reconnect the VPN.", true);
      } else if (active.application === "applied") {
        showFeedback("Profile applied to the running VPN.");
      } else if (active.application === "pending") {
        showFeedback("Profile selected. Tunnel reload pending.");
      } else {
        showFeedback("Profile selected for the next VPN connection.");
      }
    });
  });

  deleteBtn.addEventListener("click", () => {
    if (!current || busy || !window.confirm(confirmDeleteMessage(current.name))) return;
    run(async () => {
      const id = current.id;
      await api(profilePath(id), {
        method: "DELETE",
        headers: { "If-Match": '"' + current.revision + '"' },
      });
      profiles = profiles.filter((profile) => profile.id !== id);
      showEmpty();
      await refreshProfiles();
      showFeedback("Profile deleted.");
    });
  });

  function onEdit() {
    setFeedback($("feedback"));
    updateDirtyState();
  }

  nameInput.addEventListener("input", onEdit);
  yamlInput.addEventListener("input", () => {
    updateLineCount();
    onEdit();
  });
  yamlInput.addEventListener("scroll", syncLineNumbers);
  new ResizeObserver(syncLineNumbers).observe(yamlInput);

  loginForm.addEventListener("submit", (event) => {
    event.preventDefault();
    connect(tokenInput.value.trim());
  });

  document.addEventListener("keydown", (event) => {
    if (workspace.hidden || editor.hidden || !(event.metaKey || event.ctrlKey)
      || event.altKey || event.shiftKey || event.key.toLowerCase() !== "s") return;
    event.preventDefault();
    if (!event.repeat && !saveBtn.disabled) editor.requestSubmit();
  });

  window.addEventListener("beforeunload", (event) => {
    if (!dirty) return;
    event.preventDefault();
    event.returnValue = "";
  });

  // MARK: - Boot

  applyStaticLocalization();
  $("saveShortcut").textContent = navigator.userAgent.includes("Macintosh") ? "⌘ S" : "Ctrl S";

  const url = new URL(window.location.href);
  let initialToken = url.searchParams.get("token");
  if (url.searchParams.has("token")) {
    url.searchParams.delete("token");
    history.replaceState(null, "", url);
  }
  if (!initialToken) {
    try { initialToken = sessionStorage.getItem(tokenKey); } catch { /* Storage is optional. */ }
  }

  if (initialToken) {
    connect(initialToken);
  } else {
    setConnection("locked", "Token required");
    showLogin();
  }
})();
