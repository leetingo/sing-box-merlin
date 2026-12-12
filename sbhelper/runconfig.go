package main

import (
	"errors"
	"fmt"
	"slices"
)

type RunParams struct {
	IPv6     bool
	DNS6NAT  bool
	LanIP    string
	Ports    Ports
	Secret   string
	UIDir    string
	Override Override
}

// sing-box 给自己的出站打这个标记。防火墙放行所有带 0xff0000 内标记的包，防止回环。
const routeDefaultMark = 0x20000

// route 动作里不属于匹配条件的字段，见 sing-box 文档 route/rule_action。
var routeActionKeys = []string{"action", "outbound", "override_address", "override_port", "network_strategy",
	"network_type", "fallback_network_type", "fallback_delay", "udp_disable_domain_unmapping", "udp_connect",
	"udp_timeout", "tls_fragment", "tls_fragment_fallback_delay", "tls_record_fragment"}

// buildRunConfig 把用户的 sing-box 配置投影成路由器上运行的配置：
// 插件提供透明代理、DNS 和局域网代理入站，接管 Clash API，再套用页面上的运行设置。
func buildRunConfig(cfg M, p RunParams) error {
	o := p.Override
	tproxy, dns, err := setInbounds(cfg, p)
	if err != nil {
		return err
	}

	route := child(cfg, "route")
	route["default_mark"] = routeDefaultMark
	// auto_detect_interface 会把出站绑到默认网卡，绕过路由器的策略路由；find_process 在路由器上查不到局域网进程。
	delete(route, "auto_detect_interface")
	delete(route, "find_process")

	rules := arr(route["rules"])
	switch o.RouteMode {
	case "direct":
		rules = nil
		route["final"] = directTag(cfg)
	case "global":
		proxy, err := proxyTag(cfg)
		if err != nil {
			return err
		}
		rules = []any{M{"ip_is_private": true, "action": "route", "outbound": directTag(cfg)}}
		route["final"] = proxy
	}
	rules = slices.DeleteFunc(slices.Clone(rules), func(r any) bool { return isQUICReject(obj(r)) })
	if o.BlockQUIC {
		rules = blockQUIC(rules, indexOutbounds(cfg), finalTag(cfg))
	}
	route["rules"] = append([]any{
		M{"inbound": tproxy, "action": "sniff"},
		M{"inbound": dns, "action": "hijack-dns"},
		M{"inbound": tproxy, "protocol": "dns", "action": "hijack-dns"},
	}, rules...)

	log := child(cfg, "log")
	log["level"] = o.LogLevel
	log["timestamp"] = true
	log["disabled"] = false

	exp := child(cfg, "experimental")
	cache := child(exp, "cache_file")
	cache["enabled"] = true
	// 重启后 Fake-IP 映射要保留，否则客户端缓存的 Fake-IP 失效。
	cache["store_fakeip"] = true
	api := child(exp, "clash_api")
	api["external_controller"] = fmt.Sprintf("%s:%d", p.LanIP, p.Ports.API)
	api["secret"] = p.Secret
	delete(api, "external_ui")
	if p.UIDir != "" {
		api["external_ui"] = p.UIDir
	}

	applyIPv6Strategy(cfg, p.IPv6, o.IPv6Strategy)
	return nil
}

// setInbounds 用插件的入站替换用户配置里的透明代理和局域网代理入站，返回透明代理与 DNS 入站的 tag。
func setInbounds(cfg M, p RunParams) (tproxy, dns []any, err error) {
	ins := []any{
		M{"type": "tproxy", "tag": "tproxy-in", "listen": "0.0.0.0", "listen_port": p.Ports.TProxy},
		M{"type": "direct", "tag": "dns-in", "listen": "0.0.0.0", "listen_port": p.Ports.DNS},
	}
	tproxy, dns = []any{"tproxy-in"}, []any{"dns-in"}
	if p.IPv6 {
		ins = append(ins, M{"type": "tproxy", "tag": "tproxy-in-v6", "listen": "::1", "listen_port": p.Ports.TProxy6})
		tproxy = append(tproxy, "tproxy-in-v6")
		if p.DNS6NAT {
			ins = append(ins, M{"type": "direct", "tag": "dns-in-v6", "listen": "::", "listen_port": p.Ports.DNS6})
			dns = append(dns, "dns-in-v6")
		}
	}
	if o := p.Override; o.MixedEnable {
		mixed := M{"type": "mixed", "tag": "mixed-in", "listen": p.LanIP, "listen_port": o.MixedPort}
		if o.MixedUser != "" {
			mixed["users"] = []any{M{"username": o.MixedUser, "password": o.MixedPass}}
		}
		ins = append(ins, mixed)
	}
	// 插件的 tag 即使本次没有注入也要从用户配置里去掉：防火墙按运行配置里有没有 dns-in-v6 选择 IPv6 DNS 劫持方式。
	for _, in := range arr(cfg["inbounds"]) {
		m := obj(in)
		if !slices.Contains([]string{"tun", "tproxy", "redirect", "mixed"}, str(m["type"])) &&
			!slices.Contains([]string{"tproxy-in", "tproxy-in-v6", "dns-in", "dns-in-v6", "mixed-in"}, str(m["tag"])) {
			ins = append(ins, in)
		}
	}
	// sing-box check 不检查端口冲突，冲突要到启动时才失败。
	// IPv6 入站的端口在 IPv6 关闭时也保留，否则之后开启 IPv6 才发现冲突。
	used := map[string]string{fmt.Sprint(p.Ports.API): "clash_api",
		fmt.Sprint(p.Ports.TProxy6): "tproxy-in-v6", fmt.Sprint(p.Ports.DNS6): "dns-in-v6"}
	for _, in := range ins {
		m := obj(in)
		if m["listen_port"] == nil {
			continue
		}
		port, tag := fmt.Sprint(m["listen_port"]), str(m["tag"])
		if other, dup := used[port]; dup && other != tag {
			return nil, nil, fmt.Errorf("入站 %s 与 %s 的端口 %s 冲突", tag, other, port)
		}
		used[port] = tag
	}
	cfg["inbounds"] = ins
	return tproxy, dns, nil
}

type outbounds map[string]M

func indexOutbounds(cfg M) outbounds {
	ob := outbounds{}
	for _, o := range append(slices.Clone(arr(cfg["outbounds"])), arr(cfg["endpoints"])...) {
		if m := obj(o); m != nil {
			ob[str(m["tag"])] = m
		}
	}
	return ob
}

// isDirect 沿策略组的默认成员往下找，判断流量最终是否直连。
func (ob outbounds) isDirect(tag string) bool {
	for seen := map[string]bool{}; !seen[tag]; {
		seen[tag] = true
		o := ob[tag]
		if o == nil {
			return false
		}
		if str(o["type"]) == "direct" {
			return true
		}
		members := arr(o["outbounds"])
		if len(members) == 0 {
			return false
		}
		tag = str(o["default"])
		if tag == "" {
			tag = str(members[0])
		}
	}
	return false
}

// finalTag 返回兜底出站。route.final 为空时 sing-box 用第一个出站。
func finalTag(cfg M) string {
	if f := str(obj(cfg["route"])["final"]); f != "" {
		return f
	}
	if outs := arr(cfg["outbounds"]); len(outs) > 0 {
		return str(obj(outs[0])["tag"])
	}
	return ""
}

func directTag(cfg M) string {
	for _, o := range arr(cfg["outbounds"]) {
		if str(obj(o)["type"]) == "direct" {
			return str(obj(o)["tag"])
		}
	}
	cfg["outbounds"] = append(arr(cfg["outbounds"]), M{"type": "direct", "tag": "direct"})
	return "direct"
}

// proxyTag 选全局模式的出站：非直连的兜底出站，否则第一个非直连的策略组，否则第一个代理出站。
func proxyTag(cfg M) (string, error) {
	ob := indexOutbounds(cfg)
	if f := finalTag(cfg); f != "" && !ob.isDirect(f) {
		return f, nil
	}
	var first string
	for _, o := range append(slices.Clone(arr(cfg["outbounds"])), arr(cfg["endpoints"])...) {
		m := obj(o)
		tag := str(m["tag"])
		if tag == "" || ob.isDirect(tag) || slices.Contains([]string{"block", "dns"}, str(m["type"])) {
			continue
		}
		if len(arr(m["outbounds"])) > 0 {
			return tag, nil
		}
		if first == "" {
			first = tag
		}
	}
	if first == "" {
		return "", errors.New("配置没有代理出站，无法使用全局模式")
	}
	return first, nil
}

func quicMatcher() M {
	return M{"type": "logical", "mode": "or", "rules": []any{
		M{"protocol": []any{"quic"}},
		M{"network": []any{"udp"}, "port": []any{443}},
	}}
}

func rejectQUIC(match M) M {
	r := quicMatcher()
	if len(match) > 0 {
		r = M{"type": "logical", "mode": "and", "rules": []any{match, r}}
	}
	r["action"] = "reject"
	r["no_drop"] = true
	return r
}

// onlyKeys 判断规则除拒绝动作外只有给定的字段。
func onlyKeys(r M, keys ...string) bool {
	n := 0
	for k := range r {
		switch {
		case slices.Contains(keys, k):
			n++
		case !slices.Contains([]string{"action", "method", "no_drop"}, k):
			return false
		}
	}
	return n == len(keys)
}

func isQUIC(r M) bool {
	switch {
	case onlyKeys(r, "protocol"):
		return is(r["protocol"], "quic")
	case onlyKeys(r, "network", "port"):
		return is(r["network"], "udp") && is(r["port"], "443")
	case onlyKeys(r, "type", "mode", "rules") && r["type"] == "logical" && r["mode"] == "or":
		for _, s := range arr(r["rules"]) {
			if !isQUIC(obj(s)) {
				return false
			}
		}
		return len(arr(r["rules"])) > 0
	}
	return false
}

// isQUICReject 识别配置里已有的 QUIC 拒绝规则，由页面的“阻止 QUIC”开关统一管理。
func isQUICReject(r M) bool {
	if r["action"] != "reject" {
		return false
	}
	if isQUIC(r) {
		return true
	}
	if onlyKeys(r, "type", "mode", "rules") && r["type"] == "logical" && r["mode"] == "and" {
		return slices.ContainsFunc(arr(r["rules"]), func(s any) bool { return isQUIC(obj(s)) })
	}
	return false
}

// blockQUIC 在每条走代理的规则前插入同条件的 QUIC 拒绝规则，兜底出站走代理时末尾再拒绝其余 QUIC。
// 客户端收到拒绝后立即回退到 TCP。直连流量保留 QUIC。
func blockQUIC(rules []any, ob outbounds, final string) []any {
	var out []any
	for _, r := range rules {
		m := obj(r)
		if a := str(m["action"]); m != nil && (a == "" || a == "route") && !ob.isDirect(str(m["outbound"])) {
			match := M{}
			for k, v := range m {
				if !slices.Contains(routeActionKeys, k) {
					match[k] = v
				}
			}
			out = append(out, rejectQUIC(match))
		}
		out = append(out, r)
	}
	if !ob.isDirect(final) {
		out = append(out, rejectQUIC(nil))
	}
	return out
}

func aaaaEmpty() M { return M{"query_type": []any{"AAAA"}, "action": "predefined"} }

// applyIPv6Strategy 设置 DNS 与域名解析的地址族。
// all_ipv4：所有域名只返回 IPv4。ipv4_only：走 Fake-IP 的代理域名只返回 IPv4，直连域名保留 IPv6。
func applyIPv6Strategy(cfg M, ipv6 bool, strategy string) {
	dns := child(cfg, "dns")
	dnsStrategy, resolveStrategy := strategy, strategy
	switch {
	case !ipv6 || strategy == "all_ipv4":
		dnsStrategy, resolveStrategy = "ipv4_only", "ipv4_only"
		dns["rules"] = append([]any{aaaaEmpty()}, arr(dns["rules"])...)
	case strategy == "ipv4_only":
		dnsStrategy = "prefer_ipv4"
		dns["rules"] = blockFakeIPAAAA(dns)
	}
	dns["strategy"] = dnsStrategy
	route := child(cfg, "route")
	if ddr := obj(route["default_domain_resolver"]); ddr != nil {
		ddr["strategy"] = dnsStrategy
	}
	for _, r := range arr(route["rules"]) {
		if m := obj(r); m["action"] == "resolve" {
			m["strategy"] = resolveStrategy
		}
	}
}

// blockFakeIPAAAA 让发往 Fake-IP 服务器的 AAAA 查询返回空结果。
func blockFakeIPAAAA(dns M) []any {
	fakeip := map[string]bool{}
	for _, s := range arr(dns["servers"]) {
		if str(obj(s)["type"]) == "fakeip" {
			fakeip[str(obj(s)["tag"])] = true
		}
	}
	var out []any
	for _, r := range arr(dns["rules"]) {
		m := obj(r)
		a := str(m["action"])
		qt := list(m["query_type"])
		if m == nil || (a != "" && a != "route") || !fakeip[str(m["server"])] ||
			(len(qt) > 0 && !slices.Contains(qt, any("AAAA"))) {
			out = append(out, r)
			continue
		}
		block := M{}
		for k, v := range m {
			if !slices.Contains([]string{"server", "strategy", "disable_cache", "rewrite_ttl", "client_subnet"}, k) {
				block[k] = v
			}
		}
		for k, v := range aaaaEmpty() {
			block[k] = v
		}
		out = append(out, block)
		if len(qt) == 0 {
			out = append(out, r)
			continue
		}
		if rest := slices.DeleteFunc(slices.Clone(qt), func(q any) bool { return q == "AAAA" }); len(rest) > 0 {
			m["query_type"] = rest
			out = append(out, m)
		}
	}
	return out
}
