package main

import (
	"flag"
	"fmt"
	"io"
	"os"
	"strconv"
	"strings"
	// 路由器上 zoneinfo 只在 /rom 下，Go 找不到。内嵌时区数据，TZ 为 IANA 名称时仍输出本地时间。
	_ "time/tzdata"
)

var commands = map[string]struct {
	usage string
	run   func(args []string) error
}{
	"version":        {"", func([]string) error { fmt.Println("1.0.0"); return nil }},
	"override-json":  {"<override.json>  （非法时输出关闭局域网代理的默认值，退出码 1）", cmdOverrideJSON},
	"override-merge": {"<输出文件>  （stdin：singbox_ovr 的 base64 值）", cmdOverrideMerge},
	"build-config":   {"<源配置> <输出> <ipv6 0|1> <dns6 模式> <局域网 IP> <ui 目录或空>  （stdin：override-json 的输出）", cmdBuildConfig},
	"cfg":            {"<配置> fakeip4|fakeip6|local-rules|inbound <tag>", cmdCfg},
	"get":            {"<JSON 文件> <顶层键>", cmdGet},
	"clients":        {"（stdin：singbox_clients 的值）", cmdClients},
	"ipv6-overlap":   {"<Fake-IP v6 网段>  （stdin：局域网前缀，每行一个）", cmdIPv6Overlap},
	"cn-restore":     {"<ipset 名> inet|inet6 <规则集文件>", cmdCNRestore},
	"manifest-check": {"<规则集目录>", cmdManifestCheck},
	"status":         {"[选项]  （stdin：override-json 的输出）", cmdStatus},
	"upload-chunk":   {"（stdin：singbox_up 的值）", cmdUploadChunk},
	"upload-state":   {"<id> <已收> <总数> <状态> <消息>", cmdUploadState},
	"select-proxy":   {"<API 地址>  （stdin：singbox_sel 的值）", cmdSelectProxy},
	"delay-test":     {"<API 地址>  （stdin：singbox_delay 的值）", cmdDelayTest},
	"release":        {"（stdin：GitHub releases/latest 的 JSON；输出 <版本> <下载地址> <sha256>）", cmdRelease},
}

func main() {
	c, ok := commands[get(os.Args, 1)]
	if !ok {
		fmt.Fprintln(os.Stderr, "用法：sbhelper <命令> [参数]")
		for name, c := range commands {
			fmt.Fprintf(os.Stderr, "  %s %s\n", name, c.usage)
		}
		os.Exit(2)
	}
	if err := c.run(os.Args[2:]); err != nil {
		if err.Error() != "" {
			fmt.Fprintln(os.Stderr, err)
		}
		os.Exit(1)
	}
}

func get(args []string, i int) string {
	if i < len(args) {
		return args[i]
	}
	return ""
}

func stdin() string {
	data, _ := io.ReadAll(os.Stdin)
	return strings.TrimSpace(string(data))
}

// 覆盖文件损坏时关闭局域网代理，避免带着不完整的认证暴露代理。
func cmdOverrideJSON(args []string) error {
	o, err := readOverride(get(args, 0))
	if err != nil {
		o = defaultOverride()
	}
	os.Stdout.Write(encodeJSON(o))
	return err
}

func cmdOverrideMerge(args []string) error {
	env, err := loadEnv()
	if err != nil {
		return err
	}
	prev, err := readOverride(env.path("override.json"))
	if err != nil {
		prev = defaultOverride()
	}
	o, err := mergeOverride(prev, stdin())
	if err != nil {
		return err
	}
	return os.WriteFile(get(args, 0), encodeJSON(o), 0o600)
}

func cmdBuildConfig(args []string) error {
	if len(args) != 6 {
		return fmt.Errorf("build-config 需要 6 个参数")
	}
	env, err := loadEnv()
	if err != nil {
		return err
	}
	var o Override
	if err := decodeJSON([]byte(stdin()), &o); err != nil {
		return fmt.Errorf("覆盖设置非法：%v", err)
	}
	var cfg M
	if err := readJSON(args[0], &cfg); err != nil || cfg == nil {
		return fmt.Errorf("配置 %s 不是 JSON 对象：%v", args[0], err)
	}
	secret, err := env.secret()
	if err != nil {
		return fmt.Errorf("无法生成 Clash API secret：%v", err)
	}
	err = buildRunConfig(cfg, RunParams{
		IPv6: args[2] == "1", DNS6NAT: args[3] == "nat-redirect", LanIP: args[4], UIDir: args[5],
		Ports: env.Ports, Secret: secret, Override: o,
	})
	if err != nil {
		return err
	}
	return writeFileAtomic(args[1], encodeJSON(cfg), 0o600)
}

func cmdCfg(args []string) error {
	var cfg M
	if err := readJSON(get(args, 0), &cfg); err != nil {
		return err
	}
	var out []string
	switch get(args, 1) {
	case "fakeip4", "fakeip6":
		key := map[string]string{"fakeip4": "inet4_range", "fakeip6": "inet6_range"}[args[1]]
		for _, s := range arr(obj(cfg["dns"])["servers"]) {
			if r := str(obj(s)[key]); str(obj(s)["type"]) == "fakeip" && r != "" {
				out = append(out, r)
				break
			}
		}
	case "local-rules":
		for _, rs := range arr(obj(cfg["route"])["rule_set"]) {
			if str(obj(rs)["type"]) == "local" {
				out = append(out, str(obj(rs)["path"]))
			}
		}
	case "inbound":
		for _, in := range arr(cfg["inbounds"]) {
			if t := str(obj(in)["tag"]); t != "" && t == get(args, 2) {
				out = append(out, t)
			}
		}
	default:
		return fmt.Errorf("未知的配置项 %q", get(args, 1))
	}
	for _, s := range out {
		fmt.Println(s)
	}
	return nil
}

func cmdGet(args []string) error {
	var v M
	if err := readJSON(get(args, 0), &v); err != nil {
		return err
	}
	fmt.Println(v[get(args, 1)])
	return nil
}

func cmdClients([]string) error {
	seen := map[string]bool{}
	for _, raw := range strings.FieldsFunc(stdin(), func(r rune) bool { return strings.ContainsRune(" \t\r\n,", r) }) {
		c, ok := normalizeClient(raw)
		switch {
		case !ok:
			fmt.Println("BAD " + raw)
		case !seen[c]:
			seen[c] = true
			fmt.Println("OK " + c)
		}
	}
	return nil
}

func cmdIPv6Overlap(args []string) error {
	if p := ipv6Overlap(get(args, 0), strings.Split(stdin(), "\n")); p != "" {
		fmt.Println(p)
	}
	return nil
}

func cmdCNRestore(args []string) error {
	data, err := os.ReadFile(get(args, 2))
	if err != nil {
		return err
	}
	lines, err := cnRestoreLines(get(args, 0), get(args, 1), data)
	if err == nil {
		fmt.Println(strings.Join(lines, "\n"))
	}
	return err
}

func cmdManifestCheck(args []string) error {
	return manifestCheck(get(args, 0))
}

func cmdStatus(args []string) error {
	fs := flag.NewFlagSet("status", flag.ContinueOnError)
	var in StatusInput
	fs.StringVar(&in.Version, "version", "", "插件版本")
	fs.StringVar(&in.PID, "pid", "", "sing-box 进程号，未运行时为空")
	fs.BoolVar(&in.Firewall, "firewall", false, "防火墙规则完整")
	fs.StringVar(&in.IPv6, "ipv6", "0", "IPv6 接管开关")
	fs.BoolVar(&in.IPv6Firewall, "ipv6-firewall", false, "IPv6 防火墙规则完整")
	fs.StringVar(&in.IPv6DNSMode, "ipv6-dns-mode", "disabled", "IPv6 DNS 劫持模式")
	fs.StringVar(&in.APIHost, "api-host", "127.0.0.1", "Clash API 监听地址")
	fs.StringVar(&in.Clients, "clients", "", "已勾选的设备，空格分隔")
	fs.StringVar(&in.LanIf, "lan-if", "br0", "局域网接口")
	fs.StringVar(&in.Latest, "latest", "", "sing-box 最新正式版，未检查时为空")
	if err := fs.Parse(args); err != nil {
		return err
	}
	env, err := loadEnv()
	if err != nil {
		return err
	}
	decodeJSON([]byte(stdin()), &in.Override)
	return sampleStatus(env, in)
}

// 收齐后输出 "<id> <总数> <new.json 路径>"。
func cmdUploadChunk([]string) error {
	env, err := loadEnv()
	if err != nil {
		return err
	}
	raw := stdin()
	path, err := uploadChunk(env, raw)
	if err == nil && path != "" {
		f := strings.SplitN(raw, ":", 4)
		fmt.Println(f[0], f[2], path)
	}
	return err
}

func cmdUploadState(args []string) error {
	env, err := loadEnv()
	if err != nil {
		return err
	}
	received, _ := strconv.Atoi(get(args, 1))
	total, _ := strconv.Atoi(get(args, 2))
	return env.writeUploadState(get(args, 0), received, total, get(args, 3), get(args, 4))
}

func cmdSelectProxy(args []string) error {
	env, err := loadEnv()
	if err != nil {
		return err
	}
	fmt.Println(selectProxy(env, get(args, 0), stdin()))
	return nil
}

func cmdDelayTest(args []string) error {
	env, err := loadEnv()
	if err != nil {
		return err
	}
	if msg := delayTest(env, get(args, 0), stdin()); msg != "" {
		fmt.Println(msg)
	}
	return nil
}

func cmdRelease([]string) error {
	line, err := parseRelease([]byte(stdin()))
	if err == nil {
		fmt.Println(line)
	}
	return err
}
