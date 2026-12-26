/* vpsbak Console Client — Zero-Build Modular SPA */
(() => {
  "use strict";

  const $ = (sel, root = document) => root.querySelector(sel);
  const $$ = (sel, root = document) => Array.from(root.querySelectorAll(sel));

  const TAB_TITLES = {
    overview: "总览",
    batches: "批次与恢复",
    logs: "实时日志",
    reports: "覆盖与资产",
    settings: "定时与通知",
  };

  const state = {
    tab: "overview",
    status: null,
    ol: null,
    batches: [],
    reports: { stamp: "", source: "local", files: {} },
    reportKey: "coverage.md",
    cron: null,
    notify: null,
    logLevel: "ALL",
    logQuery: "",
    logLines: 500,
    logFollow: true,
    restoreStage: "all",
    drawerRun: null,
    timers: { fast: null, slow: null },
    modalResolver: null,
  };

  /* ======================== Utilities ======================== */
  function fmtBytes(n) {
    if (!n || n <= 0) return "0 B";
    const units = ["B", "KB", "MB", "GB", "TB"];
    let i = 0;
    let v = Number(n);
    while (v >= 1024 && i < units.length - 1) { v /= 1024; i++; }
    return `${v.toFixed(i === 0 ? 0 : v >= 100 ? 1 : 2)} ${units[i]}`;
  }

  function fmtDuration(sec) {
    if (sec === null || sec === undefined || Number.isNaN(Number(sec))) return "—";
    const s = Math.max(0, Math.floor(Number(sec)));
    const h = Math.floor(s / 3600);
    const m = Math.floor((s % 3600) / 60);
    const rem = s % 60;
    if (h > 0) return `${h}h ${m}m`;
    if (m > 0) return `${m}m ${rem}s`;
    return `${rem}s`;
  }

  function fmtPct(ratio) {
    return `${(Number(ratio || 0) * 100).toFixed(1)}%`;
  }

  function esc(str) {
    return String(str ?? "").replace(/[&<>"']/g, (c) => (
      { "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]
    ));
  }

  function toast(msg, kind = "info") {
    const stack = $("#toastStack");
    const el = document.createElement("div");
    el.className = `toast ${kind}`;
    el.textContent = msg;
    stack.appendChild(el);
    setTimeout(() => {
      el.style.opacity = "0";
      el.style.transition = "opacity .2s";
      setTimeout(() => el.remove(), 220);
    }, 3200);
  }

  async function copyText(text, okMsg = "已复制到剪贴板") {
    try {
      await navigator.clipboard.writeText(text);
      toast(okMsg, "ok");
    } catch {
      const ta = document.createElement("textarea");
      ta.value = text;
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      document.execCommand("copy");
      ta.remove();
      toast(okMsg, "ok");
    }
  }

  function askConfirm(title, desc, confirmLabel = "确认执行") {
    $("#modalTitle").textContent = title;
    $("#modalDesc").textContent = desc;
    $("#modalConfirm").textContent = confirmLabel;
    $("#modalBackdrop").classList.remove("hidden");
    return new Promise((resolve) => {
      state.modalResolver = resolve;
    });
  }

  function closeModal(result) {
    $("#modalBackdrop").classList.add("hidden");
    if (state.modalResolver) {
      const fn = state.modalResolver;
      state.modalResolver = null;
      fn(result);
    }
  }

  /* ======================== Theme ======================== */
  function applyTheme(theme) {
    document.documentElement.setAttribute("data-theme", theme);
    localStorage.setItem("vpsbak_theme", theme);
    const lbl = $("#themeLabel");
    if (lbl) lbl.textContent = theme === "dark" ? "浅色模式" : "深色模式";
  }

  function initTheme() {
    const saved = localStorage.getItem("vpsbak_theme");
    if (saved === "light" || saved === "dark") {
      applyTheme(saved);
    } else {
      const prefersLight = window.matchMedia && window.matchMedia("(prefers-color-scheme: light)").matches;
      applyTheme(prefersLight ? "light" : "dark");
    }
  }

  function toggleTheme() {
    const cur = document.documentElement.getAttribute("data-theme") || "dark";
    applyTheme(cur === "dark" ? "light" : "dark");
  }

  /* ======================== API Client ======================== */
  async function api(path, opts = {}) {
    const res = await fetch(path, {
      credentials: "same-origin",
      ...opts,
      headers: {
        "Content-Type": "application/json",
        "X-Requested-With": "fetch",
        ...(opts.headers || {}),
      },
    });
    if (res.status === 401 && path !== "/api/login") {
      showLogin();
      throw new Error("unauthorized");
    }
    const text = await res.text();
    let data = {};
    try { data = text ? JSON.parse(text) : {}; } catch { data = { error: text }; }
    if (!res.ok) {
      throw new Error(data.error || `HTTP ${res.status}`);
    }
    return data;
  }

  /* ======================== Lifecycle ======================== */
  function clearTimers() {
    if (state.timers.fast) { clearInterval(state.timers.fast); state.timers.fast = null; }
    if (state.timers.slow) { clearInterval(state.timers.slow); state.timers.slow = null; }
  }

  function showLogin() {
    clearTimers();
    $("#appView").classList.add("hidden");
    $("#loginView").classList.remove("hidden");
    setTimeout(() => $("#loginUser")?.focus(), 50);
  }

  function showApp() {
    $("#loginView").classList.add("hidden");
    $("#appView").classList.remove("hidden");
  }

  function switchTab(tab) {
    if (!TAB_TITLES[tab]) return;
    state.tab = tab;
    $("#pageTitle").textContent = TAB_TITLES[tab];
    $$(".nav-item").forEach((b) => b.classList.toggle("active", b.dataset.tab === tab));
    $$(".tab-panel").forEach((p) => p.classList.toggle("active", p.id === `tab-${tab}`));
    closeSidebarMobile();
    if (tab === "logs") pollLogs();
    if (tab === "reports") loadReports();
    if (tab === "settings") { loadCron(); loadNotify(); pollOl(); }
  }

  function closeSidebarMobile() {
    $("#sidebar").classList.remove("open");
    $("#sidebarOverlay").classList.add("hidden");
  }

  /* ======================== Data Polling & Rendering ======================== */
  async function pollStatus() {
    try {
      const st = await api("/api/status");
      state.status = st;
      renderStatus(st);
    } catch (e) {
      if (e.message !== "unauthorized") console.warn(e);
    }
  }

  function renderStatus(st) {
    $("#verPill").textContent = `v${st.version}`;
    $("#sideHost").textContent = st.host || "—";
    $("#destChip").textContent = st.dest || "未配置 DEST";
    $("#olDest").textContent = st.dest || "—";
    $("#secSessCount").textContent = String(st.active_sessions ?? "—");
    $("#secEncrypt").innerHTML = st.encrypt_archives
      ? '<span class="pill pill-purple">已启用 AES-256</span>'
      : '<span class="pill pill-muted">未开启（明文压缩）</span>';

    const pill = $("#topRunPill");
    if (st.running) {
      const tag = st.external ? `外部运行中 · ${st.action}` : `运行中 · ${st.action}`;
      const ela = st.elapsed != null ? ` · ${fmtDuration(st.elapsed)}` : "";
      pill.className = "dot-pill warn running";
      pill.innerHTML = `<i class="dot"></i>${esc(tag + ela)}`;
    } else {
      pill.className = "dot-pill ok";
      pill.innerHTML = `<i class="dot"></i>空闲`;
    }

    // External lock banner
    const banner = $("#externalLockBanner");
    if (st.external && st.running) {
      banner.classList.remove("hidden");
      $("#externalLockText").textContent =
        `检测到外部任务正在运行（动作: ${st.action}，PID: ${st.pid || "未知"}，已运行 ${fmtDuration(st.elapsed)}），手动执行按钮已锁定以避免并发冲突。`;
    } else {
      banner.classList.add("hidden");
    }

    // Disable action buttons while running
    $$("[data-action]").forEach((btn) => { btn.disabled = Boolean(st.running); });

    // KPI 1: Run / Exit
    if (st.running) {
      $("#kpiRunVal").innerHTML = `<span style="color:var(--warn)">${esc(st.external ? "外部运行中" : "运行中")}</span>`;
      $("#kpiRunSub").textContent = `动作 ${st.action} · 已耗时 ${fmtDuration(st.elapsed)}`;
    } else if (st.exit === 0) {
      $("#kpiRunVal").innerHTML = `<span style="color:var(--ok)">上次成功</span>`;
      $("#kpiRunSub").textContent = `动作 ${st.action || "—"} · 退出码 0`;
    } else if (st.exit !== null && st.exit !== undefined) {
      $("#kpiRunVal").innerHTML = `<span style="color:var(--err)">上次失败 (${st.exit})</span>`;
      $("#kpiRunSub").textContent = `动作 ${st.action || "—"} · 请查看日志排查`;
    } else {
      $("#kpiRunVal").textContent = "系统就绪";
      $("#kpiRunSub").textContent = "等待手动或定时触发";
    }

    // Disk & Retention KPI
    if (st.disk) {
      const pct = st.disk.used_pct;
      $("#sideDiskText").textContent = `余 ${fmtBytes(st.disk.free)}`;
      const bar = $("#sideDiskBar");
      bar.style.width = `${Math.min(100, pct)}%`;
      bar.className = `progress-fill ${pct > 90 ? "err" : pct > 78 ? "warn" : ""}`;
      $("#kpiDiskSub").textContent = `本地可用 ${fmtBytes(st.disk.free)}（已用 ${pct}%）`;
    }
    $("#kpiRetention").textContent = `${state.batches.length} / ${st.keep ?? 4}`;

    // Capabilities list
    const caps = [
      { name: "SQLite 在线快照", on: st.sqlite_snapshot, okText: "已启用", offText: "已关闭" },
      { name: "运行态自动发现", on: st.auto_discover, okText: "已启用", offText: "已关闭" },
      { name: "归档 AES 加密", on: st.encrypt_archives, okText: "已启用", offText: "可选关闭" },
      { name: "L3 大文件分桶", on: !st.skip_l3, okText: "已启用", offText: "SKIP_L3=1" },
    ];
    $("#capList").innerHTML = caps.map((c) => `
      <div class="cap-row">
        <span>${esc(c.name)}</span>
        <span class="pill ${c.on ? "pill-ok" : "pill-muted"}">${esc(c.on ? c.okText : c.offText)}</span>
      </div>
    `).join("");

    // Sync default encryption toggle on restore builder if unchanged
    updateRestoreCmd();
  }

  async function pollOl() {
    try {
      const s = await api("/api/olstatus");
      state.ol = s;
      const side = $("#sideOlBadge");
      const badge = $("#olStatusBadge");
      const cls = s.ok ? "dot-pill ok" : "dot-pill err";
      const html = `<i class="dot"></i>${s.ok ? "在线" : "异常"}`;
      side.className = cls; side.innerHTML = html;
      badge.className = cls; badge.innerHTML = html;

      $("#olMode").textContent = s.mode === "login"
        ? "账号登录（自动换新 JWT）"
        : (s.mode === "static" ? "静态令牌" : "未就绪");
      $("#olUser").textContent = s.user || "—";
      $("#olUrl").textContent = s.url || "—";
      $("#olHintBox").textContent = s.err
        ? `异常信息：${s.err}`
        : (s.mode === "login"
          ? "当前由账号密码自动签发并续期 JWT，通常无需手动更新令牌。"
          : "当前处于静态令牌模式，如过期可在此粘贴新令牌保存。");
    } catch (e) {
      if (e.message !== "unauthorized") console.warn(e);
    }
  }

  async function loadBatches(force = false) {
    try {
      const data = await api(`/api/batches${force ? "?refresh=1" : ""}`);
      if (Array.isArray(data) && data.length === 1 && data[0].error) {
        state.batches = [];
        const errRow = `<tr><td colspan="7" class="muted-cell" style="color:var(--err)">${esc(data[0].error)}</td></tr>`;
        $("#batchesTableBody").innerHTML = errRow;
        $("#recentBatchesBody").innerHTML = `<tr><td colspan="4" class="muted-cell" style="color:var(--err)">${esc(data[0].error)}</td></tr>`;
        return;
      }
      state.batches = Array.isArray(data) ? data : [];
      renderBatches();
      renderCharts();
      populateRestoreSelect();
    } catch (e) {
      if (e.message !== "unauthorized") console.warn(e);
    }
  }

  function renderBatches() {
    const list = state.batches;
    $("#navBatchCount").textContent = String(list.length);
    if (state.status) {
      $("#kpiRetention").textContent = `${list.length} / ${state.status.keep ?? 4}`;
    }

    if (!list.length) {
      $("#kpiLatestSize").textContent = "—";
      $("#kpiLatestSub").textContent = "远端尚无历史批次";
      $("#kpiCopyRatio").textContent = "0.0%";
      $("#batchesSummary").textContent = "远端暂无批次记录";
      $("#batchesTableBody").innerHTML = '<tr><td colspan="7" class="muted-cell">远端暂无批次</td></tr>';
      $("#recentBatchesBody").innerHTML = '<tr><td colspan="4" class="muted-cell">远端暂无批次</td></tr>';
      return;
    }

    const latest = list[0];
    const totalAll = list.reduce((acc, b) => acc + (b.bytes || 0), 0);
    const totalCopy = list.reduce((acc, b) => acc + (b.copied_bytes || 0), 0);
    const avgRatio = totalAll > 0 ? totalCopy / totalAll : 0;

    $("#kpiLatestSize").textContent = fmtBytes(latest.bytes);
    $("#kpiLatestSub").textContent = `${latest.name} · ${latest.files} 文件${latest.duration_sec ? ` · ${fmtDuration(latest.duration_sec)}` : ""}`;
    $("#kpiCopyRatio").textContent = fmtPct(latest.copy_ratio);
    $("#kpiCopySub").textContent = `最新省流 ${fmtBytes(latest.copied_bytes)} · 近 ${list.length} 次均省 ${fmtPct(avgRatio)}`;
    $("#batchesSummary").textContent = `共 ${list.length} 个批次，合计占用 ${fmtBytes(totalAll)}（累计服务端复制节省 ${fmtBytes(totalCopy)}）`;

    // Recent compact table (top 5)
    $("#recentBatchesBody").innerHTML = list.slice(0, 5).map((b) => `
      <tr class="clickable" data-open-manifest="${esc(b.name)}">
        <td class="mono-sm">${esc(b.name)}</td>
        <td class="mono-sm">${fmtBytes(b.bytes)}</td>
        <td class="mono-sm" style="color:var(--ok)">${fmtPct(b.copy_ratio)}</td>
        <td>${b.fail_count > 0
          ? `<span class="pill pill-err">含 ${b.fail_count} 失败</span>`
          : `<span class="pill pill-ok">正常</span>`}</td>
      </tr>
    `).join("");

    // Full batches table
    $("#batchesTableBody").innerHTML = list.map((b) => {
      const cpPct = Math.round((b.copy_ratio || 0) * 100);
      const upPct = Math.max(0, 100 - cpPct);
      const tags = [];
      if (b.encrypted) tags.push('<span class="pill pill-purple">加密</span>');
      if (b.sqlite_count > 0) tags.push(`<span class="pill pill-accent">SQLite×${b.sqlite_count}</span>`);
      if (b.fail_count > 0) tags.push(`<span class="pill pill-err">异常×${b.fail_count}</span>`);
      if (!tags.length) tags.push('<span class="pill pill-muted">标准</span>');
      return `
        <tr class="clickable" data-open-manifest="${esc(b.name)}">
          <td class="mono-sm">${esc(b.name)}</td>
          <td class="mono-sm">${b.files}</td>
          <td class="mono-sm">${fmtBytes(b.bytes)}</td>
          <td>
            <div style="display:flex;align-items:center;gap:8px">
              <div class="dist-bar" title="复制 ${fmtBytes(b.copied_bytes)} / 上传 ${fmtBytes(b.uploaded_bytes)}">
                <div class="dist-cp" style="width:${cpPct}%"></div>
                <div class="dist-up" style="width:${upPct}%"></div>
              </div>
              <span class="mono-sm" style="color:var(--fg-muted)">${cpPct}%</span>
            </div>
          </td>
          <td class="mono-sm">${fmtDuration(b.duration_sec)}</td>
          <td><div class="row-gap">${tags.join("")}</div></td>
          <td class="text-right">
            <button class="btn btn-ghost btn-xs" type="button" data-open-manifest="${esc(b.name)}">清单</button>
            <button class="btn btn-secondary btn-xs" type="button" data-restore-batch="${esc(b.name)}">恢复</button>
          </td>
        </tr>
      `;
    }).join("");
  }

  function renderCharts() {
    const box = $("#chartContainer");
    const ring = $("#ringContainer");
    const items = state.batches.slice(0, 8).reverse(); // chronological left-to-right

    if (!items.length) {
      box.innerHTML = '<div class="empty-state">尚无历史批次数据可供绘图</div>';
      ring.innerHTML = '<div class="empty-state" style="padding:8px 0">暂无统计</div>';
      return;
    }

    // Ring gauge for overall copy savings
    const totalB = items.reduce((a, b) => a + (b.bytes || 0), 0);
    const copyB = items.reduce((a, b) => a + (b.copied_bytes || 0), 0);
    const ratio = totalB > 0 ? copyB / totalB : 0;
    const r = 28;
    const circ = 2 * Math.PI * r;
    const dash = (circ * ratio).toFixed(1);
    ring.innerHTML = `
      <svg width="72" height="72" viewBox="0 0 72 72">
        <circle cx="36" cy="36" r="${r}" fill="none" stroke="var(--border)" stroke-width="7"/>
        <circle cx="36" cy="36" r="${r}" fill="none" stroke="var(--ok)" stroke-width="7"
                stroke-dasharray="${dash} ${circ.toFixed(1)}" stroke-linecap="round"
                transform="rotate(-90 36 36)"/>
        <text x="36" y="40" text-anchor="middle" fill="var(--fg)" font-size="13" font-weight="600" font-family="var(--mono)">${Math.round(ratio * 100)}%</text>
      </svg>
      <div>
        <div style="font-size:13px;font-weight:600">服务端复制省流率</div>
        <div style="font-size:12px;color:var(--fg-muted);margin-top:2px">近 ${items.length} 次共省 ${fmtBytes(copyB)} / 总计 ${fmtBytes(totalB)}</div>
      </div>
    `;

    // Stacked bar SVG chart
    const maxVal = Math.max(1, ...items.map((b) => b.bytes || 0));
    const W = 560;
    const H = 205;
    const padL = 56;
    const padR = 14;
    const padT = 16;
    const padB = 34;
    const plotW = W - padL - padR;
    const plotH = H - padT - padB;
    const slotW = plotW / items.length;
    const barW = Math.min(38, Math.max(16, slotW * 0.56));

    const gridLines = [0, 0.5, 1].map((f) => {
      const y = (padT + plotH * (1 - f)).toFixed(1);
      const lbl = fmtBytes(maxVal * f);
      return `
        <line x1="${padL}" y1="${y}" x2="${W - padR}" y2="${y}" stroke="var(--border)" stroke-dasharray="${f === 0 ? "" : "3 3"}"/>
        <text x="${padL - 8}" y="${Number(y) + 4}" text-anchor="end" fill="var(--fg-subtle)" font-size="10.5" font-family="var(--mono)">${esc(lbl)}</text>
      `;
    }).join("");

    const bars = items.map((b, i) => {
      const cx = padL + slotW * i + slotW / 2;
      const x = (cx - barW / 2).toFixed(1);
      const totalH = ((b.bytes || 0) / maxVal) * plotH;
      const cpH = ((b.copied_bytes || 0) / maxVal) * plotH;
      const upH = Math.max(0, totalH - cpH);
      const yUp = padT + plotH - totalH;
      const yCp = padT + plotH - cpH;
      const shortDate = (b.name || "").slice(5, 10) || b.name;
      return `
        <g class="chart-bar-g" data-idx="${i}" style="cursor:pointer">
          <rect x="${(cx - slotW / 2).toFixed(1)}" y="${padT}" width="${slotW.toFixed(1)}" height="${plotH}" fill="transparent"/>
          ${upH > 0 ? `<rect x="${x}" y="${yUp.toFixed(1)}" width="${barW.toFixed(1)}" height="${upH.toFixed(1)}" rx="3" fill="var(--accent)"/>` : ""}
          ${cpH > 0 ? `<rect x="${x}" y="${yCp.toFixed(1)}" width="${barW.toFixed(1)}" height="${cpH.toFixed(1)}" rx="3" fill="var(--ok)"/>` : ""}
          <text x="${cx.toFixed(1)}" y="${H - 12}" text-anchor="middle" fill="var(--fg-subtle)" font-size="10.5" font-family="var(--mono)">${esc(shortDate)}</text>
        </g>
      `;
    }).join("");

    box.innerHTML = `
      <svg class="chart-svg" viewBox="0 0 ${W} ${H}" preserveAspectRatio="none">
        ${gridLines}
        ${bars}
      </svg>
      <div id="chartTip" class="chart-tip hidden"></div>
    `;

    const tip = $("#chartTip", box);
    $$(".chart-bar-g", box).forEach((g) => {
      const b = items[Number(g.dataset.idx)];
      g.addEventListener("mouseenter", (ev) => {
        tip.innerHTML = `
          <div class="mono-sm" style="font-weight:600;margin-bottom:4px">${esc(b.name)}</div>
          <div>总大小：<span class="mono-sm">${fmtBytes(b.bytes)}</span></div>
          <div style="color:var(--accent)">上传：<span class="mono-sm">${fmtBytes(b.uploaded_bytes)}</span></div>
          <div style="color:var(--ok)">复制：<span class="mono-sm">${fmtBytes(b.copied_bytes)} (${fmtPct(b.copy_ratio)})</span></div>
          ${b.duration_sec ? `<div style="color:var(--fg-muted)">耗时：${fmtDuration(b.duration_sec)}</div>` : ""}
        `;
        tip.classList.remove("hidden");
        positionTip(ev, box, tip);
      });
      g.addEventListener("mousemove", (ev) => positionTip(ev, box, tip));
      g.addEventListener("mouseleave", () => tip.classList.add("hidden"));
      g.addEventListener("click", () => openManifestDrawer(b.name));
    });
  }

  function positionTip(ev, box, tip) {
    const rect = box.getBoundingClientRect();
    let x = ev.clientX - rect.left + 12;
    let y = ev.clientY - rect.top - 10;
    if (x + 190 > rect.width) x = Math.max(6, x - 205);
    if (y + 110 > rect.height) y = Math.max(6, rect.height - 115);
    tip.style.left = `${x}px`;
    tip.style.top = `${Math.max(4, y)}px`;
  }

  /* ======================== Logs ======================== */
  async function pollLogs() {
    try {
      const qs = new URLSearchParams({
        n: String(state.logLines),
        level: state.logLevel,
        q: state.logQuery,
      });
      const data = await api(`/api/log?${qs.toString()}`);
      renderMiniLog(data.entries || []);
      renderFullLogs(data);
    } catch (e) {
      if (e.message !== "unauthorized") console.warn(e);
    }
  }

  function buildLogNode(entry, qLow) {
    const row = document.createElement("div");
    row.className = "log-line";
    if (entry.ts) {
      const ts = document.createElement("span");
      ts.className = "log-ts";
      ts.textContent = entry.ts.slice(5);
      row.appendChild(ts);
    }
    const lvl = document.createElement("span");
    lvl.className = `log-lvl ${entry.level}`;
    lvl.textContent = `[${entry.level}]`;
    row.appendChild(lvl);

    const msg = document.createElement("span");
    msg.className = "log-msg";
    const txt = entry.msg ?? entry.raw ?? "";
    if (qLow) {
      const low = txt.toLowerCase();
      let idx = 0;
      let pos = low.indexOf(qLow, idx);
      while (pos !== -1) {
        if (pos > idx) msg.appendChild(document.createTextNode(txt.slice(idx, pos)));
        const mark = document.createElement("mark");
        mark.className = "hl";
        mark.textContent = txt.slice(pos, pos + qLow.length);
        msg.appendChild(mark);
        idx = pos + qLow.length;
        pos = low.indexOf(qLow, idx);
      }
      if (idx < txt.length) msg.appendChild(document.createTextNode(txt.slice(idx)));
    } else {
      msg.textContent = txt;
    }
    row.appendChild(msg);
    return row;
  }

  function renderMiniLog(entries) {
    const box = $("#miniLog");
    if (!entries.length) {
      box.textContent = "暂无日志记录";
      return;
    }
    const frag = document.createDocumentFragment();
    entries.slice(-12).forEach((e) => frag.appendChild(buildLogNode(e, "")));
    box.replaceChildren(frag);
    box.scrollTop = box.scrollHeight;
  }

  function renderFullLogs(data) {
    const stream = $("#logStream");
    const entries = data.entries || [];
    $("#logMetaStats").textContent =
      `日志文件 ${fmtBytes(data.size)} · 显示 ${entries.length} / ${data.filtered_lines ?? entries.length} 行（总缓冲 ${data.total_lines ?? 0} 行）`;

    const prevScroll = stream.scrollTop;
    const frag = document.createDocumentFragment();
    const qLow = (state.logQuery || "").trim().toLowerCase();
    if (!entries.length) {
      const empty = document.createElement("div");
      empty.className = "empty-state";
      empty.textContent = "没有匹配的日志行";
      frag.appendChild(empty);
    } else {
      entries.forEach((e) => frag.appendChild(buildLogNode(e, qLow)));
    }
    stream.replaceChildren(frag);
    if (state.logFollow) {
      stream.scrollTop = stream.scrollHeight;
    } else {
      stream.scrollTop = prevScroll;
    }
  }

  function setLogFollow(follow) {
    state.logFollow = follow;
    $("#btnLogFollow").textContent = follow ? "跟随滚动: 开" : "跟随滚动: 已暂停";
    $("#btnScrollBottom").classList.toggle("hidden", follow);
    if (follow) {
      const s = $("#logStream");
      s.scrollTop = s.scrollHeight;
    }
  }

  /* ======================== Manifest Drawer ======================== */
  async function openManifestDrawer(run) {
    state.drawerRun = run;
    $("#drawerTitle").textContent = run;
    $("#drawerBody").innerHTML = '<div class="empty-state">加载 MANIFEST.json 中…</div>';
    $("#drawerBackdrop").classList.remove("hidden");
    $("#manifestDrawer").classList.remove("hidden");
    try {
      const m = await api(`/api/manifest?run=${encodeURIComponent(run)}`);
      renderManifestDrawer(run, m);
    } catch (e) {
      $("#drawerBody").innerHTML = `<div class="alert-err">读取清单失败：${esc(e.message)}</div>`;
    }
  }

  function closeManifestDrawer() {
    $("#drawerBackdrop").classList.add("hidden");
    $("#manifestDrawer").classList.add("hidden");
  }

  function renderManifestDrawer(run, m) {
    const archives = m.archives || [];
    const summary = m.summary || {};
    const total = summary.total_bytes ?? archives.reduce((a, x) => a + (x.size || 0), 0);
    const copied = summary.copied_bytes ?? archives.filter((x) => x.via === "copy").reduce((a, x) => a + (x.size || 0), 0);
    const ratio = total > 0 ? copied / total : 0;

    let failHtml = "";
    if ((m.failures || []).length) {
      failHtml = `<div class="alert-err"><strong>本批次存在失败项：</strong><br>${m.failures.map(esc).join("<br>")}</div>`;
    }

    const rows = archives.map((a) => `
      <tr>
        <td class="mono-sm" style="word-break:break-all">${esc(a.file)}</td>
        <td class="mono-sm">${fmtBytes(a.size)}</td>
        <td>${a.via === "copy"
          ? '<span class="pill pill-ok">服务端复制</span>'
          : '<span class="pill pill-accent">上传</span>'}</td>
        <td>
          <button class="btn btn-ghost btn-xs mono-sm" type="button" data-copy-sha="${esc(a.sha256 || "")}" title="${esc(a.sha256 || "")}">
            ${esc((a.sha256 || "").slice(0, 10))}…
          </button>
        </td>
      </tr>
    `).join("");

    const l3 = m.l3 || [];
    const l3Html = l3.length ? `
      <h4 style="margin:18px 0 8px;font-size:13px">L3 大文件增量报告</h4>
      <table class="data-table">
        <thead><tr><th>目录</th><th>文件数</th><th>总大小</th><th>重传/未变桶</th></tr></thead>
        <tbody>${l3.map((x) => `
          <tr>
            <td class="mono-sm">${esc(x.name)}</td>
            <td class="mono-sm">${x.files}</td>
            <td class="mono-sm">${fmtBytes(x.bytes)}</td>
            <td class="mono-sm">${x.reuploaded_buckets} / ${x.unchanged_buckets}</td>
          </tr>
        `).join("")}</tbody>
      </table>
    ` : "";

    $("#drawerBody").innerHTML = `
      ${failHtml}
      <div class="info-grid" style="margin-bottom:16px">
        <div class="info-item"><span class="ik">主机</span><span class="iv mono-sm">${esc(m.host || "—")}</span></div>
        <div class="info-item"><span class="ik">创建时间</span><span class="iv mono-sm">${esc((m.created || "—").replace("T", " ").slice(0, 19))}</span></div>
        <div class="info-item"><span class="ik">总大小 / 省流</span><span class="iv mono-sm">${fmtBytes(total)} · 省 ${fmtPct(ratio)}</span></div>
        <div class="info-item"><span class="ik">耗时 / 版本</span><span class="iv mono-sm">${fmtDuration(m.duration_sec)} · v${esc(m.version || "?")}</span></div>
      </div>
      <h4 style="margin:0 0 8px;font-size:13px">归档文件列表（${archives.length} 项）</h4>
      <div class="table-wrap">
        <table class="data-table">
          <thead><tr><th>文件名</th><th>大小</th><th>方式</th><th>SHA256</th></tr></thead>
          <tbody>${rows || '<tr><td colspan="4" class="muted-cell">无归档记录</td></tr>'}</tbody>
        </table>
      </div>
      ${l3Html}
    `;
  }

  /* ======================== Restore Builder ======================== */
  function populateRestoreSelect() {
    const sel = $("#rstBatchSelect");
    const prev = sel.value;
    const opts = state.batches.map((b) => `<option value="${esc(b.name)}">${esc(b.name)} (${fmtBytes(b.bytes)})</option>`);
    opts.push('<option value="__manual__">手动指定本地目录（--src）</option>');
    sel.innerHTML = opts.join("");
    if (prev && Array.from(sel.options).some((o) => o.value === prev)) {
      sel.value = prev;
    }
    if (state.status?.encrypt_archives) {
      $("#rstOptEnc").checked = true;
    }
    updateRestoreCmd();
  }

  function updateRestoreCmd() {
    const bin = state.status?.restore_bin || "/root/vpsbak/restore.sh";
    const batch = $("#rstBatchSelect")?.value || "2026-12-20_030001";
    const stage = state.restoreStage;
    const pull = $("#rstOptPull")?.checked;
    const yes = $("#rstOptYes")?.checked;
    const fw = $("#rstOptFw")?.checked;
    const enc = $("#rstOptEnc")?.checked;

    const parts = [bin];
    if (stage !== "env" && stage !== "l3" && stage !== "up") {
      if (pull && batch !== "__manual__") {
        parts.push("--pull", batch);
      } else {
        const dir = batch === "__manual__" ? "/root/restore/<批次目录>" : `/root/restore/${batch}`;
        parts.push("--src", dir);
      }
    }
    parts.push("--stage", stage);
    if (yes) parts.push("--yes");
    if (fw && (stage === "all" || stage === "l1")) parts.push("--with-firewall");
    if (enc && stage !== "env" && stage !== "up") parts.push("--archive-key", "/etc/vpsbak/archive.key");

    const pre = $("#rstCmdPre");
    if (pre) pre.textContent = parts.join(" ");
  }

  /* ======================== Reports (Markdown Renderer) ======================== */
  async function loadReports() {
    try {
      const data = await api("/api/reports");
      state.reports = data;
      renderReport();
    } catch (e) {
      if (e.message !== "unauthorized") {
        $("#reportContent").innerHTML = `<div class="alert-err">加载报告失败：${esc(e.message)}</div>`;
      }
    }
  }

  function renderInlineMd(text) {
    return esc(text)
      .replace(/`([^`]+)`/g, "<code>$1</code>")
      .replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
  }

  function markdownToHtml(md) {
    if (!md || !md.trim()) return '<div class="empty-state">暂无该报告内容，请先执行一次「覆盖扫描」或备份任务。</div>';
    const lines = md.replace(/\r\n/g, "\n").split("\n");
    const out = [];
    let i = 0;
    while (i < lines.length) {
      const ln = lines[i];
      // Fenced code block
      if (ln.startsWith("```")) {
        const buf = [];
        i++;
        while (i < lines.length && !lines[i].startsWith("```")) { buf.push(lines[i]); i++; }
        i++;
        out.push(`<pre>${esc(buf.join("\n"))}</pre>`);
        continue;
      }
      // Headings
      const hm = ln.match(/^(#{1,3})\s+(.*)$/);
      if (hm) {
        const lvl = hm[1].length;
        out.push(`<h${lvl}>${renderInlineMd(hm[2])}</h${lvl}>`);
        i++;
        continue;
      }
      // Markdown table
      if (ln.trim().startsWith("|") && i + 1 < lines.length && /^\|[\s\-:|]+\|$/.test(lines[i + 1].trim())) {
        const hdr = ln.trim().slice(1, -1).split("|").map((c) => c.trim());
        i += 2;
        const rows = [];
        while (i < lines.length && lines[i].trim().startsWith("|")) {
          rows.push(lines[i].trim().slice(1, -1).split("|").map((c) => c.trim()));
          i++;
        }
        out.push(
          `<div class="table-wrap"><table><thead><tr>${hdr.map((h) => `<th>${renderInlineMd(h)}</th>`).join("")}</tr></thead>` +
          `<tbody>${rows.map((r) => `<tr>${r.map((c) => `<td>${renderInlineMd(c)}</td>`).join("")}</tr>`).join("")}</tbody></table></div>`
        );
        continue;
      }
      // Bullet list
      if (/^\s*-\s+/.test(ln)) {
        const items = [];
        while (i < lines.length && /^\s*-\s+/.test(lines[i])) {
          items.push(lines[i].replace(/^\s*-\s+/, ""));
          i++;
        }
        out.push(`<ul>${items.map((it) => `<li>${renderInlineMd(it)}</li>`).join("")}</ul>`);
        continue;
      }
      if (ln.trim()) {
        out.push(`<p>${renderInlineMd(ln)}</p>`);
      }
      i++;
    }
    return out.join("\n");
  }

  function renderReport() {
    const text = (state.reports.files || {})[state.reportKey] || "";
    const srcLbl = state.reports.source === "remote" ? "远端最新批次" : "本地最新快照";
    $("#reportMeta").textContent = state.reports.stamp ? `${srcLbl} · ${state.reports.stamp}` : "尚未生成";
    $("#reportContent").innerHTML = markdownToHtml(text);
  }

  /* ======================== Cron & Notify ======================== */
  function describeCron(expr) {
    const p = (expr || "").trim().split(/\s+/);
    if (p.length !== 5) return "请输入 5 段标准 Cron 表达式（分 时 日 月 周）";
    const [m, h, dom, mon, dow] = p;
    const wkMap = { "0": "日", "7": "日", "1": "一", "2": "二", "3": "三", "4": "四", "5": "五", "6": "六" };
    const hh = h.padStart(2, "0");
    const mm = m.padStart(2, "0");
    if (dom === "*" && mon === "*" && dow === "*" && /^\d+$/.test(h) && /^\d+$/.test(m)) {
      return `每天 ${hh}:${mm} 执行`;
    }
    if (dom === "*" && mon === "*" && /^[0-7,]+$/.test(dow) && /^\d+$/.test(h) && /^\d+$/.test(m)) {
      const days = dow.split(",").map((d) => `周${wkMap[d] || d}`).join("、");
      return `每${days} ${hh}:${mm} 执行`;
    }
    if (/^\*\/\d+$/.test(dom) && mon === "*" && dow === "*" && /^\d+$/.test(h) && /^\d+$/.test(m)) {
      return `每隔 ${dom.slice(2)} 天 ${hh}:${mm} 执行`;
    }
    if (/^\d+$/.test(dom) && mon === "*" && dow === "*" && /^\d+$/.test(h) && /^\d+$/.test(m)) {
      return `每月 ${dom} 日 ${hh}:${mm} 执行`;
    }
    return `计划表达式：分(${m}) 时(${h}) 日(${dom}) 月(${mon}) 周(${dow})`;
  }

  async function loadCron() {
    try {
      const c = await api("/api/cron");
      state.cron = c;
      $("#cronEnabled").checked = Boolean(c.enabled);
      $("#cronExpr").value = c.schedule || "0 3 * * 0";
      $("#cronAction").value = c.action || "all";
      $("#cronHuman").textContent = describeCron($("#cronExpr").value);
      $("#cronRawLine").textContent = c.raw_line ? `当前记录：${c.raw_line}` : "当前 crontab 中尚未写入 vpsbak 定时任务";

      const warn = $("#cronUnsupported");
      if (!c.supported) {
        warn.textContent = c.err || "当前环境不支持 crontab 管理";
        warn.classList.remove("hidden");
        $("#btnSaveCron").disabled = true;
      } else {
        warn.classList.add("hidden");
        $("#btnSaveCron").disabled = false;
      }

      $("#cronPresets").innerHTML = (c.presets || []).map((pr) => `
        <button type="button" class="chip ${pr.schedule === c.schedule ? "active" : ""}" data-preset="${esc(pr.schedule)}">
          ${esc(pr.label)}
        </button>
      `).join("");
    } catch (e) {
      if (e.message !== "unauthorized") console.warn(e);
    }
  }

  async function loadNotify() {
    try {
      const n = await api("/api/notify");
      state.notify = n;
      const map = { fail: "仅失败时告警", always: "每次完成都通知", none: "已关闭通知" };
      $("#notifyPolicyPill").textContent = map[n.notify_on] || n.notify_on;
      $("#notifyChannels").innerHTML = `
        <div class="channel-item">
          <div>
            <div style="font-weight:500;font-size:13px">Telegram Bot</div>
            <div style="font-size:12px;color:var(--fg-subtle)">${n.telegram_configured ? `Chat ID: ${esc(n.tg_chat_id_masked)}` : "未配置 NOTIFY_TG_TOKEN / NOTIFY_TG_CHAT_ID"}</div>
          </div>
          <span class="pill ${n.telegram_configured ? "pill-ok" : "pill-muted"}">${n.telegram_configured ? "已配置" : "未配置"}</span>
        </div>
        <div class="channel-item">
          <div>
            <div style="font-weight:500;font-size:13px">Generic Webhook</div>
            <div style="font-size:12px;color:var(--fg-subtle)">${n.webhook_configured ? `目标主机: ${esc(n.webhook_host)}` : "未配置 NOTIFY_WEBHOOK_URL"}</div>
          </div>
          <span class="pill ${n.webhook_configured ? "pill-ok" : "pill-muted"}">${n.webhook_configured ? "已配置" : "未配置"}</span>
        </div>
      `;
    } catch (e) {
      if (e.message !== "unauthorized") console.warn(e);
    }
  }

  /* ======================== Actions ======================== */
  async function runAction(act) {
    if (act === "prune") {
      const keep = state.status?.keep ?? 4;
      const ok = await askConfirm("确认清理旧批次", `将按保留策略删除超出最近 ${keep} 个批次的远端历史目录，此操作不可撤销。`, "确认清理");
      if (!ok) return;
    }
    try {
      await api("/api/run", { method: "POST", body: JSON.stringify({ action: act }) });
      toast(`已启动任务：${act}`, "ok");
      setTimeout(() => { pollStatus(); pollLogs(); }, 350);
    } catch (e) {
      toast(`启动失败：${e.message}`, "err");
    }
  }

  /* ======================== Event Bindings ======================== */
  function bindEvents() {
    $("#themeToggleBtn").addEventListener("click", toggleTheme);
    $("#loginThemeBtn").addEventListener("click", toggleTheme);

    $("#togglePassBtn").addEventListener("click", () => {
      const inp = $("#loginPass");
      inp.type = inp.type === "password" ? "text" : "password";
    });

    $("#loginForm").addEventListener("submit", async (e) => {
      e.preventDefault();
      const u = $("#loginUser").value.trim();
      const p = $("#loginPass").value;
      const errBox = $("#loginErr");
      errBox.classList.add("hidden");
      if (!u || !p) {
        errBox.textContent = "请输入用户名和密码";
        errBox.classList.remove("hidden");
        return;
      }
      $("#btnLogin").disabled = true;
      try {
        await api("/api/login", { method: "POST", body: JSON.stringify({ username: u, password: p }) });
        $("#loginPass").value = "";
        await boot();
      } catch (err) {
        errBox.textContent = err.message;
        errBox.classList.remove("hidden");
      } finally {
        $("#btnLogin").disabled = false;
      }
    });

    $("#btnLogout").addEventListener("click", async () => {
      try { await api("/api/logout", { method: "POST", body: "{}" }); } catch {}
      showLogin();
    });

    // Sidebar & navigation
    $("#menuBtn").addEventListener("click", () => {
      $("#sidebar").classList.add("open");
      $("#sidebarOverlay").classList.remove("hidden");
    });
    $("#sidebarOverlay").addEventListener("click", closeSidebarMobile);

    $$(".nav-item").forEach((b) => b.addEventListener("click", () => switchTab(b.dataset.tab)));
    $$("[data-goto]").forEach((b) => b.addEventListener("click", () => switchTab(b.dataset.goto)));

    $("#btnRefreshAll").addEventListener("click", async () => {
      await Promise.all([pollStatus(), pollLogs(), loadBatches(true), pollOl()]);
      toast("数据已刷新", "ok");
    });
    $("#btnRefreshBatches").addEventListener("click", async () => {
      await loadBatches(true);
      toast("远端批次列表已刷新", "ok");
    });

    // Delegated clicks for actions, manifest drawer, sha copy, restore jump
    document.addEventListener("click", (e) => {
      const actBtn = e.target.closest("[data-action]");
      if (actBtn) { runAction(actBtn.dataset.action); return; }

      const restoreBtn = e.target.closest("[data-restore-batch]");
      if (restoreBtn) {
        e.stopPropagation();
        switchTab("batches");
        $("#rstBatchSelect").value = restoreBtn.dataset.restoreBatch;
        updateRestoreCmd();
        $("#rstCmdPre").scrollIntoView({ behavior: "smooth", block: "center" });
        return;
      }

      const copySha = e.target.closest("[data-copy-sha]");
      if (copySha) {
        e.stopPropagation();
        copyText(copySha.dataset.copySha, "已复制完整 SHA256");
        return;
      }

      const manifestEl = e.target.closest("[data-open-manifest]");
      if (manifestEl) {
        openManifestDrawer(manifestEl.dataset.openManifest);
        return;
      }

      const presetBtn = e.target.closest("[data-preset]");
      if (presetBtn) {
        $("#cronExpr").value = presetBtn.dataset.preset;
        $("#cronHuman").textContent = describeCron(presetBtn.dataset.preset);
        $$("#cronPresets .chip").forEach((c) => c.classList.toggle("active", c === presetBtn));
      }
    });

    // Drawer & Modal close
    $("#drawerCloseBtn").addEventListener("click", closeManifestDrawer);
    $("#drawerBackdrop").addEventListener("click", closeManifestDrawer);
    $("#drawerRestoreBtn").addEventListener("click", () => {
      const run = state.drawerRun;
      closeManifestDrawer();
      if (run) {
        switchTab("batches");
        $("#rstBatchSelect").value = run;
        updateRestoreCmd();
      }
    });
    $("#modalCancel").addEventListener("click", () => closeModal(false));
    $("#modalConfirm").addEventListener("click", () => closeModal(true));
    document.addEventListener("keydown", (e) => {
      if (e.key === "Escape") {
        closeManifestDrawer();
        closeModal(false);
      }
    });

    // Restore builder controls
    $("#rstBatchSelect").addEventListener("change", updateRestoreCmd);
    ["#rstOptPull", "#rstOptYes", "#rstOptFw", "#rstOptEnc"].forEach((id) => {
      $(id).addEventListener("change", updateRestoreCmd);
    });
    $$("#rstStageGroup .seg-btn").forEach((b) => {
      b.addEventListener("click", () => {
        state.restoreStage = b.dataset.stage;
        $$("#rstStageGroup .seg-btn").forEach((x) => x.classList.toggle("active", x === b));
        updateRestoreCmd();
      });
    });
    $("#btnCopyRestore").addEventListener("click", () => copyText($("#rstCmdPre").textContent, "恢复命令已复制"));

    // Log controls
    $$("#logLevelGroup .seg-btn").forEach((b) => {
      b.addEventListener("click", () => {
        state.logLevel = b.dataset.lvl;
        $$("#logLevelGroup .seg-btn").forEach((x) => x.classList.toggle("active", x === b));
        pollLogs();
      });
    });
    let searchTimer = null;
    $("#logSearch").addEventListener("input", (e) => {
      state.logQuery = e.target.value;
      clearTimeout(searchTimer);
      searchTimer = setTimeout(pollLogs, 180);
    });
    $("#logLinesSelect").addEventListener("change", (e) => {
      state.logLines = Number(e.target.value);
      pollLogs();
    });
    $("#btnLogFollow").addEventListener("click", () => setLogFollow(!state.logFollow));
    $("#btnScrollBottom").addEventListener("click", () => setLogFollow(true));
    $("#logStream").addEventListener("scroll", () => {
      const el = $("#logStream");
      const atBottom = el.scrollHeight - el.scrollTop - el.clientHeight < 28;
      if (!atBottom && state.logFollow) setLogFollow(false);
      if (atBottom && !state.logFollow) setLogFollow(true);
    });

    // Report tabs
    $$("#reportTabGroup .seg-btn").forEach((b) => {
      b.addEventListener("click", () => {
        state.reportKey = b.dataset.report;
        $$("#reportTabGroup .seg-btn").forEach((x) => x.classList.toggle("active", x === b));
        renderReport();
      });
    });
    $("#btnCopyReport").addEventListener("click", () => {
      const txt = (state.reports.files || {})[state.reportKey] || "";
      if (!txt) { toast("当前报告为空", "warn"); return; }
      copyText(txt, `已复制 ${state.reportKey}`);
    });

    // Cron save
    $("#cronExpr").addEventListener("input", (e) => {
      $("#cronHuman").textContent = describeCron(e.target.value);
    });
    $("#btnSaveCron").addEventListener("click", async () => {
      $("#btnSaveCron").disabled = true;
      try {
        const res = await api("/api/cron", {
          method: "POST",
          body: JSON.stringify({
            enabled: $("#cronEnabled").checked,
            schedule: $("#cronExpr").value.trim(),
            action: $("#cronAction").value,
          }),
        });
        state.cron = res;
        $("#cronRawLine").textContent = res.raw_line ? `当前记录：${res.raw_line}` : "";
        toast("定时策略已保存到 crontab", "ok");
      } catch (e) {
        toast(`保存失败：${e.message}`, "err");
      } finally {
        $("#btnSaveCron").disabled = false;
      }
    });

    // OpenList static token
    $("#btnUpdateTok").addEventListener("click", async () => {
      const tok = $("#newTokenInput").value.trim();
      if (!tok) { toast("请先粘贴新令牌", "warn"); return; }
      $("#btnUpdateTok").disabled = true;
      try {
        const res = await api("/api/oltoken", { method: "POST", body: JSON.stringify({ token: tok }) });
        $("#newTokenInput").value = "";
        await pollOl();
        if (res.note) toast(res.note, "ok");
        else toast(res.ok ? "令牌已保存并验证通过" : `已保存但验证异常：${res.err || "未知"}`, res.ok ? "ok" : "warn");
      } catch (e) {
        toast(`更新失败：${e.message}`, "err");
      } finally {
        $("#btnUpdateTok").disabled = false;
      }
    });

    // Test notify
    $("#btnTestNotify").addEventListener("click", async () => {
      $("#btnTestNotify").disabled = true;
      $("#notifyTestRes").textContent = "发送测试通知中…";
      try {
        const res = await api("/api/notify/test", { method: "POST", body: "{}" });
        const summary = (res.results || []).map((r) => `${r.channel}: ${r.ok ? "成功" : r.detail}`).join(" · ");
        $("#notifyTestRes").textContent = `测试结果：${summary || "已发送"}`;
        toast("测试通知发送成功", "ok");
      } catch (e) {
        $("#notifyTestRes").textContent = `测试失败：${e.message}`;
        toast(`发送失败：${e.message}`, "err");
      } finally {
        $("#btnTestNotify").disabled = false;
      }
    });

    // Revoke sessions
    $("#btnRevokeOthers").addEventListener("click", async () => {
      try {
        const r = await api("/api/sessions/revoke-all", { method: "POST", body: JSON.stringify({ keep_current: true }) });
        $("#secSessCount").textContent = String(r.active_sessions ?? 1);
        toast(`已注销 ${r.removed} 个其他会话`, "ok");
      } catch (e) {
        toast(`操作失败：${e.message}`, "err");
      }
    });

    $("#btnRevokeAll").addEventListener("click", async () => {
      const ok = await askConfirm("注销全部会话", "包括当前浏览器在内的所有已登录会话都将被清除，需要重新输入密码登录。", "确认注销");
      if (!ok) return;
      try {
        await api("/api/sessions/revoke-all", { method: "POST", body: JSON.stringify({ keep_current: false }) });
        showLogin();
        toast("全部会话已注销", "ok");
      } catch (e) {
        toast(`操作失败：${e.message}`, "err");
      }
    });
  }

  /* ======================== Boot ======================== */
  async function boot() {
    try {
      const sess = await api("/api/session");
      showApp();
      $("#topUser").textContent = `${sess.user || "admin"} @ ${sess.host || "vps"}`;
      await Promise.all([pollStatus(), pollLogs(), loadBatches(), pollOl()]);
      clearTimers();
      state.timers.fast = setInterval(() => {
        pollStatus();
        if (state.tab === "overview" || state.tab === "logs") pollLogs();
      }, 3000);
      state.timers.slow = setInterval(() => {
        loadBatches(false);
        pollOl();
      }, 30000);
    } catch {
      showLogin();
    }
  }

  initTheme();
  bindEvents();
  boot();
})();
