package main

import (
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

func TestConnectionSnapshot(t *testing.T) {
	cfg := M{
		"outbounds": []any{M{"tag": "Group"}, M{"tag": "Inner"}},
		"endpoints": []any{M{"tag": "Node"}},
	}
	in := StatusInput{APIHost: "192.0.2.1", Clients: "2001:db8::5 00:11:22:33:44:55"}
	clients := []any{M{"ip": "192.0.2.2", "mac": "00:11:22:33:44:55"}}
	data := []byte(`{"connections":[
		{"chains":["Node","Inner","Group"],"rule":"rule_set=private-name => route(Group)",
		 "metadata":{"sourceIP":"192.0.2.2","host":"private.example","processPath":"/secret","destinationIP":"198.51.100.1"}},
		{"chains":["Node","Group"],"rule":"rule_set=[a b] => route(Group)","metadata":{"sourceIP":"::ffff:192.0.2.2"}},
		{"chains":["direct"],"rule":"final","metadata":{"sourceIP":"192.0.2.1"}},
		{"chains":["direct"],"rule":"final","metadata":{"sourceIP":"::1"}},
		{"chains":["Node"],"rule":"domain_suffix=private.example => route(Node)","metadata":{"sourceIP":"2001:db8:0::5"}},
		{"chains":["Node","secret-group"],"rule":"process_path=/secret","metadata":{"sourceIP":"198.51.100.2"}},
		{"chains":["secret-node"]},{"chains":[]},{}
	]}`)
	count, flows := connectionSnapshot(data, cfg, clients, in)
	want := []connectionFlow{
		{flowPath{"192.0.2.2", "ruleset", "Group", "Node"}, 2},
		{flowPath{"router", "final", "", "direct"}, 2},
		{flowPath{"", "other", "", "Node"}, 1},
		{flowPath{"2001:db8::5", "domain", "", "Node"}, 1},
	}
	if count != 9 || !slices.Equal(flows, want) {
		t.Fatalf("count = %d, flows = %+v", count, flows)
	}
	output := string(encodeJSON(flows))
	for _, private := range []string{"private", "secret", "Inner", "198.51.100.", "00:11:22", "metadata"} {
		if strings.Contains(output, private) {
			t.Errorf("unexpected %q in flows", private)
		}
	}
}

func TestConnectionSnapshotLimit(t *testing.T) {
	var tags, rows []any
	for i := maxFlowPaths; i >= 0; i-- {
		tag := fmt.Sprintf("node-%02d", i)
		tags = append(tags, M{"tag": tag})
		rows = append(rows, M{"chains": []string{tag}, "rule": "final"})
	}
	rows = append(rows, rows[0])
	count, flows := connectionSnapshot(encodeJSON(M{"connections": rows}), M{"outbounds": tags}, nil, StatusInput{})
	if count != len(rows) || len(flows) != maxFlowPaths || flows[0].Count != 2 || flows[1].Node != "node-00" {
		t.Fatalf("count = %d, flows = %+v", count, flows)
	}
}

func TestConnectionSnapshotUnavailable(t *testing.T) {
	for _, data := range []string{"", "{", "{}", `{"connections":null}`} {
		if count, flows := connectionSnapshot([]byte(data), nil, nil, StatusInput{}); count != 0 || flows != nil {
			t.Errorf("%q returned %d, %+v", data, count, flows)
		}
	}
	if count, flows := connectionSnapshot([]byte(`{"connections":[]}`), nil, nil, StatusInput{}); count != 0 || flows == nil || len(flows) != 0 {
		t.Errorf("empty snapshot returned %d, %+v", count, flows)
	}
}

func TestFlowRule(t *testing.T) {
	for input, want := range map[string]string{
		"final":                                   "final",
		"ip_is_private=true => route(direct)":     "private",
		"ip_cidr=192.0.2.0/24 => route(Proxy)":    "ip",
		"port=443 => route(Proxy)":                "port",
		"source_ip_cidr=192.0.2.5":                "source",
		"protocol=[dns tls]":                      "protocol",
		"network=tcp && port=443":                 "compound",
		"!(domain=private.example)":               "compound",
		"network=tcp rule_set=[internal example]": "compound",
		"!rule_set=cn => route(Proxy)":            "ruleset",
		"!ip_is_private=true":                     "private",
		"!domain_suffix=example.org":              "domain",
		"!port=80 || port=443":                    "compound",
		"!network=tcp rule_set=cn":                "compound",
		"!unknown=value":                          "other",
		"domain_regex=private.example":            "domain",
		"unknown=value => route(Proxy)":           "other",
	} {
		if got := flowRule(input); got != want {
			t.Errorf("flowRule(%q) = %q, want %q", input, got, want)
		}
	}
}

type snapshotTransport string

func (s snapshotTransport) RoundTrip(req *http.Request) (*http.Response, error) {
	body := "{}"
	if req.URL.Path == "/connections" {
		body = string(s)
	}
	return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(body))}, nil
}

func TestStatusFlowSources(t *testing.T) {
	root := t.TempDir()
	env := Env{
		DataDir: root, RunDir: root, WebDir: filepath.Join(root, "web"),
		ProcDir: filepath.Join(root, "proc"), Leases: filepath.Join(root, "leases"),
		Settings: filepath.Join(root, "settings"), Ports: Ports{API: 9090},
	}
	write := func(name, data string) {
		t.Helper()
		file := filepath.Join(root, name)
		if err := os.MkdirAll(filepath.Dir(file), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(file, []byte(data), 0700); err != nil {
			t.Fatal(err)
		}
	}
	write("settings", "singbox_self 1\nsingbox_ipv6 1\n")
	write("proc/net/fib_trie", `Main:
  +-- 0.0.0.0/0 1 0 0
     |-- 0.0.0.0
        /0 host LOCAL
     |-- 198.51.100.99
        /32 link UNICAST
Local:
     |-- 198.51.100.2
        /32 host LOCAL
     |-- 198.51.100.255
        /32 link BROADCAST
     |-- 203.0.113.10
        /32 host LOCAL
     |-- 192.0.2.123
        /24 host LOCAL
     |-- invalid
        /32 host LOCAL
`)
	write("proc/net/if_inet6", `20010db8ffff00000000000000000001 02 40 00 80 wan0
fd000000000000000000000000000001 04 40 00 80 br7
fe800000000000000000000000000001 02 40 20 80 wan0
not-hex 02 40 00 80 wan0
`)
	write("leases", "0 AA:BB:CC:DD:EE:01 192.0.2.10 laptop *\n")
	write("proc/net/arp", `IP address HW type Flags HW address Mask Device
192.0.2.11 0x1 0x2 aa:bb:cc:dd:ee:02 * br7
192.0.2.12 0x1 0x2 aa:bb:cc:dd:ee:03 * wan0
192.0.2.13 0x1 0x2 aa:bb:cc:dd:ee:01 * br7
192.0.2.14 0x1 0x2 00:00:00:00:00:00 * br7
`)
	write("ip", `#!/bin/sh
[ "$*" = "-6 neigh show dev br7" ] || exit 1
printf '%s\n' \
  '2001:db8:1::100 lladdr aa:bb:cc:dd:ee:01 REACHABLE' \
  '2001:db8:1::101 dev br7 lladdr aa:bb:cc:dd:ee:01 STALE' \
  'fd00::11 dev br7 lladdr AA:BB:CC:DD:EE:02 DELAY' \
  'fd00::1 lladdr aa:bb:cc:dd:ee:01 REACHABLE' \
  '2001:db8:1::200 lladdr aa:bb:cc:dd:ee:03 REACHABLE' \
  '2001:db8:1::201 dev wan0 lladdr aa:bb:cc:dd:ee:01 REACHABLE' \
  '2001:db8:1::202 lladdr aa:bb:cc:dd:ee:01 FAILED' \
  '2001:db8:1::203 INCOMPLETE' \
  '2001:db8:1::204 lladdr invalid REACHABLE' \
  '2001:db8:1::205 lladdr aa:bb:cc:dd:ee:01 INCOMPLETE' \
  '2001:db8:1::206 lladdr 00:00:00:00:00:00 STALE' \
  '198.51.100.99 lladdr aa:bb:cc:dd:ee:01 REACHABLE'
`)
	t.Setenv("PATH", root)
	local := []string{"198.51.100.2", "::ffff:203.0.113.10", "2001:db8:ffff::1", "fd00::1", "fe80::1%wan0"}
	laptop := []string{"192.0.2.10", "2001:db8:1::100", "2001:db8:1::101"}
	arp := []string{"192.0.2.11", "fd00::11"}
	unknown := []string{"198.51.100.99", "198.51.100.255", "192.0.2.123", "2001:db8:1::200",
		"2001:db8:1::201", "2001:db8:1::202", "2001:db8:1::203", "2001:db8:1::204", "2001:db8:1::205", "2001:db8:1::206"}
	var connections []any
	for _, ip := range slices.Concat(local, laptop, arp, unknown) {
		connections = append(connections, M{"metadata": M{"sourceIP": ip}, "chains": []string{"direct"}, "rule": "final"})
	}
	old := http.DefaultTransport
	http.DefaultTransport = snapshotTransport(encodeJSON(M{"connections": connections}))
	t.Cleanup(func() { http.DefaultTransport = old })
	in := StatusInput{PID: "42", APIHost: "192.0.2.1", LanIf: "br7", IPv6: "1", Clients: "aa:bb:cc:dd:ee:01 aa:bb:cc:dd:ee:02"}
	check := func(router, first, second int) {
		t.Helper()
		if err := sampleStatus(env, in); err != nil {
			t.Fatal(err)
		}
		var status struct {
			Connections int
			Flows       []connectionFlow
		}
		data := readTrimmed(filepath.Join(env.WebDir, "status.json"))
		if err := decodeJSON([]byte(data), &status); err != nil {
			t.Fatal(err)
		}
		bySource := map[string]int{}
		for _, f := range status.Flows {
			bySource[f.Source] += f.Count
		}
		if status.Connections != len(connections) || bySource["router"] != router ||
			bySource["192.0.2.10"] != first || bySource["192.0.2.11"] != second ||
			bySource[""] != len(connections)-router-first-second {
			t.Fatalf("unexpected source counts: %v", bySource)
		}
		devices := readTrimmed(filepath.Join(env.WebDir, "clients.json"))
		for _, ip := range slices.Concat(local, laptop[1:], arp[1:], unknown) {
			if strings.Contains(data, ip) || strings.Contains(devices, ip) {
				t.Errorf("unexpected address %s in public data", ip)
			}
		}
	}
	check(len(local), len(laptop), len(arp))
	in.IPv6 = "0"
	check(len(local), 1, 1)
	in.IPv6 = "1"
	write("ip", "#!/bin/sh\nexit 1\n")
	check(len(local), 1, 1)
	write("proc/net/fib_trie", "")
	write("proc/net/if_inet6", "")
	check(0, 1, 1)
}
