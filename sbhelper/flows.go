package main

import (
	"cmp"
	"net"
	"net/netip"
	"slices"
	"strings"
)

// 状态文件每五秒会被页面读取。只保留连接数最多的路径。
const maxFlowPaths = 24

type flowPath struct {
	Source string `json:"source"`
	Rule   string `json:"rule"`
	Group  string `json:"group,omitempty"`
	Node   string `json:"node"`
}

type connectionFlow struct {
	flowPath
	Count int `json:"count"`
}

// 原始规则可能包含域名、进程路径和用户信息。状态文件只公开规则类型。
func flowRule(rule string) string {
	match, _, _ := strings.Cut(rule, " => ")
	if match == "final" {
		return "final"
	}
	if strings.HasPrefix(match, "!(") || strings.Contains(match, " && ") || strings.Contains(match, " || ") {
		return "compound"
	}
	if _, rest, ok := strings.Cut(match, " "); ok && strings.Contains(rest, "=") {
		return "compound"
	}
	key, _, _ := strings.Cut(match, "=")
	switch strings.TrimPrefix(key, "!") {
	case "rule_set":
		return "ruleset"
	case "domain", "domain_suffix", "domain_keyword", "domain_regex", "domain/domain_suffix":
		return "domain"
	case "ip_is_private":
		return "private"
	case "ip_cidr", "ip_version":
		return "ip"
	case "source_ip_cidr", "source_ip_is_private", "source_port", "source_port_range":
		return "source"
	case "port", "port_range":
		return "port"
	case "protocol", "network":
		return "protocol"
	default:
		return "other"
	}
}

func flowSources(clients []any, in StatusInput) map[netip.Addr]string {
	// 邻居表只用于关联设备，不把临时 IPv6 地址加入页面的地址列表。
	sources := map[netip.Addr]string{}
	for _, value := range strings.Fields(in.Clients) {
		if ip, err := netip.ParseAddr(value); err == nil {
			sources[ip.Unmap()] = ip.String()
		}
	}
	byMAC := map[string]string{}
	for _, c := range clients {
		client := obj(c)
		ip, err := netip.ParseAddr(str(client["ip"]))
		if err != nil {
			continue
		}
		source := ip.String()
		sources[ip.Unmap()] = source
		if len(in.neighbors) == 0 || !ip.Is4() {
			continue
		}
		mac, err := net.ParseMAC(str(client["mac"]))
		if err != nil || len(mac) != 6 {
			continue
		}
		// 设备表中租约排在 ARP 记录之前。同一 MAC 优先使用租约地址。
		key := mac.String()
		if key != "00:00:00:00:00:00" && byMAC[key] == "" {
			byMAC[key] = source
		}
	}
	for ip, mac := range in.neighbors {
		if known, ok := byMAC[mac]; ok {
			sources[ip] = known
		}
	}
	for _, ip := range in.localAddrs {
		sources[ip.Unmap()] = "router"
	}
	if ip, err := netip.ParseAddr(in.APIHost); err == nil {
		sources[ip.Unmap()] = "router"
	}
	return sources
}

func connectionSnapshot(data []byte, cfg M, clients []any, in StatusInput) (int, []connectionFlow) {
	var api struct {
		Connections []struct {
			Metadata struct{ SourceIP string }
			Rule     string
			Chains   []string
		}
	}
	if decodeJSON(data, &api) != nil || api.Connections == nil {
		return 0, nil
	}

	sources := flowSources(clients, in)
	tags := indexOutbounds(cfg)
	counts := map[flowPath]int{}
	for _, c := range api.Connections {
		// sing-box 将实际出站放在首位，最外层策略组放在末位。
		if len(c.Chains) == 0 || c.Chains[0] == "" {
			continue
		}
		node := c.Chains[0]
		if tags[node] == nil && node != "direct" {
			continue
		}
		ip, _ := netip.ParseAddr(c.Metadata.SourceIP)
		ip = ip.WithZone("").Unmap()
		source := sources[ip]
		if ip.IsLoopback() {
			source = "router"
		}
		path := flowPath{Source: source, Rule: flowRule(c.Rule), Node: node}
		if group := c.Chains[len(c.Chains)-1]; len(c.Chains) > 1 && tags[group] != nil {
			path.Group = group
		}
		counts[path]++
	}
	flows := make([]connectionFlow, 0, len(counts))
	for path, n := range counts {
		flows = append(flows, connectionFlow{path, n})
	}
	slices.SortFunc(flows, func(a, b connectionFlow) int {
		return cmp.Or(cmp.Compare(b.Count, a.Count), cmp.Compare(a.Source, b.Source),
			cmp.Compare(a.Rule, b.Rule), cmp.Compare(a.Group, b.Group), cmp.Compare(a.Node, b.Node))
	})
	return len(api.Connections), flows[:min(len(flows), maxFlowPaths)]
}
