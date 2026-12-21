"use strict";

const SH = "/data/adb/modules/s25u_fastcharge/common/webui.sh";
const $ = (id) => document.getElementById(id);

let dirtyConfig = false;
let bypassSocDragging = false;
let stateEpoch = 0;
let mutationInFlight = 0;
let refreshing = false;
let activeTab = "voters";
let currentBypassMode = 0;
let selectedApps = [];
let installedApps = []; // [{ pkg, label }]
let labelMap = {};      // pkg -> display label
let pickerOpen = false;
let appsLoaded = false;

function ksuExec(cmd) {
  return new Promise((resolve, reject) => {
    if (typeof ksu === "undefined" || !ksu.exec) {
      reject(new Error("请在 KernelSU 管理器 WebUI 中打开"));
      return;
    }
    const cb = "__s25fc_" + Date.now() + "_" + Math.floor(Math.random() * 1e6);
    window[cb] = (errno, stdout, stderr) => {
      try { delete window[cb]; } catch (_) { window[cb] = undefined; }
      resolve({ errno: Number(errno) || 0, stdout: stdout || "", stderr: stderr || "" });
    };
    try {
      ksu.exec(cmd, "{}", cb);
    } catch (e) {
      reject(e);
    }
  });
}

function shq(s) {
  return "'" + String(s).replace(/'/g, "'\\''") + "'";
}

async function api(verb, arg) {
  const cmd = "sh " + SH + " " + verb + (arg !== undefined ? " " + shq(arg) : "");
  const r = await ksuExec(cmd);
  if (r.errno !== 0) {
    throw new Error((r.stdout || r.stderr || ("exit " + r.errno)).trim());
  }
  if ((r.stdout || "").trim().startsWith("err:")) {
    throw new Error(r.stdout.trim());
  }
  return r.stdout;
}

function parseKV(text) {
  const out = {};
  for (const line of (text || "").split(/\r?\n/)) {
    const idx = line.indexOf("=");
    if (idx <= 0) continue;
    out[line.slice(0, idx).trim()] = line.slice(idx + 1).trim();
  }
  return out;
}

function fmtTemp(t10) {
  if (t10 === undefined || t10 === null || t10 === "") return "--.-°C";
  const n = Number(t10);
  if (Number.isNaN(n) || n <= -100 || n >= 1500) return "--.-°C";
  return (n / 10).toFixed(1) + "°C";
}

function toast(msg) {
  const el = $("toast");
  el.textContent = msg;
  el.classList.add("show");
  clearTimeout(toast._t);
  toast._t = setTimeout(() => el.classList.remove("show"), 2200);
}

const MODE_LABELS = {
  BOOSTING: "满血亮屏快充放行中",
  HANDOVER_STOCK: "已达阈值 · 原厂温控接管中",
  BYPASS: "原生旁路供电中 (pass_through)",
  CHARGED_IDLE: "已达充电上限 · 息屏低功耗待命",
  IDLE: "未插电 · 0% CPU 深度休眠",
  DISABLED: "模块已暂停（原厂温控）",
  STOPPED: "守护进程未运行",
};

function setBypassModeUI(mode) {
  currentBypassMode = Number(mode) || 0;
  document.querySelectorAll("#bypassModeSeg .seg-btn").forEach((btn) => {
    btn.classList.toggle("active", Number(btn.dataset.mode) === currentBypassMode);
  });
  $("bypassAppPanel").classList.toggle("open", currentBypassMode === 2);
}

function updateSliderLabels() {
  const h = Number($("handoverSlider").value);
  const hyst = Number($("hystSlider").value);
  const rec = h - hyst;
  $("handoverValText").textContent = (h / 10).toFixed(1) + "°C";
  $("hystValText").textContent = (hyst / 10).toFixed(1) + "°C（降至 " + (rec / 10).toFixed(1) + "°C 恢复）";
  $("bypassSocText").textContent = $("bypassSocSlider").value + "%";
  $("markerLabel").textContent = "交还原厂 " + (h / 10).toFixed(1) + "°C";
  const pct = Math.max(0, Math.min(100, ((h - 250) / (485 - 250)) * 100));
  $("handoverMarker").style.left = pct.toFixed(1) + "%";

  document.querySelectorAll(".preset-btn").forEach((btn) => {
    const p = btn.dataset.preset;
    const match =
      (p === "balanced" && h === 420) ||
      (p === "full" && h === 450) ||
      (p === "extreme" && h === 460);
    btn.classList.toggle("active", match);
  });
}

function renderSelectedApps() {
  $("selectedAppCount").textContent = String(selectedApps.length);
  const wrap = $("selectedAppsList");
  wrap.innerHTML = "";
  if (selectedApps.length === 0) {
    const tip = document.createElement("div");
    tip.className = "empty-tip";
    tip.textContent = "尚未添加应用（点击「选择已装应用」勾选游戏/App，切回桌面或息屏自动恢复快充）";
    wrap.appendChild(tip);
    return;
  }
  for (const pkg of selectedApps) {
    const row = document.createElement("div");
    row.className = "app-row";
    const info = document.createElement("div");
    info.className = "app-row-info";
    const nameEl = document.createElement("div");
    nameEl.className = "app-name";
    nameEl.textContent = labelMap[pkg] || pkg;
    const pkgEl = document.createElement("div");
    pkgEl.className = "app-pkg";
    pkgEl.textContent = pkg;
    info.appendChild(nameEl);
    if (labelMap[pkg] && labelMap[pkg] !== pkg) info.appendChild(pkgEl);

    const delBtn = document.createElement("button");
    delBtn.className = "btn ghost sm";
    delBtn.textContent = "移除";
    delBtn.addEventListener("click", () => removeBypassApp(pkg));

    row.appendChild(info);
    row.appendChild(delBtn);
    wrap.appendChild(row);
  }
}

function renderPickerList() {
  const listEl = $("appPickerList");
  const q = ($("appSearchInput").value || "").trim().toLowerCase();
  const selSet = new Set(selectedApps);
  const filtered = installedApps.filter(
    (a) => !q || a.pkg.toLowerCase().includes(q) || a.label.toLowerCase().includes(q)
  );
  listEl.innerHTML = "";
  if (filtered.length === 0) {
    const tip = document.createElement("div");
    tip.className = "empty-tip";
    tip.textContent = appsLoaded ? "未找到匹配的应用" : "正在加载已安装应用...";
    listEl.appendChild(tip);
    return;
  }
  const showList = filtered.slice(0, 120);
  for (const item of showList) {
    const isSel = selSet.has(item.pkg);
    const el = document.createElement("div");
    el.className = "pick-item" + (isSel ? " selected" : "");

    const info = document.createElement("div");
    info.className = "app-row-info";
    const nm = document.createElement("div");
    nm.className = "app-name";
    nm.textContent = item.label;
    const pk = document.createElement("div");
    pk.className = "app-pkg";
    pk.textContent = item.pkg;
    info.appendChild(nm);
    if (item.label !== item.pkg) info.appendChild(pk);

    const tag = document.createElement("span");
    tag.className = "pick-tag";
    tag.textContent = isSel ? "已添加 ✓" : "+ 添加";

    el.appendChild(info);
    el.appendChild(tag);
    el.addEventListener("click", () => {
      if (isSel) removeBypassApp(item.pkg);
      else addBypassApp(item.pkg);
    });
    listEl.appendChild(el);
  }
}

function resolveLabelsFor(pkgs) {
  if (!Array.isArray(pkgs) || pkgs.length === 0) return;
  if (typeof ksu === "undefined" || typeof ksu.getPackagesInfo !== "function") return;
  const missing = pkgs.filter((p) => p && !labelMap[p]);
  if (missing.length === 0) return;
  const CHUNK = 60;
  for (let i = 0; i < missing.length; i += CHUNK) {
    try {
      const part = missing.slice(i, i + CHUNK);
      const raw = ksu.getPackagesInfo(JSON.stringify(part));
      const infos = JSON.parse(raw);
      if (Array.isArray(infos)) {
        for (const x of infos) {
          if (x && x.packageName) {
            labelMap[x.packageName] = x.appLabel || x.label || x.packageName;
          }
        }
      }
    } catch (_) {}
  }
}

async function loadSelectedApps() {
  try {
    const out = await api("get-bypass-apps");
    selectedApps = out.split(/\r?\n/).map((s) => s.trim()).filter(Boolean);
    resolveLabelsFor(selectedApps);
    renderSelectedApps();
    if (pickerOpen) renderPickerList();
  } catch (_) {}
}

function tryNativeKsuPackages() {
  try {
    let pkgs = null;
    if (typeof ksu !== "undefined") {
      if (typeof ksu.listPackages === "function") {
        try { pkgs = JSON.parse(ksu.listPackages("user")); } catch (_) {}
        if (!Array.isArray(pkgs) || pkgs.length === 0) {
          try { pkgs = JSON.parse(ksu.listPackages()); } catch (_) {}
        }
      } else if (typeof ksu.listUserPackages === "function") {
        pkgs = JSON.parse(ksu.listUserPackages());
      }
    }
    if (!Array.isArray(pkgs) || pkgs.length === 0) return null;

    resolveLabelsFor(pkgs);
    return pkgs.filter(Boolean).map((p) => ({
      pkg: p,
      label: labelMap[p] || p,
    }));
  } catch (_) {
    return null;
  }
}

async function loadInstalledApps() {
  if (appsLoaded) return;
  $("appPickerList").innerHTML = '<div class="empty-tip">正在读取已安装应用列表...</div>';
  let items = tryNativeKsuPackages();
  if (!items || items.length === 0) {
    try {
      const out = await api("list-apps");
      items = out.split(/\r?\n/).map((s) => s.trim()).filter(Boolean).map((p) => ({ pkg: p, label: p }));
    } catch (e) {
      $("appPickerList").innerHTML = '<div class="empty-tip">加载失败: ' + e.message + "</div>";
      return;
    }
  }
  items.sort((a, b) => a.label.localeCompare(b.label, "zh-CN"));
  installedApps = items;
  for (const it of items) {
    if (!labelMap[it.pkg] || labelMap[it.pkg] === it.pkg) labelMap[it.pkg] = it.label;
  }
  appsLoaded = true;
  renderSelectedApps();
  renderPickerList();
}

async function runMutation(fn) {
  stateEpoch++;
  mutationInFlight++;
  try {
    return await fn();
  } finally {
    mutationInFlight = Math.max(0, mutationInFlight - 1);
  }
}

async function addBypassApp(pkg) {
  const clean = (pkg || "").trim();
  if (!clean) return;
  try {
    await runMutation(async () => {
      await api("add-bypass-app", clean);
      resolveLabelsFor([clean]);
      toast("已添加: " + (labelMap[clean] || clean));
      await loadSelectedApps();
    });
    await refreshAll();
  } catch (e) {
    toast("添加失败: " + e.message);
  }
}

async function removeBypassApp(pkg) {
  try {
    await runMutation(async () => {
      await api("del-bypass-app", pkg);
      toast("已移除: " + (labelMap[pkg] || pkg));
      await loadSelectedApps();
    });
    await refreshAll();
  } catch (e) {
    toast("移除失败: " + e.message);
  }
}

function decodeProtocol(d) {
  const raw = d.chg_type || "NONE";
  const base = d.charging_type || raw;
  const hv = Number(d.hv_charger_status) || 0;
  const hvwc = Number(d.hv_wc_status) || 0;
  const dcStatus = d.dc_status === "1";
  const dcOp = Number(d.dc_op_mode) || 0;
  const dcRatio = Number(d.dc_ratio) || 0;
  const dcStep = Number(d.dc_step);
  const dcChg = d.dc_chg_status || "";
  const pdRev = d.pd_rev && d.pd_rev !== "0.0" ? " " + d.pd_rev : "";

  if (d.plugged !== "1" || raw === "NONE" || raw === "Unknown") {
    return {
      name: "未连接充电器",
      raw: "NONE",
      sub: "插入充电器后自动识别 PD / PPS / AFC / QC / 无线协议",
      isFast: false,
      badge: "未插电",
    };
  }

  const wm = raw.match(/_(\d+)$/);
  const capW = wm ? Number(wm[1]) : 0;
  const up = (raw + " " + base).toUpperCase();

  let name = raw;
  let isFast = hv >= 1 || hvwc >= 1 || dcStatus || dcOp >= 2;

  if (up.includes("PDIC_APDO") || up.includes("APDO")) {
    if (hv >= 4) {
      name = "PD" + pdRev + " PPS 超快充 2.0 (45W" + (capW && capW !== 45 ? " · 头" + capW + "W" : "") + ")";
    } else if (hv === 3) {
      name = "PD" + pdRev + " PPS 超快充 (25W" + (capW && capW !== 25 ? " · 头" + capW + "W" : "") + ")";
    } else {
      name = "PD" + pdRev + " PPS 可调快充" + (capW ? " (头" + capW + "W)" : "");
    }
    isFast = true;
  } else if (up.includes("FPDO_DC")) {
    name = "PD" + pdRev + " 固定档直充 (FPDO 22.5W" + (capW ? " · 头" + capW + "W" : "") + ")";
    isFast = true;
  } else if (up.includes("PDIC") || up.includes("PD_")) {
    name = "USB PD" + pdRev + (hv >= 1 ? " 快充" : " 固定档") + (capW ? " (" + capW + "W)" : hv >= 1 ? " (15W)" : "");
  } else if (up.includes("AFC") || up.includes("HV_MAINS")) {
    name = "三星 AFC 高压快充 (15W)";
    isFast = true;
  } else if (up.includes("QC3")) {
    name = "高通 QC 3.0 快充";
    isFast = true;
  } else if (up.includes("QC2") || up.includes("QC")) {
    name = "高通 QC 快充";
    isFast = true;
  } else if (up.includes("WIRELESS") || up.includes("WPC") || up.includes("WC_") || hvwc > 0) {
    name = (hvwc >= 2 || up.includes("HV_")) ? "三星无线快充" : "Qi 无线充电";
  } else if (up.includes("USB_CDP")) {
    name = "USB CDP 充电 (7.5W)";
  } else if (up.includes("USB")) {
    name = "标准 USB 端口 (5V)";
  } else if (up.includes("TA") || up.includes("DCP") || up.includes("MAINS")) {
    name = "标准 5V 充电 (DCP)";
  }

  const parts = [];
  let badge = raw;
  const ratio = dcRatio > 0 ? dcRatio : (dcOp >= 2 ? dcOp : 0);
  const dcRunning = dcStatus || dcOp >= 2 || (dcChg && dcChg !== "NO_CHARGING");
  const voters = d.voters || "";
  const ivM = voters.match(/\bIV=[^|]*\bv=(\d+)/);
  const iclM = voters.match(/\bICL=[^|]*\bv=(\d+)/);
  const fccM = voters.match(/\bFCC=[^|]*\bv=(\d+)/);

  const dchgName = d.direct_chg_ic || "直充 IC";
  const mainChgName = d.main_chg_ic || "主充 IC";

  if (d.pass_through === "1") {
    parts.push("PD 旁路直供主板");
    badge = d.matched_app ? "应用旁路生效" : "旁路供电激活";
  } else if (dcRunning) {
    const topo = ratio >= 2 ? dchgName + " " + ratio + ":1 直充" : dchgName + " 电荷泵直充";
    const stage = [];
    if (!Number.isNaN(dcStep) && dcStep >= 0) stage.push("Step " + dcStep);
    if (dcChg && dcChg !== "NO_CHARGING") stage.push(dcChg);
    parts.push(stage.length ? topo + " · " + stage.join(" ") : topo);
    if (up.includes("FPDO_DC")) {
      badge = "FPDO " + (ratio >= 2 ? ratio + ":1 " : "") + "直充";
    } else if (!Number.isNaN(dcStep) && dcStep >= 0) {
      badge = "PPS " + (ratio >= 2 ? ratio + ":1 " : "直充 ") + "Step " + dcStep;
    } else {
      badge = "PPS 直充中";
    }
  } else {
    const ivV = ivM && Number(ivM[1]) >= 4000 ? " (" + (Number(ivM[1]) / 1000).toFixed(0) + "V)" : "";
    parts.push(mainChgName + " 开关充" + ivV);
    badge = hv >= 1 ? (ivV ? "PD" + ivV.replace(/[()]/g, "") + " 开关充" : "高压快充") : raw;
  }

  if (iclM || fccM) {
    const lims = [];
    if (iclM) lims.push("ICL " + iclM[1] + "mA");
    if (fccM) lims.push("FCC " + fccM[1] + "mA");
    parts.push(lims.join(" / "));
  }
  if (d.typec_mode && d.typec_mode !== "usb_power_delivery") {
    parts.push("Type-C " + d.typec_mode);
  }

  return { name, raw, sub: parts.join(" · "), isFast, badge };
}

function renderTelemetry(d, allowControlSync) {
  if (d.model) $("deviceChip").textContent = d.model;
  if (d.version) $("footerVer").textContent = "Galaxy FastCharge " + d.version;
  $("dchgLabel").textContent = d.direct_chg_ic ? "直充 IC (" + d.direct_chg_ic + ")" : "直充 IC";
  $("chgLabel").textContent = d.main_chg_ic ? "主充 IC (" + d.main_chg_ic + ")" : "主充 IC";

  const mode = d.mode || "IDLE";
  $("modeBanner").dataset.mode = mode;
  $("modeTitle").textContent = MODE_LABELS[mode] || mode;
  $("statusReason").textContent = d.reason || "已就绪";
  $("modeSub").textContent =
    d.thermal_override === "1"
      ? "真实温度保留 · 框架防降频已启用"
      : "真实温度保留 · 原厂框架温控";

  const proto = decodeProtocol(d);
  $("protoNameVal").textContent = proto.name;
  $("protoRawTag").textContent = proto.raw;
  $("protoRawTag").classList.toggle("fast", proto.isFast);
  $("protoSubVal").textContent = proto.sub;

  const dcActive = d.dc_status === "1";
  const dcBadge = $("dcBadge");
  dcBadge.textContent = proto.badge;
  dcBadge.classList.toggle("active", d.pass_through === "1" || proto.isFast);

  const batPmw = Number(d.power_mw) || 0;
  const batW = batPmw / 1000;
  $("powerW").textContent = Math.abs(batW) < 0.05 ? "0.0" : batW.toFixed(1);

  const vStr = ((Number(d.voltage_mv) || 0) / 1000).toFixed(2) + "V";
  const iStr = (Number(d.current_ma) || 0) + "mA";
  const dcIinMa = Number(d.dc_iin_ma) || 0;
  const dcOp = Number(d.dc_op_mode) || Number(d.dc_ratio) || 0;
  const dchgLabel = d.direct_chg_ic || "直充IC";
  if (d.pass_through === "1") {
    $("powerDetail").textContent = "旁路直供主板 · 电芯 " + vStr + " · 净电流 " + iStr;
  } else if (dcIinMa > 0 && (dcActive || dcOp >= 2)) {
    const ratioStr = dcOp >= 2 ? " (" + dcOp + ":1)" : "";
    $("powerDetail").textContent = dchgLabel + " 输入 " + dcIinMa + "mA" + ratioStr + " | 电芯 " + vStr + " " + iStr;
  } else {
    $("powerDetail").textContent = "电芯 " + vStr + " · 瞬时 " + iStr + " · 均值 " + (d.current_avg_ma || 0) + "mA";
  }

  const capLim = Number(d.batt_full_capacity) || 100;
  $("socVal").textContent = (d.soc || "--") + "%" + (capLim < 100 ? " (限" + capLim + "%)" : "");
  $("chgTypeVal").textContent = d.chg_type || "NONE";
  $("siopLrpVal").textContent = (d.siop_level || "--") + " / " + (d.lrp_test === "300" ? "已锁放行" : fmtTemp(d.tlrp_k));

  const tbat = Number(d.tbat_raw) || 0;
  $("batTempVal").textContent = fmtTemp(tbat);
  const fillPct = Math.max(0, Math.min(100, ((tbat - 250) / (485 - 250)) * 100));
  $("tempBarFill").style.width = fillPct.toFixed(1) + "%";

  $("skinTempVal").textContent = fmtTemp(d.tskin);
  $("dchgTempVal").textContent = fmtTemp(d.tdchg);
  $("chgTempVal").textContent = fmtTemp(d.tchg);
  $("usbTempVal").textContent = fmtTemp(d.tusb);

  const bm = Number(d.bypass_mode) || 0;
  const hasPt = d.has_pass_through !== "0";
  $("bypassKernelState").textContent =
    !hasPt
      ? "当前机型不支持 (无 pass_through 节点)"
      : d.pass_through === "1"
      ? (d.matched_app ? "已激活 (1 · " + (labelMap[d.matched_app] || d.matched_app) + ")" : "已激活 (1 · 直供中)")
      : d.pass_through === "2"
      ? "已请求 (2 · 等待 PD/PPS 条件满足)"
      : "未激活 (0)";
  if (!hasPt) {
    $("bypassHint").textContent = "该机型内核未提供原生旁路节点，仍可正常使用满血快充与温控接管";
  } else if (bm === 0) {
    $("bypassHint").textContent = "已关闭（仅运行满血快充模式）";
  } else if (bm === 2) {
    $("bypassHint").textContent =
      d.plugged !== "1"
        ? "未插电深度休眠中（插电亮屏运行已选应用且电量 ≥ " + (d.bypass_min_soc || 20) + "% 自动触发）"
        : d.matched_app
        ? "当前匹配前台应用: " + (labelMap[d.matched_app] || d.matched_app)
        : "待命中（当前前台不在已选名单中，保持满血快充）";
  } else {
    $("bypassHint").textContent =
      d.plugged !== "1"
        ? "未插电（插入 PD/PPS 充电头且电量 ≥ " + (d.bypass_min_soc || 20) + "% 自动激活）"
        : "全局旁路模式（需 PD/PPS 充电头且电量 ≥ " + (d.bypass_min_soc || 20) + "%）";
  }

  const pssMb = ((Number(d.daemon_pss_kb) || 0) / 1024).toFixed(2);
  const cpuStr = d.cpu_clusters_mhz || ((d.cpu0_max_mhz || "--") + "/" + (d.cpu6_max_mhz || "--"));
  $("diagMeta").textContent =
    "原生C引擎 · PSS " + pssMb + " MB · CPU上限 " + cpuStr + "MHz" +
    " · sys.siop " + (d.sys_siop || "--") +
    " · " + (d.screen_on === "1" ? "亮屏" : "息屏");

  $("lastUpdate").textContent = "更新于 " + new Date().toLocaleTimeString();

  if (allowControlSync) {
    $("enabledToggle").checked = d.enabled === "1";
    $("handoverSlider").value = d.handover_temp || 450;
    $("hystSlider").value = d.recovery_hyst || 20;
    $("sysThrottleToggle").checked = d.prevent_sys_throttle === "1";
    $("spoofLcdToggle").checked = d.spoof_lcd_off === "1";
    $("skipSwellingToggle").checked = d.skip_swelling_42c === "1";
    if (!bypassSocDragging) {
      $("bypassSocSlider").value = d.bypass_min_soc || 20;
    }
    setBypassModeUI(bm);
    updateSliderLabels();
  }
}

async function refreshAll() {
  if (refreshing) return;
  refreshing = true;
  const myEpoch = stateEpoch;
  try {
    const raw = await api("telemetry");
    const allowSync = (myEpoch === stateEpoch && mutationInFlight === 0 && !dirtyConfig);
    renderTelemetry(parseKV(raw), allowSync);
    if (activeTab === "voters") {
      const v = await api("voters");
      $("votersPre").textContent = v.trim() || "(无数据)";
    } else {
      const l = await api("logs");
      $("logsPre").textContent = l.trim() || "(暂无日志)";
    }
  } catch (e) {
    $("statusReason").textContent = e.message || String(e);
  } finally {
    refreshing = false;
  }
}

async function saveConfig() {
  const lines = [
    "ENABLED=" + ($("enabledToggle").checked ? 1 : 0),
    "HANDOVER_TEMP=" + $("handoverSlider").value,
    "RECOVERY_HYST=" + $("hystSlider").value,
    "PREVENT_SYS_THROTTLE=" + ($("sysThrottleToggle").checked ? 1 : 0),
    "BYPASS_MODE=" + currentBypassMode,
    "BYPASS_MIN_SOC=" + $("bypassSocSlider").value,
    "SPOOF_LCD_OFF=" + ($("spoofLcdToggle").checked ? 1 : 0),
    "SKIP_SWELLING_42C=" + ($("skipSwellingToggle").checked ? 1 : 0),
  ].join("\n");
  try {
    await runMutation(async () => {
      await api("set-config", btoa(lines));
      dirtyConfig = false;
    });
    toast("配置已保存并立即生效");
    await refreshAll();
  } catch (e) {
    toast("保存失败: " + e.message);
  }
}

function bindEvents() {
  ["handoverSlider", "hystSlider"].forEach((id) => {
    $(id).addEventListener("input", () => {
      dirtyConfig = true;
      updateSliderLabels();
    });
  });

  $("bypassSocSlider").addEventListener("input", () => {
    bypassSocDragging = true;
    updateSliderLabels();
  });
  $("bypassSocSlider").addEventListener("change", async () => {
    const val = $("bypassSocSlider").value;
    bypassSocDragging = false;
    try {
      await runMutation(() => api("set-bypass-soc", String(val)));
      toast("旁路最低电量门槛已设为 " + val + "%");
      await refreshAll();
    } catch (e) {
      toast("保存失败: " + e.message);
    }
  });

  ["sysThrottleToggle", "spoofLcdToggle", "skipSwellingToggle"].forEach((id) => {
    $(id).addEventListener("change", () => { dirtyConfig = true; });
  });

  $("enabledToggle").addEventListener("change", async () => {
    const want = $("enabledToggle").checked;
    try {
      await runMutation(async () => {
        await api("toggle");
        dirtyConfig = false;
      });
      toast(want ? "已启动满血快充守护" : "已暂停并交还原厂温控");
      await refreshAll();
    } catch (e) {
      toast("切换失败: " + e.message);
    }
  });

  document.querySelectorAll("#bypassModeSeg .seg-btn").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const m = Number(btn.dataset.mode);
      setBypassModeUI(m);
      try {
        await runMutation(async () => {
          await api("set-bypass-mode", String(m));
          if (m === 2) await loadSelectedApps();
        });
        const names = { 0: "已关闭旁路供电", 1: "已开启全局旁路供电", 2: "已切换为指定应用自动旁路" };
        toast(names[m] || "已更新");
        await refreshAll();
      } catch (e) {
        toast("切换失败: " + e.message);
      }
    });
  });

  $("togglePickerBtn").addEventListener("click", async () => {
    pickerOpen = !pickerOpen;
    $("appPickerBox").classList.toggle("open", pickerOpen);
    $("togglePickerBtn").textContent = pickerOpen ? "收起应用列表" : "选择已装应用";
    if (pickerOpen) {
      await loadInstalledApps();
      renderPickerList();
    }
  });

  $("appSearchInput").addEventListener("input", renderPickerList);

  $("manualAddBtn").addEventListener("click", async () => {
    const val = $("manualPkgInput").value.trim();
    if (!val) return;
    await addBypassApp(val);
    $("manualPkgInput").value = "";
  });

  document.querySelectorAll(".preset-btn").forEach((btn) => {
    btn.addEventListener("click", async () => {
      const p = btn.dataset.preset;
      const pname = btn.querySelector(".p-name").textContent;
      try {
        await runMutation(async () => {
          await api("preset", p);
          dirtyConfig = false;
        });
        toast("已切换至「" + pname + "」");
        await refreshAll();
      } catch (e) {
        toast("切换失败: " + e.message);
      }
    });
  });

  $("saveConfigBtn").addEventListener("click", saveConfig);

  $("restoreNowBtn").addEventListener("click", async () => {
    try {
      await runMutation(async () => {
        await api("restore-now");
        dirtyConfig = false;
      });
      toast("已全部交还原厂温控");
      await refreshAll();
    } catch (e) {
      toast("恢复失败: " + e.message);
    }
  });

  document.querySelectorAll(".tab").forEach((tab) => {
    tab.addEventListener("click", () => {
      activeTab = tab.dataset.tab;
      document.querySelectorAll(".tab").forEach((t) => t.classList.toggle("active", t === tab));
      document.querySelectorAll(".tab-panel").forEach((p) =>
        p.classList.toggle("active", p.id === "panel-" + activeTab)
      );
      refreshAll();
    });
  });

  $("refreshLogsBtn").addEventListener("click", refreshAll);
  $("clearLogsBtn").addEventListener("click", async () => {
    try {
      await api("clear-logs");
      toast("日志已清空");
      await refreshAll();
    } catch (e) {
      toast("清空失败: " + e.message);
    }
  });
}

bindEvents();
updateSliderLabels();
loadSelectedApps();
refreshAll();
setInterval(refreshAll, 2500);
