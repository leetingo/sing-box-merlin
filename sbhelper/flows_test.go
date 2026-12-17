package main

import (
	"fmt"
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
		"domain_regex=private.example":            "domain",
		"unknown=value => route(Proxy)":           "other",
	} {
		if got := flowRule(input); got != want {
			t.Errorf("flowRule(%q) = %q, want %q", input, got, want)
		}
	}
}
