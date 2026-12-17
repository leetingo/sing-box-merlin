package main

import (
	"cmp"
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
	switch key {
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

	// 只公开设备表或接管列表中已有的地址。其余来源合并统计。
	sources := map[netip.Addr]string{}
	addresses := strings.Fields(in.Clients)
	for _, c := range clients {
		addresses = append(addresses, str(obj(c)["ip"]))
	}
	for _, value := range addresses {
		if ip, err := netip.ParseAddr(value); err == nil {
			sources[ip.Unmap()] = ip.String()
		}
	}
	if ip, err := netip.ParseAddr(in.APIHost); err == nil {
		sources[ip.Unmap()] = "router"
	}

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
		ip = ip.Unmap()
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
