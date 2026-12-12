package main

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type StatusInput struct {
	Version, PID, IPv6, IPv6DNSMode, APIHost, Clients, LanIf, Latest string
	Firewall, IPv6Firewall                                           bool
	Override                                                         Override
}

const timeLayout = "2006-01-02 15:04:05"

// sampleStatus 写出页面轮询的 status.json、proxies.json 和 clients.json。
func sampleStatus(env Env, in StatusInput) error {
	rss, uptime, conns := 0, 0, 0
	var proxies M
	if in.PID != "" {
		rss, uptime = procStats(env, in.PID)
		var c struct{ Connections []any }
		if data, err := env.callAPI(in.APIHost, "GET", "/connections", nil, 3*time.Second); err == nil && decodeJSON(data, &c) == nil {
			conns = len(c.Connections)
		}
		if data, err := env.callAPI(in.APIHost, "GET", "/proxies", nil, 5*time.Second); err == nil {
			decodeJSON(data, &proxies)
		}
	}

	cfgInfo := M{"sha256": "", "mtime": "", "size": 0}
	var cfg M
	if data, err := os.ReadFile(env.path("config.json")); err == nil {
		sum := sha256.Sum256(data)
		cfgInfo["sha256"] = hex.EncodeToString(sum[:])
		cfgInfo["size"] = len(data)
		if st, err := os.Stat(env.path("config.json")); err == nil {
			cfgInfo["mtime"] = st.ModTime().Format(timeLayout)
		}
		decodeJSON(data, &cfg)
	}

	rmem := env.setting("singbox_rmem")
	if rmem == "" {
		rmem = "system"
	}
	var rmemBytes any
	if n, err := strconv.Atoi(readTrimmed(filepath.Join(env.ProcDir, "sys/net/core/rmem_default"))); err == nil {
		rmemBytes = n
	}
	_, uiErr := os.Stat(filepath.Join(env.path("ui"), "index.html"))

	lastError := readTrimmed(filepath.Join(env.RunDir, "last_error"))
	if key := readTrimmed(env.path("api.secret")); key != "" {
		lastError = strings.ReplaceAll(lastError, key, "***REDACTED***")
	}
	status := M{
		"version":         in.Version,
		"enabled":         env.setting("singbox_enable"),
		"self":            env.setting("singbox_self"),
		"ipv6":            in.IPv6,
		"rmem":            rmem,
		"rmem_bytes":      rmemBytes,
		"ipv6_firewall":   in.IPv6Firewall,
		"ipv6_dns_mode":   in.IPv6DNSMode,
		"clients":         in.Clients,
		"running":         in.PID != "",
		"pid":             in.PID,
		"rss_kb":          rss,
		"uptime_s":        uptime,
		"connections":     conns,
		"config":          cfgInfo,
		"singbox_version": singboxVersion(env),
		"singbox_latest":  in.Latest,
		"firewall":        in.Firewall,
		"last_error":      lastError,
		"sampled":         time.Now().Format(timeLayout),
		"api":             M{"url": env.apiURL(in.APIHost), "ui": uiErr == nil},
		"override":        in.Override.public(),
	}
	if err := os.MkdirAll(env.WebDir, 0o755); err != nil {
		return err
	}
	for name, v := range map[string]any{
		"status.json":  status,
		"proxies.json": proxyGroups(proxies, cfg),
		"clients.json": lanClients(env, in.LanIf),
	} {
		if err := writeFileAtomic(filepath.Join(env.WebDir, name), encodeJSON(v), 0o644); err != nil {
			return err
		}
	}
	return nil
}

func procStats(env Env, pid string) (rss, uptime int) {
	for _, line := range strings.Split(readTrimmed(filepath.Join(env.ProcDir, pid, "status")), "\n") {
		if fs := strings.Fields(line); len(fs) >= 2 && fs[0] == "VmRSS:" {
			rss, _ = strconv.Atoi(fs[1])
		}
	}
	stat := strings.Fields(readTrimmed(filepath.Join(env.ProcDir, pid, "stat")))
	up := strings.Fields(readTrimmed(filepath.Join(env.ProcDir, "uptime")))
	if len(stat) >= 22 && len(up) >= 1 {
		start, _ := strconv.Atoi(stat[21])
		upSec, _ := strconv.ParseFloat(up[0], 64)
		// 进程启动时间以 USER_HZ 计，路由器内核为 100。
		uptime = int(upSec) - start/100
	}
	return rss, uptime
}

func singboxVersion(env Env) string {
	out, _ := exec.Command(env.path("bin/sing-box"), "version").Output()
	line, _, _ := strings.Cut(string(out), "\n")
	if fs := strings.Fields(line); len(fs) >= 3 {
		return fs[2]
	}
	return ""
}

// proxyGroups 按配置顺序列出策略组，附上每个成员最近一次测速的延迟。
func proxyGroups(api, cfg M) []any {
	all := obj(api["proxies"])
	out := []any{}
	for _, o := range arr(cfg["outbounds"]) {
		tag := str(obj(o)["tag"])
		g := obj(all[tag])
		if g == nil || len(arr(obj(o)["outbounds"])) == 0 {
			continue
		}
		members := arr(g["all"])
		delay := M{}
		for _, name := range members {
			var d any
			if h := arr(obj(all[str(name)])["history"]); len(h) > 0 {
				d = obj(h[len(h)-1])["delay"]
			}
			delay[str(name)] = d
		}
		if members == nil {
			members = []any{}
		}
		out = append(out, M{"name": tag, "type": g["type"], "now": str(g["now"]), "all": members, "delay": delay})
	}
	return out
}

// lanClients 先列 dnsmasq 租约，再补上 ARP 表里局域网接口上的其他设备。
func lanClients(env Env, lanIf string) []any {
	out := []any{}
	seen := map[string]bool{}
	add := func(ip, mac, name string) {
		if ip != "" && !seen[ip] {
			seen[ip] = true
			out = append(out, M{"ip": ip, "mac": mac, "name": name})
		}
	}
	for _, line := range strings.Split(readTrimmed(env.Leases), "\n") {
		if fs := strings.Fields(line); len(fs) >= 4 {
			add(fs[2], fs[1], strings.TrimPrefix(fs[3], "*"))
		}
	}
	for _, line := range strings.Split(readTrimmed(filepath.Join(env.ProcDir, "net/arp")), "\n")[1:] {
		if fs := strings.Fields(line); len(fs) >= 6 && fs[5] == lanIf && fs[2] != "0x0" {
			add(fs[0], fs[3], "")
		}
	}
	return out
}
