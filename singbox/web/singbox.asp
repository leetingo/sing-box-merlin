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
    rule: "按配置自动区分国内直连与海外代理（日常推荐）。",
    direct: "暂时关闭代理但保留日志与面板，方便排查是否为代理导致无法访问。",
    global: "sing-box 将接管的流量交给代理节点。局域网与 Tailscale 直连。"
  };
  var dnsHints = {
    all_ipv4: "经 sing-box 处理的所有 AAAA 查询（含国内）均返回空结果，未选设备不受影响；字面量 IPv6 不受 DNS 限制。",
    ipv4_only: "Fake-IP 规则只返回 IPv4 地址。其他 DNS 规则仍可返回 IPv6 地址。",
    prefer_ipv4: "国内和代理都解析双栈，双栈站点优先 IPv4。",
    prefer_ipv6: "国内和代理都解析双栈，双栈站点优先 IPv6。"
  };
  var logHints = {
    error: "仅记录错误，写入最少。",
    warn: "记录警告与错误（日常推荐）。",
    info: "记录每条连接与命中规则，适合排查分流。",
    debug: "输出完整调试日志，排障后建议切回警告。"
  };
  if (el("routeModeHint")) {
    el("routeModeHint").textContent = rmHints[el("ovr_route_mode").value] || "";
  }
  if (el("dnsStrategyHint")) {
    el("dnsStrategyHint").textContent = el("singbox_ipv6").checked
      ? (dnsHints[el("ovr_ipv6_strategy").value] || "")
      : "未勾选「接管 IPv6」时固定为仅 IPv4，避免向设备发放无法接管的 IPv6 地址。";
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
  if (!el("singbox_ipv6").checked) {
    warnEl.textContent = "";
    warnEl.style.display = "none";
    return "";
  }
  var ips = collectClients();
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
    var msg = "提示：已启用 IPv6 代理，按 IPv4/IPv6 选择的设备可能因缺少 MAC 或 SLAAC 临时地址轮换而漏过 IPv6 流量，建议勾选设备 MAC。";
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
  if (bad.length) { alert("格式错误：" + bad.join(", ")); return; }
  // 路由器 httpd 输出 custom_settings 时值只保留到第一个空格，所以用逗号分隔。
  var clientsStr = ips.join(",");
  if (clientsStr.length > 2999) { alert("设备列表超过 2999 字符上限"); return; }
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
    if (ovrRes.error) { alert(ovrRes.error); return; }
    submittedOvr = ovrRes.value;
    nextExtra.singbox_ovr = b64utf8(JSON.stringify(submittedOvr));
  }
  var nextSnapshot = snapshotWith(nextExtra);
  if (settingsSize(nextSnapshot) > 8000) {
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
  showLoading();
  el("applyForm").submit();
}
function restartSingbox() {
  postAction("restart_singboxrestart").always(function () { setNote("正在重启"); });
}
function setNote(msg) { text("actionNote", msg); }
function checkUpdate() {
  postAction("restart_singboxcheck").always(function () {
    text("updateNote", "正在检查，结果见事件日志");
    window.setTimeout(refreshAll, 5000);
  });
}
function upgradeSingbox() {
  var target = upgradeTarget;
  if (!target || !confirm("升级到 sing-box " + target + "？\n插件启用时会重启 sing-box，局域网流量中断几秒。")) return;
  postAction("restart_singboxupgrade").always(function () {
    text("updateNote", "正在升级到 " + target + "，结果见事件日志");
    window.setTimeout(refreshAll, 15000);
  });
}

// ------------------------------------------------------------ 状态
function fmtUptime(s) {
  if (!s) return "—";
  var d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
  return (d ? d + "天" : "") + (h ? h + "时" : "") + m + "分";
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
    text("scopeState", [s.clients, s.self === "1" ? "路由器" : ""].filter(Boolean).join(" ") || "无");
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
        var modeText = (modeMap[rm] || rm) + " · DNS " + ds + (s.override.mixed_enable ? " · 局域网代理 :" + s.override.mixed_port : " · 局域网代理已关");
        modeEl.textContent = modeText;
        modeEl.className = rm !== "rule" ? "warn" : "";
      }
    }
    text("perfState", s.running ? (s.connections + " 连接 · " + Math.round(s.rss_kb / 1024) + " MB · " + fmtUptime(s.uptime_s)) : "—");
    text("configState", s.config.sha256 ? (s.config.mtime + " · " + Math.round(s.config.size / 1024) + " KB · " + s.config.sha256.slice(0, 8)) : "未上传");
    if (s.api) {
      var host = s.api.url.replace(/^https?:\/\//, "").split(":");
      var link = s.api.ui
        ? s.api.url + "/ui/#/setup?hostname=" + encodeURIComponent(host[0]) + "&port=" + encodeURIComponent(host[1] || "")
        : s.api.url;
      el("apiLink").value = link;
    }
    upgradeTarget = s.singbox_latest && s.singbox_latest !== s.singbox_version ? s.singbox_latest : "";
    var upgrade = el("upgradeBtn");
    upgrade.value = "升级到 " + upgradeTarget;
    upgrade.style.display = upgradeTarget ? "" : "none";
    text("envState", "sing-box " + (s.singbox_version || "—") + (s.singbox_latest && !upgradeTarget ? "（已是最新）" : "") + " · 插件 " + s.version);
  }).fail(function () { text("runState", "无法读取状态"); });
}

// ------------------------------------------------------------ 设备
function refreshClients() {
  $.getJSON(EXT + "clients.json?_=" + Date.now()).done(function (list) {
    lastClients = list;
    var chosen = setting("singbox_clients", "").toLowerCase().split(/[\s,]+/).filter(Boolean);
    function pick(value) {
      var td = document.createElement("td");
      if (!value) return td;
      var label = document.createElement("label");
      var box = document.createElement("input");
      box.type = "checkbox"; box.value = value; box.checked = chosen.indexOf(value) >= 0;
      box.onchange = updateClientWarning;
      label.appendChild(box);
      label.appendChild(document.createTextNode(" " + value));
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
    var known = [];
    list.forEach(function (c) { known.push(c.ip); if (c.mac) known.push(c.mac.toLowerCase()); });
    el("singbox_extra").value = chosen.filter(function (ip) { return known.indexOf(ip) < 0; }).join(" ");
    clientsLoaded = true;
    updateClientWarning();
  });
}

// ------------------------------------------------------------ 策略组
function b64utf8(str) { return btoa(unescape(encodeURIComponent(str))); }
function delayText(ms) { return ms === null || ms === undefined ? "—" : (ms === 0 ? "<1 ms" : ms + " ms"); }
function refreshProxies() {
  $.getJSON(EXT + "proxies.json?_=" + Date.now()).done(function (groups) {
    var body = el("groupTable");
    while (body.firstChild) body.removeChild(body.firstChild);
    if (!groups.length) { var tr0 = document.createElement("tr"); var td = make("td", "无"); td.colSpan = 4; tr0.appendChild(td); body.appendChild(tr0); return; }
    groups.forEach(function (g) {
      var tr = document.createElement("tr");
      tr.appendChild(make("td", g.name));
      tr.appendChild(make("td", g.type === "Selector" ? "手动" : (g.type === "URLTest" ? "自动" : g.type)));
      var cell = document.createElement("td");
      if (g.type === "Selector") {
        var sel = document.createElement("select");
        sel.className = "input_option";
        sel.style.maxWidth = "100%";
        g.all.forEach(function (name) {
          var o = document.createElement("option");
          o.value = name; o.textContent = name + "  " + delayText(g.delay[name]);
          if (name === g.now) o.selected = true;
          sel.appendChild(o);
        });
        sel.onchange = function () {
          postAction("restart_singboxsel", { singbox_sel: b64utf8(JSON.stringify({ g: g.name, n: sel.value })) })
            .always(function () { setNote(g.name + " → " + sel.value); window.setTimeout(refreshProxies, 2000); });
        };
        cell.appendChild(sel);
      } else {
        cell.textContent = g.now + "  " + delayText(g.delay[g.now]);
      }
      tr.appendChild(cell);
      var tdBtn = document.createElement("td");
      var btn = document.createElement("input");
      btn.type = "button"; btn.className = "button_gen"; btn.value = "测速"; btn.style.width = "100%"; btn.style.minWidth = "0";
      btn.onclick = function () {
        postAction("restart_singboxdelay", { singbox_delay: b64utf8(g.name) })
          .always(function () { setNote(g.name + " 测速中"); window.setTimeout(refreshProxies, 15000); });
      };
      tdBtn.appendChild(btn); tr.appendChild(tdBtn);
      body.appendChild(tr);
    });
  });
}

// ------------------------------------------------------------ 日志
function refreshLog() {
  $.get(EXT + "log.htm?_=" + Date.now()).done(function (t) { text("log", t || "—"); });
  $.get(EXT + "events.htm?_=" + Date.now()).done(function (t) { text("events", t || "—"); });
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
.good{color:#2ecc71;font-weight:bold}.bad{color:#ff6b6b;font-weight:bold}.warn{color:#FFCC00;font-weight:bold}
.buttons{padding:10px 0;text-align:center}.buttons input{margin:0 4px}
pre.box{background:#111;color:#ddd;min-height:100px;max-height:260px;overflow:auto;white-space:pre-wrap;overflow-wrap:anywhere;padding:10px;margin:0;font:12px monospace}
/* 固定表格布局：列宽不随内容变化。自动布局下 Chrome 会把值列压到接近 0、把整页撑到屏幕宽。 */
#FormTitle{table-layout:fixed;width:760px !important;max-width:760px}
#FormTitle .FormTable{table-layout:fixed;width:100%}
#FormTitle .FormTable td{overflow-wrap:anywhere}
#clientTable td{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
table.devices{table-layout:fixed;width:100%}
.hint{color:#FFCC00;margin-left:6px}
.note{color:#b9c9d0;font-size:11px;margin-top:4px;line-height:1.4}
tr.subhdr td{background:#2d3940 !important;color:#9fc5d8;font-weight:bold;padding:5px 10px !important;font-size:12px}
.row{display:flex;align-items:center;gap:6px}.row .button_gen{margin:0;flex:none}.grow{flex:1;min-width:0;width:auto !important}
#clientTable td,#groupTable td{padding:3px 6px}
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

<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable" style="margin-top:8px;">
<colgroup><col style="width:150px" /><col /></colgroup>
<thead><tr><td colspan="2">状态</td></tr></thead>
<tr><th>运行</th><td id="runState">读取中…</td></tr>
<tr><th>IPv6</th><td id="ipv6State">—</td></tr>
<tr id="errorRow" style="display:none"><th>错误</th><td id="errorState" class="bad"></td></tr>
<tr><th>接管</th><td id="scopeState">—</td></tr>
<tr><th>模式</th><td id="modeState">—</td></tr>
<tr><th>资源</th><td id="perfState">—</td></tr>
<tr><th>配置</th><td id="configState">—</td></tr>
<tr><th>版本</th><td><div class="row"><span id="envState" class="grow">—</span>
<input class="button_gen" type="button" value="检查更新" onclick="checkUpdate();" />
<input id="upgradeBtn" class="button_gen" type="button" value="升级" style="display:none" onclick="upgradeSingbox();" /></div><div id="updateNote" class="hint"></div></td></tr>
<tr><th>面板链接</th><td><div class="row"><input id="apiLink" readonly class="input_32_table grow" onclick="this.select();" />
<input class="button_gen" type="button" value="复制" onclick="copyLink();" />
<input class="button_gen" type="button" value="打开" onclick="openPanel();" /></div></td></tr>
<tr><th>API secret</th><td><div class="row"><input id="apiSecret" type="password" maxlength="64" class="input_32_table grow" placeholder="输入新密钥" autocomplete="new-password" />
<input class="button_gen" type="button" value="保存" onclick="saveSecret();" /></div><div id="apiNote" class="hint">页面不显示当前密钥。请在面板中手动输入密钥。</div></td></tr>
</table>

<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable" style="margin-top:8px;">
<colgroup><col style="width:150px" /><col /></colgroup>
<thead><tr><td colspan="2">设置</td></tr></thead>
<tr class="subhdr"><td colspan="2">1. 流量接管</td></tr>
<tr><th>启用</th><td><label><input id="singbox_enable" type="checkbox" /> 启用 sing-box 透明代理</label></td></tr>
<tr><th>接管 IPv6</th><td><label><input id="singbox_ipv6" type="checkbox" onchange="updateClientWarning();updateOverrideControls();" /> 同时接管已选设备的 IPv6 流量与 IPv6 DNS</label><div class="note">路由器开启了 IPv6 时请勾选，否则已选设备的 IPv6 会直接绕过代理。</div></td></tr>
<tr><th>代理路由器</th><td><label><input id="singbox_self" type="checkbox" /> 接管路由器本机发出的流量</label></td></tr>
<tr><th>接管设备</th><td>
<table class="devices"><colgroup><col /><col style="width:150px" /><col style="width:170px" /></colgroup><thead><tr><td>名称</td><td>IP</td><td>MAC</td></tr></thead><tbody id="clientTable"></tbody></table>
</td></tr>
<tr><th>手动添加</th><td><input id="singbox_extra" maxlength="1000" class="input_32_table" placeholder="IPv4 / IPv6 / MAC，空格分隔" oninput="updateClientWarning();" /><div id="clientWarn" class="hint" style="display:none"></div></td></tr>
<tr class="subhdr"><td colspan="2">2. 分流与 DNS 解析</td></tr>
<tr><th>大陆 IP 直连</th><td><label><input id="singbox_cn_bypass" type="checkbox" /> 对大陆真实 IP 绕过 sing-box</label>
<div class="note">适用于接管范围内的 TCP 和 UDP 流量。全局模式也使用此规则。53 端口和 Fake-IP 保持原有处理方式。切换后已有 TCP 或 UDP 会话可能需要重连。</div></td></tr>
<tr><th>运行模式</th><td><select id="ovr_route_mode" class="input_option" disabled="disabled" onchange="markOverrideDirty();updateOverrideHints();">
<option value="rule" selected="selected">规则分流（默认）</option>
<option value="direct">全部直连（排障）</option>
<option value="global">全部代理</option>
</select><div id="routeModeHint" class="note"></div></td></tr>
<tr><th>DNS 解析</th><td><select id="ovr_ipv6_strategy" class="input_option" disabled="disabled" onchange="onDnsStrategyChange();">
<option value="all_ipv4">仅 IPv4（不解析任何 AAAA）</option>
<option value="ipv4_only">代理仅 IPv4，直连双栈</option>
<option value="prefer_ipv4" selected="selected">双栈 · 优先 IPv4（默认）</option>
<option value="prefer_ipv6">双栈 · 优先 IPv6</option>
</select><div id="dnsStrategyHint" class="note"></div></td></tr>
<tr><th>代理 QUIC</th><td><label><input id="ovr_block_quic" type="checkbox" checked="checked" disabled="disabled" onchange="markOverrideDirty();" /> 阻止代理流量走 QUIC（UDP 443）</label><div class="note">促使代理连接回退更稳定的 TCP/HTTP2；国内直连不受影响。</div></td></tr>
<tr class="subhdr"><td colspan="2">3. 辅助与排障</td></tr>
<tr><th><label for="singbox_rmem">UDP 默认接收缓冲区</label></th><td><select id="singbox_rmem" class="input_option">
<option value="system">系统默认</option>
<option value="512k">512 KiB</option>
<option value="1m">1 MiB</option>
<option value="2m">2 MiB</option>
<option value="4m">4 MiB</option>
</select> <span id="rmemState"></span>
<div class="note">路由器上新建的 UDP 套接字可继承此值。切换档位会重启运行中的 sing-box。选择「系统默认」可恢复插件调整前的值。</div></td></tr>
<tr><th>局域网代理</th><td>
<div><label><input id="ovr_mixed_enable" type="checkbox" disabled="disabled" onchange="markMixedDirty();updateOverrideControls();" /> 开启 HTTP / SOCKS5 入口</label></div>
<div class="note">默认关闭。开启后监听路由器局域网 IP。用户名和密码都留空时，局域网设备可免认证使用。</div>
<div id="mixedDetails" class="row" style="margin-top:6px">
<span style="flex:none">端口</span><input id="ovr_mixed_port" type="text" inputmode="numeric" maxlength="5" class="input_6_table" style="width:60px" value="7890" disabled="disabled" oninput="markMixedDirty();" />
<span style="flex:none">认证</span><input id="ovr_mixed_user" type="text" maxlength="64" class="input_15_table grow" placeholder="用户名（可空）" autocomplete="off" disabled="disabled" oninput="markMixedDirty();updateOverrideControls();" />
<input id="ovr_mixed_pass" type="password" maxlength="64" class="input_15_table grow" placeholder="密码（可空）" autocomplete="new-password" disabled="disabled" oninput="markMixedDirty();" />
<label style="flex:none"><input id="ovr_mixed_clear_auth" type="checkbox" disabled="disabled" onchange="markMixedDirty();updateOverrideControls();" /> 清除认证</label>
</div></td></tr>
<tr><th>日志级别</th><td><select id="ovr_log_level" class="input_option" disabled="disabled" onchange="markOverrideDirty();updateOverrideHints();">
<option value="error">仅错误 (error)</option>
<option value="warn" selected="selected">警告 · 默认 (warn)</option>
<option value="info">连接记录 (info)</option>
<option value="debug">调试 (debug)</option>
</select><div id="logLevelHint" class="note"></div></td></tr>
</table>
<div class="buttons">
<input class="button_gen" type="button" value="应用" onclick="applySettings();" />
<input class="button_gen" type="button" value="重启" onclick="restartSingbox();" />
<input class="button_gen" type="button" value="刷新" onclick="refreshAll();" />
<div id="actionNote" class="hint"></div>
</div>

<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable" style="margin-top:8px;">
<colgroup><col style="width:150px" /><col style="width:60px" /><col /><col style="width:100px" /></colgroup>
<thead><tr><td colspan="4">策略组</td></tr></thead>
<tbody id="groupTable"></tbody>
</table>

<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable" style="margin-top:8px;">
<colgroup><col style="width:150px" /><col /></colgroup>
<thead><tr><td colspan="2">配置</td></tr></thead>
<tr><th>上传</th><td><input id="configFile" type="file" accept=".json,application/json" />
<input id="uploadBtn" class="button_gen" type="button" value="上传" onclick="uploadConfig();" /></td></tr>
<tr><th>结果</th><td id="uploadState">—</td></tr>
</table>

<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable" style="margin-top:8px;">
<thead><tr><td>日志</td></tr></thead><tr><td><pre id="log" class="box"></pre></td></tr>
<thead><tr><td>事件</td></tr></thead><tr><td><pre id="events" class="box"></pre></td></tr>
</table>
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
