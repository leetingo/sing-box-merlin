<!DOCTYPE html>
<html xmlns="http://www.w3.org/1999/xhtml">
<head>
<meta http-equiv="X-UA-Compatible" content="IE=Edge" />
<meta http-equiv="Content-Type" content="text/html; charset=utf-8" />
<meta http-equiv="Pragma" content="no-cache" />
<meta http-equiv="Expires" content="-1" />
<title>sing-box</title>
<link rel="stylesheet" type="text/css" href="/index_style.css" />
<link rel="stylesheet" type="text/css" href="/form_style.css" />
<script type="text/javascript" src="/js/jquery.js"></script>
<script type="text/javascript" src="/state.js"></script>
<script type="text/javascript" src="/general.js"></script>
<script type="text/javascript" src="/popup.js"></script>
<script type="text/javascript">
// singbox-merlin-page:singbox
var custom_settings = <% get_custom_settings(); %>;
var currentPage = window.location.pathname.replace(/^\//, "");
var TRANSIENT = ["singbox_up", "singbox_sel", "singbox_delay", "singbox_secret", "singbox_ovr"];
var EXT = "/ext/singbox/";
var lastClients = [];
var clientsLoaded = false;
var overrideLoaded = false;
var overrideDirty = false;
var mixedDirty = false;
var overrideHasPass = false;
var savedDnsStrategy = "prefer_ipv4";
var overrideSubmitting = false;
var overrideSubmittedObj = null;
var statusPollSeq = 0;
var latestStatusPollSeq = 0;
var overrideSubmitSeq = 0;
var lastStatusSampled = "";
var overrideSubmitSampled = "";
var upgradeTarget = "";

function setting(name, fallback) {
  var v = custom_settings[name];
  return v === undefined || v === "" ? fallback : String(v);
}
function el(id) { return document.getElementById(id); }
function text(id, value) { el(id).textContent = value; }
function make(tag, value, cls) {
  var node = document.createElement(tag);
  if (value !== undefined) node.textContent = value;
  if (cls) node.className = cls;
  return node;
}

function sbShowTab(tab) {
  var tabs = document.querySelectorAll("#sbTabs [role=tab]");
  for (var i = 0; i < tabs.length; i++) {
    var panel = tabs[i].getAttribute("aria-controls");
    var active = tabs[i] === tab;
    tabs[i].setAttribute("aria-selected", String(active));
    tabs[i].tabIndex = active ? 0 : -1;
    el(panel).hidden = !active;
  }
  tab.focus();
}
function sbTabKey(event) {
  var tabs = document.querySelectorAll("#sbTabs [role=tab]");
  var index = Array.prototype.indexOf.call(tabs, event.target);
  if (index < 0) return;
  if (event.key === "ArrowRight") index = (index + 1) % tabs.length;
  else if (event.key === "ArrowLeft") index = (index + tabs.length - 1) % tabs.length;
  else if (event.key === "Home") index = 0;
  else if (event.key === "End") index = tabs.length - 1;
  else return;
  event.preventDefault();
  sbShowTab(tabs[index]);
}
function sbMarkPending(input) {
  if (/^(singbox_|ovr_)/.test(input.id) || el("clientTable").contains(input)) {
    el("sbPending").hidden = false;
  }
}
function sbToggleScope() {
  var panel = el("scopeState");
  panel.hidden = !panel.hidden;
  el("scopeToggle").setAttribute("aria-expanded", String(!panel.hidden));
}

function initial() {
  show_menu();
  el("singbox_enable").checked = setting("singbox_enable", "0") === "1";
  el("singbox_self").checked = setting("singbox_self", "0") === "1";
  el("singbox_ipv6").checked = setting("singbox_ipv6", "0") === "1";
  el("singbox_cn_bypass").checked = setting("singbox_cn_bypass", "0") === "1";
  var rmem = el("singbox_rmem");
  rmem.value = setting("singbox_rmem", "system");
  if (rmem.selectedIndex < 0) rmem.value = "system";
  updateOverrideControls();
  updateClientWarning();
  refreshAll();
  window.setInterval(refreshStatus, 5000);
}
function markOverrideDirty() {
  if (!overrideLoaded) return;
  overrideDirty = true;
  overrideSubmitting = false;
  overrideSubmittedObj = null;
}
function markMixedDirty() {
  if (!overrideLoaded) return;
  mixedDirty = true;
  markOverrideDirty();
}
function onDnsStrategyChange() {
  if (el("singbox_ipv6").checked) {
    savedDnsStrategy = el("ovr_ipv6_strategy").value || "prefer_ipv4";
  }
  markOverrideDirty();
  updateOverrideHints();
}
function updateOverrideHints() {
  var rmHints = {
    rule: "按配置文件中的路由规则分流。",
    direct: "所有连接使用直连出站。日志和面板仍可用。",
    global: "接管的流量走代理。局域网与 Tailscale 直连。"
  };
  var dnsHints = {
    all_ipv4: "经 sing-box 处理的 AAAA 查询均返回空结果。直接使用 IPv6 地址的连接不受影响。",
    ipv4_only: "Fake-IP 规则只返回 IPv4 地址。其他 DNS 规则仍可返回 IPv6 地址。",
    prefer_ipv4: "同时解析 IPv4 和 IPv6，优先使用 IPv4。",
    prefer_ipv6: "同时解析 IPv4 和 IPv6，优先使用 IPv6。"
  };
  var logHints = {
    error: "仅记录错误，写入最少。",
    warn: "记录警告和错误，适合日常使用。",
    info: "记录每条连接与命中规则，适合排查分流。",
    debug: "输出完整调试日志，排障后建议切回警告。"
  };
  if (el("routeModeHint")) {
    el("routeModeHint").textContent = rmHints[el("ovr_route_mode").value] || "";
  }
  if (el("dnsStrategyHint")) {
    el("dnsStrategyHint").textContent = el("singbox_ipv6").checked
      ? (dnsHints[el("ovr_ipv6_strategy").value] || "")
      : "未勾选「接管 IPv6」时，DNS 仅返回 IPv4 地址。";
  }
  if (el("logLevelHint")) {
    el("logLevelHint").textContent = logHints[el("ovr_log_level").value] || "";
  }
}
function updateOverrideControls() {
  var ready = overrideLoaded;
  var ipv6On = el("singbox_ipv6").checked;
  var mixedOn = el("ovr_mixed_enable").checked;
  var clearAuth = el("ovr_mixed_clear_auth") ? el("ovr_mixed_clear_auth").checked : false;
  el("ovr_route_mode").disabled = !ready;
  el("ovr_log_level").disabled = !ready;
  el("ovr_block_quic").disabled = !ready;
  el("ovr_ipv6_strategy").disabled = !ready || !ipv6On;
  if (ready) {
    el("ovr_ipv6_strategy").value = ipv6On ? savedDnsStrategy : "all_ipv4";
  }
  el("ovr_mixed_enable").disabled = !ready;
  el("ovr_mixed_port").disabled = !ready || !mixedOn;
  el("ovr_mixed_user").disabled = !ready || !mixedOn || clearAuth;
  el("ovr_mixed_pass").disabled = !ready || !mixedOn || clearAuth;
  if (el("ovr_mixed_clear_auth")) {
    el("ovr_mixed_clear_auth").disabled = !ready || !mixedOn || (!overrideHasPass && !el("ovr_mixed_user").value);
  }
  if (el("mixedDetails")) {
    el("mixedDetails").style.display = mixedOn ? "" : "none";
  }
  updateOverrideHints();
}
function applyOverrideStatus(ovr) {
  if (!ovr || overrideDirty) return;
  overrideHasPass = !!ovr.mixed_has_pass;
  mixedDirty = false;
  savedDnsStrategy = ovr.ipv6_strategy || "prefer_ipv4";
  el("ovr_route_mode").value = ovr.route_mode || "rule";
  el("ovr_log_level").value = ovr.log_level || "warn";
  el("ovr_block_quic").checked = ovr.block_quic !== false;
  el("ovr_ipv6_strategy").value = el("singbox_ipv6").checked ? savedDnsStrategy : "all_ipv4";
  el("ovr_mixed_enable").checked = ovr.mixed_enable === true;
  el("ovr_mixed_port").value = String(ovr.mixed_port || 7890);
  el("ovr_mixed_user").value = ovr.mixed_user || "";
  el("ovr_mixed_pass").value = "";
  el("ovr_mixed_pass").placeholder = overrideHasPass ? "已设置，留空保留" : "密码（可空）";
  if (el("ovr_mixed_clear_auth")) el("ovr_mixed_clear_auth").checked = false;
  overrideLoaded = true;
  updateOverrideControls();
}
function overrideMatchesSubmitted(ovr, sub) {
  if (!ovr || !sub) return false;
  if ((ovr.log_level || "warn") !== sub.log_level) return false;
  if ((ovr.route_mode || "rule") !== sub.route_mode) return false;
  if ((ovr.block_quic !== false) !== sub.block_quic) return false;
  if ((ovr.ipv6_strategy || "prefer_ipv4") !== sub.ipv6_strategy) return false;
  if (sub.hasOwnProperty("mixed_enable")) {
    if ((ovr.mixed_enable === true) !== sub.mixed_enable) return false;
    if (sub.mixed_enable) {
      if (Number(ovr.mixed_port || 7890) !== sub.mixed_port) return false;
      if ((ovr.mixed_user || "") !== (sub.mixed_user || "")) return false;
      if (sub.mixed_pass_mode === "clear" && ovr.mixed_has_pass) return false;
      if ((sub.mixed_pass_mode === "set" || sub.mixed_pass_mode === "keep") && !ovr.mixed_has_pass) return false;
    }
  }
  return true;
}
function utf8ByteLength(str) {
  var s = String(str);
  if (typeof TextEncoder !== "undefined") return new TextEncoder().encode(s).length;
  return unescape(encodeURIComponent(s)).length;
}
function collectOverride() {
  var routeMode = el("ovr_route_mode").value || "rule";
  var logLevel = el("ovr_log_level").value || "warn";
  var ipv6Strategy = el("singbox_ipv6").checked ? (el("ovr_ipv6_strategy").value || "prefer_ipv4") : savedDnsStrategy;
  if (["rule", "direct", "global"].indexOf(routeMode) < 0) return { error: "运行模式无效" };
  if (["error", "warn", "info", "debug"].indexOf(logLevel) < 0) return { error: "日志级别无效" };
  if (["prefer_ipv4", "prefer_ipv6", "ipv4_only", "all_ipv4"].indexOf(ipv6Strategy) < 0) return { error: "DNS 解析策略无效" };
  var base = {
    log_level: logLevel,
    block_quic: !!el("ovr_block_quic").checked,
    route_mode: routeMode,
    ipv6_strategy: ipv6Strategy
  };
  if (!mixedDirty) {
    return { value: base };
  }
  var mixedEnable = !!el("ovr_mixed_enable").checked;
  base.mixed_enable = mixedEnable;
  if (!mixedEnable) {
    base.mixed_port = 7890;
    base.mixed_user = "";
    base.mixed_pass_mode = "clear";
    return { value: base };
  }
  var portStr = String(el("ovr_mixed_port").value || "").trim();
  if (!/^\d+$/.test(portStr)) return { error: "局域网代理端口必须为 1–65535 的整数" };
  var port = Number(portStr);
  if (port < 1 || port > 65535) return { error: "局域网代理端口必须为 1–65535 的整数" };
  if (port === 9090) return { error: "局域网代理端口不能为 9090（保留给 Clash API）" };
  base.mixed_port = port;
  var clearAuth = !!(el("ovr_mixed_clear_auth") && el("ovr_mixed_clear_auth").checked);
  if (clearAuth) {
    base.mixed_user = "";
    base.mixed_pass_mode = "clear";
    return { value: base };
  }
  var user = String(el("ovr_mixed_user").value || "");
  var pass = String(el("ovr_mixed_pass").value || "");
  if (utf8ByteLength(user) > 64 || utf8ByteLength(pass) > 64) return { error: "局域网代理用户名和密码 UTF-8 长度不能超过 64 字节" };
  if (/[\x00-\x1f\x7f]/.test(user) || /[\x00-\x1f\x7f]/.test(pass)) return { error: "局域网代理用户名和密码不能包含控制字符" };
  if (user.indexOf(":") >= 0) return { error: "局域网代理用户名不能包含冒号" };
  if (user === "" && pass === "") {
    base.mixed_user = "";
    base.mixed_pass_mode = "clear";
    return { value: base };
  }
  if (user !== "" && pass !== "") {
    base.mixed_user = user;
    base.mixed_pass_mode = "set";
    base.mixed_pass = pass;
    return { value: base };
  }
  if (user !== "" && pass === "") {
    if (overrideHasPass) {
      base.mixed_user = user;
      base.mixed_pass_mode = "keep";
      return { value: base };
    }
    return { error: "局域网代理用户名和密码必须同时填写或同时留空" };
  }
  return { error: "局域网代理用户名和密码必须同时填写或同时留空" };
}
function copyLink() {
  var box = el("apiLink");
  box.focus(); box.select();
  // http 页面没有 navigator.clipboard，用 execCommand。
  var ok = false;
  try { ok = document.execCommand("copy"); } catch (e) { ok = false; }
  setApiNote(ok ? "已复制" : "复制失败，请手动复制");
}
function validSecret(v) { return /^[A-Za-z0-9._~-]{8,64}$/.test(v); }
function saveSecret() {
  var v = el("apiSecret").value.trim();
  if (!validSecret(v)) { alert("secret 需为 8–64 位字母、数字或 . _ ~ -"); return; }
  el("apiSecret").value = "";
  postAction("restart_singboxsecret", { singbox_secret: v }).done(function () {
    setApiNote("已提交。请查看事件日志确认结果。");
    window.setTimeout(refreshStatus, 3000);
  }).fail(function () { setApiNote("提交失败，请重试。"); });
}
function openPanel() { var v = el("apiLink").value; if (v) window.open(v, "_blank", "noopener"); }
function setApiNote(msg) { text("apiNote", msg); }
function refreshAll() { refreshStatus(); refreshClients(); refreshProxies(); refreshLog(); refreshUpload(); }

// ------------------------------------------------------------ 提交到路由器
// httpd 用 amng_custom 整体重写 custom_settings.txt（含其他插件的键），所以只发页面
// 加载时的快照 + 本次一次性键；一次性键由路由器读完即删。
function snapshotWith(extra) {
  var out = {};
  for (var k in custom_settings) {
    if (custom_settings.hasOwnProperty(k) && TRANSIENT.indexOf(k) < 0) out[k] = custom_settings[k];
  }
  for (var e in extra) { if (extra.hasOwnProperty(e)) out[e] = extra[e]; }
  return out;
}
function settingsSize(obj) {
  return utf8ByteLength(JSON.stringify(obj));
}
function postAction(action, extra) {
  var data = { current_page: currentPage, next_page: currentPage, action_mode: "apply",
               action_script: action, action_wait: "1" };
  if (extra) data.amng_custom = JSON.stringify(snapshotWith(extra));
  return $.ajax({ url: "/start_apply.htm", type: "POST", data: data });
}
function validIp(ip) {
  return /^(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(\.(25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)){3}$/.test(ip);
}
function validMac(mac) { return /^[0-9a-f]{2}(:[0-9a-f]{2}){5}$/.test(mac); }
function clientIpv6Key(ip) {
  if (typeof ip !== "string") return "";
  var s = ip.toLowerCase();
  if (!s || !/^[0-9a-f:]+$/.test(s) || s.indexOf(":::") >= 0) return "";
  var parts = s.split("::");
  if (parts.length > 2) return "";
  var groups = [];
  if (parts.length === 2) {
    if (/^:|:$/.test(parts[0]) || /^:|:$/.test(parts[1])) return "";
    var left = parts[0] ? parts[0].split(":") : [];
    var right = parts[1] ? parts[1].split(":") : [];
    var fill = 8 - left.length - right.length;
    if (fill < 1) return "";
    var k;
    for (k = 0; k < left.length; k++) groups.push(left[k]);
    for (k = 0; k < fill; k++) groups.push("0000");
    for (k = 0; k < right.length; k++) groups.push(right[k]);
  } else {
    groups = s.split(":");
    if (groups.length !== 8) return "";
  }
  var norm = [];
  for (var i = 0; i < 8; i++) {
    var h = groups[i];
    if (!/^[0-9a-f]{1,4}$/.test(h)) return "";
    norm.push(("0000" + h).slice(-4));
  }
  var key = norm.join(":");
  if (key === "0000:0000:0000:0000:0000:0000:0000:0000") return "";
  if (key === "0000:0000:0000:0000:0000:0000:0000:0001") return "";
  if (norm[0] === "0000" && norm[1] === "0000" && norm[2] === "0000" &&
      norm[3] === "0000" && norm[4] === "0000" && norm[5] === "ffff") return "";
  if (/^fe[89ab]$/.test(norm[0].slice(0, 3))) return "";
  if (norm[0].slice(0, 2) === "ff") return "";
  return key;
}
function validIpv6(ip) { return clientIpv6Key(ip) !== ""; }
function collectClients() {
  var out = [];
  var seen = {};
  function add(raw) {
    var v = String(raw || "").toLowerCase();
    if (!v) return;
    var k = validIpv6(v) ? "6:" + clientIpv6Key(v) : v;
    if (!seen[k]) { seen[k] = true; out.push(v); }
  }
  var boxes = document.querySelectorAll("#clientTable input[type=checkbox]");
  if (!clientsLoaded && boxes.length === 0) {
    setting("singbox_clients", "").split(/[\s,]+/).forEach(add);
  }
  for (var i = 0; i < boxes.length; i++) { if (boxes[i].checked) add(boxes[i].value); }
  el("singbox_extra").value.split(/[\s,]+/).forEach(add);
  return out;
}
function updateClientWarning() {
  var warnEl = el("clientWarn");
  if (!warnEl) return "";
  var ips = collectClients();
  text("choiceCount", "已选 " + ips.length + " 个地址");
  if (!el("singbox_ipv6").checked) {
    warnEl.textContent = "";
    warnEl.style.display = "none";
    return "";
  }
  var selectedMacs = {};
  var macByIp = {};
  for (var i = 0; i < ips.length; i++) {
    if (validMac(ips[i])) selectedMacs[ips[i]] = true;
  }
  for (var j = 0; j < lastClients.length; j++) {
    var c = lastClients[j];
    var m = (c.mac || "").toLowerCase();
    if (c.ip && validMac(m)) macByIp[c.ip.toLowerCase()] = m;
  }
  var needsMac = false;
  for (var n = 0; n < ips.length; n++) {
    var tok = ips[n];
    if (validIp(tok)) {
      var mapped = macByIp[tok];
      if (!mapped || !selectedMacs[mapped]) { needsMac = true; break; }
    } else if (validIpv6(tok)) {
      needsMac = true; break;
    }
  }
  if (needsMac) {
    var msg = "建议勾选设备的 MAC 地址。只选 IP 时，设备更换临时 IPv6 地址后可能绕过代理。";
    warnEl.textContent = msg;
    warnEl.style.display = "";
    return msg;
  }
  warnEl.textContent = "";
  warnEl.style.display = "none";
  return "";
}
function applySettings() {
  var ips = collectClients();
  var bad = ips.filter(function (ip) { return !validIp(ip) && !validIpv6(ip) && !validMac(ip); });
  if (bad.length) {
    sbShowTab(el("sb-tab-devices"));
    el("singbox_extra").focus();
    alert("格式错误：" + bad.join(", "));
    return;
  }
  // 路由器 httpd 输出 custom_settings 时值只保留到第一个空格，所以用逗号分隔。
  var clientsStr = ips.join(",");
  if (clientsStr.length > 2999) {
    sbShowTab(el("sb-tab-devices"));
    alert("设备列表超过 2999 字符上限");
    return;
  }
  var nextExtra = {
    singbox_enable: el("singbox_enable").checked ? "1" : "0",
    singbox_self: el("singbox_self").checked ? "1" : "0",
    singbox_ipv6: el("singbox_ipv6").checked ? "1" : "0",
    singbox_cn_bypass: el("singbox_cn_bypass").checked ? "1" : "0",
    singbox_rmem: el("singbox_rmem").value,
    singbox_clients: clientsStr
  };
  var sendingOverride = overrideLoaded && overrideDirty;
  var submittedOvr = null;
  if (sendingOverride) {
    var ovrRes = collectOverride();
    if (ovrRes.error) {
      sbShowTab(el("sb-tab-settings"));
      alert(ovrRes.error);
      return;
    }
    submittedOvr = ovrRes.value;
    nextExtra.singbox_ovr = b64utf8(JSON.stringify(submittedOvr));
  }
  var nextSnapshot = snapshotWith(nextExtra);
  if (settingsSize(nextSnapshot) > 8000) {
    sbShowTab(el("sb-tab-devices"));
    alert("custom_settings.txt 总大小超过 8000 字节上限，请减少设备数量");
    return;
  }
  updateClientWarning();
  custom_settings.singbox_enable = nextExtra.singbox_enable;
  custom_settings.singbox_self = nextExtra.singbox_self;
  custom_settings.singbox_ipv6 = nextExtra.singbox_ipv6;
  custom_settings.singbox_cn_bypass = nextExtra.singbox_cn_bypass;
  custom_settings.singbox_rmem = nextExtra.singbox_rmem;
  custom_settings.singbox_clients = nextExtra.singbox_clients;
  if (sendingOverride) {
    overrideSubmitting = true;
    overrideSubmittedObj = submittedOvr;
    overrideSubmitSeq = statusPollSeq;
    overrideSubmitSampled = lastStatusSampled;
  }
  var custom = el("amng_custom");
  custom.value = JSON.stringify(nextSnapshot);
  el("action_script").value = "restart_singbox";
  el("current_page").value = currentPage;
  el("next_page").value = currentPage;
  el("sbPending").hidden = true;
  showLoading();
  el("applyForm").submit();
}
function restartSingbox() {
  postAction("restart_singboxrestart").done(function () {
    setNote("已提交重启请求");
    window.setTimeout(refreshAll, 5000);
  }).fail(function () { setNote("重启请求提交失败"); });
}
var sbNoteTimer;
function setNote(msg) {
  text("actionNote", msg);
  window.clearTimeout(sbNoteTimer);
  sbNoteTimer = window.setTimeout(function () { text("actionNote", ""); }, 5000);
}
function checkUpdate() {
  postAction("restart_singboxcheck").done(function () {
    text("updateNote", "已提交检查请求。请查看事件日志。");
    window.setTimeout(refreshAll, 5000);
  }).fail(function () { text("updateNote", "检查更新请求提交失败"); });
}
function upgradeSingbox() {
  var target = upgradeTarget;
  if (!target || !confirm("升级到 sing-box " + target + "？\n插件启用时会重启 sing-box，局域网流量中断几秒。")) return;
  postAction("restart_singboxupgrade").done(function () {
    text("updateNote", "已提交升级到 " + target + " 的请求。请查看事件日志。");
    window.setTimeout(refreshAll, 15000);
  }).fail(function () { text("updateNote", "升级请求提交失败"); });
}

// ------------------------------------------------------------ 状态
function fmtUptime(s) {
  if (!(s >= 0)) return "—";
  if (s < 60) return "<1 分";
  var d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
  return (d ? d + "天 " : "") + (h ? h + "时 " : "") + m + "分";
}
function refreshStatus() {
  var pollSeq = ++statusPollSeq;
  $.getJSON(EXT + "status.json?_=" + Date.now()).done(function (s) {
    if (pollSeq < latestStatusPollSeq) return;
    latestStatusPollSeq = pollSeq;
    var sampled = s && s.sampled ? String(s.sampled) : "";
    if (sampled) lastStatusSampled = sampled;
    var run = el("runState");
    if (s.running && s.firewall) { run.textContent = "运行中"; run.className = "good"; }
    else if (s.running) { run.textContent = "规则未生效"; run.className = "bad"; }
    else if (s.enabled === "1") { run.textContent = "未运行"; run.className = "bad"; }
    else { run.textContent = "已停用"; run.className = ""; }
    el("errorRow").style.display = s.last_error ? "" : "none";
    text("errorState", s.last_error || "");
    var v6 = el("ipv6State");
    if (v6) {
      if (s.ipv6 === "1") {
        var mode = s.ipv6_dns_mode && s.ipv6_dns_mode !== "disabled" ? s.ipv6_dns_mode : "未就绪";
        if (s.running && s.ipv6_firewall) { v6.textContent = "已启用（" + mode + "）"; v6.className = "good"; }
        else if (s.running) { v6.textContent = "已启用（规则未生效）"; v6.className = "bad"; }
        else { v6.textContent = "已启用（未运行）"; v6.className = ""; }
      } else {
        v6.textContent = "已停用"; v6.className = "";
      }
    }
    var scope = (s.clients || "").split(/[\s,]+/).filter(Boolean);
    if (s.self === "1") scope.push("路由器");
    text("scopeCount", scope.length);
    text("scopeState", scope.join("  ·  ") || "未选择设备或路由器");
    text("sampleTime", sampled ? "采样于 " + sampled : "");
    var rmemBytes = Number(s.rmem_bytes);
    var rmemText = "";
    if (rmemBytes > 0) {
      var size = rmemBytes + " B";
      if (rmemBytes % 1048576 === 0) size = rmemBytes / 1048576 + " MiB";
      else if (rmemBytes % 1024 === 0) size = rmemBytes / 1024 + " KiB";
      rmemText = "内核当前值 " + size;
    }
    text("rmemState", rmemText);
    if (s.override) {
      if (overrideSubmitting) {
        var isFresh = pollSeq > overrideSubmitSeq && (!overrideSubmitSampled || (sampled && sampled > overrideSubmitSampled));
        if (isFresh) {
          if (s.last_error) {
            overrideSubmitting = false;
            overrideSubmittedObj = null;
          } else if (overrideMatchesSubmitted(s.override, overrideSubmittedObj)) {
            overrideSubmitting = false;
            overrideSubmittedObj = null;
            overrideDirty = false;
            mixedDirty = false;
            applyOverrideStatus(s.override);
          }
        }
      } else {
        applyOverrideStatus(s.override);
      }
      var modeEl = el("modeState");
      if (modeEl) {
        var modeMap = { rule: "规则分流", direct: "全部直连", global: "全部代理" };
        var dnsMap = { all_ipv4: "仅 IPv4", ipv4_only: "代理仅 IPv4", prefer_ipv4: "双栈优先 IPv4", prefer_ipv6: "双栈优先 IPv6" };
        var rm = s.override.route_mode || "rule";
        var ds = (s.ipv6 === "1" && s.ipv6_firewall) ? (dnsMap[s.override.ipv6_strategy] || s.override.ipv6_strategy || "双栈优先 IPv4") : "仅 IPv4";
        var modeText = (modeMap[rm] || rm) + " · DNS " + ds + (s.override.mixed_enable ? " · 局域网代理 :" + s.override.mixed_port : " · 局域网代理已关闭");
        modeEl.textContent = modeText;
        modeEl.className = rm !== "rule" ? "warn" : "";
      }
    }
    text("connections", s.running ? s.connections : "—");
    text("memory", s.running ? Math.round(s.rss_kb / 1024) : "—");
    el("memoryUnit").hidden = !s.running;
    text("uptime", s.running ? fmtUptime(s.uptime_s) : "—");
    text("configState", s.config.sha256 ? (s.config.mtime + " · " + Math.round(s.config.size / 1024) + " KiB · SHA-256 " + s.config.sha256.slice(0, 8) + "…") : "未上传");
    el("openPanelBtn").disabled = !s.api;
    el("copyBtn").disabled = !s.api;
    text("panelLabel", s.api && !s.api.ui ? "打开 API" : "打开面板");
    if (s.api) {
      var host = s.api.url.replace(/^https?:\/\//, "").split(":");
      var link = s.api.ui
        ? s.api.url + "/ui/#/setup?hostname=" + encodeURIComponent(host[0]) + "&port=" + encodeURIComponent(host[1] || "")
        : s.api.url;
      el("apiLink").value = link;
    } else el("apiLink").value = "";
    upgradeTarget = s.singbox_latest && s.singbox_latest !== s.singbox_version ? s.singbox_latest : "";
    var upgrade = el("upgradeBtn");
    upgrade.value = "升级到 " + upgradeTarget;
    upgrade.style.display = upgradeTarget ? "" : "none";
    text("coreVersion", s.singbox_version ? "v" + s.singbox_version : "");
    text("envState", "sing-box " + (s.singbox_version || "—") + (s.singbox_latest && !upgradeTarget ? "（已是最新）" : "") + " · 插件 " + (s.version || "—"));
  }).fail(function () {
    if (pollSeq < latestStatusPollSeq) return;
    latestStatusPollSeq = pollSeq;
    text("runState", "无法读取状态");
    el("runState").className = "bad";
  });
}

// ------------------------------------------------------------ 设备
function sbFilterClients() {
  if (!clientsLoaded) return;
  var query = el("clientSearch").value.trim().toLowerCase();
  var rows = el("clientTable").rows;
  var count = 0;
  for (var i = 0; i < rows.length; i++) {
    rows[i].hidden = rows[i].textContent.toLowerCase().indexOf(query) < 0;
    if (!rows[i].hidden) count++;
  }
  text("clientCount", query ? count + " / " + rows.length : rows.length);
  el("clientEmpty").hidden = count > 0;
  text("clientEmpty", rows.length ? "没有匹配的设备" : "未发现局域网设备，可手动添加地址。");
}
function refreshClients() {
  $.getJSON(EXT + "clients.json?_=" + Date.now()).done(function (list) {
    lastClients = list;
    // 刷新期间用户仍能编辑。收到响应后再读取当前选择，保留尚未应用的地址。
    var chosen = collectClients();
    var known = [];
    function pick(value) {
      var td = document.createElement("td");
      if (!value) { td.textContent = "—"; return td; }
      known.push(value);
      var label = document.createElement("label");
      var box = document.createElement("input");
      box.type = "checkbox"; box.value = value; box.checked = chosen.indexOf(value) >= 0;
      box.onchange = updateClientWarning;
      label.appendChild(box);
      label.appendChild(make("span", value));
      td.appendChild(label);
      return td;
    }
    var body = el("clientTable");
    while (body.firstChild) body.removeChild(body.firstChild);
    list.forEach(function (c) {
      var tr = document.createElement("tr");
      var mac = validMac((c.mac || "").toLowerCase()) ? c.mac.toLowerCase() : "";
      var nameTd = make("td", c.name || "—"); nameTd.title = c.name || "";
      tr.appendChild(nameTd); tr.appendChild(pick(c.ip)); tr.appendChild(pick(mac));
      body.appendChild(tr);
    });
    el("singbox_extra").value = chosen.filter(function (ip) { return known.indexOf(ip) < 0; }).join(" ");
    clientsLoaded = true;
    sbFilterClients();
    updateClientWarning();
  }).fail(function () {
    if (clientsLoaded) setNote("设备列表刷新失败，已保留当前选择");
    else text("clientEmpty", "无法读取设备列表。请刷新重试。");
  });
}

// ------------------------------------------------------------ 策略组
function b64utf8(str) { return btoa(unescape(encodeURIComponent(str))); }
function delayText(ms) { return ms === null || ms === undefined ? "—" : (ms === 0 ? "<1 ms" : ms + " ms"); }
function refreshProxies() {
  $.getJSON(EXT + "proxies.json?_=" + Date.now()).done(function (groups) {
    var body = el("groupTable");
    while (body.firstChild) body.removeChild(body.firstChild);
    el("groupList").hidden = !groups.length;
    el("groupEmpty").hidden = !!groups.length;
    text("groupMessage", "暂无策略组。请确认已上传配置并启用代理。");
    groups.forEach(function (g) {
      var tr = document.createElement("tr");
      var title = make("td", g.name, "group-name");
      var manual = g.type === "Selector";
      title.appendChild(make("span", manual ? "手动" : (g.type === "URLTest" ? "自动" : g.type), manual ? "tag" : "tag auto"));
      tr.appendChild(title);
      var cell = document.createElement("td");
      var delay = make("td", delayText(g.delay[g.now]), g.delay[g.now] == null ? "" : "delay");
      if (manual) {
        var sel = document.createElement("select");
        sel.setAttribute("aria-label", g.name + " 的节点");
        g.all.forEach(function (name) {
          var o = document.createElement("option");
          o.value = name; o.textContent = name === g.now ? name : name + "  " + delayText(g.delay[name]);
          if (name === g.now) o.selected = true;
          sel.appendChild(o);
        });
        sel.disabled = !g.all.length;
        sel.title = g.now;
        sel.onchange = function () {
          sel.disabled = true;
          delay.textContent = "—";
          postAction("restart_singboxsel", { singbox_sel: b64utf8(JSON.stringify({ g: g.name, n: sel.value })) })
            .done(function () { setNote(g.name + " → " + sel.value); })
            .fail(function () { setNote("节点切换请求提交失败"); })
            .always(function () { window.setTimeout(refreshProxies, 2000); });
        };
        cell.appendChild(sel);
      } else {
        cell.textContent = g.now || "—";
      }
      tr.appendChild(cell);
      tr.appendChild(delay);
      var tdBtn = document.createElement("td");
      var btn = make("button", "测速", "test-btn");
      btn.type = "button";
      btn.setAttribute("aria-label", g.name + " 测速");
      btn.onclick = function () {
        btn.disabled = true;
        btn.textContent = "测速中";
        postAction("restart_singboxdelay", { singbox_delay: b64utf8(g.name) })
          .done(function () { window.setTimeout(refreshProxies, 15000); })
          .fail(function () { btn.disabled = false; btn.textContent = "测速"; setNote("测速请求提交失败"); });
      };
      tdBtn.appendChild(btn); tr.appendChild(tdBtn);
      body.appendChild(tr);
    });
  }).fail(function () {
    el("groupList").hidden = true;
    el("groupEmpty").hidden = false;
    text("groupMessage", "无法读取策略组。请刷新重试。");
  });
}

// ------------------------------------------------------------ 日志
function refreshLog() {
  $.get(EXT + "log.htm?_=" + Date.now()).done(function (t) { text("log", t || "暂无运行日志"); })
    .fail(function () { text("log", "无法读取运行日志"); });
  $.get(EXT + "events.htm?_=" + Date.now()).done(function (t) { text("events", t || "暂无事件"); })
    .fail(function () { text("events", "无法读取事件日志"); });
}

// ------------------------------------------------------------ 分块上传
// 路由器 WebUI 是 http，crypto.subtle 不可用，SHA-256 用纯 JS 实现。
function sha256Hex(bytes) {
  var K = [0x428a2f98,0x71374491,0xb5c0fbcf,0xe9b5dba5,0x3956c25b,0x59f111f1,0x923f82a4,0xab1c5ed5,0xd807aa98,0x12835b01,0x243185be,0x550c7dc3,0x72be5d74,0x80deb1fe,0x9bdc06a7,0xc19bf174,0xe49b69c1,0xefbe4786,0x0fc19dc6,0x240ca1cc,0x2de92c6f,0x4a7484aa,0x5cb0a9dc,0x76f988da,0x983e5152,0xa831c66d,0xb00327c8,0xbf597fc7,0xc6e00bf3,0xd5a79147,0x06ca6351,0x14292967,0x27b70a85,0x2e1b2138,0x4d2c6dfc,0x53380d13,0x650a7354,0x766a0abb,0x81c2c92e,0x92722c85,0xa2bfe8a1,0xa81a664b,0xc24b8b70,0xc76c51a3,0xd192e819,0xd6990624,0xf40e3585,0x106aa070,0x19a4c116,0x1e376c08,0x2748774c,0x34b0bcb5,0x391c0cb3,0x4ed8aa4a,0x5b9cca4f,0x682e6ff3,0x748f82ee,0x78a5636f,0x84c87814,0x8cc70208,0x90befffa,0xa4506ceb,0xbef9a3f7,0xc67178f2];
  var H = [0x6a09e667,0xbb67ae85,0x3c6ef372,0xa54ff53a,0x510e527f,0x9b05688c,0x1f83d9ab,0x5be0cd19];
  var len = bytes.length, total = ((len + 9 + 63) >> 6) << 6;
  var m = new Uint8Array(total); m.set(bytes); m[len] = 0x80;
  var bits = len * 8;
  m[total - 4] = (bits >>> 24) & 255; m[total - 3] = (bits >>> 16) & 255; m[total - 2] = (bits >>> 8) & 255; m[total - 1] = bits & 255;
  m[total - 5] = Math.floor(len / 0x20000000) & 255;
  var w = new Array(64), i, j;
  function r(x, n) { return (x >>> n) | (x << (32 - n)); }
  for (i = 0; i < total; i += 64) {
    for (j = 0; j < 16; j++) w[j] = (m[i + j * 4] << 24) | (m[i + j * 4 + 1] << 16) | (m[i + j * 4 + 2] << 8) | m[i + j * 4 + 3];
    for (j = 16; j < 64; j++) {
      var s0 = r(w[j - 15], 7) ^ r(w[j - 15], 18) ^ (w[j - 15] >>> 3);
      var s1 = r(w[j - 2], 17) ^ r(w[j - 2], 19) ^ (w[j - 2] >>> 10);
      w[j] = (w[j - 16] + s0 + w[j - 7] + s1) | 0;
    }
    var a = H[0], b = H[1], c = H[2], d = H[3], e = H[4], f = H[5], g = H[6], h = H[7];
    for (j = 0; j < 64; j++) {
      var t1 = (h + (r(e, 6) ^ r(e, 11) ^ r(e, 25)) + ((e & f) ^ (~e & g)) + K[j] + w[j]) | 0;
      var t2 = ((r(a, 2) ^ r(a, 13) ^ r(a, 22)) + ((a & b) ^ (a & c) ^ (b & c))) | 0;
      h = g; g = f; f = e; e = (d + t1) | 0; d = c; c = b; b = a; a = (t1 + t2) | 0;
    }
    H[0] = (H[0] + a) | 0; H[1] = (H[1] + b) | 0; H[2] = (H[2] + c) | 0; H[3] = (H[3] + d) | 0;
    H[4] = (H[4] + e) | 0; H[5] = (H[5] + f) | 0; H[6] = (H[6] + g) | 0; H[7] = (H[7] + h) | 0;
  }
  return H.map(function (x) { return ("00000000" + (x >>> 0).toString(16)).slice(-8); }).join("");
}
function bytesToB64(bytes) {
  var s = "";
  for (var i = 0; i < bytes.length; i += 0x8000) s += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
  return btoa(s);
}
function gzipBytes(bytes) {
  if (typeof CompressionStream === "undefined") return Promise.resolve(null);
  var stream = new Blob([bytes]).stream().pipeThrough(new CompressionStream("gzip"));
  return new Response(stream).arrayBuffer().then(function (buf) { return new Uint8Array(buf); });
}
function randomId() {
  var a = "abcdefghijklmnopqrstuvwxyz0123456789", s = "";
  for (var i = 0; i < 8; i++) s += a.charAt(Math.floor(Math.random() * a.length));
  return s;
}
function readUpload() {
  return $.getJSON(EXT + "upload.json?_=" + Date.now()).then(function (u) { return u; }, function () { return $.Deferred().resolve(null); });
}
function sleep(ms) { return new Promise(function (ok) { window.setTimeout(ok, ms); }); }
function waitFor(id, test, seconds) {
  var deadline = Date.now() + seconds * 1000;
  function poll() {
    return Promise.resolve(readUpload()).then(function (u) {
      if (u && u.id === id && (u.state === "rejected" || test(u))) return u;
      if (Date.now() > deadline) throw new Error("路由器在 " + seconds + " 秒内没有确认");
      return sleep(700).then(poll);
    });
  }
  return poll();
}
function refreshUpload() {
  readUpload().then(function (u) {
    if (u) text("uploadState", u.at + " · " + (u.state === "applied" ? "成功" : u.state === "rejected" ? "失败" : "未完成") + (u.message ? "：" + u.message : ""));
  });
}
function uploadConfig() {
  var file = el("configFile").files[0];
  if (!file) { alert("请选择文件"); return; }
  var btn = el("uploadBtn");
  var reader = new FileReader();
  reader.onload = function () {
    var raw = new Uint8Array(reader.result);
    try { JSON.parse(new TextDecoder().decode(raw)); } catch (e) { alert("JSON 格式错误：" + e.message); return; }
    btn.disabled = true;
    var sha = sha256Hex(raw);
    gzipBytes(raw).then(function (gz) {
      var enc = gz ? "gz" : "raw";
      var b64 = bytesToB64(gz || raw);
      var id = randomId();
      var header = id + ":000:000:" + enc + ":" + sha + ":";
      // 单值上限 2999 字符，整个 custom_settings.txt JSON 序列化上限 8192 字节（含其他插件的键）。
      var room = 8000 - settingsSize(snapshotWith({})) - ',"singbox_up":""'.length - header.length;
      var size = Math.min(2999 - header.length - 10, room);
      if (size < 400) throw new Error("custom_settings.txt 空间不足");
      var total = Math.ceil(b64.length / size);
      var seq = 0;
      function next() {
        if (seq >= total) {
          text("uploadState", "校验中…");
          return waitFor(id, function (u) { return u.state === "applied"; }, 120);
        }
        var part = b64.substr(seq * size, size);
        var value = id + ":" + seq + ":" + total + ":" + enc + ":" + sha + ":" + part;
        text("uploadState", "上传 " + (seq + 1) + "/" + total);
        var mine = seq;
        return Promise.resolve(postAction("restart_singboxup", { singbox_up: value })).then(function () {
          return waitFor(id, function (u) { return u.received >= mine + 1 || u.state === "applied"; }, 30);
        }).then(function (u) {
          if (u.state === "rejected") return u;
          seq += 1;
          return next();
        });
      }
      return next();
    }).then(function (u) {
      text("uploadState", (u.state === "applied" ? "成功：" : "失败：") + u.message);
      el("uploadState").className = u.state === "applied" ? "good" : "bad";
      refreshStatus();
    }).catch(function (e) {
      text("uploadState", "失败：" + e.message);
      el("uploadState").className = "bad";
    }).then(function () { btn.disabled = false; });
  };
  reader.readAsArrayBuffer(file);
}
</script>
<style type="text/css">
/* 固定梅林内容区宽度，避免长地址和节点名称撑开外层表格。 */
#FormTitle{table-layout:fixed;width:760px !important;max-width:760px}
#sb {
  --ink:#f0f6fa; --muted:#b5c9d4; --accent:#83dbff; --good:#75e4c1; --bad:#ffb4b1; --warn:#ffd286;
  --panel:#30434d; --rule:#475d68; --base:#24343d; --input:#243740;
  margin:0 4px 8px; padding:16px; border:1px solid #243139; border-radius:7px;
  color:var(--ink); background:var(--base); font:14px/1.5 Arial,"PingFang SC","Microsoft YaHei",sans-serif;
  text-align:left; font-variant-numeric:tabular-nums; color-scheme:dark; overflow-wrap:anywhere
}
#sb, #sb * {box-sizing:border-box}
#sb [hidden], #sb :is(#coreVersion,#actionNote,#uploadState,#apiNote,#updateNote):empty {display:none}
#sb :is(h2,p,pre,button,input,select) {margin:0; padding:0; text-shadow:none; letter-spacing:normal}
#sb h2 {font-size:15px; font-weight:600}
#sb svg {
  width:17px; height:17px; flex:none; fill:none; stroke:currentColor;
  stroke-width:1.75; stroke-linecap:round; stroke-linejoin:round
}
#sb .line, #sb .option {display:flex; align-items:center; gap:9px}
#sb .between, #sb .option {justify-content:space-between}
#sb .wrap {flex-wrap:wrap}
#sb .grow {flex:1; min-width:0}
#sb :is(button,input,select) {font:inherit; color:inherit; max-width:100%; box-shadow:none}
#sb :is(button,input[type="button"]) {
  display:inline-flex; align-items:center; justify-content:center; gap:6px; flex:none;
  border:1px solid #5b7481; border-radius:5px; background:#364d59; color:var(--ink);
  cursor:pointer; font-size:13px; padding:6px 13px; min-height:34px
}
#sb button.plain {background:transparent; border-color:transparent; color:#c7d8e1; padding:6px 9px}
#sb :is(button,input[type="button"]):enabled:hover {background:#405b68; border-color:#7d9ba9; color:white}
#sb :is(button,input,select,pre):focus-visible {outline:2px solid var(--accent); outline-offset:2px}
#sb :is(button,input,select):disabled {cursor:not-allowed; opacity:.56}
#sb select, #sb input:is([type="text"],[type="search"],[type="password"]) {
  background:var(--input); border:1px solid #59717c; border-radius:5px; padding:5px 9px; height:34px; font-size:13px
}
#sb select {cursor:pointer; text-overflow:ellipsis}
#sb input::placeholder {color:#aec1cb; opacity:1}
#sb input[type="checkbox"] {cursor:pointer; accent-color:var(--accent); width:16px; height:16px; flex:none}
#sb input[role="switch"] {
  appearance:none; -webkit-appearance:none; display:flex; align-items:center; width:36px; height:20px;
  border-radius:12px; background:#607480; border:1px solid #8296a0; padding:2px
}
#sb input[role="switch"]::before {
  content:""; width:14px; height:14px; border-radius:50%; background:#fff; box-shadow:0 1px 2px #0003
}
#sb input[role="switch"]:checked {background:var(--accent); border-color:var(--accent)}
#sb input[role="switch"]:checked::before {transform:translateX(16px); background:#173743}
@media (prefers-reduced-motion:no-preference) {
  #sb input[role="switch"]::before {transition:transform .15s}
  #sb button, #sb input[role="switch"] {transition:background-color .15s, border-color .15s}
}
#sb .good, #sb .delay {color:var(--good)}
#sb .bad {color:var(--bad)}
#sb .warn, #sb #updateNote, #sb #apiNote {color:var(--warn)}
#sb .overview {border:1px solid #47616c; border-radius:8px; background:linear-gradient(115deg,#2d4654,#2c444e 57%,#254b50)}
#sb .health {position:relative; padding:18px 20px 16px; padding-right:255px}
#sb .routes {position:absolute; right:12px; width:235px; height:84px; top:50%; transform:translateY(-50%); color:#78d7ed; stroke-width:1.35}
#sb #runState {display:flex; align-items:center; font-size:20px; gap:11px; padding-left:4px}
#sb #runState::before {content:""; width:9px; height:9px; background:currentColor; border-radius:50%; box-shadow:0 0 0 4px #bfe8fc1c}
#sb #runState.good::before {box-shadow:0 0 0 4px #69ffce22,0 0 11px #69ffce42}
#sb #coreVersion {font-size:12px; color:#d1e0e8; background:#ffffff11; padding:1px 7px; border-radius:4px}
#sb .ipv6 {font-size:12px; color:#c2d2da; margin-left:4px}
#sb #modeState {margin-top:6px; font-size:13px; color:#d3e4ed}
#sb #modeState.warn {color:var(--warn)}
#sb .metrics {display:grid; grid-template-columns:1fr 1fr 1.3fr 1fr; padding:14px 0; border-top:1px solid #ffffff24}
#sb .metrics > *, #sb #scopeToggle {display:block; padding:0 20px; min-width:0; text-align:left}
#sb .metrics > *+*, #sb #scopeToggle {border:0; border-left:1px solid #ffffff29; border-radius:0; background:none}
#sb .metrics .line {font-size:12px; color:#c3d7e1; gap:7px}
#sb .metrics svg {width:16px; height:16px; color:var(--accent)}
#sb .metrics strong {display:inline-block; margin-top:5px; font-size:22px; line-height:28px; font-weight:600}
#sb .metrics #uptime {font-size:18px}
#sb .metrics small {font-size:12px; color:#c3d7e1; margin-left:1px}
#sb .chevron {vertical-align:middle; margin-left:4px}
#sb #scopeToggle:hover .line {color:var(--accent)}
#sb #scopeToggle[aria-expanded="true"] .chevron {transform:rotate(180deg)}
#sb #scopeState {max-height:150px; overflow:auto; padding:12px 20px; border-top:1px solid #ffffff24; font:12px/1.8 ui-monospace,Consolas,monospace}
#sb #errorRow, #sb #clientWarn, #sb #actionNote {margin-top:12px; padding:10px 14px; border-radius:5px; font-size:13px}
#sb #errorRow {color:#ffc7c4; background:#593940}
#sb #errorRow b {margin-right:8px}
#sb #clientWarn {background:#4c4234; color:var(--warn)}
#sb #actionNote {color:#bdeaff; background:#2d4a59}
#sb #sbTabs {display:flex; gap:29px; margin:10px 0 16px; border-bottom:1px solid var(--rule)}
#sb #sbTabs button {
  background:none; border:none; border-bottom:2px solid transparent; border-radius:0; color:var(--muted);
  font-weight:600; padding:12px 2px; font-size:14px; gap:7px
}
#sb #sbTabs button:hover {color:white}
#sb #sbTabs button[aria-selected="true"] {border-color:var(--accent); color:var(--accent)}
#sb .panel {background:var(--panel); border:1px solid var(--rule); border-radius:7px; overflow:hidden}
#sb .data {width:100%; table-layout:fixed; border-spacing:0; font-size:13px; color:var(--ink)}
#sb .data :is(thead,tbody) {line-height:1.5; background:none; text-align:left}
#sb .data th {color:#c6d8e0; background:#384e59; font-size:12px; font-weight:500; padding:9px 16px}
#sb .data td {padding:10px 16px; border-top:1px solid var(--rule)}
#sb .data tbody tr:hover {background:#364d58}
#sb #groupList th:first-child {width:29%}
#sb #groupList th:nth-child(3) {width:15%}
#sb #groupList th:last-child {width:98px}
#sb #groupList :is(th,td):last-child {text-align:center}
#sb #groupTable select {width:100%}
#sb .group-name {font-weight:600}
#sb .tag {display:inline-block; color:#a7dfff; background:#284f63; border-radius:4px; margin-left:9px; padding:1px 6px; font-size:11px; font-weight:400}
#sb .tag.auto {color:#9debd5; background:#285450}
#sb button.test-btn {font-size:12px; min-height:29px; padding:4px 8px; width:60px; color:var(--accent); background:transparent}
#sb .empty {padding:28px 16px; text-align:center; color:var(--muted)}
#sb .empty button {margin-top:14px}
#sb .footnote {margin-top:10px; font-size:12px; color:var(--muted)}
#sb .toolbar {margin-bottom:10px}
#sb .search {position:relative}
#sb .search svg {position:absolute; left:10px; top:9px; color:var(--muted)}
#sb #clientSearch {padding-left:34px; width:230px}
#sb #choiceCount, #sb #rmemState {font-size:12px; color:var(--muted)}
#sb .device-list, #sb #groupList {max-height:325px; overflow:auto}
#sb .data th {position:sticky; top:0; z-index:1}
#sb #clientCount {margin:0}
#sb #groupList[hidden] ~ .footnote span:first-child {visibility:hidden}
#sb #clientTable label {display:flex; align-items:center; gap:8px; cursor:pointer; min-height:24px; font:12px ui-monospace,Consolas,monospace}
#sb #clientTable td {padding-block:8px}
#sb #clientTable td:has(:checked) {color:var(--accent)}
#sb .manual {margin:14px 0; font-size:13px}
#sb [role="tabpanel"] > h2 {margin:18px 0 9px}
#sb :is(.option,.field) {padding:13px 16px}
#sb .panel > :is(.field,.option):not(:first-child) {border-top:1px solid var(--rule)}
#sb label.option {cursor:pointer; gap:25px}
#sb .option select {flex:none; width:190px}
#sb :is(.option,.field) small {display:block; margin-top:4px; color:var(--muted); font-size:12px; line-height:1.6}
#sb #mixedDetails {display:grid; grid-template-columns:85px 1fr 1fr auto; align-items:end; gap:12px; padding:0 16px 15px; font-size:13px}
#sb #mixedDetails input:not([type="checkbox"]) {width:100%; margin-top:4px}
#sb #mixedDetails .line {min-height:34px}
#sb #configFile {font-size:13px; color:#cddde6}
#sb #configFile::file-selector-button {cursor:pointer; border-radius:4px; border:1px solid #5d7784; padding:7px 12px; margin-right:12px; background:var(--input); color:var(--ink)}
#sb .field .line label {font-size:13px; width:80px}
#sb :is(#uploadState,#updateNote,#apiNote) {margin-top:8px; font-size:13px}
#sb pre {
  background:#182831; color:#dae8ef; padding:12px 15px; border:1px solid var(--rule); border-radius:6px;
  min-height:95px; max-height:268px; overflow:auto; white-space:pre-wrap; overflow-wrap:anywhere;
  font:12px/1.8 ui-monospace,Consolas,monospace
}
#sb .controls {border-top:1px solid var(--rule); padding-top:15px; margin-top:17px; gap:10px}
#sb .enable {cursor:pointer; font-size:13px}
#sb .actions {gap:6px; margin-left:auto}
#sb #sbPending {font-size:12px; color:var(--warn)}
#sb button.apply {background:var(--accent); border-color:var(--accent); color:#153341; font-weight:600; padding:6px 16px}
#sb button.apply:hover {background:#b3edff; border-color:#b3edff; color:#153341}
</style>
</head>
<body onload="initial();" class="bg">
<div id="TopBanner"></div>
<div id="Loading" class="popup_bg"></div>
<table class="content" align="center" cellpadding="0" cellspacing="0">
<tr>
<td width="17">&nbsp;</td>
<td valign="top" width="202"><div id="mainMenu"></div><div id="subMenu"></div></td>
<td valign="top">
<div id="tabMenu" class="submenuBlock"></div>
<table width="98%" border="0" align="left" cellpadding="0" cellspacing="0"><tr><td valign="top">
<table width="760px" border="0" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTitle" id="FormTitle"><tbody><tr bgcolor="#4D595D"><td valign="top">
<div>&nbsp;</div>
<div class="formfonttitle">sing-box</div>
<div style="margin:10px 0 10px 5px;" class="splitLine"></div>

<main id="sb" lang="zh-CN" oninput="sbMarkPending(event.target);">
  <section class="overview" aria-label="运行状态">
    <div class="health">
      <svg class="routes" viewBox="0 0 246 88" aria-hidden="true">
        <defs>
          <pattern id="sbDots" width="12" height="12" patternUnits="userSpaceOnUse">
            <circle cx="2" cy="2" r="1" fill="currentColor" stroke="none" opacity=".22"/>
          </pattern>
          <linearGradient id="sbTrace"><stop stop-color="#75daff" stop-opacity="0"/><stop offset=".54" stop-color="#75daff"/><stop offset="1" stop-color="#63ecd0"/></linearGradient>
        </defs>
        <path d="M0 0h246v88H0z" fill="url(#sbDots)" stroke="none"/>
        <g stroke="url(#sbTrace)">
          <path d="M0 15h62c29 0 25 29 55 29h12m21 0h13c22 0 20-29 45-29h21M0 44h118m42 0h53M0 73h49c36 0 29-29 62-29m51 0c23 0 21 29 46 29h21"/>
        </g>
        <g fill="#183544"><circle cx="62" cy="15" r="3"/><circle cx="36" cy="44" r="3"/><circle cx="49" cy="73" r="3"/></g>
        <circle cx="137" cy="44" r="26" stroke-opacity=".2"/>
        <circle cx="137" cy="44" r="19" fill="#1d4351"/>
        <path d="M129 44h16m-6-6 6 6-6 6" stroke-width="2"/>
        <g stroke="#61dfc0" fill="#244b50"><circle cx="229" cy="15" r="4"/><circle cx="213" cy="44" r="4"/><circle cx="229" cy="73" r="4"/></g>
      </svg>
      <div class="line wrap">
        <h2 id="runState" role="status">读取中…</h2>
        <span id="coreVersion"></span>
        <span class="ipv6">IPv6 <span id="ipv6State">—</span></span>
      </div>
      <p id="modeState">—</p>
    </div>
    <div class="metrics">
      <div>
        <span class="line"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="M2 12h5l3-9 4 18 3-9h5"/></svg>当前连接</span>
        <strong id="connections">—</strong>
      </div>
      <div>
        <span class="line"><svg viewBox="0 0 24 24" aria-hidden="true"><rect x="5" y="5" width="14" height="14" rx="2"/><path d="M9 2v3m6-3v3M9 19v3m6-3v3M2 9h3m-3 6h3M19 9h3m-3 6h3M9 9h6v6H9z"/></svg>内存占用</span>
        <strong id="memory">—</strong> <small id="memoryUnit" hidden>MiB</small>
      </div>
      <div>
        <span class="line"><svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 7v5l3 2"/></svg>运行时间</span>
        <strong id="uptime">—</strong>
      </div>
      <button type="button" id="scopeToggle" aria-controls="scopeState" aria-expanded="false" onclick="sbToggleScope();">
        <span class="line"><svg viewBox="0 0 24 24" aria-hidden="true"><rect x="9" y="2" width="6" height="6" rx="1"/><path d="M12 8v4M5 16v-4h14v4"/><rect x="2" y="16" width="6" height="6" rx="1"/><rect x="16" y="16" width="6" height="6" rx="1"/></svg>接管范围</span>
        <strong id="scopeCount">—</strong> <small>项</small>
        <svg class="chevron" viewBox="0 0 24 24" aria-hidden="true"><path d="m6 9 6 6 6-6"/></svg>
      </button>
    </div>
    <div id="scopeState" hidden></div>
  </section>
  <div id="errorRow" role="alert" style="display:none"><b>错误</b> <span id="errorState"></span></div>

  <nav id="sbTabs" role="tablist" aria-label="插件功能" onkeydown="sbTabKey(event);">
    <button type="button" role="tab" id="sb-tab-groups" aria-selected="true" aria-controls="sb-groups" onclick="sbShowTab(this);">
      <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 6h4c6 0 2 12 8 12M6 18h3c6 0 3-12 9-12M15 3l3 3-3 3m0 6 3 3-3 3"/></svg>策略组
    </button>
    <button type="button" role="tab" id="sb-tab-devices" aria-selected="false" aria-controls="sb-devices" tabindex="-1" onclick="sbShowTab(this);">
      <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 16H3a1 1 0 0 1-1-1V5a1 1 0 0 1 1-1h15a1 1 0 0 1 1 1v2M9 16v4m-3 0h6"/><rect x="15" y="10" width="7" height="11" rx="1.5"/></svg>接管设备
    </button>
    <button type="button" role="tab" id="sb-tab-settings" aria-selected="false" aria-controls="sb-settings" tabindex="-1" onclick="sbShowTab(this);">
      <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M3 7h3m5 0h10M3 17h10m5 0h3"/><circle cx="8.5" cy="7" r="2.5"/><circle cx="15.5" cy="17" r="2.5"/></svg>运行设置
    </button>
    <button type="button" role="tab" id="sb-tab-config" aria-selected="false" aria-controls="sb-config" tabindex="-1" onclick="sbShowTab(this);">
      <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 3h9l5 5v13H5zM14 3v6h5M9 13h6M9 17h4"/></svg>配置管理
    </button>
    <button type="button" role="tab" id="sb-tab-logs" aria-selected="false" aria-controls="sb-logs" tabindex="-1" onclick="sbShowTab(this);">
      <svg viewBox="0 0 24 24" aria-hidden="true"><rect x="2" y="4" width="20" height="16" rx="2"/><path d="m6 9 3 3-3 3m6 0h5"/></svg>日志
    </button>
  </nav>

  <section id="sb-groups" role="tabpanel" aria-labelledby="sb-tab-groups">
    <div class="panel" id="groupList" hidden>
      <table class="data" aria-label="策略组">
        <thead><tr><th>策略组</th><th>当前节点</th><th>延迟</th><th>操作</th></tr></thead>
        <tbody id="groupTable"></tbody>
      </table>
    </div>
    <div class="panel empty" id="groupEmpty">
      <p id="groupMessage">正在读取策略组…</p>
      <button type="button" onclick="sbShowTab(el('sb-tab-config'));">查看配置</button>
    </div>
    <div class="line between wrap footnote"><span>选择节点后自动提交，无需应用设置。</span><span id="sampleTime"></span></div>
  </section>

  <section id="sb-devices" role="tabpanel" aria-labelledby="sb-tab-devices" hidden>
    <div class="line between wrap toolbar">
      <div class="line"><h2>局域网设备</h2><span id="clientCount" class="tag"></span><span id="choiceCount"></span></div>
      <label class="search">
        <svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="10" cy="10" r="6.8"/><path d="m15 15 6 6"/></svg>
        <input id="clientSearch" type="search" aria-label="搜索设备" placeholder="搜索名称、IP 或 MAC" oninput="sbFilterClients();" />
      </label>
    </div>
    <div class="panel device-list">
      <table class="data" aria-label="接管设备">
        <thead><tr><th>设备名称</th><th>IP 地址</th><th>MAC 地址</th></tr></thead>
        <tbody id="clientTable"></tbody>
      </table>
      <div id="clientEmpty" class="empty">正在读取设备…</div>
    </div>
    <label class="line manual">手动添加
      <input id="singbox_extra" type="text" maxlength="1000" class="grow" placeholder="IPv4、IPv6 或 MAC 地址，用空格分隔" oninput="updateClientWarning();" />
    </label>
    <div class="panel">
      <label class="option">
        <span>接管 IPv6<small>开启后同时接管 IPv6 流量与 DNS。关闭时，IPv6 流量可绕过代理。</small></span>
        <input id="singbox_ipv6" type="checkbox" role="switch" onchange="updateClientWarning();updateOverrideControls();" />
      </label>
      <label class="option">
        <span>代理路由器<small>接管路由器本机发出的流量。</small></span>
        <input id="singbox_self" type="checkbox" role="switch" />
      </label>
    </div>
    <div id="clientWarn" role="status" style="display:none"></div>
  </section>

  <section id="sb-settings" role="tabpanel" aria-labelledby="sb-tab-settings" hidden>
    <h2>分流与 DNS</h2>
    <div class="panel">
      <label class="option">
        <span>运行模式<small id="routeModeHint"></small></span>
        <select id="ovr_route_mode" disabled onchange="markOverrideDirty();updateOverrideHints();">
          <option value="rule" selected>规则分流</option>
          <option value="direct">全部直连</option>
          <option value="global">全部代理</option>
        </select>
      </label>
      <label class="option">
        <span>DNS 解析<small id="dnsStrategyHint"></small></span>
        <select id="ovr_ipv6_strategy" disabled onchange="onDnsStrategyChange();">
          <option value="all_ipv4">仅 IPv4</option>
          <option value="ipv4_only">代理仅 IPv4，直连双栈</option>
          <option value="prefer_ipv4" selected>双栈优先 IPv4</option>
          <option value="prefer_ipv6">双栈优先 IPv6</option>
        </select>
      </label>
      <label class="option">
        <span>大陆 IP 直连<small>大陆真实 IP 的 TCP 和 UDP 流量直连。全部代理模式也生效。<br>53 端口和 Fake-IP 保持原有处理方式。已有连接可能需要重连。</small></span>
        <input id="singbox_cn_bypass" type="checkbox" role="switch" />
      </label>
      <label class="option">
        <span>阻止 QUIC<small>在代理路由上拒绝 QUIC 和 UDP 443 流量。直连不受影响。</small></span>
        <input id="ovr_block_quic" type="checkbox" role="switch" checked disabled onchange="markOverrideDirty();" />
      </label>
    </div>
    <h2>网络与排障</h2>
    <div class="panel">
      <label class="option">
        <span>局域网代理<small>在局域网 IP 上提供 HTTP 和 SOCKS5 代理。用户名和密码都留空时，设备可免认证使用。<br>关闭局域网代理并应用设置后，插件会清除认证信息。端口恢复为 7890。</small></span>
        <input id="ovr_mixed_enable" type="checkbox" role="switch" disabled onchange="markMixedDirty();updateOverrideControls();" />
      </label>
      <div id="mixedDetails" style="display:none">
        <label>端口<input id="ovr_mixed_port" type="text" inputmode="numeric" maxlength="5" value="7890" disabled oninput="markMixedDirty();" /></label>
        <label>用户名<input id="ovr_mixed_user" type="text" maxlength="64" placeholder="可选" autocomplete="off" disabled oninput="markMixedDirty();updateOverrideControls();" /></label>
        <label>密码<input id="ovr_mixed_pass" type="password" maxlength="64" placeholder="可选" autocomplete="new-password" disabled oninput="markMixedDirty();" /></label>
        <label class="line"><input id="ovr_mixed_clear_auth" type="checkbox" disabled onchange="markMixedDirty();updateOverrideControls();" />清除认证</label>
      </div>
      <label class="option">
        <span>UDP 默认接收缓冲区 <span id="rmemState"></span><small>此值影响路由器新建的 UDP 套接字。修改后会重启运行中的 sing-box。选择「系统默认」可恢复原值。</small></span>
        <select id="singbox_rmem">
          <option value="system">系统默认</option>
          <option value="512k">512 KiB</option>
          <option value="1m">1 MiB</option>
          <option value="2m">2 MiB</option>
          <option value="4m">4 MiB</option>
        </select>
      </label>
      <label class="option">
        <span>日志级别<small id="logLevelHint"></small></span>
        <select id="ovr_log_level" disabled onchange="markOverrideDirty();updateOverrideHints();">
          <option value="error">仅错误 · error</option>
          <option value="warn" selected>警告 · warn</option>
          <option value="info">连接记录 · info</option>
          <option value="debug">调试 · debug</option>
        </select>
      </label>
    </div>
  </section>

  <section id="sb-config" role="tabpanel" aria-labelledby="sb-tab-config" hidden>
    <h2>配置文件</h2>
    <div class="panel">
      <div class="option">
        <span>当前配置<small id="configState">—</small></span>
      </div>
      <div class="field">
        <div class="line">
          <input id="configFile" class="grow" aria-label="选择 JSON 配置文件" type="file" accept=".json,application/json" />
          <button id="uploadBtn" type="button" onclick="uploadConfig();">上传配置</button>
        </div>
        <small>此处只上传 JSON 配置。若使用本地规则集，请先用 push.sh 推送配置和规则集。</small>
        <div id="uploadState" role="status"></div>
      </div>
    </div>
    <h2>Clash API</h2>
    <div class="panel">
      <div class="field">
        <div class="line">
          <label for="apiLink">面板链接</label>
          <input id="apiLink" type="text" readonly class="grow" onclick="this.select();" />
          <button type="button" id="copyBtn" disabled onclick="copyLink();">复制</button>
        </div>
      </div>
      <div class="field">
        <div class="line">
          <label for="apiSecret">API secret</label>
          <input id="apiSecret" type="password" maxlength="64" class="grow" placeholder="输入新密钥，8 至 64 位" autocomplete="new-password" />
          <button type="button" onclick="saveSecret();">保存</button>
        </div>
        <small>页面不显示当前密钥。请在面板中手动输入密钥。插件启用时，保存会重启 sing-box。</small>
        <div id="apiNote" role="status"></div>
      </div>
    </div>
    <h2>版本更新</h2>
    <div class="panel field">
      <div class="line wrap">
        <span class="grow" id="envState">—</span>
        <button type="button" onclick="checkUpdate();">检查更新</button>
        <input id="upgradeBtn" type="button" value="升级" style="display:none" onclick="upgradeSingbox();" />
      </div>
      <div id="updateNote" role="status"></div>
    </div>
  </section>

  <section id="sb-logs" role="tabpanel" aria-labelledby="sb-tab-logs" hidden>
    <div class="line between toolbar">
      <h2>事件日志</h2><button type="button" onclick="refreshLog();">刷新日志</button>
    </div>
    <pre id="events" tabindex="0" aria-label="事件日志">正在读取事件日志…</pre>
    <h2>运行日志</h2>
    <pre id="log" tabindex="0" aria-label="运行日志">正在读取运行日志…</pre>
  </section>
  <div class="line controls">
    <label class="line enable"><input id="singbox_enable" type="checkbox" role="switch" />启用代理</label>
    <button type="button" class="plain" onclick="restartSingbox();">
      <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 2v10M6 5.5a9 9 0 1 0 12 0"/></svg>重启服务
    </button>
    <span class="grow" id="sbPending" role="status" hidden>修改待应用</span>
    <div class="line actions">
      <button type="button" class="plain" aria-label="刷新" title="刷新状态、设备、策略组和日志" onclick="refreshAll();">
        <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M20 4v6h-6M4 20v-6h6M4.5 9a8 8 0 0 1 15.3 1M19.5 15a8 8 0 0 1-15.3-1"/></svg><span>刷新</span>
      </button>
      <button type="button" id="openPanelBtn" onclick="openPanel();" disabled>
        <span id="panelLabel">打开面板</span>
        <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M13 4h7v7M20 4 10 14M9 5H5a1 1 0 0 0-1 1v13a1 1 0 0 0 1 1h13a1 1 0 0 0 1-1v-4"/></svg>
      </button>
    </div>
    <button type="button" class="apply" onclick="applySettings();">
      <svg viewBox="0 0 24 24" aria-hidden="true"><path d="m4 12 5 5L20 6"/></svg>应用设置
    </button>
  </div>
  <div id="actionNote" role="status"></div>
</main>
</td></tr></tbody></table>
</td></tr></table>
</td></tr>
</table>
<div id="footer"></div>
<form id="applyForm" method="post" action="/start_apply.htm" target="hidden_frame">
<input type="hidden" name="current_page" id="current_page" value="" /><input type="hidden" name="next_page" id="next_page" value="" />
<input type="hidden" name="action_mode" value="apply" /><input type="hidden" name="action_script" id="action_script" value="restart_singbox" />
<input type="hidden" name="action_wait" id="action_wait" value="8" /><input type="hidden" name="amng_custom" id="amng_custom" value="" />
</form><iframe name="hidden_frame" id="hidden_frame" style="display:none"></iframe>
</body></html>
