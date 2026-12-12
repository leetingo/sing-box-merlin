package main

import (
	"fmt"
	"net"
	"net/netip"
	"strings"
)

// normalizeClient 返回设备地址的规范写法：IPv4、IPv6 或小写 MAC。
func normalizeClient(s string) (string, bool) {
	if a, err := netip.ParseAddr(s); err == nil && a.Zone() == "" && !a.Is4In6() {
		return a.String(), true
	}
	if mac, err := net.ParseMAC(s); err == nil && len(mac) == 6 {
		return mac.String(), true
	}
	return "", false
}

// ipv6Overlap 返回第一个与 Fake-IP 网段重叠的局域网前缀。
func ipv6Overlap(fake string, prefixes []string) string {
	f, err := netip.ParsePrefix(fake)
	if err != nil {
		return ""
	}
	for _, s := range prefixes {
		if p, err := netip.ParsePrefix(strings.TrimSpace(s)); err == nil && p.Overlaps(f) {
			return p.String()
		}
	}
	return ""
}

// cnRestoreLines 把 sing-box 规则集里的 ip_cidr 转成 ipset restore 的 add 行，只取指定地址族。
func cnRestoreLines(set, family string, data []byte) ([]string, error) {
	var rs struct {
		Rules []struct {
			IPCIDR any `json:"ip_cidr"`
		}
	}
	if err := decodeJSON(data, &rs); err != nil {
		return nil, err
	}
	var out []string
	for _, r := range rs.Rules {
		for _, c := range list(r.IPCIDR) {
			s := str(c)
			p, err := netip.ParsePrefix(s)
			if err != nil {
				a, aerr := netip.ParseAddr(s)
				if aerr != nil {
					return nil, fmt.Errorf("非法的 IP 前缀 %q", s)
				}
				p = netip.PrefixFrom(a, a.BitLen())
			}
			if p.Addr().Is6() == (family == "inet6") {
				out = append(out, fmt.Sprintf("add %s %s", set, p.Masked()))
			}
		}
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("规则集里没有 %s 地址", family)
	}
	return out, nil
}
