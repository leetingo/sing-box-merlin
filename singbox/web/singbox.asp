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
function sbFitName(label) {
  if (!label.clientHeight) return;
  var parent = label.parentElement;
  var details = parent.localName === "summary" ? parent.parentElement : null;
  if (details && details.open) return;
  if (label.scrollHeight <= label.clientHeight + 1) {
    if (details) details.replaceWith(label);
    return;
  }
  if (details) return;
  details = make("details");
  var summary = make("summary");
  summary.title = label.textContent;
  label.replaceWith(details);
  details.appendChild(summary);
  summary.appendChild(label);
  details.ontoggle = function () { if (!details.open) sbFitName(label); };
}
// 隐藏的标签页没有可测量的宽度。等名称可见后，再按实际行高判断。
var sbNameObserver = window.ResizeObserver && new window.ResizeObserver(function (entries) {
  window.requestAnimationFrame(function () {
    entries.forEach(function (entry) { sbFitName(entry.target); });
  });
});
function nameField(tag, value, cls) {
  if (!sbNameObserver) return make(tag, value, cls);
  var field = make(tag, undefined, cls);
  var label = make("span", value, "name-text");
  field.appendChild(label);
  sbNameObserver.observe(label);
  return field;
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
  if (/^(singbox_|ovr_)/.test(input.id) || el("clientTable").contains(input) || el("flowInfo").contains(input)) {
    el("sbPending").hidden = false;
  }
}
function sbToggleScope() {
  var panel = el("scopeState");
  panel.hidden = !panel.hidden;
  el("scopeToggle").setAttribute("aria-expanded", String(!panel.hidden));
}
function showScope(clients, includeRouter) {
  var items = (clients || "").split(/[\s,]+/).filter(Boolean);
  if (includeRouter) items.push("路由器");
  text("scopeCount", items.length);
  var panel = el("scopeState");
  if (!items.length) { panel.textContent = "未选择设备或路由器"; return; }
  // 相同的采样不能打断用户选择或复制地址。
  if (panel.textContent === items.join(" ")) return;
  panel.textContent = "";
  items.forEach(function (item, index) {
    panel.append(index ? " " : "", make("span", item));
  });
}

var sbCloseWindow;
function sbInitWindow() {
  var dialog = el("sbWindow");
  if (typeof dialog.showModal !== "function" || !window.CSS ||
      !window.CSS.supports("container-type:inline-size") || !window.CSS.supports("selector(:has(*))")) return;
  var panel = el("sb");
  var host = panel.parentElement;
  var button = el("sbExpand");
  var nativeViewport = document.querySelector('meta[name="viewport"]');
  var viewport = nativeViewport || document.createElement("meta");
  if (!nativeViewport) viewport.name = "viewport";
  var content = viewport.getAttribute("content");
  var nativeWidth, visibleWidth, scrollLeft, scrollTop;

  function setExpanded(expanded) {
    button.setAttribute("aria-expanded", String(expanded));
    button.title = expanded ? "收起面板" : "展开面板";
    button.setAttribute("aria-label", button.title);
    button.focus({preventScroll:true});
  }
  function expand() {
    // 梅林菜单使用固定宽度。只有展开的插件面板需要设备宽度。
    if (!nativeWidth) {
      nativeWidth = window.innerWidth;
      visibleWidth = window.visualViewport ? window.visualViewport.width : nativeWidth;
      scrollLeft = window.scrollX;
      scrollTop = window.scrollY;
    }
    viewport.content = "width=device-width, initial-scale=1";
    if (!nativeViewport) document.head.appendChild(viewport);
    dialog.appendChild(panel);
    dialog.showModal();
    setExpanded(true);
  }
  function collapse() {
    if (!dialog.open) return;
    // 用户可能在展开后旋转屏幕。按当前屏宽还原原来的可见范围。
    var scale = window.innerWidth / visibleWidth;
    dialog.close();
    host.appendChild(panel);
    // Chrome 直接删除临时标签后仍会沿用设备宽度。
    viewport.content = "width=" + nativeWidth + ", initial-scale=" + scale;
    window.requestAnimationFrame(function () {
      if (dialog.open) return;
      nativeWidth = null;
      viewport.content = content || "";
      if (!nativeViewport) viewport.remove();
      else if (content === null) viewport.removeAttribute("content");
    });
    setExpanded(false);
    window.scrollTo(scrollLeft, scrollTop);
  }
  button.hidden = false;
  button.onclick = function () { if (dialog.open) collapse(); else expand(); };
  dialog.oncancel = function (event) { event.preventDefault(); collapse(); };
  dialog.onclick = function (event) { if (event.target === dialog) collapse(); };
  return collapse;
}

function initial() {
  show_menu();
  sbCloseWindow = sbInitWindow();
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
  window.setInterval(sbRefreshStatus, 5000);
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
    window.setTimeout(sbRefreshStatus, 3000);
  }).fail(function () { setApiNote("提交失败，请重试。"); });
}
function openPanel() { var v = el("apiLink").value; if (v) window.open(v, "_blank", "noopener"); }
function setApiNote(msg) { text("apiNote", msg); }
function refreshAll() { sbRefreshStatus(); refreshClients(); refreshProxies(); refreshLog(); refreshUpload(); }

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
  if (sbCloseWindow) sbCloseWindow();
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
function showUptime(s) {
  var output = el("uptime");
  if (!(s >= 0)) { output.textContent = "—"; return; }
  output.textContent = "";
  var d = Math.floor(s / 86400), h = Math.floor(s % 86400 / 3600), m = Math.floor(s % 3600 / 60);
  if (d) output.append(make("strong", d), make("small", "天"), " ");
  if (h) output.append(make("strong", h), make("small", "时"), " ");
  output.append(make("strong", s < 60 ? "<1" : m), make("small", "分"));
}
function sbRefreshStatus() {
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
    showScope(s.clients, s.self === "1");
    text("sampleTime", sampled ? "采样 " + sampled.split(" ").pop() : "");
    el("sampleTime").dateTime = sampled.replace(" ", "T");
    el("sampleTime").title = sampled;
    el("sampleTime").setAttribute("aria-label", sampled ? "采样时间 " + sampled : "");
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
    sbFlows.update(s);
    text("connections", s.running && s.flows !== null ? s.connections : "—");
    text("memory", s.running ? Math.round(s.rss_kb / 1024) : "—");
    el("memoryUnit").hidden = !s.running;
    showUptime(s.running ? s.uptime_s : -1);
    text("configState", s.config.sha256 ? (s.config.mtime + " · " + Math.round(s.config.size / 1024) + " KiB · SHA-256 " + s.config.sha256.slice(0, 8) + "…") : "未上传");
    el("configState").title = s.config.sha256 || "";
    text("groupHint", !s.config.sha256 ? "请先上传 JSON 配置，再启用代理。" :
      s.enabled !== "1" ? "打开下方的「启用代理」，再点击「应用设置」。" :
      !s.running ? "服务未运行。请在「日志」中查看启动结果。" : "请检查配置文件中是否有策略组。");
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
    sbFlows.update(null);
    text("runState", "无法读取状态");
    el("runState").className = "bad";
  });
}

// ------------------------------------------------------------ 设备
function sbSvg(tag, attrs) {
  var node = document.createElementNS("http://www.w3.org/2000/svg", tag);
  Object.keys(attrs).forEach(function (key) { node.setAttribute(key, attrs[key]); });
  return node;
}
var sbGlyphs = {
  laptop: "M4 16V5h16v11M2 17h20l-2 3H4zM10 17h4",
  phone: "M8 2h8q2 0 2 2v16q0 2-2 2H8q-2 0-2-2V4q0-2 2-2ZM10 19h4",
  tablet: "M6 2h12q2 0 2 2v16q0 2-2 2H6q-2 0-2-2V4q0-2 2-2ZM11 19h2",
  tv: "M2 5h20v13H2zM9 18l-3 3m9-3 3 3",
  desktop: "M2 4h20v13H2zM12 17v4m-5 0h10",
  nas: "M4 3h16v18H4zM4 12h16M8 7.5h4m-4 9h4m4-9h.1m-.1 9h.1",
  game: "M8 6h8c3 0 4 2 5 6l1 5c.5 3-2 4-4 2l-3-3H9l-3 3c-2 2-4.5 1-4-2l1-5c1-4 2-6 5-6ZM6 11h4m-2-2v4m7-1h.1m2.4-2h.1",
  speaker: "M5 2h14v20H5zM12 10a4 4 0 1 0 .01 0M11 6h2",
  printer: "M6 8V3h12v5M6 17H2V8h20v9h-4M6 14h12v7H6zM17 11h1",
  camera: "M4 6h16v12H4zM12 9a3 3 0 1 0 .01 0M8 21h8m-4-3v3",
  router: "M4 13h16q2 0 2 2v4q0 1-1 1H3q-1 0-1-1v-4q0-2 2-2ZM5 13V4m14 9V4M6 16.5h1m3 0h1",
  device: "M3 4h18v12H3zM8 20h8m-4-4v4M7 8h.1m3 0h.1"
};
function sbDeviceKind(name) {
  if (/ipad|tablet|(?:^|[\W_])pad\b|平板/i.test(name)) return "tablet";
  if (/apple[\s_-]*tv|smart[\s_-]*tv|(?:^|[\W_])tv(?:[\W_]|$)|电视|盒子|chromecast/i.test(name)) return "tv";
  if (/iphone|pixel|galaxy|android|redmi|oneplus|手机/i.test(name)) return "phone";
  if (/macbook|thinkpad|laptop|notebook|笔记本/i.test(name)) return "laptop";
  if (/synology|qnap|(?:^|[\W_])nas(?:[\W_\d]|$)|diskstation|存储|群晖/i.test(name)) return "nas";
  if (/xbox|playstation|nintendo|(?:^|[\W_])ps[345]|游戏机/i.test(name)) return "game";
  if (/homepod|sonos|speaker|音响|音箱/i.test(name)) return "speaker";
  if (/print|打印机/i.test(name)) return "printer";
  if (/camera|webcam|摄像/i.test(name)) return "camera";
  if (/router|openwrt|路由器/i.test(name)) return "router";
  if (/imac|mac[\s_-]*(?:mini|studio)|desk(?:top|mini)|(?:^|[\W_])pc(?:[\W_]|$)|台式/i.test(name)) return "desktop";
  return "device";
}
function sbDeviceIcon(name) {
  var kind = sbDeviceKind(name);
  var svg = sbSvg("svg", {viewBox:"0 0 24 24", "class":"device-icon", "data-kind":kind, "aria-hidden":"true"});
  svg.appendChild(sbSvg("path", {d:sbGlyphs[kind]}));
  return svg;
}
function sbAddressChoice(name, type, value, chosen) {
  var label = make("label", undefined, "address");
  label.setAttribute("data-kind", type);
  var box = make("input");
  box.setAttribute("aria-label", name + " 的 " + type + " 地址 " + value);
  box.type = "checkbox";
  box.value = value;
  box.checked = chosen.indexOf(value) >= 0;
  box.onchange = function () {
    // 同一 MAC 可能出现在多行。提交时只读取设备表。
    el("sb").querySelectorAll(".address input").forEach(function (other) {
      if (other.value === value) other.checked = box.checked;
    });
    updateClientWarning();
  };
  label.append(box, make("span", value));
  return label;
}
function sbFilterClients() {
  if (!clientsLoaded) return;
  var search = el("clientSearch");
  var query = search.value.trim().toLowerCase();
  var exact = query && search.getAttribute("data-ip") === query;
  if (!exact) search.setAttribute("data-ip", "");
  var rows = el("clientTable").rows;
  var count = 0;
  for (var i = 0; i < rows.length; i++) {
    rows[i].hidden = exact ? rows[i].dataset.ip !== query : rows[i].textContent.toLowerCase().indexOf(query) < 0;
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
    function pick(value, type, name) {
      var td = document.createElement("td");
      if (!value) { td.textContent = "—"; return td; }
      known.push(value);
      td.appendChild(sbAddressChoice(name, type, value, chosen));
      return td;
    }
    var body = el("clientTable");
    while (body.firstChild) body.removeChild(body.firstChild);
    list.forEach(function (c) {
      var tr = document.createElement("tr");
      tr.dataset.ip = (c.ip || "").toLowerCase();
      var mac = validMac((c.mac || "").toLowerCase()) ? c.mac.toLowerCase() : "";
      var name = c.name || "未命名设备";
      var cell = make("td");
      var identity = make("div", undefined, "device-name");
      identity.append(sbDeviceIcon(name), nameField("div", name, "grow"));
      cell.appendChild(identity);
      tr.append(cell, pick(c.ip, "IP", name), pick(mac, "MAC", name));
      body.appendChild(tr);
    });
    el("singbox_extra").value = chosen.filter(function (ip) { return known.indexOf(ip) < 0; }).join(" ");
    clientsLoaded = true;
    sbFilterClients();
    sbFlows.redraw();
    updateClientWarning();
  }).fail(function () {
    if (clientsLoaded) setNote("设备列表刷新失败，已保留当前选择");
    else text("clientEmpty", "无法读取设备列表。请刷新重试。");
  });
}

// ------------------------------------------------------------ 连接流向
var sbFlowRules = {
  ruleset:"规则集", domain:"域名规则", private:"私有地址", ip:"IP 规则", source:"来源规则",
  port:"端口规则", protocol:"协议规则", final:"默认路由", compound:"组合规则", other:"其他规则"
};
function sbFlowSource(ip) {
  if (ip === "router") return {name:"路由器", sub:"本机"};
  if (!ip) return {name:"其他来源", sub:"未识别"};
  var client = lastClients.find(function (item) { return item.ip === ip; });
  return {name:client && client.name || "未命名设备", sub:ip, client:client};
}
function sbFlowColumns(rows) {
  var columns = [[], [], []];
  // 每一位对应本页的一条路径。两列相邻项有共同路径时才连线。
  function add(col, key, name, sub, row, i) {
    var item = columns[col].find(function (v) { return v.key === key; });
    if (!item) {
      item = {key:key, name:name, sub:sub, count:0, mask:0};
      columns[col].push(item);
    }
    item.count += row.count;
    item.mask |= 1 << i;
  }
  rows.forEach(function (r, i) {
    var src = sbFlowSource(r.source);
    var rule = sbFlowRules[r.rule] || sbFlowRules.other;
    add(0, r.source, src.name, src.sub, r, i);
    add(1, JSON.stringify([r.rule, r.group]), r.group || rule, r.group ? rule : "", r, i);
    add(2, r.node, r.node, "", r, i);
  });
  return columns;
}
var sbFlows = (function () {
  var flows = [], total = 0, page = 0, pageSize = 6, signature = "", selected = "";
  function highlight(mask) {
    var items = el("flowMap").querySelectorAll("[data-mask]");
    for (var i = 0; i < items.length; i++) {
      items[i].classList.toggle("dim", !!mask && !(items[i].dataset.mask & mask));
    }
  }
  function showDetails(key, rows) {
    selected = key;
    var info = el("flowInfo");
    info.textContent = "";
    var match = null;
    el("flowMap").querySelectorAll("button").forEach(function (b) {
      var active = b.dataset.key === key;
      b.setAttribute("aria-pressed", String(active));
      if (active) match = b;
    });
    info.hidden = !match;
    highlight(match && match.dataset.mask);
    if (!match) { selected = ""; return; }
    rows.forEach(function (r, i) {
      if (!(match.dataset.mask & (1 << i))) return;
      var src = sbFlowSource(r.source);
      var source = match.dataset.source && src.client && src.client.name ? src.name : src.name + " " + src.sub;
      var parts = [source, sbFlowRules[r.rule] || sbFlowRules.other];
      if (r.group) parts.push(r.group);
      parts.push(r.node);
      var line = make("div", undefined, "line between");
      var path = make("span", undefined, "flow-steps");
      parts.forEach(function (part, index) {
        path.appendChild(make("span", (index ? " → " : "") + part));
      });
      line.append(path, make("span", r.count + " 条"));
      info.appendChild(line);
    });
    if (match.dataset.source) {
      var src = sbFlowSource(match.dataset.source);
      if (src.client) {
        var controls = make("div", undefined, "flow-choices");
        var chosen = collectClients();
        var mac = (src.client.mac || "").toLowerCase();
        controls.append(make("span", "接管"), sbAddressChoice(src.name, "IP", src.client.ip, chosen));
        if (validMac(mac)) controls.appendChild(sbAddressChoice(src.name, "MAC", mac, chosen));
        var jump = make("button", "查看设备", "plain");
        jump.type = "button";
        jump.onclick = function () {
          sbShowTab(el("sb-tab-devices"));
          el("clientSearch").value = src.client.ip;
          el("clientSearch").setAttribute("data-ip", src.client.ip.toLowerCase());
          sbFilterClients();
          el("clientSearch").select();
        };
        controls.appendChild(jump);
        info.appendChild(controls);
      }
    }
  }
  function column(items, col, rows) {
    var list = make("div", undefined, "flow-col");
    items.forEach(function (item, i) {
      var b = make("button", undefined, "flow-item");
      b.type = "button";
      b.dataset.key = col + ":" + item.key;
      b.dataset.mask = item.mask;
      if (col === 0) {
        b.dataset.source = item.key;
        b.appendChild(sbDeviceIcon(item.name));
      }
      if (col === 1) b.dataset.route = i;
      var labels = make("span", undefined, "flow-label");
      var sub = col === 2 ? item.count + " 条连接" : item.sub;
      labels.appendChild(make("strong", item.name));
      if (sub) labels.appendChild(make("small", sub));
      b.appendChild(labels);
      b.title = [item.name, item.sub, item.count + " 条连接"].filter(Boolean).join(" · ");
      b.setAttribute("aria-label", b.title);
      b.onclick = function () { showDetails(selected === b.dataset.key ? "" : b.dataset.key, rows); };
      b.onmouseenter = b.onfocus = function () { if (!selected) highlight(item.mask); };
      b.onmouseleave = b.onblur = function () { if (!selected) highlight(0); };
      list.appendChild(b);
    });
    return list;
  }
  function wires(from, to, side, height) {
    var svg = sbSvg("svg", {viewBox:"0 0 100 " + height, preserveAspectRatio:"none", "aria-hidden":"true"});
    from.forEach(function (a, i) {
      to.forEach(function (b, j) {
        var mask = a.mask & b.mask;
        if (!mask) return;
        var route = side ? i : j;
        var group = sbSvg("g", {"data-mask":mask, "data-route":route});
        var y1 = (i + .5) * height / from.length;
        var y2 = (j + .5) * height / to.length;
        var d = "M0 " + y1 + " C46 " + y1 + " 54 " + y2 + " 100 " + y2;
        var pulse = sbSvg("path", {d:d, pathLength:100, "class":"pulse"});
        pulse.style.animationDelay = -(route * .72 + (side ? 1.6 : 0)) + "s";
        group.append(sbSvg("path", {d:d, "class":"track"}), pulse);
        svg.appendChild(group);
      });
    });
    return svg;
  }
  function draw() {
    var panel = el("flowPanel");
    panel.hidden = !flows.length;
    if (panel.hidden) { signature = selected = ""; page = 0; return; }
    var pages = Math.ceil(flows.length / pageSize);
    page = Math.min(pages - 1, page);
    var rows = flows.slice(page * pageSize, (page + 1) * pageSize);
    var count = rows.reduce(function (sum, row) { return sum + row.count; }, 0);
    text("flowCount", (count === total ? count : count + " / " + total) + " 条连接");
    el("flowPages").hidden = pages < 2;
    el("flowPrev").disabled = page === 0;
    el("flowNext").disabled = page === pages - 1;
    text("flowPage", (page + 1) + " / " + pages);
    var key = JSON.stringify(rows.map(function (r) { return [r, sbFlowSource(r.source).client]; }));
    if (key === signature) return;
    signature = key;
    var cols = sbFlowColumns(rows);
    var map = el("flowMap");
    var height = Math.max(cols[0].length, cols[1].length, cols[2].length) * 52;
    map.textContent = "";
    map.style.height = height + "px";
    map.append(column(cols[0], 0, rows), wires(cols[0], cols[1], 0, height),
      column(cols[1], 1, rows), wires(cols[1], cols[2], 1, height), column(cols[2], 2, rows));
    showDetails(selected, rows);
  }
  return {
    update:function (s) {
      flows = s && s.running && Array.isArray(s.flows) ? s.flows : [];
      total = s && s.connections;
      draw();
    },
    redraw:draw,
    step:function (delta) { page += delta; selected = ""; draw(); },
    toggle:function () {
      var body = el("flowBody");
      body.hidden = !body.hidden;
      el("flowToggle").setAttribute("aria-expanded", String(!body.hidden));
      el("flowControls").hidden = body.hidden;
    },
    pause:function () {
      var paused = el("flowMap").classList.toggle("paused");
      var b = el("flowPause");
      b.title = paused ? "播放流向动画" : "暂停流向动画";
      b.setAttribute("aria-pressed", String(paused));
    }
  };
})();


// ------------------------------------------------------------ 策略组
function b64utf8(str) { return btoa(unescape(encodeURIComponent(str))); }
function delayText(ms) { return ms === null || ms === undefined ? "—" : (ms === 0 ? "<1 ms" : ms + " ms"); }
function nodeDelay(group, name) {
  var ms = group.delay && group.delay[name];
  return Number.isFinite(ms) && ms >= 0 ? ms : null;
}
function refreshProxies() {
  $.getJSON(EXT + "proxies.json?_=" + Date.now()).done(function (groups) {
    var body = el("groupTable");
    while (body.firstChild) body.removeChild(body.firstChild);
    el("groupList").hidden = !groups.length;
    el("groupEmpty").hidden = !!groups.length;
    text("groupMessage", "暂无策略组");
    el("groupHint").hidden = false;
    el("groupConfig").hidden = false;
    el("groupRetry").hidden = true;
    // 各行共用同一刻度。未测速的节点不参与比较。
    var longest = groups.reduce(function (max, g) { return Math.max(max, nodeDelay(g, g.now) || 0); }, 0);
    groups.forEach(function (g) {
      var tr = document.createElement("tr");
      var title = nameField("th", g.name, "group-name");
      title.scope = "row";
      var manual = g.type === "Selector";
      tr.appendChild(title);
      tr.appendChild(make("td", manual ? "手动" : (g.type === "URLTest" ? "自动" : g.type), "method"));
      var cell = make("td", undefined, "node");
      var ms = nodeDelay(g, g.now);
      var delay = make("td", delayText(ms), "delay");
      if (ms !== null && longest) {
        delay.classList.add("measured");
        delay.style.setProperty("--length", ms * 100 / longest + "%");
        delay.title = "当前节点延迟，最长 " + longest + " ms";
      }
      if (manual) {
        var picker = make("div", undefined, "picker");
        var sel = document.createElement("select");
        sel.setAttribute("aria-label", g.name + " 的节点");
        g.all.forEach(function (name) {
          var o = document.createElement("option");
          o.value = name; o.textContent = name === g.now ? name : name + "  " + delayText(nodeDelay(g, name));
          if (name === g.now) o.selected = true;
          sel.appendChild(o);
        });
        sel.disabled = !g.all.length;
        sel.title = g.now;
        sel.onchange = function () {
          sel.disabled = true;
          sel.title = sel.value;
          delay.textContent = "—";
          delay.classList.remove("measured");
          delay.style.removeProperty("--length");
          delay.title = "";
          postAction("restart_singboxsel", { singbox_sel: b64utf8(JSON.stringify({ g: g.name, n: sel.value })) })
            .done(function () { setNote("已提交切换请求，" + g.name + " → " + sel.value); })
            .fail(function () { setNote("节点切换请求提交失败"); })
            .always(function () { window.setTimeout(refreshProxies, 2000); });
        };
        picker.appendChild(sel);
        cell.appendChild(picker);
      } else {
        cell.appendChild(nameField("div", g.now || "—", "auto-node"));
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
    text("groupMessage", "无法读取策略组");
    el("groupHint").hidden = true;
    el("groupConfig").hidden = true;
    el("groupRetry").hidden = false;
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
      if (total > 400) throw new Error("配置超过 400 块上传上限。请使用 push.sh 推送。");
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
      sbRefreshStatus();
    }).catch(function (e) {
      text("uploadState", "失败：" + e.message);
      el("uploadState").className = "bad";
    }).then(function () { btn.disabled = false; });
  };
  reader.readAsArrayBuffer(file);
}
</script>
<style type="text/css">
#sb {
  --paper:#191b1e; --field:#23262b; --hover:#2a2e33; --line:#32363b; --edge:#454950;
  --ink:#f5f5f4; --soft:#c3c6ca; --muted:#9fa5ad; --accent:#ff9659;
  --good:#83d4a8; --warn:#ffc17c; --bad:#ff968d; --gutter:28px;
  --mono:"SFMono-Regular",Menlo,Consolas,"Liberation Mono",monospace;
  margin:0 4px 8px; border-radius:10px;
  color:var(--ink); background:var(--paper); color-scheme:dark;
  font:400 14px/1.5 -apple-system,BlinkMacSystemFont,"Segoe UI","PingFang SC","Microsoft YaHei",sans-serif;
  -webkit-text-size-adjust:100%; text-size-adjust:100%;
  font-variant-numeric:tabular-nums; text-align:left; text-shadow:none; overflow-wrap:anywhere
}
#sb, #sb * {box-sizing:border-box}
#sb .sb-body {padding:0 var(--gutter)}
#sb [hidden] {display:none !important}
#sb :is(#coreVersion,#actionNote,#uploadState,#apiNote,#updateNote):empty {display:none}
#sb :is(h1,h2,p,pre,button,input,select) {margin:0; padding:0; text-shadow:none; letter-spacing:normal}
#sb h2 {font-size:15px; font-weight:600}
#sb svg {
  width:16px; height:16px; flex:none; fill:none; stroke:currentColor;
  stroke-width:1.6; stroke-linecap:round; stroke-linejoin:round
}
#sb .line, #sb .option, #sb .mast, #sb .identity, #sb .tabbar, #sb .sync, #sb .controls {
  display:flex; align-items:center; gap:12px
}
#sb .between, #sb .option, #sb .mast, #sb .tabbar {justify-content:space-between}
#sb .wrap {flex-wrap:wrap}
#sb .grow {flex:1; min-width:0}
#sb :is(button,input,select) {
  min-width:0; max-width:100%; color:inherit; font:inherit; font-size:13px; box-shadow:none
}
#sb :is(button,input[type="button"]) {
  display:inline-flex; align-items:center; justify-content:center; gap:6px;
  border:1px solid var(--edge); border-radius:5px; background:var(--field); color:var(--ink);
  cursor:pointer; font-weight:500; padding:6px 13px; min-height:34px; white-space:nowrap
}
#sb button.plain, #sb button.test-btn {background:transparent; border-color:transparent; color:var(--soft); padding:5px 9px}
#sb :is(button,input[type="button"]):enabled:hover {background:var(--hover); color:white}
#sb :focus-visible {outline:2px solid var(--accent); outline-offset:2px}
#sb :is(button,input,select):disabled {cursor:not-allowed; opacity:.6}
#sb select, #sb input:is([type="text"],[type="search"],[type="password"]) {
  background:var(--field); border:1px solid var(--edge); border-radius:5px; padding:6px 10px; height:36px
}
#sb select {cursor:pointer; text-overflow:ellipsis}
#sb input::placeholder {color:var(--muted); opacity:1}
#sb input[type="checkbox"] {cursor:pointer; accent-color:var(--accent); width:16px; height:16px; flex:none}
#sb input[role="switch"] {
  appearance:none; -webkit-appearance:none; display:flex; align-items:center; width:34px; height:20px;
  border-radius:12px; background:#464b53; border:1px solid #696e76; padding:2px
}
#sb input[role="switch"]::before {content:""; width:14px; height:14px; border-radius:50%; background:#fff}
#sb input[role="switch"]:checked {background:var(--accent); border-color:var(--accent)}
#sb input[role="switch"]:checked::before {transform:translateX(14px); background:var(--paper)}
@media (prefers-reduced-motion:no-preference) {
  #sb input[role="switch"]::before {transition:transform .14s ease-out}
  #sb button, #sb select, #sb input[role="switch"] {transition:background-color .14s, border-color .14s, color .14s}
}
#sb .good {color:var(--good)}
#sb .bad {color:var(--bad)}
#sb .warn, #sb #updateNote, #sb #apiNote {color:var(--warn)}

#sb .mast {padding:23px 0 22px; border-bottom:1px solid var(--line)}
#sb .identity {gap:9px; margin-right:auto}
#sb .identity svg {width:26px; height:30px; fill:var(--accent); stroke:none}
#sb h1 {display:none; font-size:25px; font-weight:650; letter-spacing:-1px; line-height:1.15}
#sb #coreVersion {font:12px var(--mono); color:var(--muted)}
#sb #runState {display:flex; align-items:center; gap:7px; font-size:19px; font-weight:600}
#sb #runState:not(.good,.bad) {color:var(--muted)}
#sb #runState::before {content:""; width:7px; height:7px; background:currentColor; border-radius:50%}
#sb #sbExpand {width:34px; padding:0}
#sb #sbExpand svg {width:19px; height:19px}
#sb #sbExpand[aria-expanded=false] .collapse, #sb #sbExpand[aria-expanded=true] .expand {display:none}
#sb .metrics {display:grid; grid-template-columns:23% 24% 35% 18%; padding:24px 0 16px}
#sb .metrics > *, #sb #scopeToggle {
  display:block; min-width:0; padding:0; border:none; text-align:left; background:transparent; color:var(--ink)
}
#sb .metrics span {display:block; font-size:13px; color:var(--muted); font-weight:400; margin-bottom:6px}
#sb .metrics strong {font-weight:500; font-size:30px; line-height:36px; letter-spacing:-.8px}
#sb .metrics #uptime {font-size:30px; line-height:36px; font-weight:500; letter-spacing:-.4px}
#sb .metrics small {font-weight:400; font-size:13px; line-height:1.5; margin-left:6px; color:var(--soft)}
#sb #uptime small {margin-left:4px}
#sb #scopeToggle svg {vertical-align:middle; margin-left:8px; color:var(--muted)}
#sb #scopeToggle:hover :is(span,svg) {color:var(--accent)}
#sb #scopeToggle[aria-expanded="true"] svg {transform:rotate(180deg)}
#sb #scopeState:not([hidden]) {
  display:grid; grid-template-columns:repeat(auto-fit,minmax(172px,1fr)); gap:2px 16px;
  max-height:140px; overflow:auto; padding:12px 16px; margin-bottom:12px;
  background:var(--field); color:var(--soft); font:13px/1.9 var(--mono)
}
#sb .details {display:flex; justify-content:space-between; flex-wrap:wrap; gap:6px; font-size:12px; color:var(--muted)}
#sb #ipv6State.good {color:var(--soft)}
#sb #errorRow, #sb #clientWarn {margin-top:14px; padding:10px 14px; font-size:13px}
#sb #errorRow {color:var(--bad); background:#382526}
#sb #errorRow b {margin-right:8px}
#sb #clientWarn {background:#392e24; color:var(--warn)}
#sb #actionNote {font-size:13px; color:var(--soft); max-height:60px; overflow:auto}
#sb .tabbar {border-bottom:1px solid var(--edge); margin-top:16px}
#sb #sbTabs {display:flex; gap:30px; margin-bottom:-1px}
#sb #sbTabs button {
  background:none; border:0; border-bottom:2px solid transparent; border-radius:0; color:var(--muted);
  padding:14px 0; font-size:14px
}
#sb #sbTabs button:hover {color:var(--ink)}
#sb #sbTabs button[aria-selected="true"] {border-color:var(--accent); color:var(--ink); font-weight:600}
#sb .sync {font-size:12px; color:var(--muted); gap:5px}
#sb .sync button {padding:8px}
#sb .sync svg {width:17px; height:17px}
#sb [role="tabpanel"] {padding:8px 0 20px}

#sb .data {width:100%; table-layout:fixed; border-spacing:0; color:var(--ink); font:inherit}
#sb .data :is(thead,tbody) {line-height:1.5; background:none; text-align:left}
#sb .data :is(th,td) {padding:10px 12px 10px 0; text-align:left; vertical-align:middle; font-weight:400}
#sb .data thead th {
  position:sticky; top:0; z-index:1; background:var(--paper); color:var(--muted);
  font-size:12px; font-weight:400; padding-block:12px
}
#sb .data tbody :is(th,td) {border-top:1px solid var(--line)}
#sb .data tbody tr:hover {background:#ffffff06}
#sb .data :is(th,td):last-child {padding-right:0}
#sb #groupList, #sb .device-list {max-height:420px; overflow:auto; scrollbar-width:thin; scrollbar-color:var(--edge) transparent}
#sb #groupList thead th:first-child {width:23%}
#sb #groupList thead th:nth-child(2) {width:10%}
#sb #groupList thead th:nth-child(3) {padding-left:11px}
#sb #groupList thead th:nth-child(4) {width:25%; text-align:right}
#sb #groupList thead th:last-child {width:68px; text-align:right; padding-right:10px}
#sb #groupList td:last-child {text-align:right}
#sb .data .group-name {font-weight:500; height:57px}
#sb .method {color:var(--muted); font-size:13px}
#sb .data .node {padding-right:18px}
#sb .auto-node {padding:6px 11px}
#sb .data summary {
  position:relative; padding-left:14px; list-style:none; cursor:pointer; overflow-wrap:anywhere
}
#sb .data summary::-webkit-details-marker {display:none}
#sb .data summary::before {content:"▸"; position:absolute; left:0; top:0; color:var(--muted)}
#sb .data details[open] summary::before {content:"▾"}
#sb .data .name-text {
  display:-webkit-box; -webkit-box-orient:vertical; -webkit-line-clamp:2; overflow:hidden; overflow-wrap:anywhere
}
#sb .data details[open] .name-text {display:block; -webkit-line-clamp:unset; overflow:visible}
#sb .data summary:focus-visible {outline-offset:-1px}
#sb .picker {position:relative}
#sb .picker::after {
  content:""; position:absolute; top:13px; right:14px; width:6px; height:6px;
  border-right:1.5px solid var(--soft); border-bottom:1.5px solid var(--soft);
  transform:rotate(45deg); pointer-events:none
}
#sb .picker select {
  appearance:none; -webkit-appearance:none; width:100%; font-size:14px; padding-right:30px; border-color:transparent
}
#sb .picker select:enabled:hover {background:var(--hover); border-color:var(--edge)}
#sb .data .delay {font:13px var(--mono); text-align:right; position:relative; white-space:nowrap}
#sb .delay.measured::before, #sb .delay.measured::after {
  content:""; position:absolute; top:calc(50% - 1px); left:16px; height:3px;
  width:calc(100% - 104px); background:var(--line)
}
#sb .delay.measured::after {background:var(--accent); clip-path:inset(0 calc(100% - var(--length, 0%)) 0 0)}
#sb button.test-btn {font-size:13px; min-height:32px; font-weight:400; color:var(--ink); border-color:var(--line)}
#sb button.test-btn:enabled:hover {color:var(--accent); border-color:var(--edge)}
#sb .empty {padding:56px 0; text-align:center; color:var(--soft)}
#sb .empty h2 {color:var(--ink); margin-bottom:8px}
#sb .empty button {margin-top:16px}
#sb .footnote {margin-top:10px; font-size:12px; color:var(--muted)}
#sb #groupList[hidden] ~ .footnote {display:none}

#sb #flowPanel {padding:6px 0 14px; border-bottom:1px solid var(--edge)}
#sb .flow-bar {color:var(--muted); font-size:12px; margin:2px 0 7px; flex-wrap:wrap}
#sb .flow-bar .line {gap:8px}
#sb #flowToggle {padding:4px 0; color:var(--ink); font-size:15px; font-weight:600; flex:none}
#sb #flowControls {margin-left:auto}
#sb #flowToggle svg {color:var(--muted)}
#sb #flowToggle[aria-expanded="false"] svg {transform:rotate(-90deg)}
#sb #flowControls, #sb #flowPages {gap:2px}
#sb #flowControls button {width:32px; padding:4px}
#sb #flowPause svg {width:15px; height:15px; stroke-width:2.6}
#sb #flowPause[aria-pressed="false"] path + path, #sb #flowPause[aria-pressed="true"] path:first-child {display:none}
#sb .flow-grid {display:grid; grid-template-columns:23% 17% 20% 20% 20%}
#sb .flow-head {color:var(--muted); font-size:12px; margin-bottom:4px}
#sb .flow-head span:nth-child(2) {grid-column:3; text-align:center}
#sb .flow-head span:last-child {grid-column:5; padding-left:18px}
#sb .flow-col {display:grid; grid-auto-rows:1fr; min-width:0; align-items:center}
#sb button.flow-item {
  width:100%; padding:3px 10px 3px 0; background:transparent; border:0; text-align:left; gap:11px;
  justify-content:flex-start; min-height:44px; -webkit-tap-highlight-color:transparent
}
#sb .flow-label {min-width:0; line-height:1.45}
#sb .flow-label > * {display:block; overflow:hidden; text-overflow:ellipsis}
#sb .flow-label strong {font-size:14px; font-weight:500}
#sb .flow-label small {font-size:12px; color:var(--muted); font-weight:400}
#sb .flow-col:first-child small {font:11.5px/1.5 var(--mono)}
#sb .flow-col:first-child .device-icon {color:var(--soft)}
#sb .flow-col:nth-child(3) button {text-align:center; justify-content:center; color:var(--route); padding-inline:5px}
#sb .flow-col:last-child button {padding:3px 0 3px 18px}
#sb button.flow-item[aria-pressed="true"] {background:var(--field)}
#sb .flow-col:first-child button[aria-pressed="true"] {box-shadow:-6px 0 var(--field)}
#sb .flow-col:first-child button[aria-pressed="true"] .device-icon {color:var(--accent)}
#sb [data-route="0"] {--route:var(--accent)}
#sb [data-route="1"] {--route:#8dbdff}
#sb [data-route="2"] {--route:#76d8b4}
#sb [data-route="3"] {--route:#c3a5ff}
#sb [data-route="4"] {--route:#f0cc74}
#sb [data-route="5"] {--route:#ff9aae}
#sb #flowMap svg:not(.device-icon) {width:100%; height:100%; min-width:0; stroke:none; pointer-events:none}
#sb #flowMap g path {stroke:var(--route)}
#sb .track {stroke-width:1.5; opacity:.56; vector-effect:non-scaling-stroke}
#sb .pulse {
  stroke-width:3.6; stroke-dasharray:3 200; animation:sb-flow 3.2s linear infinite;
  filter:drop-shadow(0 0 2px var(--route))
}
#sb .paused .pulse {animation-play-state:paused}
#sb #flowMap .dim {opacity:.4}
#sb #flowMap g.dim {opacity:.2}
#sb #flowInfo {margin-top:10px; font-size:12px; color:var(--soft); border-top:1px solid var(--line); padding-top:10px}
#sb #flowInfo .line {padding:3px 0}
#sb #flowInfo .line > span:last-child {white-space:nowrap; flex:none; color:var(--ink)}
#sb .flow-steps {display:flex; flex-wrap:wrap; min-width:0}
#sb .flow-steps > span {white-space:pre-wrap; max-width:100%}
#sb .flow-choices {display:flex; align-items:center; flex-wrap:wrap; gap:4px 20px; margin-top:8px}
#sb .flow-choices > span {color:var(--muted)}
#sb .flow-choices button.plain {color:var(--accent); margin-left:auto; padding:4px 0}
@keyframes sb-flow {
  0% {stroke-dashoffset:8}
  50%, 100% {stroke-dashoffset:-104}
}
@media (prefers-reduced-motion:reduce) {
  #sb #flowPause, #sb .pulse {display:none; animation:none}
}
@container sb-window (max-width:620px) {
  #sb .flow-choices {display:grid; grid-template-columns:auto 1fr auto; gap:0 12px}
  #sb .flow-choices label {grid-column:2}
  #sb .flow-choices button {grid-column:3; grid-row:1}
  #sb .flow-grid {grid-template-columns:31% 12% 20% 13% 24%}
  #sb .flow-bar, #sb .flow-bar .line {gap:4px}
  #sb #flowControls button {width:28px}
  #sb button.flow-item {padding-right:3px; gap:5px}
  #sb .flow-col:first-child .device-icon {width:16px; height:16px}
  #sb .flow-col:first-child small {font-size:10px}
  #sb .flow-label strong {font-size:12px}
  #sb .flow-label small {font-size:11px}
  #sb .flow-col:last-child button, #sb .flow-head span:last-child {padding-left:8px}
}
@container sb-window (max-width:480px) {
  #sb .flow-col:first-child button {position:relative; display:block}
  #sb .flow-col:first-child .device-icon {position:absolute; left:0; top:5px}
  #sb .flow-col:first-child strong {padding-left:20px; margin-bottom:3px}
}
@container sb-window (max-width:365px) {
  #sb .flow-bar {font-size:11px}
  #sb #flowToggle {gap:2px; font-size:14px}
  #sb .flow-col:first-child button {display:flex; flex-direction:column; align-items:flex-start; gap:0; padding:0}
  #sb .flow-col:first-child .device-icon {position:static; height:14px; width:14px}
  #sb .flow-col:first-child .flow-label {max-width:100%}
  #sb .flow-col:first-child strong {padding:0; margin:0}
}

#sb .toolbar {margin:12px 0 4px}
#sb .search {position:relative}
#sb .search svg {position:absolute; left:12px; top:10px; color:var(--muted)}
#sb #clientSearch {width:238px; padding-left:36px}
#sb :is(#clientCount,#choiceCount,#rmemState) {color:var(--muted); font-size:12px}
#sb #clientCount {margin-left:-6px; font-family:var(--mono)}
#sb #choiceCount {border-left:1px solid var(--edge); padding-left:12px}
#sb .device-list {max-height:330px}
#sb .address {display:flex; align-items:center; gap:10px; min-height:30px; cursor:pointer; font:13px var(--mono)}
#sb .flow-choices .address {font-size:12px; gap:7px; min-height:34px}
#sb .flow-choices .address::before, #sb #clientTable label::before {
  content:attr(data-kind); width:24px; flex:none; font:11px var(--mono); color:var(--muted)
}
#sb #clientTable label::before {display:none}
#sb .address input {order:-1}
#sb #clientTable td {padding-block:6px}
#sb .device-name {display:flex; align-items:center; gap:11px; font-weight:500}
#sb svg.device-icon {width:21px; height:21px; color:var(--muted)}
#sb #clientTable tr:has(:checked) .device-icon {color:var(--accent)}
#sb .address:hover {color:var(--ink)}
#sb .address:hover input {outline:1px solid var(--accent); outline-offset:2px}
#sb .address:has(:checked) {color:var(--accent)}
#sb .manual {margin:14px 0 6px; padding:16px 0; border-block:1px solid var(--line)}
#sb :is(#sb-settings,#sb-config):not([hidden]) {display:grid; grid-template-columns:120px minmax(0,1fr)}
#sb :is(#sb-settings,#sb-config) > h2 {padding:18px 8px 0 0}
#sb :is(#sb-settings,#sb-config) > h2:not(:first-child), #sb h2:not(:first-child) + .panel {
  border-top:1px solid var(--edge); margin-top:10px
}
#sb .panel > .option:not(:first-child) {border-top:1px solid var(--line)}
#sb :is(.option,.field) {padding:18px 0; gap:20px}
#sb .field + .field {padding-top:0}
#sb label.option {cursor:pointer}
#sb .option select {flex:none; width:188px}
#sb :is(.option,.field) small {display:block; margin-top:4px; color:var(--muted); font-size:12px; line-height:1.7}
#sb #mixedDetails {display:grid; grid-template-columns:78px 1fr 1fr auto; align-items:end; gap:14px; padding:0 0 16px; font-size:13px}
#sb #mixedDetails label {min-width:0}
#sb #mixedDetails input:not([type="checkbox"]) {width:100%; margin-top:6px}
#sb #mixedDetails .line {min-height:36px; gap:8px}
#sb #configState {margin-bottom:16px; font:13px/22px var(--mono); color:var(--soft)}
#sb .file {position:relative; display:flex; align-items:center; gap:12px; cursor:pointer}
#sb #configFile {position:absolute; inset:0; width:100%; height:100%; opacity:0; cursor:pointer}
#sb .file span:first-of-type {padding:6px 13px; background:var(--field); border:1px solid var(--edge); border-radius:5px; flex:none}
#sb .file:hover span:first-of-type {background:var(--hover)}
#sb .file:focus-within {outline:2px solid var(--accent); outline-offset:2px}
#sb #fileName {color:var(--soft); overflow:hidden; text-overflow:ellipsis; white-space:nowrap}
#sb #apiLink {font:13px var(--mono); text-overflow:ellipsis}
#sb .field .line label {width:74px; font-size:13px}
#sb .field button {min-width:84px}
#sb .field small {margin-top:10px}
#sb :is(#uploadState,#updateNote,#apiNote) {margin-top:8px; font-size:13px}
#sb pre + h2 {margin-top:24px}
#sb pre {
  background:#111315; color:var(--soft); padding:16px; margin-top:12px; border-radius:4px;
  min-height:100px; max-height:270px; overflow:auto; white-space:pre-wrap; overflow-wrap:anywhere;
  font:12px/1.85 var(--mono)
}
#sb .controls {
  flex:none; margin:0 var(--gutter); border-top:1px solid var(--edge); padding:18px 0 22px
}
#sb .enable {flex:none; cursor:pointer; gap:10px; margin-right:auto; font-size:13px}
#sb #sbPending {flex:none; font-size:12px; color:var(--warn)}
#sb button.apply {flex:none; background:var(--accent); border-color:var(--accent); color:#201912; font-weight:600; padding:8px 22px}
#sb button.apply:enabled:hover {background:#ffab79; color:#201912}

#sbWindow {
  container:sb-window / inline-size; width:min(956px,96vw); max-width:none;
  max-height:96vh; max-height:96dvh; overscroll-behavior:contain; color-scheme:dark;
  background:#191b1e; border:0; padding:0; border-radius:10px
}
#sbWindow::backdrop {background:#081018cc}
#sbWindow #sb {margin:0; display:flex; flex-direction:column; max-height:inherit}
#sbWindow .sb-body {overflow:auto}
#sbWindow #sb h1 {display:block}
#sbWindow #sb #runState {order:1; margin-left:10px; font-size:13px; font-weight:500}
html:has(#sbWindow[open]), body:has(#sbWindow[open]) {overflow:hidden}
@media (max-width:700px) {
  #sbWindow {width:100vw; max-height:100vh; max-height:100dvh; border-radius:0}
}
@container sb-window (max-width:740px) {
  #sb {--gutter:18px}
  #sb #sbTabs {gap:20px}
  #sb .metrics {grid-template-columns:21% 22% 38% 19%}
  #sb .metrics strong, #sb .metrics #uptime {font-size:25px}
  #sb :is(#sb-settings,#sb-config):not([hidden]) {grid-template-columns:minmax(0,1fr)}
  #sb :is(#sb-settings,#sb-config) > h2 {padding-top:16px}
  #sb h2:not(:first-child) + .panel {border-top:none; margin:0}
  #sb .delay.measured::before, #sb .delay.measured::after {left:6px; width:calc(100% - 86px)}
  #sb #clientTable label {font-size:12px}
}
@container sb-window (max-width:620px) {
  #sb .sb-body {display:grid; grid-template-columns:minmax(0,1fr) auto}
  #sb .sb-body > *, #sb .identity, #sb #sbTabs {grid-column:1 / -1}
  #sb .mast, #sb .tabbar {display:contents}
  #sb .identity {grid-row:1; margin-right:44px; padding:20px 0 12px}
  #sb .identity svg {width:23px; height:26px}
  #sb #sbExpand {grid-area:1/2; align-self:center; justify-self:end; margin-top:8px}
  #sb h1 {font-size:23px}
  #sbWindow #sb #runState {margin-left:auto}
  #sb .mast .line {grid-area:2/1; gap:12px}
  #sb .mast button {padding:5px 8px}
  #sb .mast button.plain {padding:5px 0}
  #sb .sync {grid-area:2/2; gap:2px}
  #sb .overview {border-top:1px solid var(--line); margin-top:16px}
  #sb .metrics {padding:16px 0}
  #sb .metrics span {margin-bottom:2px}
  #sb .metrics strong, #sb .metrics #uptime {font-size:23px; line-height:30px}
  #sb .metrics small {font-size:12px}
  #sb .details {gap:3px; line-height:1.7}
  #sb #sbTabs {justify-content:space-between; gap:0; margin:12px 0 0; border-bottom:1px solid var(--edge)}
  #sb #sbTabs button {margin-bottom:-1px; font-size:13px}
  #sb .toolbar {align-items:stretch; gap:10px; margin:10px 0 12px}
  #sb .search, #sb #clientSearch {width:100%}
  #sb #groupList, #sb .device-list {max-height:none; overflow:visible}
  #sb .data thead {position:absolute; clip-path:inset(50%); width:1px; height:1px; overflow:hidden}
  #sb .data tbody tr {display:grid; align-items:center; padding:10px 0; gap:8px 12px}
  #sb .data tbody tr + tr {border-top:1px solid var(--line)}
  #sb .data tbody tr :is(th,td) {padding:0; border:0; height:auto; min-width:0}
  #sb #groupTable tr {grid-template-columns:minmax(0,1fr) 66px auto}
  #sb #groupTable .group-name {grid-column:1 / 3; height:auto}
  #sb #groupTable .method {text-align:right; font-size:12px}
  #sb #groupTable .node, #sb #clientTable td {padding:0}
  #sb .data .delay {text-align:right; padding-bottom:7px}
  #sb .delay.measured::before, #sb .delay.measured::after {top:auto; bottom:0; left:0; width:100%; height:2px}
  #sb .auto-node {padding-left:0}
  #sb button.test-btn {min-height:36px}
  #sb #clientTable tr {grid-template-columns:minmax(0,1fr) minmax(194px,54%); gap:0 10px; padding:6px 0}
  #sb #clientTable td:first-child {grid-row:1 / 3}
  #sb #clientTable label {min-height:34px; gap:8px}
  #sb #clientTable label::before {display:block}
  #sb .device-name {gap:8px}
  #sb .manual {display:block; margin-top:8px; font-size:13px}
  #sb #singbox_extra {width:100%; margin-top:8px}
  #sb .option, #sb .field {gap:14px; padding:14px 0}
  #sb .option:has(select) {flex-direction:column; align-items:stretch; gap:10px}
  #sb .option select {width:100%}
  #sb #mixedDetails {grid-template-columns:1fr 1fr}
  #sb .field .line {gap:10px; flex-wrap:wrap}
  #sb .field .line label:not(.file) {width:100%}
  #sb .field button {min-width:60px}
  #sb #envState {min-width:100%}
  #sb .controls {flex-wrap:wrap; gap:8px; padding:12px 0}
  #sb #actionNote {width:100%; order:-1}
  #sb button.apply {padding:9px 14px}
}
@container sb-window (max-width:480px) {
  #sb .metrics {grid-template-columns:20% 22% 40% 18%}
  #sb .metrics span {font-size:12px}
  #sb .metrics strong, #sb .metrics #uptime {font-size:clamp(18px,5cqi,23px)}
  #sb .metrics small, #sb #uptime small {margin-left:2px; font-size:11px}
  #sb #scopeToggle svg {margin-left:4px}
  #sb .details {font-size:11px}
}
@container sb-window (max-width:360px) {
  #sb {--gutter:12px}
  #sb .device-name {align-items:flex-start; flex-direction:column; gap:3px; font-size:12px}
  #sb #coreVersion {display:none}
  #sb .sync {font-size:11px}
  #sb #sbTabs button {font-size:12px}
  #sb .metrics {grid-template-columns:60% 40%; row-gap:12px}
  #sb #uptime strong {font-size:20px}
  #sb .mast .line {gap:6px}
  #sb .mast button {font-size:12px}
}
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
<table width="760px" border="0" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTitle" id="FormTitle" style="table-layout:fixed">
<tbody><tr bgcolor="#4D595D"><td valign="top">
<div>&nbsp;</div>
<div class="formfonttitle">sing-box</div>
<div style="margin:10px 0 10px 5px;" class="splitLine"></div>
<main id="sb" lang="zh-CN" oninput="sbMarkPending(event.target);">
<div class="sb-body">
  <header class="mast">
    <div class="identity">
      <svg viewBox="0 0 32 36" aria-hidden="true">
        <path d="m16 0 15.6 9-5.2 3L16 6l-5.2 3 20.8 12v6L16 36 .4 27l5.2-3L16 30l5.2-3L.4 15V9z"/>
      </svg>
      <h1>sing-box</h1>
      <span id="runState" role="status">读取中…</span>
      <span id="coreVersion"></span>
    </div>
    <div class="line">
      <button type="button" class="plain" onclick="restartSingbox();">重启服务</button>
      <button type="button" id="openPanelBtn" onclick="openPanel();" disabled>
        <span id="panelLabel">打开面板</span>
        <svg viewBox="0 0 16 16" aria-hidden="true"><path d="M4 12l8-8M4.5 4H12v7.5"/></svg>
      </button>
    </div>
    <button type="button" id="sbExpand" class="plain" title="展开面板" aria-label="展开面板" aria-expanded="false" aria-controls="sbWindow" hidden>
      <svg viewBox="0 0 24 24" aria-hidden="true">
        <path class="expand" d="M9 4H4v5m11-5h5v5M4 15v5h5m11-5v5h-5"/>
        <path class="collapse" d="M4 9h5V4m6 0v5h5M4 15h5v5m6 0v-5h5"/>
      </svg>
    </button>
  </header>

  <section class="overview" aria-label="运行状态">
    <div class="metrics">
      <div><span>当前连接</span><strong id="connections">—</strong></div>
      <div><span>内存占用</span><strong id="memory">—</strong><small id="memoryUnit" hidden>MiB</small></div>
      <div><span>运行时间</span><div id="uptime">—</div></div>
      <button type="button" id="scopeToggle" aria-controls="scopeState" aria-expanded="false" onclick="sbToggleScope();">
        <span>接管范围</span><strong id="scopeCount">—</strong><small>项</small>
        <svg viewBox="0 0 16 16" aria-hidden="true"><path d="m3 6 5 5 5-5"/></svg>
      </button>
    </div>
    <div id="scopeState" tabindex="0" hidden></div>
    <div class="details">
      <span id="modeState">—</span>
      <span>IPv6 <span id="ipv6State">—</span></span>
    </div>
  </section>
  <div id="errorRow" role="alert" style="display:none"><b>错误</b> <span id="errorState"></span></div>

  <div class="tabbar">
    <nav id="sbTabs" role="tablist" aria-label="插件功能" onkeydown="sbTabKey(event);">
      <button type="button" role="tab" id="sb-tab-groups" aria-selected="true" aria-controls="sb-groups" onclick="sbShowTab(this);">策略组</button>
      <button type="button" role="tab" id="sb-tab-devices" aria-selected="false" aria-controls="sb-devices" tabindex="-1" onclick="sbShowTab(this);">接管设备</button>
      <button type="button" role="tab" id="sb-tab-settings" aria-selected="false" aria-controls="sb-settings" tabindex="-1" onclick="sbShowTab(this);">运行设置</button>
      <button type="button" role="tab" id="sb-tab-config" aria-selected="false" aria-controls="sb-config" tabindex="-1" onclick="sbShowTab(this);">配置管理</button>
      <button type="button" role="tab" id="sb-tab-logs" aria-selected="false" aria-controls="sb-logs" tabindex="-1" onclick="sbShowTab(this);">日志</button>
    </nav>
    <div class="sync">
      <time id="sampleTime"></time>
      <button type="button" class="plain" aria-label="刷新" title="刷新状态、设备、策略组和日志" onclick="refreshAll();">
        <svg viewBox="0 0 20 20" aria-hidden="true"><path d="M17 3v5h-5M3 17v-5h5M3.5 7a7 7 0 0 1 13-1l.5 2M3 12l.5 2a7 7 0 0 0 13-1"/></svg>
      </button>
    </div>
  </div>

  <section id="sb-groups" role="tabpanel" aria-labelledby="sb-tab-groups">
    <div id="flowPanel" hidden>
      <div class="line between flow-bar">
        <div class="line">
          <button type="button" id="flowToggle" class="plain" aria-expanded="true" aria-controls="flowBody" onclick="sbFlows.toggle();">
            连接流向<svg viewBox="0 0 24 24" aria-hidden="true"><path d="m6 9 6 6 6-6"/></svg>
          </button>
          <span id="flowCount" title="本页连接数和最近一次采样的总数。光点表示方向，速度不代表网速。"></span>
        </div>
        <div class="line" id="flowControls">
          <div class="line" id="flowPages" hidden>
            <button type="button" class="plain" id="flowPrev" aria-label="上一页流向" onclick="sbFlows.step(-1);"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="m14 6-6 6 6 6"/></svg></button>
            <span id="flowPage"></span>
            <button type="button" class="plain" id="flowNext" aria-label="下一页流向" onclick="sbFlows.step(1);"><svg viewBox="0 0 24 24" aria-hidden="true"><path d="m10 6 6 6-6 6"/></svg></button>
          </div>
          <button type="button" class="plain" id="flowPause" title="暂停流向动画" aria-label="暂停流向动画" aria-pressed="false" onclick="sbFlows.pause();">
            <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M8 5v14m8-14v14"/><path d="M6 4v16l13-8z"/></svg>
          </button>
        </div>
      </div>
      <div id="flowBody">
        <div class="flow-grid flow-head"><span>来源设备</span><span>命中规则</span><span>出站节点</span></div>
        <div id="flowMap" class="flow-grid" role="group" aria-label="最近一次采样的连接流向。选择设备、规则或节点查看路径。"></div>
        <div id="flowInfo" aria-live="polite" hidden></div>
      </div>
    </div>

    <div id="groupList" hidden>
      <table class="data" aria-label="策略组">
        <thead><tr><th>策略组</th><th>类型</th><th>当前节点</th><th>延迟</th><th>操作</th></tr></thead>
        <tbody id="groupTable"></tbody>
      </table>
    </div>
    <div class="empty" id="groupEmpty">
      <h2 id="groupMessage">正在读取策略组…</h2>
      <p id="groupHint" hidden></p>
      <button type="button" id="groupConfig" hidden onclick="sbShowTab(el('sb-tab-config'));">查看配置</button>
      <button type="button" id="groupRetry" hidden onclick="refreshProxies();">重试</button>
    </div>
    <p class="footnote">切换节点时自动提交，无需点击「应用设置」。</p>
  </section>

  <section id="sb-devices" role="tabpanel" aria-labelledby="sb-tab-devices" hidden>
    <div class="line between wrap toolbar">
      <div class="line"><h2>局域网设备</h2><span id="clientCount"></span><span id="choiceCount"></span></div>
      <label class="search">
        <svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="10" cy="10" r="6.8"/><path d="m15 15 6 6"/></svg>
        <input id="clientSearch" type="search" aria-label="搜索设备" placeholder="搜索名称、IP 或 MAC" oninput="sbFilterClients();" />
      </label>
    </div>
    <div class="device-list">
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
        <span>代理路由器<small>接管路由器自身发出的流量。</small></span>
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
        <span>局域网代理<small>在局域网提供 HTTP 和 SOCKS5 代理。用户名和密码都留空时免认证。<br>关闭后应用设置会清除认证信息，并将端口恢复为 7890。</small></span>
        <input id="ovr_mixed_enable" type="checkbox" role="switch" disabled onchange="markMixedDirty();updateOverrideControls();" />
      </label>
      <div id="mixedDetails" style="display:none">
        <label>端口<input id="ovr_mixed_port" type="text" inputmode="numeric" maxlength="5" value="7890" disabled oninput="markMixedDirty();" /></label>
        <label>用户名<input id="ovr_mixed_user" type="text" maxlength="64" placeholder="可选" autocomplete="off" disabled oninput="markMixedDirty();updateOverrideControls();" /></label>
        <label>密码<input id="ovr_mixed_pass" type="password" maxlength="64" placeholder="可选" autocomplete="new-password" disabled oninput="markMixedDirty();" /></label>
        <label class="line"><input id="ovr_mixed_clear_auth" type="checkbox" disabled onchange="markMixedDirty();updateOverrideControls();" />清除认证</label>
      </div>
      <label class="option">
        <span>UDP 默认接收缓冲区 <span id="rmemState"></span><small>设置影响新建的 UDP 套接字。选择「系统默认」可恢复原值。<br>修改后，插件会重启运行中的 sing-box。</small></span>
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
      <div class="field">
        <p id="configState">—</p>
        <div class="line">
          <label class="file grow">
            <input id="configFile" aria-label="选择 JSON 配置文件" type="file" accept=".json,application/json"
                   onchange="text('fileName', this.files.length ? this.files[0].name : '未选择文件');" />
            <span>选择文件</span><span id="fileName">未选择文件</span>
          </label>
          <button id="uploadBtn" type="button" onclick="uploadConfig();">上传配置</button>
        </div>
        <small>这里只能上传 JSON 文件。使用本地规则集时，请先用 <code>push.sh</code> 推送配置和规则集。</small>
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
        <small>页面不显示当前密钥。请在面板中手动输入密钥。代理启用时，保存会重启 sing-box。</small>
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
</div>

<div class="controls">
  <label class="line enable"><input id="singbox_enable" type="checkbox" role="switch" />启用代理</label>
  <span id="actionNote" role="status"></span>
  <span id="sbPending" role="status" hidden>修改待应用</span>
  <button type="button" class="apply" onclick="applySettings();">应用设置</button>
</div>
</main>
</td></tr></tbody></table>
</td></tr></table>
</td></tr>
</table>
<div id="footer"></div>
<dialog id="sbWindow" aria-label="sing-box"></dialog>
<form id="applyForm" method="post" action="/start_apply.htm" target="hidden_frame">
<input type="hidden" name="current_page" id="current_page" value="" /><input type="hidden" name="next_page" id="next_page" value="" />
<input type="hidden" name="action_mode" value="apply" /><input type="hidden" name="action_script" id="action_script" value="restart_singbox" />
<input type="hidden" name="action_wait" id="action_wait" value="8" /><input type="hidden" name="amng_custom" id="amng_custom" value="" />
</form><iframe name="hidden_frame" id="hidden_frame" style="display:none"></iframe>
</body></html>
