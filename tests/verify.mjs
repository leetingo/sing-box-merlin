import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import vm from "node:vm";
import { fileURLToPath } from "node:url";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, "..");

const IPV6_FIXTURES = {
  valid: [
    "2001:db8::1",
    "240e:3b4:1234::10",
    "fd12:3456:789a::1",
    "2001:0DB8:0000:0000:0000:0000:0000:0001",
    "fe00::1",
    "fec0::1",
    "2400:da00::6666",
    "1:2:3:4:5:6:7:8",
  ],
  invalid: [
    "::",
    "0:0:0:0:0:0:0:0",
    "::1",
    "0000:0000:0000:0000:0000:0000:0000:0001",
    "fe80::1",
    "fe90::1",
    "fea0::1",
    "febf::ffff",
    "ff02::1",
    "ff00::1",
    "::ffff:192.0.2.1",
    "::ffff:c000:0201",
    "::ffff:0:1",
    "2001:db8::/64",
    "fe80::1%br0",
    "2001:db8::1%eth0",
    "1::2::3",
    "1:::2",
    ":2001:db8::1",
    "2001:db8::1:",
    "1:2:3:4:5:6:7:8:9",
    "1::2:3:4:5:6:7:8",
    "2001:db8:12345::1",
    "2001:db8::g1",
    "not-an-ip",
    "*",
    ";echo",
    "$(id)",
  ],
};

function makeRouterConfig({ dualStack = true, extraInbounds = [], overrides = {} } = {}) {
  const base = {
    log: { level: "warn" },
    dns: {
      servers: [
        { type: "hosts", tag: "hosts", predefined: { "router.lan": "192.0.2.1" } },
        { type: "local", tag: "dns-direct" },
        { type: "fakeip", tag: "dns-fakeip", inet4_range: "198.18.0.0/15", inet6_range: "fc00::/18" },
      ],
      rules: [
        { rule_set: ["skk-global"], rule_set_ip_cidr_match_source: true, query_type: ["A", "AAAA"], action: "route", server: "dns-fakeip" },
      ],
      strategy: "prefer_ipv4",
      final: "dns-direct",
    },
    inbounds: [{ type: "mixed", tag: "mixed-in", listen: "0.0.0.0", listen_port: 7890 }],
    outbounds: [
      { type: "selector", tag: "Proxy", outbounds: ["Node-AnyTLS"] },
      { type: "selector", tag: "China", outbounds: ["direct", "Proxy"], default: "direct" },
      { type: "anytls", tag: "Node-AnyTLS", server: "node.example.com", server_port: 443, password: "test", tls: { enabled: true } },
      { type: "direct", tag: "direct" },
    ],
    route: {
      rules: [
        { action: "reject", ip_cidr: ["198.18.0.0/15", "fc00::/18"], no_drop: true },
        { rule_set: ["skk-global"], action: "route", outbound: "Proxy" },
        { action: "resolve", server: "dns-direct", strategy: "prefer_ipv4" },
      ],
      rule_set: [{ type: "inline", tag: "skk-global", rules: [{ domain_suffix: ["example.com"] }] }],
      final: "Proxy",
      default_domain_resolver: { server: "dns-direct", strategy: "prefer_ipv4" },
    },
    experimental: {},
  };
  if (!dualStack) {
    const fakeip = base.dns.servers.find((s) => s.type === "fakeip");
    delete fakeip.inet6_range;
    base.dns.strategy = "ipv4_only";
  }
  if (extraInbounds.length) base.inbounds.push(...extraInbounds);
  return Object.assign(base, overrides);
}

const IPTABLES_STUB_SH = `#!/bin/dash
set -u
CMD=\${0##*/}
STATE=\$STUB_STATE_DIR
TBL=filter
if [ "\${1:-}" = "-t" ]; then TBL=\$2; shift 2; fi
OP=\${1:-}; CHN=\${2:-}; shift 2 2>/dev/null || :
FULL="\$*"

if [ "\$CMD" = ip6tables ]; then
  if [ -n "\${STUB_IP6TABLES_FAIL_ON:-}" ]; then
    case "\$TBL \$OP \$CHN \$FULL" in *"\$STUB_IP6TABLES_FAIL_ON"*) exit 1 ;; esac
  fi
  [ "\$TBL" = nat ] && [ "\${STUB_IP6TABLES_NO_NAT:-0}" = 1 ] && exit 1
  if [ "\${STUB_IP6TABLES_NO_TPROXY:-0}" = 1 ]; then
    case "\$FULL" in *"-j TPROXY"*) exit 1 ;; esac
  fi
  if [ "\${STUB_IP6TABLES_NO_REJECT:-0}" = 1 ]; then
    case "\$FULL" in *"-j REJECT"*) exit 1 ;; esac
  fi
fi

TDIR="\$STATE/ipt/\$CMD/\$TBL"
[ -d "\$TDIR" ] || exit 1
CFILE="\$TDIR/\$CHN"

is_builtin() {
  case "\$1" in PREROUTING|INPUT|FORWARD|OUTPUT|POSTROUTING) return 0 ;; *) return 1 ;; esac
}

check_ipsets() {
  _prev=
  for _tok in \$@; do
    if [ "\$_prev" = "--match-set" ]; then
      [ -f "\$STATE/ipsets/\$_tok.meta" ] || exit 1
    fi
    _prev=\$_tok
  done
}

case "\$OP" in
  -N)
    [ ! -f "\$CFILE" ] || exit 1
    : > "\$CFILE"
    ;;
  -F)
    [ -f "\$CFILE" ] || exit 1
    : > "\$CFILE"
    ;;
  -X)
    [ -f "\$CFILE" ] || exit 1
    is_builtin "\$CHN" && exit 1
    [ ! -s "\$CFILE" ] || exit 1
    for _f in "\$TDIR"/*; do
      [ -f "\$_f" ] || continue
      grep -Eq -- "-j \$CHN\$" "\$_f" && exit 1
    done
    rm -f "\$CFILE"
    ;;
  -A)
    [ -f "\$CFILE" ] || exit 1
    check_ipsets "\$@"
    printf '%s\\n' "\$*" >> "\$CFILE"
    ;;
  -I)
    [ -f "\$CFILE" ] || exit 1
    POS=1
    case "\${1:-}" in
      ''|*[!0-9]*) ;;
      *) POS=\$1; shift ;;
    esac
    check_ipsets "\$@"
    RULE=\$*
    awk -v pos="\$POS" -v r="\$RULE" '
      BEGIN { ins = 0 }
      NR == pos { print r; ins = 1 }
      { print }
      END { if (!ins) print r }
    ' "\$CFILE" > "\$CFILE.tmp" && mv "\$CFILE.tmp" "\$CFILE"
    ;;
  -D)
    [ -f "\$CFILE" ] || exit 1
    RULE=\$*
    awk -v r="\$RULE" '
      !done && \$0 == r { done = 1; next }
      { print }
      END { exit (done ? 0 : 1) }
    ' "\$CFILE" > "\$CFILE.tmp" || { rm -f "\$CFILE.tmp"; exit 1; }
    mv "\$CFILE.tmp" "\$CFILE"
    ;;
  -C)
    [ -f "\$CFILE" ] || exit 1
    grep -Fxq -- "\$*" "\$CFILE"
    ;;
  -S)
    [ -f "\$CFILE" ] || exit 1
    if is_builtin "\$CHN"; then printf '%s\\n' "-P \$CHN ACCEPT"; else printf '%s\\n' "-N \$CHN"; fi
    sed "s/^/-A \$CHN /" "\$CFILE"
    ;;
  *)
    exit 1
    ;;
esac
`;

const IPSET_STUB_SH = `#!/bin/dash
set -u
STATE=\$STUB_STATE_DIR
SUB=\${1:-}; NAME=\${2:-}; shift 2 2>/dev/null || :
META="\$STATE/ipsets/\$NAME.meta"
ENTRIES="\$STATE/ipsets/\$NAME.entries"

case "\$SUB" in
  create)
    TYPE=\${1:-}; shift 1 2>/dev/null || :
    FAM=inet; EXIST=0
    while [ \$# -gt 0 ]; do
      case "\$1" in
        family) FAM=\$2; shift 2 ;;
        -exist) EXIST=1; shift ;;
        *) shift ;;
      esac
    done
    if [ -f "\$META" ]; then
      [ "\$EXIST" = 1 ] || exit 1
    else
      printf '%s %s\\n' "\$TYPE" "\$FAM" > "\$META"
      : > "\$ENTRIES"
    fi
    ;;
  add)
    ENTRY=\${1:-}
    [ -f "\$META" ] || exit 1
    read -r TYPE FAM < "\$META"
    if [ "\$TYPE" = "hash:ip" ]; then
      case "\$FAM:\$ENTRY" in
        inet:*:*) exit 1 ;;
        inet6:*.*) exit 1 ;;
      esac
    fi
    grep -Fxq -- "\$ENTRY" "\$ENTRIES" || printf '%s\\n' "\$ENTRY" >> "\$ENTRIES"
    ;;
  restore)
    while read -r OP SET CIDR EXTRA; do
      [ "\$OP" = add ] && [ -z "\$EXTRA" ] && [ -f "\$STATE/ipsets/\$SET.meta" ] || exit 1
      printf '%s\\n' "\$CIDR" >> "\$STATE/ipsets/\$SET.entries"
    done
    ;;
  rename)
    DEST=\$1
    [ ! -f "\$STATE/ipsets/\$DEST.meta" ] || exit 1
    mv "\$META" "\$STATE/ipsets/\$DEST.meta" && mv "\$ENTRIES" "\$STATE/ipsets/\$DEST.entries" || exit 1
    ;;
  list)
    [ -f "\$META" ] || exit 1
    printf 'Number of entries: %s\\n' "\$(awk 'END { print NR }' "\$ENTRIES")"
    ;;
  destroy)
    [ -f "\$META" ] || exit 1
    if grep -Fq -- "--match-set \$NAME " "\$STATE"/ipt/*/*/* 2>/dev/null; then
      exit 1
    fi
    rm -f "\$META" "\$ENTRIES"
    ;;
  *)
    exit 1
    ;;
esac
`;

const IP_STUB_SH = `#!/bin/dash
set -u
STATE=\$STUB_STATE_DIR
FAM=4
if [ "\${1:-}" = "-6" ]; then FAM=6; shift; fi
OBJ=\${1:-}; SUB=\${2:-}; shift 2 2>/dev/null || :
RFILE="\$STATE/ip/\$FAM/rules"

case "\$OBJ:\$SUB" in
  rule:show)
    [ -f "\$RFILE" ] && awk -F'|' '{ printf "%s:\\tfrom all fwmark %s lookup %s\\n", \$1, \$2, \$3 }' "\$RFILE"
    ;;
  rule:add)
    FWM=; TBL=; PREF=
    while [ \$# -gt 0 ]; do
      case "\$1" in
        fwmark) FWM=\$2; shift 2 ;;
        lookup) TBL=\$2; shift 2 ;;
        pref) PREF=\$2; shift 2 ;;
        *) shift ;;
      esac
    done
    printf '%s|%s|%s\\n' "\$PREF" "\$FWM" "\$TBL" >> "\$RFILE"
    ;;
  rule:del)
    PREF=; FWM=; TBL=
    while [ \$# -gt 0 ]; do
      case "\$1" in
        pref) PREF=\$2; shift 2 ;;
        fwmark) FWM=\$2; shift 2 ;;
        lookup) TBL=\$2; shift 2 ;;
        *) shift ;;
      esac
    done
    [ -f "\$RFILE" ] || exit 1
    awk -F'|' -v p="\$PREF" -v f="\$FWM" -v t="\$TBL" '
      !done && (p == "" || \$1 == p) && (f == "" || \$2 == f) && (t == "" || \$3 == t) { done = 1; next }
      { print }
      END { exit (done ? 0 : 1) }
    ' "\$RFILE" > "\$RFILE.tmp" || { rm -f "\$RFILE.tmp"; exit 1; }
    mv "\$RFILE.tmp" "\$RFILE"
    ;;
  route:replace)
    TBL=; ENTRY=
    while [ \$# -gt 0 ]; do
      if [ "\$1" = table ]; then TBL=\$2; shift 2; else ENTRY="\${ENTRY:+\$ENTRY }\$1"; shift; fi
    done
    printf '%s\\n' "\$ENTRY" > "\$STATE/ip/\$FAM/route.\$TBL"
    ;;
  route:flush)
    TBL=
    while [ \$# -gt 0 ]; do
      if [ "\$1" = table ]; then TBL=\$2; shift 2; else shift; fi
    done
    rm -f "\$STATE/ip/\$FAM/route.\$TBL"
    ;;
  route:show)
    case " \$* " in
      *" dev "*)
        [ "\$FAM" = 6 ] && [ -f "\$STUB_LAN6_ROUTES_FILE" ] && cat "\$STUB_LAN6_ROUTES_FILE"
        ;;
      *" table "*)
        TBL=
        while [ \$# -gt 0 ]; do
          if [ "\$1" = table ]; then TBL=\$2; shift 2; else shift; fi
        done
        [ -f "\$STATE/ip/\$FAM/route.\$TBL" ] && cat "\$STATE/ip/\$FAM/route.\$TBL"
        ;;
    esac
    ;;
  *)
    exit 1
    ;;
esac
`;

const SINGBOX_STUB_SH = `#!/bin/dash
set -u
case "\${1:-}" in
  version)
    echo "sing-box version 1.14.4"
    exit 0
    ;;
  check)
    [ "\${STUB_SINGBOX_CHECK_FAIL:-0}" = 1 ] && { echo "stub sing-box check failed" >&2; exit 1; }
    _cfg=
    shift
    while [ \$# -gt 0 ]; do
      if [ "\$1" = "-c" ]; then _cfg=\$2; shift 2; else shift; fi
    done
    jq -e 'all(.inbounds[]?; .type == "tproxy" or .type == "direct" or .type == "mixed" or .type == "tun" or .type == "socks" or .type == "http")' "\$_cfg" >/dev/null 2>&1 || { echo "invalid json or unknown inbound type" >&2; exit 1; }
    jq -e '[.inbounds[]? | select(.listen_port != null) | "\\(.listen // "0.0.0.0"):\\(.listen_port)"] | length == (unique | length)' "\$_cfg" >/dev/null 2>&1 || { echo "duplicate listen port" >&2; exit 1; }
    exit 0
    ;;
  run)
    [ "\${STUB_SINGBOX_RUN_FAIL:-0}" = 1 ] && { echo "stub sing-box run failed" >&2; exit 1; }
    _cfg=
    shift
    while [ \$# -gt 0 ]; do
      if [ "\$1" = "-c" ]; then _cfg=\$2; shift 2; else shift; fi
    done
    if [ -n "\${STUB_FAIL_IF_CFG_CONTAINS:-}" ] && grep -Fq "\$STUB_FAIL_IF_CFG_CONTAINS" "\$_cfg" 2>/dev/null; then
      echo "stub sing-box run failed for \$STUB_FAIL_IF_CFG_CONTAINS" >&2
      exit 1
    fi
    mkdir -p "\$STUB_PROC/\$\$/fd" "\$STUB_PROC/net"
    if [ -r "\$STUB_PROC/sys/net/core/rmem_default" ]; then
      cp "\$STUB_PROC/sys/net/core/rmem_default" "\$STUB_PROC/\$\$/rmem_at_start"
    fi
    printf '%s\\0run\\0-c\\0%s\\0' "\$0" "\$_cfg" > "\$STUB_PROC/\$\$/cmdline"
    printf 'VmRSS:\\t20480 kB\\n' > "\$STUB_PROC/\$\$/status"
    printf '1 (sing-box) S 1 1 1 0 -1 0 0 0 0 0 0 0 0 0 20 0 1 0 100 0 0\\n' > "\$STUB_PROC/\$\$/stat"
    printf '1000.00 500.00\\n' > "\$STUB_PROC/uptime"

    _cnt=\$(cat "\$STUB_START_COUNT" 2>/dev/null || echo 0)
    echo \$((_cnt + 1)) > "\$STUB_START_COUNT"

    for _nf in tcp udp tcp6 udp6; do
      if [ -f "\$STUB_PROC/net/\$_nf" ]; then
        awk 'NR == 1 || \$10 !~ /^900[0-9][0-9]\$/' "\$STUB_PROC/net/\$_nf" > "\$STUB_PROC/net/\$_nf.tmp" && mv "\$STUB_PROC/net/\$_nf.tmp" "\$STUB_PROC/net/\$_nf"
      else
        printf '  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\\n' > "\$STUB_PROC/net/\$_nf"
      fi
    done

    _ino=90001
    _fd=10
    jq -r '
      def has_net(\$n): (.network == null) or (.network == \$n) or ((.network | type) == "array" and (.network | index(\$n) != null));
      .inbounds[]? | select(.type == "tproxy" or .type == "mixed") |
      [(.type // ""), (.listen // ""), (.listen_port // 0 | tostring), (if has_net("tcp") then "1" else "0" end), (if has_net("udp") then "1" else "0" end)] | join(" ")
    ' "\$_cfg" | while read -r _t _l _p _tcp _udp; do
      [ "\$_p" -gt 0 ] 2>/dev/null || continue
      _h=\$(printf '%04X' "\$_p")
      case "\$_l" in
        0.0.0.0) _ah4=00000000 ;;
        127.0.0.1) _ah4=0100007F ;;
        *.*.*.*) _ah4=\$(printf '%s' "\$_l" | awk -F. '{ printf "%02X%02X%02X%02X", \$4, \$3, \$2, \$1 }') ;;
        *) _ah4= ;;
      esac
      if [ -n "\$_ah4" ]; then
        if [ "\$_tcp" = 1 ]; then
          printf '   0: %s:%s 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 %s\\n' "\$_ah4" "\$_h" "\$_ino" >> "\$STUB_PROC/net/tcp"
          ln -s "socket:[\$_ino]" "\$STUB_PROC/\$\$/fd/\$_fd" 2>/dev/null || :
          _ino=\$((_ino + 1)); _fd=\$((_fd + 1))
        fi
        if [ "\$_t" = tproxy ] && [ "\$_udp" = 1 ]; then
          printf '   0: %s:%s 00000000:0000 07 00000000:00000000 00:00000000 00000000     0        0 %s\\n' "\$_ah4" "\$_h" "\$_ino" >> "\$STUB_PROC/net/udp"
          ln -s "socket:[\$_ino]" "\$STUB_PROC/\$\$/fd/\$_fd" 2>/dev/null || :
          _ino=\$((_ino + 1)); _fd=\$((_fd + 1))
        fi
      fi
      case "\$_l" in
        ::1)
          [ "\$_tcp" = 1 ] && printf '   0: 00000000000000000000000001000000:%s 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 %s\\n' "\$_h" "\$_ino" >> "\$STUB_PROC/net/tcp6"
          [ "\$_udp" = 1 ] && printf '   0: 00000000000000000000000001000000:%s 00000000000000000000000000000000:0000 07 00000000:00000000 00:00000000 00000000     0        0 %s\\n' "\$_h" "\$_ino" >> "\$STUB_PROC/net/udp6"
          ;;
        ::)
          [ "\$_tcp" = 1 ] && printf '   0: 00000000000000000000000000000000:%s 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 %s\\n' "\$_h" "\$_ino" >> "\$STUB_PROC/net/tcp6"
          [ "\$_udp" = 1 ] && printf '   0: 00000000000000000000000000000000:%s 00000000000000000000000000000000:0000 07 00000000:00000000 00:00000000 00000000     0        0 %s\\n' "\$_h" "\$_ino" >> "\$STUB_PROC/net/udp6"
          ;;
      esac
    done

    if [ -n "\${STUB_TZ_OUT:-}" ]; then
      printf '%s\\n' "\${TZ:-}" > "\$STUB_TZ_OUT"
    fi

    cleanup() {
      rm -rf "\$STUB_PROC/\$\$"
      for _nf in tcp udp tcp6 udp6; do
        if [ -f "\$STUB_PROC/net/\$_nf" ]; then
          awk 'NR == 1 || \$10 !~ /^900[0-9][0-9]\$/' "\$STUB_PROC/net/\$_nf" > "\$STUB_PROC/net/\$_nf.tmp" && mv "\$STUB_PROC/net/\$_nf.tmp" "\$STUB_PROC/net/\$_nf"
        fi
      done
      exit 0
    }
    trap cleanup TERM INT
    while :; do sleep 1; done
    ;;
esac
`;

let sbhelperBuild;
test.after(() => {
  if (sbhelperBuild) fs.rmSync(path.dirname(sbhelperBuild), { recursive: true, force: true });
});
function sbhelperBinary() {
  if (!sbhelperBuild) {
    sbhelperBuild = path.join(fs.mkdtempSync(path.join(os.tmpdir(), "sbhelper-")), "sbhelper");
    execFileSync("go", ["build", "-o", sbhelperBuild, "."], { cwd: path.join(REPO_ROOT, "sbhelper"), stdio: "pipe" });
  }
  return sbhelperBuild;
}

function createMerlinHarness(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "sb-merlin-"));
  const addonDir = path.join(root, "jffs/addons/singbox");
  const dataDir = path.join(root, "opt/share/singbox");
  const webDir = path.join(root, "tmp/var/wwwext/singbox");
  const runDir = path.join(root, "tmp/singbox");
  const procDir = path.join(root, "proc");
  const scriptsDir = path.join(root, "jffs/scripts");
  const settingsFile = path.join(root, "jffs/addons/custom_settings.txt");
  const stubBin = path.join(root, "bin");
  const stateDir = path.join(root, "state");
  const lan6File = path.join(stateDir, "lan6_routes.txt");
  const startCountFile = path.join(stateDir, "start_count");

  for (const dir of [
    addonDir,
    path.join(dataDir, "bin"),
    webDir,
    runDir,
    path.join(procDir, "net"),
    scriptsDir,
    stubBin,
    stateDir,
    path.join(stateDir, "ipsets"),
    path.join(stateDir, "ip/4"),
    path.join(stateDir, "ip/6"),
    path.join(root, "www/user"),
  ]) {
    fs.mkdirSync(dir, { recursive: true });
  }
  const builtinsByTable = {
    mangle: ["PREROUTING", "INPUT", "FORWARD", "OUTPUT", "POSTROUTING"],
    nat: ["PREROUTING", "INPUT", "OUTPUT", "POSTROUTING"],
    filter: ["INPUT", "FORWARD", "OUTPUT"],
  };
  for (const cmd of ["iptables", "ip6tables"]) {
    for (const [tbl, chains] of Object.entries(builtinsByTable)) {
      const tdir = path.join(stateDir, "ipt", cmd, tbl);
      fs.mkdirSync(tdir, { recursive: true });
      for (const chn of chains) fs.writeFileSync(path.join(tdir, chn), "");
    }
  }
  fs.writeFileSync(path.join(stateDir, "ip/4/rules"), "");
  fs.writeFileSync(path.join(stateDir, "ip/6/rules"), "");
  fs.writeFileSync(settingsFile, "");
  fs.writeFileSync(path.join(procDir, "uptime"), "1000.00 500.00\n");
  fs.writeFileSync(path.join(procDir, "net/arp"), "IP address HW type Flags HW address Mask Device\n");
  fs.writeFileSync(lan6File, "240e:3b4:1234::/64 proto kernel metric 256 pref medium\nfe80::/64 proto kernel metric 256\n");

  fs.writeFileSync(path.join(stubBin, "iptables"), IPTABLES_STUB_SH, { mode: 0o755 });
  fs.writeFileSync(path.join(stubBin, "ip6tables"), IPTABLES_STUB_SH, { mode: 0o755 });
  fs.writeFileSync(path.join(stubBin, "ipset"), IPSET_STUB_SH, { mode: 0o755 });
  fs.writeFileSync(path.join(stubBin, "ip"), IP_STUB_SH, { mode: 0o755 });
  fs.writeFileSync(
    path.join(stubBin, "nvram"),
    '#!/bin/dash\ncase "${1:-}:${2:-}" in get:lan_ifname) echo br0;; get:lan_ipaddr) echo 192.0.2.1;; esac\n',
    { mode: 0o755 },
  );
  for (const noop of ["modprobe", "fc", "logger", "cru"]) {
    fs.writeFileSync(path.join(stubBin, noop), "#!/bin/dash\nexit 0\n", { mode: 0o755 });
  }
  const singboxBin = path.join(dataDir, "bin/sing-box");
  fs.writeFileSync(singboxBin, SINGBOX_STUB_SH, { mode: 0o755 });
  fs.copyFileSync(sbhelperBinary(), path.join(dataDir, "bin/sbhelper"));
  fs.chmodSync(path.join(dataDir, "bin/sbhelper"), 0o755);

  const rewritePaths = (src) =>
    src
      .replaceAll("/jffs/addons/singbox", addonDir)
      .replaceAll("/opt/share/singbox", dataDir)
      .replaceAll("/tmp/var/wwwext/singbox", webDir)
      .replaceAll("/jffs/addons/custom_settings.txt", settingsFile)
      .replaceAll("/usr/sbin/helper.sh", path.join(root, "usr/sbin/helper.sh"))
      .replaceAll("/tmp/singbox", runDir)
      .replaceAll("/jffs/scripts", scriptsDir)
      .replaceAll("/var/lib/misc/dnsmasq.leases", path.join(root, "var/lib/misc/dnsmasq.leases"))
      .replaceAll("/www/user", path.join(root, "www/user"))
      .replaceAll("/www/require/modules/menuTree.js", path.join(root, "www/menuTree.js"))
      .replaceAll("/tmp/menuTree.js", path.join(root, "tmp/menuTree.js"))
      .replaceAll("/etc/localtime", path.join(root, "etc/localtime"))
      .replaceAll("/proc/", `${procDir}/`);

  const singboxSh = path.join(addonDir, "singbox.sh");
  const uninstallSh = path.join(addonDir, "uninstall.sh");
  fs.writeFileSync(singboxSh, rewritePaths(fs.readFileSync(path.join(REPO_ROOT, "singbox/singbox.sh"), "utf8")), { mode: 0o755 });
  fs.writeFileSync(uninstallSh, rewritePaths(fs.readFileSync(path.join(REPO_ROOT, "singbox/uninstall.sh"), "utf8")), { mode: 0o755 });

  const env = {
    ...process.env,
    PATH: `${stubBin}:/bin:/usr/bin:/sbin:/usr/sbin`,
    STUB_STATE_DIR: stateDir,
    STUB_LAN6_ROUTES_FILE: lan6File,
    STUB_PROC: procDir,
    STUB_START_COUNT: startCountFile,
    http_proxy: "http://127.0.0.1:9",
    no_proxy: "",
  };

  t.after(() => {
    const pidFile = path.join(runDir, "sing-box.pid");
    if (fs.existsSync(pidFile)) {
      const pid = Number(fs.readFileSync(pidFile, "utf8").trim());
      if (pid > 0) {
        try {
          process.kill(pid, "SIGKILL");
        } catch {}
      }
    }
    fs.rmSync(root, { recursive: true, force: true });
  });

  const runDash = (script, extraEnv = {}) =>
    spawnSync("/bin/dash", ["-c", script], {
      encoding: "utf8",
      env: { ...env, ...extraEnv },
      cwd: root,
      timeout: 15000,
    });

  const singboxLib = path.join(root, "singbox.lib.sh");
  const libSrc = fs
    .readFileSync(singboxSh, "utf8")
    .replace(/\ncase "\$\{1:-\}" in[\s\S]*$/, "\n");
  fs.writeFileSync(singboxLib, libSrc, { mode: 0o755 });

  const readLines = (file) =>
    fs.existsSync(file) ? fs.readFileSync(file, "utf8").split("\n").filter(Boolean) : [];

  return {
    root,
    addonDir,
    dataDir,
    webDir,
    runDir,
    procDir,
    settingsFile,
    stateDir,
    lan6File,
    startCountFile,
    singboxSh,
    singboxLib,
    uninstallSh,
    setSettings(map) {
      const lines = Object.entries(map).map(([k, v]) => `${k} ${v}`);
      fs.writeFileSync(settingsFile, lines.length ? `${lines.join("\n")}\n` : "");
    },
    writeConfig(cfg, file = path.join(dataDir, "config.json")) {
      fs.writeFileSync(file, JSON.stringify(cfg, null, 2));
      return file;
    },
    readState() {
      const out = { iptables: {}, ip6tables: {}, ipsets: {}, ip4: { rules: [], routes: {} }, ip6: { rules: [], routes: {} } };
      for (const cmd of ["iptables", "ip6tables"]) {
        for (const tbl of ["mangle", "nat", "filter"]) {
          out[cmd][tbl] = {};
          const tdir = path.join(stateDir, "ipt", cmd, tbl);
          for (const chn of fs.readdirSync(tdir)) {
            out[cmd][tbl][chn] = readLines(path.join(tdir, chn));
          }
        }
      }
      const isetDir = path.join(stateDir, "ipsets");
      for (const f of fs.readdirSync(isetDir)) {
        if (!f.endsWith(".meta")) continue;
        const name = f.slice(0, -5);
        const [type, family] = fs.readFileSync(path.join(isetDir, f), "utf8").trim().split(/\s+/);
        out.ipsets[name] = { type, family, entries: readLines(path.join(isetDir, `${name}.entries`)) };
      }
      for (const fam of ["4", "6"]) {
        const key = `ip${fam}`;
        const fdir = path.join(stateDir, "ip", fam);
        out[key].rules = readLines(path.join(fdir, "rules")).map((line) => {
          const [pref, fwmark, table] = line.split("|");
          return { pref, fwmark, table };
        });
        for (const f of fs.readdirSync(fdir)) {
          if (f.startsWith("route.")) out[key].routes[f.slice(6)] = readLines(path.join(fdir, f));
        }
      }
      return out;
    },
    startCount() {
      return fs.existsSync(startCountFile) ? Number(fs.readFileSync(startCountFile, "utf8").trim()) : 0;
    },
    runCmd(args, extraEnv = {}) {
      const res = spawnSync("/bin/dash", [singboxSh, ...args], {
        encoding: "utf8",
        env: { ...env, ...extraEnv },
        cwd: root,
        timeout: 15000,
      });
      assert.equal(res.error, undefined, `runCmd(${args.join(" ")}) spawn error: ${res.error?.message}`);
      assert.equal(res.signal, null, `runCmd(${args.join(" ")}) terminated by signal ${res.signal}`);
      return res;
    },
    runFn(code, extraEnv = {}) {
      const res = runDash(`. "${singboxLib}"\n${code}`, extraEnv);
      assert.equal(res.error, undefined, `runFn spawn error: ${res.error?.message}`);
      assert.equal(res.signal, null, `runFn terminated by signal ${res.signal}`);
      return res;
    },
    runUninstall(extraEnv = {}) {
      const res = spawnSync("/bin/dash", [uninstallSh], {
        encoding: "utf8",
        env: { ...env, ...extraEnv },
        cwd: root,
        timeout: 15000,
      });
      assert.equal(res.error, undefined, `runUninstall spawn error: ${res.error?.message}`);
      assert.equal(res.signal, null, `runUninstall terminated by signal ${res.signal}`);
      return res;
    },
  };
}

test("syntax checks pass for all JS, shell, and ASP script blocks", () => {
  execFileSync(process.execPath, ["--check", path.join(REPO_ROOT, "tests/verify.mjs")]);
  for (const rel of [
    "singbox/singbox.sh",
    "singbox/uninstall.sh",
    "singbox/install.sh",
    "push.sh",
    "build.sh",
  ]) {
    execFileSync("/bin/dash", ["-n", path.join(REPO_ROOT, rel)], { stdio: "pipe" });
  }
  execFileSync("go", ["vet", "./..."], { cwd: path.join(REPO_ROOT, "sbhelper"), stdio: "pipe" });
  const asp = fs.readFileSync(path.join(REPO_ROOT, "singbox/web/singbox.asp"), "utf8");
  const match = asp.match(/<script type="text\/javascript">\n([\s\S]*?)<\/script>/);
  assert.ok(match, "singbox.asp should contain inline script block");
  const jsSource = match[1].replace("<% get_custom_settings(); %>", "{}");
  new vm.Script(jsSource, { filename: "singbox.asp" });
});

test("sbhelper aggregates connection snapshots and limits public fields", () => {
  execFileSync("go", ["test", "./..."], { cwd: path.join(REPO_ROOT, "sbhelper"), stdio: "inherit" });
});

test("singbox.sh build_run_config_to injects plugin inbounds per IPv6 mode and rejects port conflicts", (t) => {
  const h = createMerlinHarness(t);
  const userInbounds = [
    { type: "tun", tag: "tun-in", interface_name: "tun0" },
    { type: "redirect", tag: "redir-in", listen: "0.0.0.0", listen_port: 7900 },
    { type: "socks", tag: "socks-in", listen: "127.0.0.1", listen_port: 7902 },
  ];
  const render = (ipv6, dns6, cfg = makeRouterConfig({ dualStack: true, extraInbounds: userInbounds })) => {
    h.writeConfig(cfg);
    const out = path.join(h.root, "run.json");
    const res = h.runFn(`build_run_config_to "${out}" ${ipv6} ${dns6}`);
    return { res, run: res.status === 0 ? JSON.parse(fs.readFileSync(out, "utf8")) : null };
  };
  // 入站顺序对 sing-box 没有意义，按 tag 比较。
  const byTag = (ins) => [...ins].sort((a, b) => a.tag.localeCompare(b.tag));
  const dns4 = { type: "direct", tag: "dns-in", listen: "0.0.0.0", listen_port: 7853 };
  const dns6 = { type: "direct", tag: "dns-in-v6", listen: "::", listen_port: 7854 };
  const socks = userInbounds[2];
  const tp4 = { type: "tproxy", tag: "tproxy-in", listen: "0.0.0.0", listen_port: 7893 };
  const tp6 = { type: "tproxy", tag: "tproxy-in-v6", listen: "::1", listen_port: 7894 };

  const v4 = render(0, "disabled").run;
  assert.deepStrictEqual(byTag(v4.inbounds), [dns4, socks, tp4]);
  assert.deepStrictEqual(v4.route.rules.slice(0, 3), [
    { inbound: ["tproxy-in"], action: "sniff" },
    { inbound: ["dns-in"], action: "hijack-dns" },
    { inbound: ["tproxy-in"], protocol: "dns", action: "hijack-dns" },
  ]);
  assert.equal(v4.dns.strategy, "ipv4_only");
  assert.deepStrictEqual(v4.dns.rules[0], { query_type: ["AAAA"], action: "predefined" });
  assert.equal(v4.dns.servers.find((s) => s.type === "fakeip").inet6_range, "fc00::/18");
  assert.equal(v4.route.default_domain_resolver.strategy, "ipv4_only");
  assert.equal(v4.route.rules.find((r) => r.action === "resolve").strategy, "ipv4_only");

  const rej = render(1, "reject-local").run;
  assert.deepStrictEqual(byTag(rej.inbounds), [dns4, socks, tp4, tp6]);
  assert.equal(rej.dns.strategy, "prefer_ipv4");
  assert.notDeepStrictEqual(rej.dns.rules[0], { query_type: ["AAAA"], action: "predefined" });

  // An IPv4-only config still gets the IPv6 inbounds.
  const nat = render(1, "nat-redirect", makeRouterConfig({ dualStack: false, extraInbounds: userInbounds })).run;
  assert.deepStrictEqual(byTag(nat.inbounds), [dns4, dns6, socks, tp4, tp6]);
  assert.deepStrictEqual(nat.route.rules.slice(0, 3), [
    { inbound: ["tproxy-in", "tproxy-in-v6"], action: "sniff" },
    { inbound: ["dns-in", "dns-in-v6"], action: "hijack-dns" },
    { inbound: ["tproxy-in", "tproxy-in-v6"], protocol: "dns", action: "hijack-dns" },
  ]);

  // sing-box check does not catch port conflicts, so the build must.
  for (const [port, other] of [[7893, "tproxy-in"], [9090, "clash_api"]]) {
    const { res } = render(1, "nat-redirect", makeRouterConfig({ extraInbounds: [{ ...socks, listen_port: port }] }));
    assert.notEqual(res.status, 0);
    assert.match(res.stderr, new RegExp(`入站 socks-in 与 ${other} 的端口 ${port} 冲突`));
  }
});

test("singbox.sh valid_clients normalizes, deduplicates, and resists shell globbing", (t) => {
  const h = createMerlinHarness(t);
  fs.writeFileSync(path.join(h.root, "canary-file"), "x");

  const tokens = [
    "192.0.2.10",
    "AA:BB:CC:DD:EE:FF",
    "aa:bb:cc:dd:ee:ff",
    ...IPV6_FIXTURES.valid,
    ...IPV6_FIXTURES.invalid,
  ];
  h.setSettings({ singbox_clients: tokens.join(",") });
  const res = h.runFn("valid_clients");
  assert.equal(res.status, 0);
  const lines = res.stdout.trim().split("\n").filter(Boolean);

  assert.deepStrictEqual(lines, [
    "192.0.2.10",
    "aa:bb:cc:dd:ee:ff",
    "2001:db8::1",
    "240e:3b4:1234::10",
    "fd12:3456:789a::1",
    "fe00::1",
    "fec0::1",
    "2400:da00::6666",
    "1:2:3:4:5:6:7:8",
    "::",
    "::1",
    "fe80::1",
    "fe90::1",
    "fea0::1",
    "febf::ffff",
    "ff02::1",
    "ff00::1",
  ]);
  assert.equal(lines.includes("canary-file"), false);
});

test("singbox.sh sample_status passes the selected LAN, IPv6 mode and MAC to sbhelper", (t) => {
  const h = createMerlinHarness(t);
  const mac = "aa:bb:cc:dd:ee:01";
  h.setSettings({ singbox_ipv6: "1", singbox_clients: mac.toUpperCase() });
  fs.appendFileSync(path.join(h.procDir, "net/arp"), [
    `192.0.2.10 0x1 0x2 ${mac} * br7`,
    "192.0.2.11 0x1 0x2 aa:bb:cc:dd:ee:02 * br0",
  ].join("\n") + "\n");
  const result = h.runFn("lan_if() { echo br7; }\nsample_status");
  assert.equal(result.status, 0, result.stderr);
  const status = JSON.parse(fs.readFileSync(path.join(h.webDir, "status.json")));
  assert.equal(status.ipv6, "1");
  assert.equal(status.clients, mac);
  const clients = JSON.parse(fs.readFileSync(path.join(h.webDir, "clients.json")));
  assert.deepEqual(clients, [{ ip: "192.0.2.10", mac, name: "" }]);
});

test("mainland IP bypass retains the active policy on invalid rules and removes both sets when disabled", (t) => {
  const h = createMerlinHarness(t);
  h.writeConfig(makeRouterConfig({ dualStack: true }));
  const settings = { singbox_enable: "1", singbox_ipv6: "1", singbox_self: "1", singbox_cn_bypass: "1" };
  h.setSettings(settings);
  const rulesDir = path.join(h.dataDir, "rules");
  fs.mkdirSync(rulesDir, { recursive: true });
  function writeRules(name, rules) {
    fs.writeFileSync(path.join(rulesDir, name), JSON.stringify({ version: 2, rules }));
  }
  const v4 = "skk-ip-china.json";
  const v6 = "skk-ip-china-ipv6.json";
  writeRules(v4, [{ ip_cidr: ["1.2.4.0/24"], domain: ["ignored.example"] }]);
  writeRules(v6, [{ ip_cidr: ["2001:250::/30"] }]);
  const applied = h.runCmd(["converge"]);
  assert.equal(applied.status, 0, applied.stderr);
  const initial = h.readState();
  assert.equal(h.runFn("prepare_cn_sets 1 1").status, 0);
  h.setSettings({ ...settings, singbox_cn_bypass: "0", singbox_ipv6: "0" });
  assert.equal(h.runFn("apply_firewall 1 1").status, 0);
  assert.deepEqual(h.readState(), initial);
  assert.equal(h.runFn("ipt -D SINGBOX_LAN -m set --match-set SINGBOX_CN4 dst -j RETURN").status, 0);
  assert.notEqual(h.runFn("firewall4_present").status, 0);
  h.setSettings(settings);
  assert.equal(h.runCmd(["firewall"]).status, 0);
  for (const [cmd, chain, check] of [
    ["iptables", "SINGBOX_DNS", "firewall4_present"],
    ["ip6tables", "SINGBOX_DNS6", "firewall6_present"],
  ]) {
    assert.equal(h.runFn(`${cmd} -t nat -F ${chain}`).status, 0);
    assert.notEqual(h.runFn(check).status, 0);
    assert.notEqual(h.runFn("existing_firewall_present").status, 0);
    assert.equal(h.runCmd(["firewall"]).status, 0);
    assert.equal(h.runFn(check).status, 0);
  }
  assert.deepEqual(initial.ipsets.SINGBOX_CN4.entries, ["1.2.4.0/24"]);
  assert.deepEqual(initial.ipsets.SINGBOX_CN6.entries, ["2001:250::/30"]);
  assert.equal(h.runFn("firewall_present").status, 0);
  for (const reply of ["return 0", "echo 'Number of entries: 0'", "echo 'Number of entries: 1'; return 1"]) {
    const check = h.runFn(`ipset() { ${reply}; }; cn_bypass_present ipt SINGBOX_LAN SINGBOX_OUT SINGBOX_CN4`);
    assert.notEqual(check.status, 0);
  }
  for (const [tables, suffix, set] of [["iptables", "", "SINGBOX_CN4"], ["ip6tables", "6", "SINGBOX_CN6"]]) {
    const lan = initial[tables].mangle["SINGBOX_LAN" + suffix];
    const out = initial[tables].mangle["SINGBOX_OUT" + suffix];
    const match = `--match-set ${set} dst -j RETURN`;
    const lanIndex = lan.findIndex(line => line.includes(match));
    assert.ok(lan.findIndex(line => line.includes("--dport 53")) < lanIndex && lanIndex < lan.length - 1);
    const outIndex = out.findIndex(line => line.includes(match));
    assert.ok(outIndex > 0 && outIndex < out.length - 2);
  }
  writeRules(v4, [{ ip_cidr: ["223.5.5.0/24"] }]);
  for (const invalid of [
    [{ ip_cidr: ["2001:250::/30\nflush SINGBOX_CN4"] }],
    [{ ip_cidr: ["1.2.3.4/32"] }],
  ]) {
    writeRules(v6, invalid);
    assert.notEqual(h.runFn("prepare_cn_sets 1 1").status, 0);
    assert.deepEqual(h.readState().ipsets, initial.ipsets);
  }
  fs.rmSync(path.join(h.runDir, "cn.retry"), { force: true });
  fs.unlinkSync(path.join(rulesDir, v6));
  assert.notEqual(h.runCmd(["converge"], { STUB_SINGBOX_CHECK_FAIL: "1" }).status, 0);
  assert.ok(fs.existsSync(path.join(h.runDir, "cn.retry")));
  assert.deepEqual(h.readState(), initial);
  assert.match(fs.readFileSync(path.join(h.runDir, "last_error"), "utf8"), /sing-box check/);
  const pid = h.runFn("singbox_pid").stdout.trim();
  writeRules(v6, [{ ip_cidr: ["2400:3200::/32"] }]);
  assert.notEqual(h.runCmd(["converge"], { STUB_SINGBOX_CHECK_FAIL: "1" }).status, 0);
  assert.deepEqual(h.readState(), initial);
  assert.equal(h.runCmd(["cron"]).status, 0);
  assert.deepEqual(h.readState().ipsets.SINGBOX_CN4.entries, ["223.5.5.0/24"]);
  assert.deepEqual(h.readState().ipsets.SINGBOX_CN6.entries, ["2400:3200::/32"]);
  assert.equal(fs.existsSync(path.join(h.runDir, "last_error")), false);
  assert.equal(h.runFn("singbox_pid").stdout.trim(), pid);
  fs.unlinkSync(path.join(rulesDir, v6));
  assert.equal(h.runFn("ipt -F SINGBOX_LAN").status, 0);
  assert.notEqual(h.runFn("existing_firewall_present").status, 0);
  assert.notEqual(h.runCmd(["firewall"]).status, 0);
  const fallback = h.readState();
  assert.equal(fallback.ipsets.SINGBOX_CN4, undefined);
  assert.equal(fallback.ipsets.SINGBOX_CN6, undefined);
  assert.ok(fallback.iptables.mangle.PREROUTING.includes("-j SINGBOX_PRE"));
  assert.ok(fallback.ip6tables.mangle.PREROUTING.includes("-j SINGBOX_PRE6"));
  assert.equal(h.runFn("singbox_pid").status, 0);
  h.setSettings({ ...settings, singbox_ipv6: "0", singbox_self: "0" });
  assert.equal(h.runCmd(["converge"]).status, 0);
  assert.deepEqual(h.readState().ipsets.SINGBOX_CN4.entries, ["223.5.5.0/24"]);
  assert.equal(h.readState().ipsets.SINGBOX_CN6, undefined);
  const v4Pid = h.runFn("singbox_pid").stdout.trim();
  const v4Active = h.readState();
  fs.unlinkSync(path.join(rulesDir, v4));
  h.setSettings({ ...settings, singbox_ipv6: "0", singbox_self: "1" });
  assert.notEqual(h.runCmd(["converge"]).status, 0);
  assert.deepEqual(h.readState(), v4Active);
  assert.equal(h.runFn("singbox_pid").stdout.trim(), v4Pid);
  writeRules(v4, [{ ip_cidr: ["223.5.5.0/24"] }]);
  h.setSettings({ ...settings, singbox_ipv6: "1", singbox_self: "1" });
  assert.notEqual(h.runCmd(["converge"]).status, 0);
  assert.equal(h.runFn("singbox_pid").stdout.trim(), v4Pid);
  assert.deepEqual(h.readState(), v4Active);
  h.setSettings({ ...settings, singbox_cn_bypass: "0" });
  assert.equal(h.runCmd(["converge"]).status, 0);
  assert.equal(h.readState().ipsets.SINGBOX_CN4, undefined);
  assert.equal(h.readState().ipsets.SINGBOX_CN6, undefined);
  assert.equal(h.runFn("firewall_present").status, 0);
});

test("mainland IP bypass keeps takeover on cold start or crash and retries after the rules return", (t) => {
  const h = createMerlinHarness(t);
  h.writeConfig(makeRouterConfig({ dualStack: true }));
  h.setSettings({ singbox_enable: "1", singbox_ipv6: "1", singbox_cn_bypass: "1" });
  const lastError = path.join(h.runDir, "last_error");
  const rulesDir = path.join(h.dataDir, "rules");
  const v4 = path.join(rulesDir, "skk-ip-china.json");
  const v6 = path.join(rulesDir, "skk-ip-china-ipv6.json");
  const rule = ip_cidr => JSON.stringify({ version: 2, rules: [{ ip_cidr: [ip_cidr] }] });
  const upload = h.writeConfig(makeRouterConfig({ dualStack: true }), path.join(h.root, "first-upload.json"));
  const config = path.join(h.dataDir, "config.json");
  fs.unlinkSync(config);
  assert.notEqual(h.runCmd(["install-config", upload]).status, 0);
  assert.equal(fs.existsSync(config), false);
  assert.notEqual(h.runFn("singbox_pid").status, 0);
  fs.copyFileSync(upload, config);
  assert.notEqual(h.runCmd(["converge"]).status, 0);
  const firstPid = h.runFn("singbox_pid").stdout.trim();
  assert.ok(Number(firstPid) > 0);
  assert.match(fs.readFileSync(lastError, "utf8"), /skk-ip-china.json/);
  assert.equal(h.runFn("firewall_present 0").status, 0);
  assert.notEqual(h.runFn("firewall_present").status, 0);
  assert.equal(h.runFn("ipt -A SINGBOX_LAN -d 192.0.2.7 -j RETURN").status, 0);
  assert.equal(h.runCmd(["cron"]).status, 0);
  assert.equal(h.runFn("ipt -C SINGBOX_LAN -d 192.0.2.7 -j RETURN").status, 0);
  assert.equal(h.runFn("singbox_pid").stdout.trim(), firstPid);

  fs.mkdirSync(rulesDir, { recursive: true });
  fs.writeFileSync(v4, rule("1.2.4.0/24"));
  fs.writeFileSync(v6, rule("2001:250::/30"));
  assert.equal(h.runCmd(["cron"]).status, 0);
  assert.equal(h.runFn("firewall_present").status, 0);
  assert.equal(h.runFn("singbox_pid").stdout.trim(), firstPid);
  assert.equal(fs.existsSync(lastError), false);

  fs.unlinkSync(v6);
  process.kill(Number(firstPid), "SIGKILL");
  fs.rmSync(path.join(h.procDir, firstPid), { recursive: true, force: true });
  assert.equal(h.runCmd(["cron"]).status, 0);
  const restarted = h.runFn("singbox_pid").stdout.trim();
  assert.ok(Number(restarted) > 0 && restarted !== firstPid);
  assert.match(fs.readFileSync(lastError, "utf8"), /skk-ip-china-ipv6/);
  assert.equal(h.runFn("firewall_present 0").status, 0);
  fs.writeFileSync(v6, rule("2001:250::/30"));
  assert.equal(h.runCmd(["cron"]).status, 0);
  assert.equal(h.runFn("firewall_present").status, 0);
  assert.equal(h.runFn("singbox_pid").stdout.trim(), restarted);
  assert.equal(fs.existsSync(lastError), false);
});

test("singbox.sh apply_firewall + firewall_present + teardown in IPv6-off, reject-local, and nat-redirect modes", (t) => {
  const h = createMerlinHarness(t);
  h.writeConfig(makeRouterConfig({ dualStack: true }));

  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_self: "0",
    singbox_clients: "192.0.2.10,aa:bb:cc:dd:ee:ff,240e:3b4:1234::10",
  });
  let res = h.runCmd(["converge"]);
  assert.equal(res.status, 0, res.stderr);
  let st = h.readState();
  assert.deepStrictEqual(st.ipsets.SINGBOX_CLIENTS.entries, ["192.0.2.10"]);
  assert.deepStrictEqual(st.ipsets.SINGBOX_MACS.entries, ["aa:bb:cc:dd:ee:ff"]);
  assert.equal(st.ipsets.SINGBOX_CLIENTS6, undefined);
  assert.equal(st.ip6tables.mangle.SINGBOX_PRE6, undefined);
  const pre4 = st.iptables.mangle.SINGBOX_PRE;
  const fake4Idx = pre4.indexOf("-i br0 -d 198.18.0.0/15 -j SINGBOX_TP");
  const set4Idx = pre4.findIndex((r) => r.includes("--match-set SINGBOX_CLIENTS"));
  assert.ok(fake4Idx >= 0 && fake4Idx < set4Idx, "SINGBOX_PRE must capture Fake-IP v4 before client sets");
  assert.equal(h.runFn("firewall_present").status, 0);
  let statusJson = JSON.parse(fs.readFileSync(path.join(h.webDir, "status.json"), "utf8"));
  assert.equal(statusJson.ipv6, "0");
  assert.equal(statusJson.ipv6_firewall, false);
  assert.equal(statusJson.ipv6_dns_mode, "disabled");

  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "1",
    singbox_self: "1",
    singbox_clients: "192.0.2.10,aa:bb:cc:dd:ee:ff,240e:3b4:1234::10",
  });
  res = h.runCmd(["converge"], { STUB_IP6TABLES_NO_NAT: "1" });
  assert.equal(res.status, 0, res.stderr);
  st = h.readState();
  assert.deepStrictEqual(st.ipsets.SINGBOX_CLIENTS6.entries, ["240e:3b4:1234::10"]);
  assert.deepStrictEqual(st.ip6tables.mangle.SINGBOX_TP6, [
    "-p tcp -j TPROXY --on-ip ::1 --on-port 7894 --tproxy-mark 0x10000/0xff0000",
    "-p udp -j TPROXY --on-ip ::1 --on-port 7894 --tproxy-mark 0x10000/0xff0000",
  ]);
  assert.deepStrictEqual(st.ip6tables.filter.SINGBOX_DNS6_BLK, [
    "-m mark --mark 0x10000/0xff0000 -j RETURN",
    "-m addrtype --dst-type LOCAL -p udp --dport 53 -j REJECT --reject-with icmp6-port-unreachable",
    "-m addrtype --dst-type LOCAL -p tcp --dport 53 -j REJECT --reject-with tcp-reset",
  ]);
  const pre6 = st.ip6tables.mangle.SINGBOX_PRE6;
  const fakeIdx = pre6.indexOf("-i br0 -d fc00::/18 -j SINGBOX_TP6");
  const setIdx = pre6.findIndex((r) => r.includes("--match-set SINGBOX_CLIENTS6"));
  assert.ok(fakeIdx >= 0 && fakeIdx < setIdx, "SINGBOX_PRE6 must capture Fake-IP v6 before client sets");
  const lan6 = st.ip6tables.mangle.SINGBOX_LAN6;
  const idxTs = lan6.indexOf("-d fd7a:115c:a1e0::/48 -j RETURN");
  const idxDhcp6c = lan6.indexOf("-p udp --dport 546 -j RETURN");
  const idxDhcp6s = lan6.indexOf("-p udp --dport 547 -j RETURN");
  const idxLocal = lan6.indexOf("-m addrtype --dst-type LOCAL -j RETURN");
  const idxDns = lan6.indexOf("-p udp --dport 53 -j SINGBOX_TP6");
  const idxFake = lan6.indexOf("-d fc00::/18 -j SINGBOX_TP6");
  const idxPfx = lan6.indexOf("-d 240e:3b4:1234::/64 -j RETURN");
  const idxV4Mapped = lan6.indexOf("-d ::ffff:0.0.0.0/96 -j RETURN");
  const idxUla = lan6.indexOf("-d fc00::/7 -j RETURN");
  const idxTp = lan6.lastIndexOf("-j SINGBOX_TP6");
  assert.ok(
    idxTs === 0 &&
      idxDhcp6c > idxTs &&
      idxDhcp6s > idxDhcp6c &&
      idxLocal > idxDhcp6s &&
      idxDns > idxLocal &&
      idxFake > idxDns &&
      idxPfx > idxFake &&
      idxV4Mapped > idxPfx &&
      idxUla > idxV4Mapped &&
      idxTp === lan6.length - 1,
    `Unexpected SINGBOX_LAN6 order: ${JSON.stringify(lan6)}`,
  );
  const out6 = st.ip6tables.mangle.SINGBOX_OUT6;
  const out6Dhcp6c = out6.indexOf("-p udp --dport 546 -j RETURN");
  const out6Dhcp6s = out6.indexOf("-p udp --dport 547 -j RETURN");
  const out6TcpFake = out6.indexOf("-d fc00::/18 -p tcp -j MARK --set-xmark 0x10000/0xff0000");
  const out6UdpFake = out6.indexOf("-d fc00::/18 -p udp -j MARK --set-xmark 0x10000/0xff0000");
  const out6Ula = out6.indexOf("-d fc00::/7 -j RETURN");
  assert.ok(
    out6Dhcp6c >= 0 && out6Dhcp6s >= 0 && out6TcpFake >= 0 && out6UdpFake >= 0 && out6Ula >= 0,
    `Missing DHCPv6, Fake-IP, or ULA rule in SINGBOX_OUT6: ${JSON.stringify(out6)}`,
  );
  assert.ok(out6TcpFake < out6Ula && out6UdpFake < out6Ula, "Fake-IP v6 MARK rules must precede fc00::/7 RETURN in SINGBOX_OUT6");
  assert.equal(h.runFn("firewall_present", { STUB_IP6TABLES_NO_NAT: "1" }).status, 0);
  // Flushing SINGBOX_TP6 must make firewall6_present fail even when jumps and prefixes remain intact.
  assert.equal(h.runFn("ip6tables -t mangle -F SINGBOX_TP6").status, 0);
  assert.equal(h.runFn("firewall6_present", { STUB_IP6TABLES_NO_NAT: "1" }).status, 1);
  // Restore via converge, then verify missing MAC DNS6_BLK jump is detected.
  assert.equal(h.runCmd(["converge"], { STUB_IP6TABLES_NO_NAT: "1" }).status, 0);
  assert.equal(h.runFn('ip6tables -t filter -D INPUT -i br0 -m set --match-set SINGBOX_MACS src -j SINGBOX_DNS6_BLK').status, 0);
  assert.equal(h.runFn("firewall6_present", { STUB_IP6TABLES_NO_NAT: "1" }).status, 1);
  // Flushing IPv4 SINGBOX_TP must make firewall4_present fail.
  assert.equal(h.runFn("iptables -t mangle -F SINGBOX_TP").status, 0);
  assert.equal(h.runFn("firewall4_present").status, 1);
  statusJson = JSON.parse(fs.readFileSync(path.join(h.webDir, "status.json"), "utf8"));
  assert.equal(statusJson.ipv6, "1");
  assert.equal(statusJson.ipv6_firewall, true);
  assert.equal(statusJson.ipv6_dns_mode, "reject-local");

  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "1",
    singbox_self: "0",
    singbox_clients: "192.0.2.10,aa:bb:cc:dd:ee:ff,240e:3b4:1234::10",
  });
  res = h.runCmd(["converge"]);
  assert.equal(res.status, 0, res.stderr);
  st = h.readState();
  assert.deepStrictEqual(st.ip6tables.nat.SINGBOX_DNS6, [
    "-d fd7a:115c:a1e0::/48 -j RETURN",
    "-p udp --dport 53 -j REDIRECT --to-ports 7854",
    "-p tcp --dport 53 -j REDIRECT --to-ports 7854",
  ]);
  assert.equal(st.ip6tables.filter.SINGBOX_DNS6_BLK, undefined);
  assert.equal(st.ip6tables.mangle.SINGBOX_OUT6, undefined);
  assert.equal(h.runFn("firewall_present").status, 0);
  // Missing MAC DNS6 jump must be detected by firewall6_present.
  assert.equal(h.runFn('ip6tables -t nat -D PREROUTING -i br0 -m set --match-set SINGBOX_MACS src -j SINGBOX_DNS6').status, 0);
  assert.notEqual(h.runFn("firewall6_present").status, 0);
  // Missing MAC DNS jump must be detected by firewall4_present.
  assert.equal(h.runFn('iptables -t nat -D PREROUTING -i br0 -m set --match-set SINGBOX_MACS src -j SINGBOX_DNS').status, 0);
  assert.notEqual(h.runFn("firewall4_present").status, 0);
  statusJson = JSON.parse(fs.readFileSync(path.join(h.webDir, "status.json"), "utf8"));
  assert.equal(statusJson.ipv6_dns_mode, "nat-redirect");

  // Unrelated pref-1717 policy rules must survive teardown_firewall.
  assert.equal(h.runFn("ip rule add fwmark 0x80000/0xff0000 lookup 52 pref 1717").status, 0);
  assert.equal(h.runFn("ip -6 rule add fwmark 0x80000/0xff0000 lookup 52 pref 1717").status, 0);
  assert.equal(h.runFn("teardown_firewall").status, 0);
  st = h.readState();
  assert.deepStrictEqual(Object.keys(st.ipsets), []);
  assert.deepStrictEqual(st.ip4.rules, [{ pref: "1717", fwmark: "0x80000/0xff0000", table: "52" }]);
  assert.deepStrictEqual(st.ip6.rules, [{ pref: "1717", fwmark: "0x80000/0xff0000", table: "52" }]);
  assert.deepStrictEqual(st.ip6.routes, {});
  assert.equal(st.ip6tables.mangle.SINGBOX_PRE6, undefined);
  assert.equal(st.ip6tables.nat.SINGBOX_DNS6, undefined);
});

test("singbox.sh detects LAN IPv6 prefix overlap and auto-heals prefix drift without restarting sing-box", (t) => {
  const h = createMerlinHarness(t);
  h.writeConfig(makeRouterConfig({ dualStack: true }));
  h.setSettings({ singbox_enable: "1", singbox_ipv6: "1", singbox_clients: "aa:bb:cc:dd:ee:ff" });

  assert.equal(h.runCmd(["converge"]).status, 0);
  const pid1 = fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim();
  const starts1 = h.startCount();
  assert.equal(h.runFn("firewall_present").status, 0);

  // Added prefix triggers drift healing without restarting sing-box.
  fs.writeFileSync(
    h.lan6File,
    "240e:3b4:1234::/64 proto kernel metric 256\n240e:3b4:5678::/64 proto kernel metric 256\n",
  );
  assert.notEqual(h.runFn("firewall_present").status, 0);
  assert.equal(h.runCmd(["cron"]).status, 0);
  assert.equal(h.runFn("firewall_present").status, 0);
  assert.equal(h.startCount(), starts1, "prefix drift healing must not restart sing-box");
  assert.equal(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim(), pid1);

  // Expired prefix triggers firewall6_present failure and heals without restarting sing-box.
  fs.writeFileSync(h.lan6File, "240e:3b4:5678::/64 proto kernel metric 256\n");
  assert.notEqual(h.runFn("firewall6_present").status, 0, "firewall6_present must detect expired dynamic LAN prefix");
  assert.equal(h.runCmd(["cron"]).status, 0);
  assert.equal(h.runFn("firewall6_present").status, 0);
  assert.equal(h.startCount(), starts1, "expired prefix cleanup must not restart sing-box");
  assert.equal(
    h.readState().ip6tables.mangle.SINGBOX_LAN6.includes("-d 240e:3b4:1234::/64 -j RETURN"),
    false,
  );

  // Overlapping LAN prefix tears down IPv6 firewall while preserving IPv4 and running sing-box.
  fs.writeFileSync(h.lan6File, "fc00::/64 proto kernel metric 256\n");
  const badRes = h.runCmd(["converge"]);
  assert.notEqual(badRes.status, 0);
  assert.equal(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim(), pid1);
  assert.equal(h.runFn("firewall4_present").status, 0, "IPv4 firewall must stay intact on IPv6 LAN overlap");
  const stOverlap = h.readState();
  assert.equal(stOverlap.ip6tables.mangle.SINGBOX_PRE6, undefined, "IPv6 firewall must be torn down on overlap");
  assert.equal(stOverlap.ipsets.SINGBOX_CLIENTS6, undefined);
  assert.ok(stOverlap.ipsets.SINGBOX_MACS, "shared SINGBOX_MACS ipset must remain for IPv4");
  const errText = fs.readFileSync(path.join(h.runDir, "last_error"), "utf8");
  assert.match(errText, /fc00::\/64/);
});

test("singbox.sh converge safety: toggle 0->1->0, apply_firewall failure cleanup, apply_new_config rc", (t) => {
  const h = createMerlinHarness(t);

  h.writeConfig(makeRouterConfig({ dualStack: true }));
  h.setSettings({ singbox_enable: "1", singbox_ipv6: "0", singbox_clients: "192.0.2.10" });
  assert.equal(h.runCmd(["converge"]).status, 0);
  const pidV4 = fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim();
  const countV4 = h.startCount();

  h.setSettings({ singbox_enable: "1", singbox_ipv6: "1", singbox_clients: "192.0.2.10" });
  assert.notEqual(
    h.runCmd(["converge"], { STUB_IP6TABLES_NO_NAT: "1", STUB_IP6TABLES_NO_REJECT: "1" }).status,
    0,
  );
  assert.equal(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim(), pidV4);
  assert.equal(h.startCount(), countV4);
  assert.equal(h.runFn("firewall4_present").status, 0);
  let probeSt = h.readState();
  assert.equal(probeSt.ip6tables.mangle.SINGBOX_PROBE6, undefined);
  assert.equal(probeSt.ip6tables.filter.SINGBOX_PROBE6, undefined);
  assert.equal(probeSt.ipsets.SINGBOX_PROBE6, undefined);

  assert.notEqual(h.runCmd(["converge"], { STUB_IP6TABLES_NO_TPROXY: "1" }).status, 0);
  assert.equal(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim(), pidV4);
  assert.equal(h.startCount(), countV4);
  probeSt = h.readState();
  assert.equal(probeSt.ip6tables.mangle.SINGBOX_PROBE6, undefined);
  assert.equal(probeSt.ipsets.SINGBOX_PROBE6, undefined);

  h.setSettings({ singbox_enable: "1", singbox_ipv6: "0", singbox_clients: "192.0.2.10" });
  assert.equal(h.runCmd(["converge"]).status, 0);
  assert.equal(h.startCount(), countV4);
  assert.equal(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim(), pidV4);

  h.setSettings({ singbox_enable: "1", singbox_ipv6: "1", singbox_clients: "aa:bb:cc:dd:ee:ff" });
  assert.equal(h.runCmd(["converge"]).status, 0);
  const pidV6 = fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim();
  assert.notEqual(pidV6, pidV4);
  assert.equal(h.startCount(), countV4 + 1);

  h.setSettings({ singbox_enable: "1", singbox_ipv6: "0", singbox_clients: "aa:bb:cc:dd:ee:ff" });
  assert.equal(h.runCmd(["converge"]).status, 0);
  const pidBack = fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim();
  assert.notEqual(pidBack, pidV6);
  assert.equal(h.startCount(), countV4 + 2);

  h.setSettings({ singbox_enable: "1", singbox_ipv6: "1", singbox_clients: "aa:bb:cc:dd:ee:ff" });
  const failRes = h.runCmd(["converge"], { STUB_IP6TABLES_FAIL_ON: "SINGBOX_TP6" });
  assert.notEqual(failRes.status, 0);
  assert.notEqual(h.runFn("singbox_pid").status, 0, "sing-box must be stopped on apply_firewall failure");
  const st = h.readState();
  assert.deepStrictEqual(Object.keys(st.ipsets), []);
  assert.equal(st.iptables.mangle.SINGBOX_PRE, undefined);
  assert.equal(st.ip6tables.mangle.SINGBOX_PRE6, undefined);

  const applyRes = h.runFn("apply_new_config", { STUB_SINGBOX_CHECK_FAIL: "1" });
  assert.notEqual(applyRes.status, 0);
  assert.match(applyRes.stdout, /启动失败/);
});

test("singbox.sh port_listening4 and port_listening6 check bind address, TCP LISTEN (0A), and unconnected UDP (07)", (t) => {
  const h = createMerlinHarness(t);
  const netDir = path.join(h.procDir, "net");
  const hex4 = (7893).toString(16).toUpperCase().padStart(4, "0");
  const hex6 = (7894).toString(16).toUpperCase().padStart(4, "0");

  fs.writeFileSync(netDir + "/tcp", `  sl  local_address rem_address st\n   0: 00000000:9999 01020304:${hex4} 0A\n   1: 00000000:${hex4} 01020304:01BB 01\n`);
  fs.writeFileSync(netDir + "/udp", `  sl  local_address rem_address st\n   0: 00000000:9999 01020304:${hex4} 07\n`);
  fs.writeFileSync(netDir + "/tcp6", `  sl  local_address rem_address st\n   0: 00000000000000000000000001000000:${hex6} 00000000000000000000000000000000:01BB 06\n`);
  fs.writeFileSync(netDir + "/udp6", `  sl  local_address rem_address st\n   0: 00000000000000000000000001000000:9999 00000000000000000000000000000000:${hex6} 07\n`);
  assert.notEqual(h.runFn("port_listening4 7893").status, 0);
  assert.notEqual(h.runFn("port_listening6 7894").status, 0);

  // Connected UDP socket (state 01) must be rejected.
  fs.writeFileSync(netDir + "/tcp", `  sl  local_address rem_address st\n   0: 00000000:${hex4} 00000000:0000 0A\n`);
  fs.writeFileSync(netDir + "/udp", `  sl  local_address rem_address st\n   0: 00000000:${hex4} 01020304:0035 01\n`);
  fs.writeFileSync(netDir + "/tcp6", `  sl  local_address rem_address st\n   0: 00000000000000000000000001000000:${hex6} 00000000000000000000000000000000:0000 0A\n`);
  fs.writeFileSync(netDir + "/udp6", `  sl  local_address rem_address st\n   0: 00000000000000000000000001000000:${hex6} 00000000000000000000000000000000:0035 01\n`);
  assert.notEqual(h.runFn("port_listening4 7893").status, 0);
  assert.notEqual(h.runFn("port_listening6 7894").status, 0);

  // Sockets bound to 127.0.0.1 or :: instead of 0.0.0.0 or ::1 must be rejected.
  fs.writeFileSync(netDir + "/tcp", `  sl  local_address rem_address st\n   0: 0100007F:${hex4} 00000000:0000 0A\n`);
  fs.writeFileSync(netDir + "/udp", `  sl  local_address rem_address st\n   0: 0100007F:${hex4} 00000000:0000 07\n`);
  fs.writeFileSync(netDir + "/tcp6", `  sl  local_address rem_address st\n   0: 00000000000000000000000000000000:${hex6} 00000000000000000000000000000000:0000 0A\n`);
  fs.writeFileSync(netDir + "/udp6", `  sl  local_address rem_address st\n   0: 00000000000000000000000000000000:${hex6} 00000000000000000000000000000000:0000 07\n`);
  assert.notEqual(h.runFn("port_listening4 7893").status, 0);
  assert.notEqual(h.runFn("port_listening6 7894").status, 0);

  // Exact matching bind address and states 0A / 07 pass.
  fs.writeFileSync(netDir + "/tcp", `  sl  local_address rem_address st\n   0: 00000000:${hex4} 00000000:0000 0A\n`);
  fs.writeFileSync(netDir + "/udp", `  sl  local_address rem_address st\n   0: 00000000:${hex4} 00000000:0000 07\n`);
  fs.writeFileSync(netDir + "/tcp6", `  sl  local_address rem_address st\n   0: 00000000000000000000000001000000:${hex6} 00000000000000000000000000000000:0000 0A\n`);
  fs.writeFileSync(netDir + "/udp6", `  sl  local_address rem_address st\n   0: 00000000000000000000000001000000:${hex6} 00000000000000000000000000000000:0000 07\n`);
  assert.equal(h.runFn("port_listening4 7893").status, 0);
  assert.equal(h.runFn("port_listening6 7894").status, 0);
});

test("singbox.sh lan_ipv6_overlap and lan_ipv6_prefixes handle boundary cases", (t) => {
  const h = createMerlinHarness(t);
  const checkOverlap = (routesText) => {
    fs.writeFileSync(h.lan6File, routesText);
    return h.runFn("lan_ipv6_overlap fc00::/18").stdout.trim();
  };
  assert.equal(checkOverlap("fc00:3fff::/64 proto kernel metric 256\n"), "fc00:3fff::/64");
  assert.equal(checkOverlap("fc00:4000::/64 proto kernel metric 256\n"), "");
  assert.equal(checkOverlap("fc00::/16 proto kernel metric 256\n"), "fc00::/16");
  assert.equal(checkOverlap("fd12::/64 proto kernel metric 256\n"), "");
  assert.equal(checkOverlap("fc00::1 proto kernel metric 256\n"), "fc00::1/128");
  assert.equal(checkOverlap("fc00::/64 via fe80::1 metric 256\n"), "");

  // lan_ipv6_prefixes excludes link-local/multicast (fe80::/10, ff00::/8) but keeps 0fe8::/64 and 00ff::/64.
  fs.writeFileSync(
    h.lan6File,
    [
      "fe80::/64 proto kernel metric 256",
      "ff02::/16 proto kernel metric 256",
      "fe8::/64 proto kernel metric 256",
      "ff::/64 proto kernel metric 256",
      "",
    ].join("\n"),
  );
  const pfxs = h.runFn("lan_ipv6_prefixes").stdout.trim().split("\n").filter(Boolean);
  assert.deepStrictEqual(pfxs, ["fe8::/64", "ff::/64"]);
});

test("singbox.sh lifecycle safety: restart preflight, loaded.sha, dead-process cleanup, firewall_hook, install_config, event log rotation", (t) => {
  const h = createMerlinHarness(t);
  h.writeConfig(makeRouterConfig({ dualStack: true }));
  h.setSettings({ singbox_enable: "1", singbox_ipv6: "0", singbox_clients: "192.0.2.10" });

  assert.equal(h.runCmd(["converge"]).status, 0);
  const pid1 = fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim();
  const starts1 = h.startCount();

  // restart() runs preflight before teardown, preserving running IPv4 when preflight fails.
  const badRestart = h.runCmd(["restart"], { STUB_SINGBOX_CHECK_FAIL: "1" });
  assert.notEqual(badRestart.status, 0);
  assert.equal(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim(), pid1);
  assert.equal(h.startCount(), starts1);
  assert.equal(h.runFn("firewall4_present").status, 0);

  // Interrupted activation: RUN_CONFIG already equals candidate, but loaded.sha does not match running pid+sha.
  fs.writeFileSync(path.join(h.runDir, "loaded.sha"), `${pid1} 0000000000000000000000000000000000000000000000000000000000000000\n`);
  assert.equal(h.runCmd(["converge"]).status, 0);
  const pid2 = fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim();
  assert.notEqual(pid2, pid1);
  assert.equal(h.startCount(), starts1 + 1);

  // Dead process + failed preflight tears down stale firewall so clients are never blackholed.
  try {
    process.kill(Number(pid2), "SIGKILL");
  } catch {}
  fs.rmSync(path.join(h.procDir, pid2), { recursive: true, force: true });
  assert.equal(h.runFn("firewall4_present").status, 0, "stale firewall should exist before converge");
  const deadFail = h.runCmd(["converge"], { STUB_SINGBOX_CHECK_FAIL: "1" });
  assert.notEqual(deadFail.status, 0);
  assert.notEqual(h.runFn("firewall4_present").status, 0, "stale firewall must be torn down when daemon is dead");
  assert.deepStrictEqual(Object.keys(h.readState().ipsets), []);

  // Re-converge into IPv6 mode, then test firewall_hook failure stops sing-box and returns non-zero.
  h.setSettings({ singbox_enable: "1", singbox_ipv6: "1", singbox_clients: "aa:bb:cc:dd:ee:ff" });
  assert.equal(h.runCmd(["converge"]).status, 0);
  const fwHookFail = h.runCmd(["firewall"], { STUB_IP6TABLES_FAIL_ON: "SINGBOX_TP6" });
  assert.notEqual(fwHookFail.status, 0);
  assert.notEqual(h.runFn("singbox_pid").status, 0, "firewall_hook failure must stop sing-box");
  assert.deepStrictEqual(Object.keys(h.readState().ipsets), []);
  assert.match(fs.readFileSync(path.join(h.runDir, "last_error"), "utf8"), /防火墙重建/);

  // install_config accepts an IPv4-only upload while singbox_ipv6=1: the plugin injects the IPv6 inbounds.
  assert.equal(h.runCmd(["converge"]).status, 0);
  const legacyFile = h.writeConfig(makeRouterConfig({ dualStack: false }), path.join(h.root, "upload-v4.json"));
  const instRes = h.runCmd(["install-config", legacyFile]);
  assert.equal(instRes.status, 0, instRes.stdout);
  assert.equal(fs.readFileSync(path.join(h.dataDir, "config.json"), "utf8"), fs.readFileSync(legacyFile, "utf8"));
  const runCfg = JSON.parse(fs.readFileSync(path.join(h.runDir, "config.run.json"), "utf8"));
  assert.ok(runCfg.inbounds.some((i) => i.tag === "tproxy-in-v6"));

  // rotate_file trims oversized addon.log during cron.
  const eventLog = path.join(h.dataDir, "addon.log");
  fs.writeFileSync(eventLog, "x".repeat(300000));
  assert.equal(h.runCmd(["cron"]).status, 0);
  assert.ok(fs.statSync(eventLog).size <= 70000, "addon.log should be rotated to ~64 KiB");
});

test("uninstall.sh fallback branch stops live daemon, preserves unrelated pref-1717 rules, and cleans nat-redirect + reject-local state", (t) => {
  const h = createMerlinHarness(t);
  h.writeConfig(makeRouterConfig({ dualStack: true }));
  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "1",
    singbox_self: "1",
    singbox_clients: "192.0.2.10,aa:bb:cc:dd:ee:ff,240e:3b4:1234::10",
  });
  // Run in nat-redirect mode and keep daemon alive before deleting singbox.sh.
  assert.equal(h.runCmd(["converge"]).status, 0);
  const livePid = Number(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim());
  assert.equal(h.runFn("ip rule add fwmark 0x80000/0xff0000 lookup 52 pref 1717").status, 0);
  assert.equal(h.runFn("ip -6 rule add fwmark 0x80000/0xff0000 lookup 52 pref 1717").status, 0);
  fs.rmSync(h.singboxSh);

  const res = h.runUninstall();
  assert.equal(res.status, 0, res.stderr);
  assert.throws(() => process.kill(livePid, 0), "uninstall.sh fallback must stop live sing-box process");
  const st = h.readState();
  assert.deepStrictEqual(st.iptables.mangle.PREROUTING, []);
  assert.deepStrictEqual(st.iptables.mangle.OUTPUT, []);
  assert.deepStrictEqual(st.iptables.nat.PREROUTING, []);
  assert.deepStrictEqual(st.ip6tables.mangle.PREROUTING, []);
  assert.deepStrictEqual(st.ip6tables.mangle.OUTPUT, []);
  assert.deepStrictEqual(st.ip6tables.nat.PREROUTING, []);
  assert.deepStrictEqual(st.ip6tables.filter.INPUT, []);
  assert.equal(st.ip6tables.mangle.SINGBOX_PRE6, undefined);
  assert.equal(st.ip6tables.nat.SINGBOX_DNS6, undefined);
  assert.equal(st.ip6tables.filter.SINGBOX_DNS6_BLK, undefined);
  assert.deepStrictEqual(st.ip4.rules, [{ pref: "1717", fwmark: "0x80000/0xff0000", table: "52" }]);
  assert.deepStrictEqual(st.ip4.routes, {});
  assert.deepStrictEqual(st.ip6.rules, [{ pref: "1717", fwmark: "0x80000/0xff0000", table: "52" }]);
  assert.deepStrictEqual(st.ip6.routes, {});
  assert.deepStrictEqual(Object.keys(st.ipsets), []);

  // Also verify reject-local mode (SINGBOX_DNS6_BLK) cleanup without singbox.sh.
  const h2 = createMerlinHarness(t);
  h2.writeConfig(makeRouterConfig({ dualStack: true }));
  h2.setSettings({ singbox_enable: "1", singbox_ipv6: "1", singbox_clients: "aa:bb:cc:dd:ee:ff" });
  assert.equal(h2.runCmd(["converge"], { STUB_IP6TABLES_NO_NAT: "1" }).status, 0);
  const livePid2 = Number(fs.readFileSync(path.join(h2.runDir, "sing-box.pid"), "utf8").trim());
  fs.rmSync(h2.singboxSh);
  assert.equal(h2.runUninstall().status, 0);
  assert.throws(() => process.kill(livePid2, 0));
  const st2 = h2.readState();
  assert.deepStrictEqual(st2.ip6tables.filter.INPUT, []);
  assert.equal(st2.ip6tables.filter.SINGBOX_DNS6_BLK, undefined);
  assert.deepStrictEqual(Object.keys(st2.ipsets), []);
});

function loadWebUiContext(initialSettings = {}) {
  const asp = fs.readFileSync(path.join(REPO_ROOT, "singbox/web/singbox.asp"), "utf8");
  const match = asp.match(/<script type="text\/javascript">\n([\s\S]*?)<\/script>/);
  const jsSource = match[1].replace("<% get_custom_settings(); %>", JSON.stringify(initialSettings));

  const alerts = [];
  let submitted = 0;
  let checkboxes;
  let focused;
  const observers = new Map();
  function makeEl(id, localName, namespaceURI = "http://www.w3.org/1999/xhtml") {
    const attrs = new Map();
    const el = {
      id, localName, namespaceURI, parentElement: null, childNodes: [],
      value: "", placeholder: "", className: "", dataset: {},
      checked: false, disabled: id.startsWith("ovr_"),
      style: { display: "", setProperty(k, v) { this[k] = v; }, removeProperty(k) { delete this[k]; } },
      get children() { return this.childNodes.filter(n => typeof n !== "string"); },
      get firstChild() { return this.childNodes[0] ?? null; },
      get rows() { return this.mockRows ?? this.children; },
      set rows(rows) { this.mockRows = rows; },
      get textContent() { return this.childNodes.map(n => typeof n === "string" ? n : n.textContent).join(""); },
      set textContent(value) {
        for (const child of this.children) child.parentElement = null;
        this.childNodes = value === "" ? [] : [String(value)];
      },
      append(...nodes) {
        for (const n of nodes) {
          if (typeof n !== "string") {
            n.parentElement?.removeChild(n);
            n.parentElement = this;
          }
          this.childNodes.push(n);
        }
      },
      appendChild(n) { this.append(n); return n; },
      remove() { this.parentElement?.removeChild(this); },
      removeChild(n) {
        const i = this.childNodes.indexOf(n);
        assert.notEqual(i, -1);
        this.childNodes.splice(i, 1);
        n.parentElement = null;
      },
      replaceWith(n) {
        const parent = this.parentElement;
        n.parentElement?.removeChild(n);
        parent.childNodes[parent.childNodes.indexOf(this)] = n;
        n.parentElement = parent;
        this.parentElement = null;
      },
      contains(n) { return this === n || this.children.some(c => c.contains(n)); },
      querySelectorAll(selector) {
        return this.children.flatMap(c => {
          let matches = c.localName === selector;
          if (selector === "[data-mask]") matches = c.dataset.mask !== undefined;
          if (selector === ".address input") matches = c.localName === "input" && this.classList.contains("address");
          const nested = c.querySelectorAll(selector);
          return matches ? [c, ...nested] : nested;
        });
      },
      getAttribute(name) {
        if (name.startsWith("data-")) return this.dataset[name.slice(5)] ?? null;
        return attrs.get(name) ?? null;
      },
      removeAttribute(name) { attrs.delete(name); },
      get content() { return attrs.get("content") ?? ""; },
      set content(value) { this.setAttribute("content", value); },
      setAttribute(name, value) {
        attrs.set(name, String(value));
        if (name.startsWith("data-")) this.dataset[name.slice(5)] = String(value);
        if (name === "class") this.className = value;
        if (name === "title") this.title = value;
      },
      focus() { focused = id; },
      select() { this.focus(); },
      submit() { submitted++; },
    };
    el.classList = {
      contains(cls) { return el.className.split(/\s+/).includes(cls); },
      toggle(cls, on = !this.contains(cls)) {
        const names = new Set(el.className.split(/\s+/).filter(Boolean));
        if (on) names.add(cls);
        else names.delete(cls);
        el.className = [...names].join(" ");
        return on;
      },
      add(cls) { this.toggle(cls, true); },
      remove(cls) { this.toggle(cls, false); },
    };
    return el;
  }
  const elements = new Map();
  const tabs = [];
  for (const [tag, id] of asp.split("</head>")[1].matchAll(/<\w+\b[^>]*\sid="([^"]+)"[^>]*>/g)) {
    assert.ok(!elements.has(id), `duplicate element id: ${id}`);
    const element = makeEl(id, tag.match(/^<(\w+)/)[1]);
    for (const [, name, value] of tag.matchAll(/\s(aria-[\w-]+|title)="([^"]*)"/g)) {
      element.setAttribute(name, value);
    }
    element.hidden = /\shidden\b/.test(tag);
    if (tag.includes('role="tab"')) tabs.push(element);
    elements.set(id, element);
  }
  elements.get("sb").append(elements.get("clientTable"), elements.get("flowInfo"));
  const rmemSelect = asp.match(/<select\b[^>]*\bid="singbox_rmem"[^>]*>([\s\S]*?)<\/select>/)[1];
  const rmemOptions = Array.from(rmemSelect.matchAll(/<option value="([^"]+)"/g), (match) => match[1]);
  const rmem = elements.get("singbox_rmem");
  rmem.value = rmemOptions[0];
  Object.defineProperty(rmem, "selectedIndex", { get: () => rmemOptions.indexOf(rmem.value) });
  elements.get("ovr_route_mode").value = "rule";
  elements.get("ovr_log_level").value = "warn";
  elements.get("ovr_block_quic").checked = true;
  elements.get("ovr_ipv6_strategy").value = "prefer_ipv4";
  elements.get("ovr_mixed_enable").checked = false;
  elements.get("ovr_mixed_port").value = "7890";

  let nextStatusPayload = null;
  let clientsPayload;
  let manualPolls = false;
  const pendingPolls = [];
  const merlinRefresh = () => assert.fail("sing-box called the firmware status callback");
  const sandbox = {
    btoa: globalThis.btoa,
    atob: globalThis.atob,
    TextEncoder: globalThis.TextEncoder,
    window: {
      location: { pathname: "/user1.asp" }, setInterval() {}, setTimeout() {},
      requestAnimationFrame(fn) { fn(); },
      ResizeObserver: class {
        constructor(fn) { this.fn = fn; }
        observe(node) { observers.set(node, this.fn); }
      },
    },
    document: {
      createElement: tag => makeEl("", tag),
      createElementNS: (ns, tag) => makeEl("", tag, ns),
      getElementById: (id) => elements.get(id) ?? null,
      querySelectorAll(sel) {
        if (sel === "#clientTable input[type=checkbox]") {
          return checkboxes ?? elements.get("clientTable").querySelectorAll("input").filter(n => n.type === "checkbox");
        }
        if (sel === "#sbTabs [role=tab]") return tabs;
        return [];
      },
    },
    alert: (msg) => alerts.push(msg),
    showLoading() {},
    show_menu() {},
    refreshStatus: merlinRefresh,
    $: {
      ajax: () => ({ always() {} }),
      get: () => ({ done() { return { fail() {} }; } }),
      getJSON: (url) => ({
        done(cb) {
          if (url.includes("clients.json") && clientsPayload) cb(clientsPayload);
          if (url.includes("status.json")) {
            if (manualPolls) pendingPolls.push(cb);
            else if (nextStatusPayload) cb(nextStatusPayload);
          }
          return { fail() {} };
        },
        then() {
          return { then() {} };
        },
      }),
    },
  };
  vm.createContext(sandbox);
  vm.runInContext(jsSource, sandbox, { filename: "singbox.asp" });
  assert.equal(sandbox.refreshStatus, merlinRefresh, "sing-box replaced the firmware status callback");

  return {
    sandbox,
    elements,
    alerts,
    getFocused: () => focused,
    getSubmitted: () => submitted,
    setCheckboxes: (list) => {
      checkboxes = list;
    },
    resizeName(label, clientHeight, scrollHeight) {
      Object.assign(label, { clientHeight, scrollHeight });
      observers.get(label)([{ target: label }]);
    },
    setClientsPayload(list) { clientsPayload = list; },
    setStatusPayload: (payload) => {
      nextStatusPayload = payload;
    },
    setManualPolls: (enabled) => {
      manualPolls = enabled;
    },
    pendingPollsCount: () => pendingPolls.length,
    resolvePoll: (index, payload) => {
      const cb = pendingPolls[index];
      assert.ok(cb, `missing pending poll at index ${index}`);
      pendingPolls[index] = null;
      cb(payload);
    },
  };
}

test("singbox.asp leaves the Merlin frame visible without an expanded panel", () => {
  const asp = fs.readFileSync(path.join(REPO_ROOT, "singbox/web/singbox.asp"), "utf8");
  const css = asp.match(/<style[^>]*>([\s\S]*?)<\/style>/)[1];
  assert.doesNotMatch(asp, /<meta\b[^>]*name=["']viewport["']/i);
  assert.doesNotMatch(css, /#(?:TopBanner|mainMenu|subMenu|tabMenu|FormTitle|footer)\b|\.content\b/);
  assert.match(asp, /<table\b[^>]*width="760px"[^>]*id="FormTitle"[^>]*table-layout:fixed/);
  assert.match(asp, /class="formfonttitle">sing-box<\/div>\s*<div [^>]*class="splitLine"><\/div>\s*<main id="sb"/);
  for (const supportsDialog of [false, true]) {
    const { sandbox, elements } = loadWebUiContext();
    let menus = 0;
    sandbox.show_menu = () => { menus++; };
    if (supportsDialog) elements.get("sbWindow").showModal = () => {};
    sandbox.window.CSS = { supports: () => false };
    sandbox.initial();
    assert.equal(menus, 1);
    assert.equal(elements.get("sbExpand").hidden, true);
  }
});

test("singbox.asp restores the Merlin viewport and draft on collapse, cancel and apply", () => {
  for (const content of [undefined, null, "width=1024, initial-scale=0.4"]) {
    const { sandbox, elements, getFocused, getSubmitted } = loadWebUiContext();
    const { document, window } = sandbox;
    const host = document.createElement("td");
    const panel = elements.get("sb");
    const dialog = elements.get("sbWindow");
    const button = elements.get("sbExpand");
    const extra = elements.get("singbox_extra");
    host.appendChild(panel);
    panel.append(button, extra);
    dialog.showModal = () => {
      dialog.open = true;
      window.scrollX = window.scrollY = 0;
    };
    dialog.close = () => { dialog.open = false; };
    const head = document.createElement("head");
    document.head = head;
    const original = content === undefined ? null : head.appendChild(document.createElement("meta"));
    if (original && content !== null) original.content = content;
    document.querySelector = selector => {
      assert.equal(selector, 'meta[name="viewport"]');
      return head.firstChild;
    };
    window.innerWidth = 1024;
    window.visualViewport = { width: 1000 };
    window.scrollTo = (x, y) => { window.scrollX = x; window.scrollY = y; };
    window.scrollTo(278, 145);
    window.CSS = { supports: () => true };
    const frames = [];
    window.requestAnimationFrame = fn => frames.push(fn);
    sandbox.initial();
    assert.equal(button.hidden, false);
    assert.equal(head.firstChild, original);
    const checkClosed = (scale) => {
      assert.equal(dialog.open, false);
      assert.equal(host.firstChild, panel);
      assert.equal(button.getAttribute("aria-expanded"), "false");
      assert.equal(getFocused(), "sbExpand");
      assert.deepEqual([window.scrollX, window.scrollY], [278, 145]);
      assert.equal(head.firstChild.content, "width=1024, initial-scale=" + scale);
      frames.shift()();
      window.innerWidth = 1024;
      assert.equal(head.firstChild, original);
      assert.equal(original?.getAttribute("content"), content);
    };
    button.onclick();
    assert.equal(dialog.firstChild, panel);
    assert.equal(button.getAttribute("aria-expanded"), "true");
    assert.equal(head.children.length, 1);
    assert.equal(head.firstChild.content, "width=device-width, initial-scale=1");
    window.innerWidth = 400;
    extra.value = "192.0.2.10";
    sandbox.sbMarkPending(extra);
    button.onclick();
    checkClosed(0.4);
    assert.equal(extra.value, "192.0.2.10");
    assert.equal(elements.get("sbPending").hidden, false);
    button.onclick();
    window.innerWidth = 840;
    let canceled = false;
    dialog.oncancel({ preventDefault() { canceled = true; } });
    assert.ok(canceled);
    checkClosed(0.84);
    button.onclick();
    window.innerWidth = 400;
    dialog.onclick({ target: panel });
    assert.equal(dialog.open, true);
    dialog.onclick({ target: dialog });
    button.onclick();
    frames.shift()();
    assert.equal(head.firstChild.content, "width=device-width, initial-scale=1");
    extra.value = "invalid";
    sandbox.applySettings();
    assert.equal(getSubmitted(), 0);
    assert.equal(dialog.open, true);
    assert.equal(getFocused(), "singbox_extra");
    extra.value = "192.0.2.20";
    sandbox.showLoading = () => assert.equal(host.firstChild, panel);
    sandbox.applySettings();
    checkClosed(0.4);
    assert.equal(getSubmitted(), 1);
    assert.equal(JSON.parse(elements.get("amng_custom").value).singbox_clients, extra.value);
  }
});

test("singbox.asp switches tabs by keyboard and opens the tab with invalid settings", () => {
  const { sandbox, elements, getFocused, getSubmitted } = loadWebUiContext();
  const tabs = sandbox.document.querySelectorAll("#sbTabs [role=tab]");
  assert.equal(tabs.length, 5);
  const checkTab = (id) => {
    for (const tab of tabs) {
      const panel = elements.get(tab.getAttribute("aria-controls"));
      assert.equal(panel.hidden, tab.id !== id);
      assert.equal(tab.getAttribute("aria-selected"), String(tab.id === id));
    }
  };
  checkTab("sb-tab-groups");
  sandbox.sbShowTab(tabs[0]);
  for (const [key, next] of [["ArrowLeft", 4], ["ArrowRight", 0], ["End", 4], ["Home", 0]]) {
    let prevented = false;
    sandbox.sbTabKey({ key, target: elements.get(getFocused()), preventDefault() { prevented = true; } });
    assert.ok(prevented);
    assert.equal(getFocused(), tabs[next].id);
    checkTab(tabs[next].id);
  }

  const extra = elements.get("singbox_extra");
  extra.value = "invalid";
  sandbox.sbMarkPending(extra);
  sandbox.applySettings();
  checkTab("sb-tab-devices");
  assert.equal(getFocused(), "singbox_extra");
  assert.equal(getSubmitted(), 0);
  assert.equal(elements.get("sbPending").hidden, false);
  extra.value = "192.0.2.8";
  sandbox.applyOverrideStatus({ mixed_enable: true });
  sandbox.markMixedDirty();
  elements.get("ovr_mixed_port").value = "9090";
  sandbox.applySettings();
  checkTab("sb-tab-settings");
  assert.equal(getSubmitted(), 0);
  elements.get("ovr_mixed_port").value = "7890";
  sandbox.applySettings();
  assert.equal(getSubmitted(), 1);
  assert.equal(elements.get("sbPending").hidden, true);
  assert.equal(JSON.parse(elements.get("amng_custom").value).singbox_clients, extra.value);
});

test("singbox.asp distinguishes missing latency samples from a zero reading", () => {
  const { sandbox } = loadWebUiContext();
  const group = { delay: { fast: 0, slow: 187, missing: null, invalid: -1 } };
  const read = (name) => sandbox.delayText(sandbox.nodeDelay(group, name));
  assert.equal(read("fast"), "<1 ms");
  assert.equal(read("slow"), "187 ms");
  for (const name of ["missing", "invalid", "unknown", "constructor"]) {
    assert.equal(read(name), "—");
  }
  assert.equal(sandbox.nodeDelay({}, "fast"), null);
});

test("singbox.asp maps devices, matched rules and nodes without inventing paths", () => {
  const { sandbox, elements } = loadWebUiContext();
  sandbox.lastClients = [{ name: "ThinkPad", ip: "192.0.2.10" }];
  const rows = [
    { source: "192.0.2.10", rule: "domain", group: "Group", node: "Node A", count: 6 },
    { source: "router", rule: "final", group: "Group", node: "Node B", count: 5 },
    { source: "192.0.2.10", rule: "private", node: "direct", count: 4 },
    { source: "", rule: "domain", group: "Group", node: "Node A", count: 2 },
  ];
  const [devices, rules, nodes] = sandbox.sbFlowColumns(rows);
  assert.deepEqual(Array.from(devices, d => d.name), ["ThinkPad", "路由器", "其他来源"]);
  assert.deepEqual(Array.from(rules, r => [r.name, r.sub]), [
    ["Group", "域名规则"], ["Group", "默认路由"], ["私有地址", ""],
  ]);
  assert.deepEqual(Array.from(nodes, n => n.count), [8, 5, 4]);
  assert.equal(devices[0].mask & rules[0].mask & nodes[0].mask, 1);
  assert.equal(devices[0].mask & nodes[1].mask, 0);
  assert.equal(devices[0].mask & rules[2].mask & nodes[2].mask, 4);
  assert.equal(devices[2].mask & rules[0].mask & nodes[0].mask, 8);
  for (const sample of [null, { running: true }, { running: true, flows: [] }, { running: false, flows: rows }]) {
    elements.get("flowPanel").hidden = false;
    sandbox.sbFlows.update(sample);
    assert.equal(elements.get("flowPanel").hidden, true);
  }
});

test("singbox.asp expands names only when the visible text exceeds two lines", () => {
  const { sandbox, resizeName } = loadWebUiContext();
  for (const value of ["workstation-ethernet-office-01", "短中文名", "跨区域媒体服务线路备用节点"]) {
    const field = sandbox.nameField("div", value, "grow");
    const label = field.firstChild;
    resizeName(label, 0, 63);
    assert.equal(field.querySelectorAll("summary").length, 0);
    resizeName(label, 42, 42);
    assert.equal(field.querySelectorAll("summary").length, 0);
    resizeName(label, 42, 63);
    const details = field.firstChild;
    assert.equal(details.localName, "details");
    assert.equal(details.firstChild.title, value);
    assert.equal(field.textContent, value);
    resizeName(label, 42, 84);
    assert.equal(field.querySelectorAll("summary").length, 1);
    details.open = true;
    resizeName(label, 84, 84);
    assert.equal(field.firstChild, details);
    details.open = false;
    resizeName(label, 42, 42);
    assert.equal(field.firstChild, label);
    assert.equal(field.textContent, value);
  }
});

test("singbox.asp keeps the pause button name stable and exposes its pressed state", () => {
  const { sandbox, elements } = loadWebUiContext();
  const pause = elements.get("flowPause");
  function check(paused) {
    assert.equal(pause.getAttribute("aria-label"), "暂停流向动画");
    assert.equal(pause.getAttribute("aria-pressed"), String(paused));
    assert.equal(pause.title, paused ? "播放流向动画" : "暂停流向动画");
    assert.equal(elements.get("flowMap").classList.contains("paused"), paused);
  }
  check(false);
  sandbox.sbFlows.pause();
  check(true);
  sandbox.sbFlows.pause();
  check(false);
});

test("singbox.asp renders sampled paths, links device controls and pages the graph", () => {
  const mac = "02:11:22:33:44:55";
  const ip = "192.0.2.2";
  const ui = loadWebUiContext({ singbox_clients: mac });
  const { sandbox, elements } = ui;
  const chart = sandbox.sbFlows;
  const map = elements.get("flowMap");
  const info = elements.get("flowInfo");
  const rows = [
    { source: ip, rule: "domain", group: "Group", node: "A", count: 7 },
    { source: "router", rule: "final", group: "Default", node: "B", count: 6 },
    { source: ip, rule: "private", node: "direct", count: 5 },
    { source: "", rule: "domain", group: "Group", node: "A", count: 4 },
    { source: "router", rule: "ruleset", group: "Work", node: "A", count: 3 },
    { source: "", rule: "domain", group: "Group", node: "B", count: 2 },
    { source: ip, rule: "protocol", node: "<img src=x>", count: 1 },
  ];
  const sample = { running: true, connections: 28, flows: rows };
  chart.update(sample);
  assert.equal(elements.get("flowPanel").hidden, false);
  assert.equal(elements.get("flowCount").textContent, "27 / 28 条连接");
  assert.equal(elements.get("flowPage").textContent, "1 / 2");
  assert.equal(elements.get("flowPrev").disabled, true);
  assert.equal(elements.get("flowNext").disabled, false);
  assert.match(map.textContent, /未命名设备/);
  ui.setClientsPayload([{ ip, mac, name: "ThinkPad" }, { ip: ip + "0", mac: "", name: "TV" }]);
  sandbox.refreshClients();
  assert.deepEqual(map.children.map(c => c.localName), ["div", "svg", "div", "svg", "div"]);
  assert.equal(map.style.height, "208px");
  const [devices, left, rules, right, nodes] = map.children;
  assert.deepEqual([devices, rules, nodes].map(c => c.children.length), [3, 4, 3]);
  const device = devices.firstChild;
  assert.match(device.textContent, /ThinkPad/);
  assert.equal(device.firstChild.dataset.kind, "laptop");
  for (const svg of [left, right]) {
    assert.equal(svg.namespaceURI, "http://www.w3.org/2000/svg");
    assert.equal(svg.getAttribute("viewBox"), "0 0 100 208");
    assert.equal(svg.children.length, 5);
    for (const g of svg.children) {
      assert.equal(g.localName, "g");
      assert.deepEqual(g.children.map(p => p.className), ["track", "pulse"]);
      assert.equal(g.children[0].getAttribute("d"), g.children[1].getAttribute("d"));
      assert.match(g.children[1].style.animationDelay, /s$/);
    }
  }

  const bright = n => !n.classList.contains("dim");
  device.onfocus();
  assert.deepEqual(nodes.children.map(bright), [true, false, true]);
  device.onblur();
  assert.ok(nodes.children.every(bright));
  device.onclick();
  assert.equal(info.hidden, false);
  assert.equal(device.getAttribute("aria-pressed"), "true");
  const paths = info.children.filter(n => n.classList.contains("line"));
  assert.deepEqual(paths.map(n => n.children.map(c => c.textContent)), [
    ["ThinkPad → 域名规则 → Group → A", "7 条"],
    ["ThinkPad → 私有地址 → direct", "5 条"],
  ]);
  assert.equal(map.querySelectorAll("g").filter(bright).length, 4);
  chart.update(sample);
  assert.equal(map.firstChild, devices);
  assert.equal(info.hidden, false);

  const [pickIP, pickMAC] = info.querySelectorAll("input");
  assert.deepEqual([pickIP.checked, pickMAC.checked], [false, true]);
  pickIP.checked = true;
  pickIP.onchange();
  assert.deepEqual(Array.from(sandbox.collectClients()), [ip, mac]);
  info.querySelectorAll("button")[0].onclick();
  assert.equal(ui.getFocused(), "clientSearch");
  assert.equal(elements.get("sb-devices").hidden, false);
  const table = elements.get("clientTable");
  assert.deepEqual(table.rows.map(r => r.hidden), [false, true]);
  const savedMAC = table.querySelectorAll("input")[1];
  savedMAC.checked = false;
  savedMAC.onchange();
  assert.equal(pickMAC.checked, false);
  assert.equal(ui.getSubmitted(), 0);

  sandbox.sbShowTab(elements.get("sb-tab-groups"));
  rules.firstChild.onclick();
  assert.equal(info.querySelectorAll("input").length, 0);
  assert.deepEqual(nodes.children.map(bright), [true, true, false]);
  nodes.children[1].onclick();
  assert.deepEqual(devices.children.map(bright), [false, true, true]);
  nodes.children[1].onclick();
  assert.equal(info.hidden, true);
  devices.children[1].onclick();
  assert.equal(info.querySelectorAll("input").length, 0);
  chart.step(1);
  assert.equal(info.hidden, true);
  assert.equal(elements.get("flowPage").textContent, "2 / 2");
  assert.equal(elements.get("flowNext").disabled, true);
  assert.equal(elements.get("flowPrev").disabled, false);
  assert.equal(elements.get("flowCount").textContent, "1 / 28 条连接");
  assert.match(map.textContent, /<img src=x>/);
  assert.equal(map.querySelectorAll("img").length, 0);
  chart.step(-1);
  map.firstChild.firstChild.onclick();
  assert.deepEqual(info.querySelectorAll("input").map(n => n.checked), [true, false]);
  chart.step(1);
  chart.update({ running: true, connections: 7, flows: rows.slice(0, 1) });
  assert.equal(elements.get("flowPages").hidden, true);
  assert.equal(elements.get("flowCount").textContent, "7 条连接");
  chart.toggle();
  assert.equal(elements.get("flowToggle").getAttribute("aria-expanded"), "false");
  assert.equal(elements.get("flowBody").hidden, true);
  chart.toggle();
  chart.update(null);
  assert.equal(elements.get("flowPanel").hidden, true);
});

test("singbox.asp chooses device icons from the hostname with a generic fallback", () => {
  const { sandbox } = loadWebUiContext();
  for (const [name, expected] of [
    ["ThinkPad", "laptop"], ["iPad", "tablet"], ["iPhone", "phone"], ["客厅 Apple TV", "tv"],
    ["DS-NAS", "nas"], ["PlayStation 5", "game"], ["打印机", "printer"], ["HomePod", "speaker"],
    ["", "device"], ["another-host", "device"],
  ]) {
    assert.equal(sandbox.sbDeviceKind(name), expected, name);
  }
});

test("singbox.asp shares address selections across flow details and matching device rows", () => {
  const { sandbox, elements, setCheckboxes, getSubmitted } = loadWebUiContext();
  const mac = "aa:bb:cc:dd:ee:ff";
  const ip = "192.0.2.2";
  const choice = (type, value) => sandbox.sbAddressChoice("Lab", type, value, [mac]).children[0];
  const master = [choice("IP", ip), choice("MAC", mac), choice("MAC", mac)];
  const detail = [choice("IP", ip), choice("MAC", mac)];
  elements.get("sb").querySelectorAll = () => [...master, ...detail];
  setCheckboxes(master);
  sandbox.clientsLoaded = true;
  detail[0].checked = true;
  detail[0].onchange();
  assert.deepEqual(Array.from(sandbox.collectClients()), [ip, mac]);
  detail[1].checked = false;
  detail[1].onchange();
  assert.deepEqual(master.map(el => el.checked), [true, false, false]);
  master[1].checked = true;
  master[1].onchange();
  assert.equal(detail[1].checked, true);
  assert.equal(master[2].checked, true);
  assert.equal(getSubmitted(), 0);

  const search = elements.get("clientSearch");
  const rows = [ip, ip + "0"].map(value => ({ textContent: value, dataset: { ip: value } }));
  elements.get("clientTable").rows = rows;
  search.value = ip;
  search.setAttribute("data-ip", ip);
  sandbox.sbFilterClients();
  assert.deepEqual(rows.map(r => r.hidden), [false, true]);
  search.value = "192.0.";
  sandbox.sbFilterClients();
  assert.deepEqual(rows.map(r => r.hidden), [false, false]);
});

test("singbox.asp keeps filtered addresses and distinguishes saved scope from draft selections", () => {
  const ui = loadWebUiContext();
  const { sandbox, elements } = ui;
  const rows = [{ textContent: "Office 192.0.2.10 aa:bb:cc:dd:ee:ff" }, { textContent: "NAS 192.0.2.11" }];
  sandbox.clientsLoaded = true;
  elements.get("clientTable").rows = rows;
  ui.setCheckboxes([{ checked: true, value: "192.0.2.11" }]);
  for (const query of ["office", "192.0.2.10", "AA:BB:CC", "absent", ""]) {
    elements.get("clientSearch").value = query;
    sandbox.sbFilterClients();
    assert.equal(rows[0].hidden, query === "absent");
    assert.equal(rows[1].hidden, query !== "");
    assert.equal(elements.get("clientEmpty").hidden, query !== "absent");
    assert.deepEqual(Array.from(sandbox.collectClients()), ["192.0.2.11"]);
  }
  sandbox.updateClientWarning();
  assert.match(elements.get("choiceCount").textContent, /1 个地址/);
  const status = {
    config: {}, clients: "192.0.2.7 192.0.2.8", self: "1",
    running: true, firewall: true, connections: 0, rss_kb: 32768, uptime_s: 90060,
  };
  ui.setStatusPayload(status);
  sandbox.sbRefreshStatus();
  assert.equal(elements.get("runState").textContent, "运行中");
  assert.equal(String(elements.get("scopeCount").textContent), "3");
  assert.equal(elements.get("scopeState").hidden, true);
  sandbox.sbToggleScope();
  assert.equal(elements.get("scopeState").hidden, false);
  assert.equal(elements.get("scopeToggle").getAttribute("aria-expanded"), "true");
  assert.match(elements.get("scopeState").textContent, /192\.0\.2\.8.*路由器/);
  assert.equal(String(elements.get("connections").textContent), "0");
  assert.equal(String(elements.get("memory").textContent), "32");
  assert.equal(elements.get("uptime").textContent, "1天 1时 1分");
  ui.setStatusPayload({ ...status, flows: null });
  sandbox.sbRefreshStatus();
  assert.equal(elements.get("connections").textContent, "—");
  for (const [seconds, expected] of [
    [0, "<1分"], [59, "<1分"], [60, "1分"], [3600, "1时 0分"], [86400, "1天 0分"],
  ]) {
    ui.setStatusPayload({ ...status, uptime_s: seconds });
    sandbox.sbRefreshStatus();
    assert.equal(elements.get("uptime").textContent, expected);
  }
  ui.setStatusPayload({ ...status, running: false });
  sandbox.sbRefreshStatus();
  assert.equal(elements.get("memoryUnit").hidden, true);
  assert.equal(elements.get("connections").textContent, "—");
  assert.equal(elements.get("uptime").textContent, "—");
  assert.equal(elements.get("scopeState").hidden, false);
});

test("singbox.asp saves buffer sizes and mainland bypass independently of kernel status", () => {
  const ui = loadWebUiContext({ other_addon: "keep" });
  ui.sandbox.initial();
  const rmem = ui.elements.get("singbox_rmem");
  const bypass = ui.elements.get("singbox_cn_bypass");
  const current = ui.elements.get("rmemState");
  assert.equal(rmem.value, "system");
  assert.equal(bypass.checked, false);
  for (const mode of ["512k", "1m", "2m", "4m", "system"]) {
    for (const enabled of [true, false]) {
      rmem.value = mode;
      bypass.checked = enabled;
      assert.ok(rmem.selectedIndex >= 0, `buffer option ${mode} missing from page`);
      ui.setStatusPayload({ config: {}, rmem: "system", rmem_bytes: 4194304 });
      ui.sandbox.sbRefreshStatus();
      assert.match(current.textContent, /4 MiB/);
      ui.sandbox.applySettings();
      const posted = JSON.parse(ui.elements.get("amng_custom").value);
      assert.equal(posted.singbox_rmem, mode);
      assert.equal(posted.singbox_cn_bypass, enabled ? "1" : "0");
      assert.equal(posted.other_addon, "keep");
      const reload = loadWebUiContext(posted);
      reload.sandbox.initial();
      assert.equal(reload.elements.get("singbox_rmem").value, mode);
      assert.equal(reload.elements.get("singbox_cn_bypass").checked, enabled);
    }
  }
  ui.setStatusPayload({ config: {}, rmem_bytes: 524288 });
  ui.sandbox.sbRefreshStatus();
  assert.match(current.textContent, /512 KiB/);
  ui.setStatusPayload({ config: {}, rmem_bytes: 200000 });
  ui.sandbox.sbRefreshStatus();
  assert.match(current.textContent, /200000 B/);
  ui.setStatusPayload({ config: {} });
  ui.sandbox.sbRefreshStatus();
  assert.equal(current.textContent, "");
  const unknown = loadWebUiContext({ singbox_rmem: "unknown" });
  unknown.sandbox.initial();
  assert.equal(unknown.elements.get("singbox_rmem").value, "system");
});

test("singbox.asp validIpv6 matches exact fixture matrix, enforces limits, warns on non-MAC IPv6, and marks singbox_secret transient", () => {
  const ui = loadWebUiContext({ singbox_secret: "should-be-stripped", other_addon: "keep" });
  const { sandbox, elements, alerts } = ui;

  assert.ok(sandbox.TRANSIENT.includes("singbox_secret"));
  const snap = sandbox.snapshotWith({});
  assert.equal("singbox_secret" in snap, false);
  assert.equal(snap.other_addon, "keep");

  for (const ip of IPV6_FIXTURES.valid) {
    assert.equal(sandbox.validIpv6(ip), true, `validIpv6 should accept ${ip}`);
  }
  for (const ip of IPV6_FIXTURES.invalid) {
    assert.equal(sandbox.validIpv6(ip), false, `validIpv6 should reject ${ip}`);
  }

  sandbox.lastClients = [{ ip: "192.0.2.10", mac: "aa:bb:cc:dd:ee:ff", name: "client" }];
  elements.get("singbox_ipv6").checked = true;

  ui.setCheckboxes([{ checked: true, value: "192.0.2.10" }]);
  elements.get("singbox_extra").value = "";
  assert.ok(sandbox.updateClientWarning().length > 0);
  assert.equal(elements.get("clientWarn").style.display, "");

  ui.setCheckboxes([
    { checked: true, value: "192.0.2.10" },
    { checked: true, value: "aa:bb:cc:dd:ee:ff" },
  ]);
  assert.equal(sandbox.updateClientWarning(), "");
  assert.equal(elements.get("clientWarn").style.display, "none");

  ui.setCheckboxes([]);
  elements.get("singbox_extra").value = "240e:3b4:1234::10";
  assert.ok(sandbox.updateClientWarning().length > 0);

  elements.get("singbox_ipv6").checked = false;
  assert.equal(sandbox.updateClientWarning(), "");

  elements.get("singbox_enable").checked = true;
  elements.get("singbox_ipv6").checked = true;
  elements.get("singbox_extra").value = "2001:db8::1 2001:0DB8:0000:0000:0000:0000:0000:0001";
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), 1);
  const posted = JSON.parse(elements.get("amng_custom").value);
  assert.equal(posted.singbox_ipv6, "1");
  assert.equal(posted.singbox_clients, "2001:db8::1");

  const manyIps = [];
  for (let i = 1; i <= 260; i++) manyIps.push(`192.168.${Math.floor(i / 250)}.${(i % 250) + 1}`);
  elements.get("singbox_extra").value = manyIps.join(" ");
  const beforeSubmit = ui.getSubmitted();
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), beforeSubmit);
  assert.match(alerts.at(-1), /2999/);

  const bigUi = loadWebUiContext({
    other1: "x".repeat(2500),
    other2: "y".repeat(2500),
    other3: "z".repeat(2500),
  });
  const okIps = [];
  for (let i = 1; i <= 50; i++) okIps.push(`192.0.2.${i}`);
  bigUi.elements.get("singbox_extra").value = okIps.join(" ");
  bigUi.sandbox.applySettings();
  assert.equal(bigUi.getSubmitted(), 0);
  assert.match(bigUi.alerts.at(-1), /8000/);

  const aspHtml = fs.readFileSync(path.join(REPO_ROOT, "singbox/web/singbox.asp"), "utf8");
  assert.match(aspHtml, /<input[^>]+name="amng_custom"[^>]+id="amng_custom"/, "singbox.asp form must include amng_custom input");

  // Applying settings before clients.json finishes loading must preserve saved singbox_clients.
  const pendingUi = loadWebUiContext({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_clients: "aa:bb:cc:dd:ee:ff",
  });
  pendingUi.elements.get("singbox_enable").checked = true;
  pendingUi.elements.get("singbox_ipv6").checked = true;
  pendingUi.sandbox.applySettings();
  assert.equal(pendingUi.getSubmitted(), 1);
  const pendingPosted = JSON.parse(pendingUi.elements.get("amng_custom").value);
  assert.equal(pendingPosted.singbox_ipv6, "1");
  assert.equal(pendingPosted.singbox_clients, "aa:bb:cc:dd:ee:ff");

  // settingsSize counts exact UTF-8 byte length of JSON.stringify(obj) matching Merlin amng_custom limit.
  assert.equal(
    sandbox.settingsSize({ k: "中文🚀" }),
    Buffer.byteLength(JSON.stringify({ k: "中文🚀" }), "utf8"),
  );

  const baseStatus = {
    version: "1.0.0",
    enabled: "1",
    self: "0",
    clients: "aa:bb:cc:dd:ee:ff",
    running: true,
    firewall: true,
    connections: 0,
    rss_kb: 20480,
    uptime_s: 120,
    config: { sha256: "abcdef0123456789", mtime: "2026-11-24 12:00:00", size: 4096 },
    singbox_version: "1.14.4",
    last_error: "",
  };
  ui.setStatusPayload({ ...baseStatus, ipv6: "0", ipv6_firewall: false, ipv6_dns_mode: "disabled" });
  sandbox.sbRefreshStatus();
  assert.equal(elements.get("ipv6State").textContent, "已停用");

  ui.setStatusPayload({ ...baseStatus, ipv6: "1", ipv6_firewall: true, ipv6_dns_mode: "reject-local" });
  sandbox.sbRefreshStatus();
  assert.equal(elements.get("ipv6State").textContent, "已启用（reject-local）");
  assert.equal(elements.get("ipv6State").className, "good");

  ui.setStatusPayload({ ...baseStatus, ipv6: "1", ipv6_firewall: false, ipv6_dns_mode: "nat-redirect" });
  sandbox.sbRefreshStatus();
  assert.equal(elements.get("ipv6State").textContent, "已启用（规则未生效）");
  assert.equal(elements.get("ipv6State").className, "bad");
});

test("singbox.sh platform overlay sets default_mark and cache_file and clears POSIX TZ for Go", (t) => {
  const h = createMerlinHarness(t);
  const cfg = makeRouterConfig({ dualStack: true });
  cfg.route.default_mark = 999;
  cfg.route.auto_detect_interface = true;
  cfg.route.find_process = true;
  cfg.experimental.cache_file = { enabled: false, path: "custom-cache.db", store_rdrc: true };
  cfg.experimental.clash_api = { external_controller: "0.0.0.0:9090", secret: "bad" };
  h.writeConfig(cfg);

  const out = path.join(h.root, "run-overlay.json");
  assert.equal(h.runFn(`build_run_config_to "${out}" 1 nat-redirect`).status, 0);
  const run = JSON.parse(fs.readFileSync(out, "utf8"));
  assert.equal(run.route.default_mark, 131072);
  assert.equal("auto_detect_interface" in run.route, false);
  assert.equal("find_process" in run.route, false);
  assert.deepStrictEqual(run.experimental.cache_file, {
    enabled: true,
    path: "custom-cache.db",
    store_rdrc: true,
    store_fakeip: true,
  });
  assert.equal(run.experimental.clash_api.external_controller, "192.0.2.1:9090");
  const key = run.experimental.clash_api.secret;
  assert.ok(key.length >= 16);
  assert.equal(fs.statSync(path.join(h.dataDir, "api.secret")).mode & 0o777, 0o600);
  assert.equal(h.runCmd(["status"]).status, 0);
  const status = fs.readFileSync(path.join(h.webDir, "status.json"), "utf8");
  assert.equal("secret" in JSON.parse(status).api, false);
  assert.equal(status.includes(key), false);
  assert.equal(h.runCmd(["api-info"]).stdout.includes(key), false);

  // Verify POSIX TZ (GMT-8 and EST5EDT,M3.2.0/2,M11.1.0/2) is unset when /etc/localtime exists, while IANA TZ is kept.
  fs.mkdirSync(path.join(h.root, "etc"), { recursive: true });
  fs.writeFileSync(path.join(h.root, "etc/localtime"), "TZif2");
  const tzOut = path.join(h.stateDir, "tz.txt");
  h.writeConfig(makeRouterConfig({ dualStack: true }));
  h.setSettings({ singbox_enable: "1", singbox_ipv6: "0", singbox_clients: "192.0.2.10" });
  assert.equal(h.runCmd(["converge"], { TZ: "GMT-8", STUB_TZ_OUT: tzOut }).status, 0);
  assert.equal(fs.readFileSync(tzOut, "utf8").trim(), "");

  assert.equal(h.runCmd(["restart"], { TZ: "EST5EDT,M3.2.0/2,M11.1.0/2", STUB_TZ_OUT: tzOut }).status, 0);
  assert.equal(fs.readFileSync(tzOut, "utf8").trim(), "");

  assert.equal(h.runCmd(["restart"], { TZ: "Asia/Shanghai", STUB_TZ_OUT: tzOut }).status, 0);
  assert.equal(fs.readFileSync(tzOut, "utf8").trim(), "Asia/Shanghai");
});

test("singbox.sh save_override_setting validates boundaries, checks collisions, and rolls back atomically", (t) => {
  const h = createMerlinHarness(t);
  const ovrFile = path.join(h.dataDir, "override.json");
  const enc = (obj) => Buffer.from(JSON.stringify(obj), "utf8").toString("base64");

  // Missing override.json yields the defaults; status.json reports whether a password is set, never the password.
  assert.deepStrictEqual(JSON.parse(h.runFn("override_json").stdout), {
    log_level: "warn",
    mixed_enable: false,
    mixed_port: 7890,
    mixed_user: "",
    mixed_pass: "",
    block_quic: true,
    route_mode: "rule",
    ipv6_strategy: "prefer_ipv4",
  });
  assert.equal(h.runCmd(["status"]).status, 0);
  const initStatus = JSON.parse(fs.readFileSync(path.join(h.webDir, "status.json"), "utf8"));
  assert.equal(initStatus.override.route_mode, "rule");
  assert.equal(initStatus.override.mixed_enable, false);
  assert.equal(initStatus.override.mixed_port, 7890);
  assert.equal(initStatus.override.mixed_has_pass, false);
  assert.equal("mixed_pass" in initStatus.override, false);

  // Saving override when config.json does not exist yet succeeds without singbox_check.
  h.setSettings({ singbox_ovr: enc({ log_level: "error", mixed_port: 7891 }) });
  assert.equal(h.runCmd(["event", "singbox"]).status, 0);
  assert.equal(fs.statSync(ovrFile).mode & 0o777, 0o600);
  assert.deepStrictEqual(JSON.parse(fs.readFileSync(ovrFile, "utf8")), {
    log_level: "error",
    mixed_enable: false,
    mixed_port: 7891,
    mixed_user: "",
    mixed_pass: "",
    block_quic: true,
    route_mode: "rule",
    ipv6_strategy: "prefer_ipv4",
  });

  // Start live daemon so we can verify failed override leaves daemon + old override.json intact.
  h.writeConfig(makeRouterConfig({ dualStack: true }));
  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_clients: "192.0.2.10",
    singbox_ovr: enc({
      log_level: "info",
      mixed_enable: true,
      mixed_port: 7899,
      mixed_user: "alice",
      mixed_pass: "p@ss",
      block_quic: false,
      route_mode: "rule",
      ipv6_strategy: "prefer_ipv4",
    }),
  });
  assert.equal(h.runCmd(["event", "singbox"]).status, 0);
  assert.equal(fs.statSync(ovrFile).mode & 0o777, 0o600);
  assert.equal(fs.readFileSync(h.settingsFile, "utf8").includes("singbox_ovr"), false);
  const livePid = fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim();
  const savedBefore = fs.readFileSync(ovrFile, "utf8");
  assert.deepStrictEqual(JSON.parse(savedBefore), {
    log_level: "info",
    mixed_enable: true,
    mixed_port: 7899,
    mixed_user: "alice",
    mixed_pass: "p@ss",
    block_quic: false,
    route_mode: "rule",
    ipv6_strategy: "prefer_ipv4",
  });

  // Invalid inputs must all fail, set last_error, leave override.json untouched, and not disrupt running daemon.
  const encRaw = (str) => Buffer.from(str, "utf8").toString("base64");
  const invalidPayloads = [
    { name: "bad base64", raw: "not!valid!base64" },
    { name: "multi-object json", raw: encRaw("{} {}") },
    { name: "non-object", raw: enc([1, 2, 3]) },
    { name: "bad log_level", raw: enc({ log_level: "trace" }) },
    { name: "bad route_mode", raw: enc({ route_mode: "auto" }) },
    { name: "bad ipv6_strategy", raw: enc({ ipv6_strategy: "prefer_v6" }) },
    { name: "non-bool mixed_enable", raw: enc({ mixed_enable: "false" }) },
    { name: "non-bool block_quic", raw: enc({ block_quic: 0 }) },
    { name: "port 0", raw: enc({ mixed_port: 0 }) },
    { name: "port 65536", raw: enc({ mixed_port: 65536 }) },
    { name: "port float", raw: enc({ mixed_port: 7890.5 }) },
    { name: "port 9090", raw: enc({ mixed_port: 9090 }) },
    { name: "collide tproxy-in", raw: enc({ mixed_enable: true, mixed_port: 7893 }) },
    { name: "collide dns-in", raw: enc({ mixed_enable: true, mixed_port: 7853 }) },
    { name: "collide tproxy-in-v6 while IPv6 is off", raw: enc({ mixed_enable: true, mixed_port: 7894 }) },
    { name: "collide dns-in-v6 while IPv6 is off", raw: enc({ mixed_enable: true, mixed_port: 7854 }) },
    { name: "user colon", raw: enc({ mixed_user: "al:ice", mixed_pass: "p" }) },
    { name: "partial auth user only", raw: enc({ mixed_user: "alice", mixed_pass: "" }) },
    { name: "partial auth pass only", raw: enc({ mixed_user: "", mixed_pass: "secret" }) },
  ];
  for (const { name, raw } of invalidPayloads) {
    h.setSettings({
      singbox_enable: "1",
      singbox_ipv6: "0",
      singbox_clients: "192.0.2.10",
      singbox_ovr: raw,
    });
    const r = h.runCmd(["event", "singbox"]);
    assert.notEqual(r.status, 0, `${name} should fail`);
    assert.equal(fs.readFileSync(h.settingsFile, "utf8").includes("singbox_ovr"), false, `${name} must consume singbox_ovr`);
    assert.equal(fs.readFileSync(ovrFile, "utf8"), savedBefore, `${name} must not touch override.json`);
    assert.equal(fs.existsSync(`${ovrFile}.new`), false, `${name} must clean override.json.new`);
    assert.equal(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim(), livePid, `${name} must not stop daemon`);
    assert.ok(fs.readFileSync(path.join(h.runDir, "last_error"), "utf8").trim().length > 0, `${name} must set last_error`);
  }

  // singbox_check failure also rolls back cleanly without stopping running daemon.
  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_clients: "192.0.2.10",
    singbox_ovr: enc({ log_level: "debug" }),
  });
  const chkFail = h.runCmd(["event", "singbox"], { STUB_SINGBOX_CHECK_FAIL: "1" });
  assert.notEqual(chkFail.status, 0);
  assert.equal(fs.readFileSync(ovrFile, "utf8"), savedBefore);
  assert.equal(fs.existsSync(`${ovrFile}.new`), false);
  assert.equal(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim(), livePid);
  const errStatus = JSON.parse(fs.readFileSync(path.join(h.webDir, "status.json"), "utf8"));
  assert.ok(errStatus.last_error.length > 0);
  assert.equal(errStatus.override.mixed_port, 7899);
  assert.equal(errStatus.override.mixed_has_pass, true);
  assert.equal("mixed_pass" in errStatus.override, false);

  // mixed_enable: false is allowed even when mixed_port happens to equal 7893.
  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_clients: "192.0.2.10",
    singbox_ovr: enc({ mixed_enable: false, mixed_port: 7893, mixed_user: "", mixed_pass: "" }),
  });
  assert.equal(h.runCmd(["event", "singbox"]).status, 0);
  assert.equal(JSON.parse(fs.readFileSync(ovrFile, "utf8")).mixed_enable, false);
});

test("singbox.sh build_run_config_to applies all 5 managed overrides accurately", (t) => {
  const h = createMerlinHarness(t);
  const ovrPath = path.join(h.root, "ovr.json");
  const outPath = path.join(h.root, "out.json");
  const render = (cfg, ovr, ipv6 = "1", dns6 = "nat-redirect") => {
    h.writeConfig(cfg);
    fs.writeFileSync(ovrPath, JSON.stringify(ovr));
    const res = h.runFn(`build_run_config_to "${outPath}" ${ipv6} ${dns6} "${ovrPath}"`);
    assert.equal(res.status, 0, res.stderr);
    return JSON.parse(fs.readFileSync(outPath, "utf8"));
  };

  // 1. log_level & mixed_enable (true without auth, true with auth, false)
  const baseCfg = makeRouterConfig({ dualStack: true });
  baseCfg.inbounds.find((i) => i.tag === "mixed-in").users = [{ username: "old", password: "old" }];

  const r1 = render(baseCfg, { log_level: "debug", mixed_enable: true, mixed_port: 8890, mixed_user: "", mixed_pass: "" });
  assert.deepStrictEqual(r1.log, { level: "debug", timestamp: true, disabled: false });
  assert.deepStrictEqual(r1.inbounds.find((i) => i.tag === "mixed-in"), {
    type: "mixed",
    tag: "mixed-in",
    listen: "192.0.2.1",
    listen_port: 8890,
  });

  const r2 = render(baseCfg, { log_level: "error", mixed_enable: true, mixed_port: 8891, mixed_user: "u1", mixed_pass: "p1" });
  assert.equal(r2.log.level, "error");
  assert.deepStrictEqual(r2.inbounds.find((i) => i.tag === "mixed-in"), {
    type: "mixed",
    tag: "mixed-in",
    listen: "192.0.2.1",
    listen_port: 8891,
    users: [{ username: "u1", password: "p1" }],
  });

  const r3 = render(baseCfg, { mixed_enable: false });
  assert.equal(r3.inbounds.some((i) => i.tag === "mixed-in" || i.type === "mixed"), false);

  // 2. block_quic false strips QUIC reject rules while keeping stale fakeip & ad reject
  const rQuicOff = render(makeRouterConfig({ dualStack: true }), { block_quic: false });
  assert.equal(
    rQuicOff.route.rules.some((r) => r.action === "reject" && JSON.stringify(r).includes("quic")),
    false,
  );
  assert.equal(
    rQuicOff.route.rules.some((r) => r.action === "reject" && Array.isArray(r.ip_cidr) && r.ip_cidr.includes("198.18.0.0/15")),
    true,
  );

  // block_quic true injects QUIC reject rules on a plain config without blocking direct/China selectors
  const plainCfg = makeRouterConfig({ dualStack: true });
  plainCfg.route.rules = [
    { action: "sniff" },
    { inbound: ["dns-in", "dns-in-v6"], action: "hijack-dns" },
    { domain_suffix: ["lan"], action: "route", outbound: "direct" },
    { domain_suffix: ["cn"], action: "route", outbound: "China" },
    { rule_set: ["skk-global"], action: "route", outbound: "Proxy" },
  ];
  const rQuicOn = render(plainCfg, { block_quic: true });
  const quicRules = rQuicOn.route.rules.filter((r) => r.action === "reject");
  assert.equal(quicRules.length, 2, "must inject 1 per-rule QUIC reject for Proxy and 1 fallback QUIC reject for final=Proxy");
  assert.deepStrictEqual(quicRules[0].rules[0], { rule_set: ["skk-global"] });
  assert.equal(quicRules[0].no_drop, true);
  assert.equal(quicRules[1].type, "logical");
  assert.equal(quicRules[1].mode, "or");
  assert.equal(quicRules[1].no_drop, true);
  assert.equal(rQuicOn.route.rules.indexOf(quicRules[0]) < rQuicOn.route.rules.findIndex((r) => r.outbound === "Proxy"), true);
  assert.equal(rQuicOn.route.rules.indexOf(quicRules[1]), rQuicOn.route.rules.length - 1);

  // block_quic true when route.final is direct must NOT append catch-all QUIC reject.
  const directFinalCfg = makeRouterConfig({ dualStack: true });
  directFinalCfg.route.rules = [
    { action: "sniff" },
    { domain_suffix: ["google.com"], action: "route", outbound: "Proxy" },
  ];
  directFinalCfg.route.final = "direct";
  const rQuicDirectFinal = render(directFinalCfg, { block_quic: true });
  assert.equal(rQuicDirectFinal.route.rules.filter((r) => r.action === "reject").length, 1);

  // 3. route_mode changes routes only. DNS stays as the user wrote it.
  const modeCfg = makeRouterConfig({ dualStack: true });
  const quicReject = {
    type: "logical",
    mode: "or",
    rules: [{ protocol: ["quic"] }, { network: ["udp"], port: [443] }],
    action: "reject",
    no_drop: true,
  };
  const rDirect = render(modeCfg, { route_mode: "direct" });
  assert.equal(rDirect.route.final, "direct");
  assert.deepStrictEqual(rDirect.route.rules.slice(3), []);

  const rGlobal = render(modeCfg, { route_mode: "global", block_quic: true });
  assert.equal(rGlobal.route.final, "Proxy");
  assert.deepStrictEqual(rGlobal.route.rules.slice(3), [
    { ip_is_private: true, action: "route", outbound: "direct" },
    quicReject,
  ]);
  const rGlobalNoQuic = render(modeCfg, { route_mode: "global", block_quic: false });
  assert.deepStrictEqual(rGlobalNoQuic.route.rules.slice(3), [{ ip_is_private: true, action: "route", outbound: "direct" }]);

  for (const r of [rDirect, rGlobal]) {
    assert.deepStrictEqual(r.dns.rules, modeCfg.dns.rules);
    assert.equal(r.dns.final, modeCfg.dns.final);
  }

  // global mode proxy_tag fallback when "Proxy" is absent (falls back to first non-direct selector).
  const noProxyTagCfg = makeRouterConfig({ dualStack: true });
  noProxyTagCfg.outbounds = noProxyTagCfg.outbounds
    .filter((o) => o.tag !== "Proxy")
    .map((o) => (o.tag === "China" ? o : { ...o }));
  noProxyTagCfg.outbounds.unshift({ type: "selector", tag: "Select", outbounds: ["Node-AnyTLS", "direct"] });
  noProxyTagCfg.route.final = "direct";
  const rGlobalFallback = render(noProxyTagCfg, { route_mode: "global" });
  assert.equal(rGlobalFallback.route.final, "Select");

  // 4. ipv6_strategy under ipv6=1 (prefer_ipv6, ipv4_only) & ipv6=0 override
  const v6Pref6 = render(makeRouterConfig({ dualStack: true }), { ipv6_strategy: "prefer_ipv6" }, "1", "nat-redirect");
  assert.equal(v6Pref6.dns.strategy, "prefer_ipv6");
  assert.equal(v6Pref6.route.default_domain_resolver.strategy, "prefer_ipv6");
  assert.equal(v6Pref6.route.rules.find((r) => r.action === "resolve").strategy, "prefer_ipv6");

  const v6OnlyOff = render(makeRouterConfig({ dualStack: true }), { ipv6_strategy: "prefer_ipv6" }, "0", "disabled");
  assert.equal(v6OnlyOff.dns.strategy, "ipv4_only");
  assert.deepStrictEqual(v6OnlyOff.dns.rules[0], { query_type: ["AAAA"], action: "predefined" });

  const v6ProxyOnly = render(makeRouterConfig({ dualStack: true }), { ipv6_strategy: "ipv4_only" }, "1", "nat-redirect");
  assert.equal(v6ProxyOnly.dns.strategy, "prefer_ipv4", "direct domains must keep prefer_ipv4");
  assert.equal(v6ProxyOnly.dns.servers.find((s) => s.type === "fakeip").inet6_range, "fc00::/18");
  assert.equal(v6ProxyOnly.route.default_domain_resolver.strategy, "prefer_ipv4", "direct hostname dialing must keep prefer_ipv4");
  assert.equal(v6ProxyOnly.route.rules.find((r) => r.action === "resolve").strategy, "ipv4_only");
  assert.equal(
    v6ProxyOnly.dns.rules.some((r) => r.server === "dns-fakeip" && Array.isArray(r.query_type) && r.query_type.includes("AAAA")),
    false,
    "no fakeip DNS rule may request AAAA under ipv4_only",
  );
  // The split rules match disjoint query types, so their order does not matter.
  const splitRules = v6ProxyOnly.dns.rules
    .filter((r) => r.rule_set?.includes("skk-global") && r.query_type?.some((q) => q === "A" || q === "AAAA"))
    .sort((a, b) => a.query_type[0].localeCompare(b.query_type[0]));
  assert.deepStrictEqual(splitRules, [
    { rule_set: ["skk-global"], rule_set_ip_cidr_match_source: true, query_type: ["A"], action: "route", server: "dns-fakeip" },
    { rule_set: ["skk-global"], rule_set_ip_cidr_match_source: true, query_type: ["AAAA"], action: "predefined" },
  ]);

  const singleAaaaCfg = makeRouterConfig({ dualStack: true });
  singleAaaaCfg.dns.rules.unshift({ domain_suffix: ["v6only.example"], query_type: ["AAAA"], action: "route", server: "dns-fakeip" });
  const rSingleAaaa = render(singleAaaaCfg, { ipv6_strategy: "ipv4_only" }, "1", "nat-redirect");
  const v6OnlyRules = rSingleAaaa.dns.rules.filter((r) => r.domain_suffix?.includes("v6only.example"));
  assert.deepStrictEqual(v6OnlyRules, [
    { domain_suffix: ["v6only.example"], query_type: ["AAAA"], action: "predefined" },
  ]);
});

test("singbox.asp loads override, guards pending/dirty/stale-poll state, validates inputs, and submits mixed_pass_mode", () => {
  const ui = loadWebUiContext({ singbox_enable: "1", singbox_ipv6: "0", singbox_clients: "aa:bb:cc:dd:ee:ff" });
  const { sandbox, elements, alerts } = ui;
  assert.ok(sandbox.TRANSIENT.includes("singbox_ovr"));

  // Pending-load guard: before status.json arrives, ALL ovr_* controls are disabled and edits/submits do not send singbox_ovr.
  sandbox.initial();
  for (const id of [
    "ovr_route_mode",
    "ovr_log_level",
    "ovr_block_quic",
    "ovr_ipv6_strategy",
    "ovr_mixed_enable",
    "ovr_mixed_port",
    "ovr_mixed_user",
    "ovr_mixed_pass",
    "ovr_mixed_clear_auth",
  ]) {
    assert.equal(elements.get(id).disabled, true, `${id} must stay disabled before first status.json`);
  }
  sandbox.markOverrideDirty();
  assert.equal(sandbox.overrideDirty, false);
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), 1);
  let posted = JSON.parse(elements.get("amng_custom").value);
  assert.equal("singbox_ovr" in posted, false);

  // Status load populates controls, never populates ovr_mixed_pass, and sets placeholder when mixed_has_pass is true.
  const firstStatus = {
    version: "1.0.0",
    enabled: "1",
    self: "0",
    ipv6: "1",
    ipv6_firewall: true,
    ipv6_dns_mode: "nat-redirect",
    clients: "aa:bb:cc:dd:ee:ff",
    running: true,
    firewall: true,
    connections: 1,
    rss_kb: 10240,
    uptime_s: 60,
    config: { sha256: "abcdef01", mtime: "2026-11-24 12:00:00", size: 2048 },
    singbox_version: "1.14.4",
    last_error: "",
    sampled: "2026-11-24 12:00:00",
    override: {
      log_level: "debug",
      mixed_enable: true,
      mixed_port: 7895,
      mixed_user: "中文用户",
      mixed_has_pass: true,
      block_quic: false,
      route_mode: "global",
      ipv6_strategy: "ipv4_only",
    },
  };
  ui.setStatusPayload(firstStatus);
  elements.get("singbox_ipv6").checked = true;
  sandbox.sbRefreshStatus();
  assert.equal(elements.get("ovr_route_mode").value, "global");
  assert.equal(elements.get("ovr_route_mode").disabled, false);
  assert.equal(elements.get("ovr_log_level").value, "debug");
  assert.equal(elements.get("ovr_block_quic").checked, false);
  assert.equal(elements.get("ovr_ipv6_strategy").value, "ipv4_only");
  assert.equal(elements.get("ovr_ipv6_strategy").disabled, false);
  assert.equal(elements.get("ovr_mixed_enable").checked, true);
  assert.equal(elements.get("ovr_mixed_port").value, "7895");
  assert.equal(elements.get("ovr_mixed_user").value, "中文用户");
  assert.equal(elements.get("ovr_mixed_pass").value, "");
  assert.equal(elements.get("ovr_mixed_pass").placeholder, "已设置，留空保留");
  assert.equal(elements.get("ovr_mixed_clear_auth").disabled, false);
  assert.match(elements.get("modeState").textContent, /全部代理.*DNS 代理仅 IPv4.*7895/);

  // Applying without dirty edits omits singbox_ovr.
  const subNoEdit = ui.getSubmitted();
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), subNoEdit + 1);
  posted = JSON.parse(elements.get("amng_custom").value);
  assert.equal("singbox_ovr" in posted, false);

  // Destructive event order: edit one field, start an in-flight poll, submit Apply, then resolve stale in-flight poll and same-timestamp poll.
  ui.setManualPolls(true);
  elements.get("ovr_route_mode").value = "direct";
  sandbox.markOverrideDirty();
  sandbox.sbRefreshStatus(); // poll #0 starts before submit
  const beforeSubmit = ui.getSubmitted();
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), beforeSubmit + 1);
  assert.equal(sandbox.overrideDirty, true);
  posted = JSON.parse(elements.get("amng_custom").value);
  // Changing route mode must leave the saved LAN proxy settings alone.
  assert.deepStrictEqual(JSON.parse(Buffer.from(posted.singbox_ovr, "base64").toString("utf8")), {
    log_level: "debug",
    block_quic: false,
    route_mode: "direct",
    ipv6_strategy: "ipv4_only",
  });

  // Stale in-flight poll #0 returns old route_mode="global" -> must NOT overwrite draft "direct" or clear overrideDirty.
  ui.resolvePoll(0, firstStatus);
  assert.equal(elements.get("ovr_route_mode").value, "direct");
  assert.equal(sandbox.overrideDirty, true);

  // Post-submit poll #1 returns same sampled timestamp -> still treated as stale.
  sandbox.sbRefreshStatus();
  ui.resolvePoll(1, firstStatus);
  assert.equal(elements.get("ovr_route_mode").value, "direct");
  assert.equal(sandbox.overrideDirty, true);

  // Unrelated cron poll #2 returns a NEWER sampled timestamp but still has OLD route_mode="global" -> must NOT clear overrideDirty or overwrite draft!
  sandbox.sbRefreshStatus();
  ui.resolvePoll(2, { ...firstStatus, sampled: "2026-11-24 12:00:03", last_error: "" });
  assert.equal(elements.get("ovr_route_mode").value, "direct");
  assert.equal(sandbox.overrideDirty, true);

  // Post-submit poll #3 returns newer sampled timestamp WITH last_error -> preserves draft and keeps overrideDirty true.
  sandbox.sbRefreshStatus();
  ui.resolvePoll(3, { ...firstStatus, sampled: "2026-11-24 12:00:05", last_error: "端口冲突" });
  assert.equal(elements.get("ovr_route_mode").value, "direct");
  assert.equal(sandbox.overrideDirty, true);

  // Re-submit and receive newer sampled timestamp WITHOUT last_error matching submitted route_mode="direct" -> clears overrideDirty and applies new status.
  sandbox.applySettings();
  sandbox.sbRefreshStatus();
  ui.resolvePoll(4, {
    ...firstStatus,
    sampled: "2026-11-24 12:00:10",
    last_error: "",
    override: { ...firstStatus.override, route_mode: "direct" },
  });
  assert.equal(sandbox.overrideDirty, false);
  assert.equal(elements.get("ovr_route_mode").value, "direct");
  ui.setManualPolls(false);

  // Client-side validation rejects bad port, colon/UTF-8>64 in user, control char, and partial auth when mixed_has_pass is false.
  sandbox.markMixedDirty();
  const beforeBad = ui.getSubmitted();
  elements.get("ovr_mixed_port").value = "9090";
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), beforeBad);
  assert.match(alerts.at(-1), /9090/);

  elements.get("ovr_mixed_port").value = "70000";
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), beforeBad);
  assert.match(alerts.at(-1), /65535/);

  elements.get("ovr_mixed_port").value = "7895";
  elements.get("ovr_mixed_user").value = "bad:user";
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), beforeBad);
  assert.match(alerts.at(-1), /冒号/);

  elements.get("ovr_mixed_user").value = "中".repeat(22); // 66 UTF-8 bytes
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), beforeBad);
  assert.match(alerts.at(-1), /64/);

  elements.get("ovr_mixed_user").value = "alice";
  elements.get("ovr_mixed_pass").value = "bad\npass";
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), beforeBad);
  assert.match(alerts.at(-1), /控制字符/);

  // mixed_pass_mode: "set"
  elements.get("ovr_mixed_pass").value = "密码123";
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), beforeBad + 1);
  posted = JSON.parse(elements.get("amng_custom").value);
  assert.deepStrictEqual(JSON.parse(Buffer.from(posted.singbox_ovr, "base64").toString("utf8")), {
    log_level: "debug",
    mixed_enable: true,
    block_quic: false,
    route_mode: "direct",
    ipv6_strategy: "ipv4_only",
    mixed_port: 7895,
    mixed_user: "alice",
    mixed_pass_mode: "set",
    mixed_pass: "密码123",
  });

  // mixed_pass_mode: "clear" via ovr_mixed_clear_auth checkbox
  elements.get("ovr_mixed_clear_auth").checked = true;
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), beforeBad + 2);
  posted = JSON.parse(elements.get("amng_custom").value);
  assert.deepStrictEqual(JSON.parse(Buffer.from(posted.singbox_ovr, "base64").toString("utf8")), {
    log_level: "debug",
    mixed_enable: true,
    block_quic: false,
    route_mode: "direct",
    ipv6_strategy: "ipv4_only",
    mixed_port: 7895,
    mixed_user: "",
    mixed_pass_mode: "clear",
  });

  // Partial auth without saved password must fail.
  ui.setStatusPayload({ ...firstStatus, sampled: "2026-11-24 12:00:20", override: { ...firstStatus.override, route_mode: "direct", mixed_user: "", mixed_has_pass: false } });
  sandbox.sbRefreshStatus();
  sandbox.markMixedDirty();
  elements.get("ovr_mixed_user").value = "alice";
  elements.get("ovr_mixed_pass").value = "";
  const beforeNoPass = ui.getSubmitted();
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), beforeNoPass);
  assert.match(alerts.at(-1), /同时/);

  // Disabling mixed_enable succeeds even when draft port/user/pass are invalid.
  elements.get("ovr_mixed_enable").checked = false;
  elements.get("ovr_mixed_port").value = "invalid-port";
  elements.get("ovr_mixed_user").value = "bad:user";
  sandbox.applySettings();
  assert.equal(ui.getSubmitted(), beforeNoPass + 1);
  posted = JSON.parse(elements.get("amng_custom").value);
  assert.deepStrictEqual(JSON.parse(Buffer.from(posted.singbox_ovr, "base64").toString("utf8")), {
    log_level: "debug",
    mixed_enable: false,
    block_quic: false,
    route_mode: "direct",
    ipv6_strategy: "ipv4_only",
    mixed_port: 7890,
    mixed_user: "",
    mixed_pass_mode: "clear",
  });
  assert.equal("singbox_ovr" in sandbox.snapshotWith({}), false);

  // JSON.stringify 8000-byte limit check catches payloads whose line-based count would be under 8000.
  const tightUi = loadWebUiContext({
    other1: "x".repeat(3950),
    other2: "y".repeat(3950),
  });
  assert.ok(Buffer.byteLength(JSON.stringify(tightUi.sandbox.snapshotWith({})), "utf8") < 8000);
  tightUi.elements.get("singbox_extra").value = "192.0.2.10";
  tightUi.sandbox.applySettings();
  assert.equal(tightUi.getSubmitted(), 0);
  assert.match(tightUi.alerts.at(-1), /8000/);
});

test("singbox.sh mixed-in follows only override.json and fails closed on a corrupt override.json", (t) => {
  const h = createMerlinHarness(t);
  const ovrFile = path.join(h.dataDir, "override.json");
  const outPath = path.join(h.root, "out-first.json");

  // Without override.json the defaults apply. The config's own mixed inbound and its users are dropped.
  const wildCfg = makeRouterConfig({ dualStack: true });
  wildCfg.inbounds = wildCfg.inbounds.map((i) =>
    i.tag === "mixed-in"
      ? { type: "mixed", tag: "mixed-in", listen: "0.0.0.0", listen_port: 7892, users: [{ username: "u2", password: "p2" }] }
      : i,
  );
  h.writeConfig(wildCfg);
  assert.equal(h.runFn(`build_run_config_to "${outPath}" 1 nat-redirect`).status, 0);
  assert.equal(JSON.parse(fs.readFileSync(outPath, "utf8")).inbounds.some((i) => i.type === "mixed"), false);
  assert.equal(h.runCmd(["status"]).status, 0);
  const st = JSON.parse(fs.readFileSync(path.join(h.webDir, "status.json"), "utf8"));
  assert.equal(st.override.mixed_enable, false);
  assert.equal(st.override.mixed_port, 7890);
  assert.equal(st.override.mixed_user, "");
  assert.equal(st.override.mixed_has_pass, false);

  // A corrupt, multi-object, partial-auth, empty, or unreadable override.json disables the mixed proxy and sets last_error.
  for (const [label, content, mode] of [
    ["invalid json", "{broken", 0o600],
    ["multi-object", "{} {}", 0o600],
    ["partial auth", JSON.stringify({ mixed_enable: true, mixed_user: "alice", mixed_pass: "" }), 0o600],
    ["empty file", "", 0o600],
    ["unreadable", "{}", 0o000],
  ]) {
    fs.rmSync(path.join(h.runDir, "last_error"), { force: true });
    fs.writeFileSync(ovrFile, content, { mode: 0o600 });
    if (mode !== 0o600) fs.chmodSync(ovrFile, mode);
    const parsed = JSON.parse(h.runFn("override_json").stdout);
    assert.equal(parsed.mixed_enable, false, `${label} must fail closed`);
    assert.match(fs.readFileSync(path.join(h.runDir, "last_error"), "utf8"), /运行覆盖文件 .*override\.json 非法（.+），已禁用局域网代理/, label);
    assert.equal(h.runFn(`build_run_config_to "${outPath}" 1 nat-redirect`).status, 0);
    assert.equal(JSON.parse(fs.readFileSync(outPath, "utf8")).inbounds.some((i) => i.type === "mixed"), false, `${label} must drop mixed-in`);
    fs.chmodSync(ovrFile, 0o600);
  }
});

test("singbox.sh shutdown ignores invalid override, setting_take preserves 0600 and propagates mv failure", (t) => {
  const h = createMerlinHarness(t);
  h.writeConfig(makeRouterConfig({ dualStack: true }));
  h.setSettings({ singbox_enable: "1", singbox_ipv6: "0", singbox_clients: "192.0.2.10" });
  assert.equal(h.runCmd(["converge"]).status, 0);
  const pid = Number(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim());
  assert.equal(h.runFn("firewall4_present").status, 0);

  // Unchecking singbox_enable=0 with invalid singbox_ovr still shuts down daemon, tears down firewall, and consumes singbox_ovr.
  h.setSettings({
    singbox_enable: "0",
    singbox_ipv6: "0",
    singbox_clients: "192.0.2.10",
    singbox_ovr: "not!valid!base64",
  });
  assert.equal(h.runCmd(["event", "singbox"]).status, 0);
  assert.throws(() => process.kill(pid, 0), "sing-box must be stopped even with invalid singbox_ovr");
  assert.notEqual(h.runFn("firewall4_present").status, 0, "firewall must be torn down");
  assert.equal(fs.readFileSync(h.settingsFile, "utf8").includes("singbox_ovr"), false);

  // setting_take preserves 0600 on custom_settings.txt and fails without echoing when mv fails.
  h.setSettings({ singbox_ovr: "YWJj", keep_key: "1" });
  fs.chmodSync(h.settingsFile, 0o600);
  const taken = h.runFn("setting_take singbox_ovr");
  assert.equal(taken.status, 0);
  assert.equal(taken.stdout, "YWJj");
  assert.equal(fs.statSync(h.settingsFile).mode & 0o777, 0o600);

  h.setSettings({ singbox_ovr: "c2VjcmV0", keep_key: "1" });
  const settingsDir = path.dirname(h.settingsFile);
  fs.chmodSync(settingsDir, 0o555);
  t.after(() => {
    try { fs.chmodSync(settingsDir, 0o755); } catch {}
  });
  const failTake = h.runFn("setting_take singbox_ovr");
  assert.notEqual(failTake.status, 0);
  assert.equal(failTake.stdout, "");
  fs.chmodSync(settingsDir, 0o755);
  assert.equal(fs.readFileSync(h.settingsFile, "utf8").includes("c2VjcmV0"), true);
});

test("singbox.sh checks non-mixed inbounds, /proc/net/tcp, install_config/install_bundle rollback, mixed_pass_mode, log redaction, and IPv6 preflight", (t) => {
  const h = createMerlinHarness(t);
  const enc = (obj) => Buffer.from(JSON.stringify(obj), "utf8").toString("base64");

  // Config with an extra socks-in on 8890.
  const cfg = makeRouterConfig({ dualStack: true, extraInbounds: [{ type: "socks", tag: "socks-in", listen: "127.0.0.1", listen_port: 8890 }] });
  h.writeConfig(cfg);
  h.setSettings({ singbox_enable: "1", singbox_ipv6: "0", singbox_clients: "192.0.2.10" });
  assert.equal(h.runCmd(["converge"]).status, 0);

  // mixed_pass_mode: "keep" reuses only a saved password, so it fails before the first save.
  const ovrFile = path.join(h.dataDir, "override.json");
  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_clients: "192.0.2.10",
    singbox_ovr: enc({ mixed_enable: true, mixed_port: 7899, mixed_user: "alice", mixed_pass_mode: "keep" }),
  });
  assert.notEqual(h.runCmd(["event", "singbox"]).status, 0);
  assert.match(fs.readFileSync(path.join(h.runDir, "last_error"), "utf8"), /没有已保存的密码，请重新输入密码/);
  assert.equal(fs.existsSync(ovrFile), false);

  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_clients: "192.0.2.10",
    singbox_ovr: enc({ log_level: "info", mixed_enable: true, mixed_port: 7899, mixed_user: "alice", mixed_pass: "init-password" }),
  });
  assert.equal(h.runCmd(["event", "singbox"]).status, 0);
  const pid2 = fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim();

  // Keeping identical config + port 7899 does not restart; changing log_level while keeping port 7899 (owned by sing-box PID) succeeds!
  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_clients: "192.0.2.10",
    singbox_ovr: enc({ log_level: "info", mixed_enable: true, mixed_port: 7899, mixed_user: "alice", mixed_pass_mode: "keep" }),
  });
  assert.equal(h.runCmd(["event", "singbox"]).status, 0);
  assert.equal(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim(), pid2, "keeping identical rendered config must not restart daemon");

  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_clients: "192.0.2.10",
    singbox_ovr: enc({ log_level: "warn", mixed_enable: true, mixed_port: 7899, mixed_user: "alice", mixed_pass_mode: "keep" }),
  });
  assert.equal(h.runCmd(["event", "singbox"]).status, 0);
  const savedBefore = fs.readFileSync(ovrFile, "utf8");
  const livePid = fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim();

  // Port colliding with socks-in (8890) is rejected.
  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_clients: "192.0.2.10",
    singbox_ovr: enc({ mixed_enable: true, mixed_port: 8890, mixed_user: "alice", mixed_pass_mode: "keep" }),
  });
  assert.notEqual(h.runCmd(["event", "singbox"]).status, 0);
  assert.equal(fs.readFileSync(ovrFile, "utf8"), savedBefore);
  assert.equal(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim(), livePid);

  // Port occupied by another process in /proc/net/tcp (192.0.2.1:7895 and 0.0.0.0:7896) is rejected before touching override.json or live daemon.
  const tcpFile = path.join(h.procDir, "net/tcp");
  const origTcp = fs.readFileSync(tcpFile, "utf8");
  fs.writeFileSync(
    tcpFile,
    `${origTcp}   9: 010200C0:1ED7 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 55555\n   10: 00000000:1ED8 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 55556\n`,
  );
  for (const occPort of [7895, 7896]) {
    h.setSettings({
      singbox_enable: "1",
      singbox_ipv6: "0",
      singbox_clients: "192.0.2.10",
      singbox_ovr: enc({ mixed_enable: true, mixed_port: occPort, mixed_user: "alice", mixed_pass_mode: "keep" }),
    });
    assert.notEqual(h.runCmd(["event", "singbox"]).status, 0, `occupied port ${occPort} must be rejected`);
    assert.equal(fs.readFileSync(ovrFile, "utf8"), savedBefore);
    assert.equal(fs.readFileSync(path.join(h.runDir, "sing-box.pid"), "utf8").trim(), livePid);
  }
  fs.writeFileSync(tcpFile, origTcp);

  // IPv6 preflight parity: when singbox_ipv6=1 and capability probe fails, save_override_setting rejects override cleanly.
  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "1",
    singbox_clients: "aa:bb:cc:dd:ee:ff",
    singbox_ovr: enc({ log_level: "debug", mixed_enable: true, mixed_port: 7899, mixed_user: "alice", mixed_pass_mode: "keep" }),
  });
  assert.notEqual(h.runCmd(["event", "singbox"], { STUB_IP6TABLES_NO_TPROXY: "1" }).status, 0);
  assert.equal(fs.readFileSync(ovrFile, "utf8"), savedBefore);

  // mixed_pass_mode: "set" and "clear".
  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_clients: "192.0.2.10",
    singbox_ovr: enc({ mixed_enable: true, mixed_port: 7899, mixed_user: "bob", mixed_pass_mode: "set", mixed_pass: "new-secret" }),
  });
  assert.equal(h.runCmd(["event", "singbox"]).status, 0);
  assert.equal(JSON.parse(fs.readFileSync(ovrFile, "utf8")).mixed_pass, "new-secret");

  h.setSettings({
    singbox_enable: "1",
    singbox_ipv6: "0",
    singbox_clients: "192.0.2.10",
    singbox_ovr: enc({ mixed_enable: true, mixed_port: 7899, mixed_user: "bob", mixed_pass_mode: "clear" }),
  });
  assert.equal(h.runCmd(["event", "singbox"]).status, 0);
  const clearedOvr = JSON.parse(fs.readFileSync(ovrFile, "utf8"));
  assert.equal(clearedOvr.mixed_user, "");
  assert.equal(clearedOvr.mixed_pass, "");

  // install_config validates rendered candidate (with active override.json mixed_port=7899) BEFORE swapping.
  const cfgBeforeInstall = fs.readFileSync(path.join(h.dataDir, "config.json"), "utf8");
  const collidingUpload = makeRouterConfig({ dualStack: true, extraInbounds: [{ type: "socks", tag: "socks-7899", listen: "0.0.0.0", listen_port: 7899 }] });
  const collidingFile = h.writeConfig(collidingUpload, path.join(h.root, "collide-upload.json"));
  assert.notEqual(h.runCmd(["install-config", collidingFile]).status, 0);
  assert.equal(fs.readFileSync(path.join(h.dataDir, "config.json"), "utf8"), cfgBeforeInstall, "install_config must reject rendered port collision before swap");

  // install_bundle validates rendered candidate against $STAGE_DIR BEFORE swapping config/rules.
  const bundleStage = path.join(h.root, "bundle-stage");
  fs.mkdirSync(path.join(bundleStage, "rules"), { recursive: true });
  const ruleBytes = JSON.stringify({ version: 2, rules: [{ domain_suffix: ["example.com"] }] });
  const ruleFile = path.join(bundleStage, "rules", "test.json");
  fs.writeFileSync(ruleFile, ruleBytes);
  const sha = execFileSync("sha256sum", [ruleFile], { encoding: "utf8" }).split(/\s+/)[0];
  fs.writeFileSync(path.join(bundleStage, "rules", "manifest.json"), JSON.stringify([{ file: "test.json", sha256: sha }]));
  const badBundleCfg = makeRouterConfig({ dualStack: true, extraInbounds: [{ type: "socks", tag: "socks-7899", listen: "0.0.0.0", listen_port: 7899 }] });
  badBundleCfg.route.rule_set = [{ type: "local", tag: "skk-global", format: "source", path: "rules/test.json" }];
  fs.writeFileSync(path.join(bundleStage, "config.json"), JSON.stringify(badBundleCfg));
  const badBundleTgz = path.join(h.root, "bad-bundle.tgz");
  execFileSync("tar", ["-C", bundleStage, "-czf", badBundleTgz, "config.json", "rules"], { env: { ...process.env, COPYFILE_DISABLE: "1" } });
  assert.notEqual(h.runCmd(["install-bundle", badBundleTgz]).status, 0);
  assert.equal(fs.readFileSync(path.join(h.dataDir, "config.json"), "utf8"), cfgBeforeInstall, "install_bundle must reject rendered candidate before swap");
  assert.equal(fs.existsSync(path.join(h.dataDir, "rules")), false, "rules/ must not be touched on preflight failure");

  // Post-swap startup failure in install_bundle restores config.prev.json and rules.prev/ and re-converges!
  fs.mkdirSync(path.join(h.dataDir, "rules"), { recursive: true });
  fs.writeFileSync(path.join(h.dataDir, "rules", "old-marker.json"), "old-rule-content");
  const validBundleCfg = makeRouterConfig({ dualStack: true });
  validBundleCfg.route.rule_set = [{ type: "local", tag: "skk-global", format: "source", path: "rules/test.json" }];
  fs.writeFileSync(path.join(bundleStage, "config.json"), JSON.stringify(validBundleCfg));
  const goodBundleTgz = path.join(h.root, "good-bundle.tgz");
  execFileSync("tar", ["-C", bundleStage, "-czf", goodBundleTgz, "config.json", "rules"], { env: { ...process.env, COPYFILE_DISABLE: "1" } });
  const failBootBundle = h.runCmd(["install-bundle", goodBundleTgz], { STUB_FAIL_IF_CFG_CONTAINS: "rules/test.json" });
  assert.notEqual(failBootBundle.status, 0);
  assert.match(failBootBundle.stdout, /回滚/);
  assert.equal(fs.readFileSync(path.join(h.dataDir, "config.json"), "utf8"), cfgBeforeInstall, "config.json must be restored after startup failure");
  assert.equal(fs.readFileSync(path.join(h.dataDir, "rules", "old-marker.json"), "utf8"), "old-rule-content", "rules/ must be restored from rules.prev/");
  assert.equal(h.runFn("singbox_pid").status, 0, "daemon must be running again after rollback");

  // Post-swap startup failure in install_config restores config.prev.json and re-converges!
  const failCfgUpload = makeRouterConfig({ dualStack: true });
  failCfgUpload.outbounds.find((o) => o.tag === "Node-AnyTLS").server = "bad-boot-marker.example";
  const failCfgFile = h.writeConfig(failCfgUpload, path.join(h.root, "fail-boot-upload.json"));
  const failBootCfg = h.runCmd(["install-config", failCfgFile], { STUB_FAIL_IF_CFG_CONTAINS: "bad-boot-marker.example" });
  assert.notEqual(failBootCfg.status, 0);
  assert.match(failBootCfg.stdout, /回滚/);
  assert.equal(fs.readFileSync(path.join(h.dataDir, "config.json"), "utf8"), cfgBeforeInstall);
  assert.equal(h.runFn("singbox_pid").status, 0, "daemon must be running again after install_config rollback");

  // log.htm redacts credential leak patterns.
  fs.writeFileSync(
    path.join(h.dataDir, "singbox.log"),
    [
      "INFO[0000] normal line",
      'ERROR[0001] inbound/mixed[mixed-in]: invalid credentials: alice:super-secret-123',
      'ERROR[0002] auth failed username=alice password=my_secret_pw',
      'DEBUG[0003] Proxy-Authorization: Basic YWxpY2U6c2VjcmV0',
    ].join("\n") + "\n",
  );
  assert.equal(h.runCmd(["status"]).status, 0);
  const pubLog = fs.readFileSync(path.join(h.webDir, "log.htm"), "utf8");
  assert.equal(pubLog.includes("super-secret-123"), false);
  assert.equal(pubLog.includes("my_secret_pw"), false);
  assert.equal(pubLog.includes("YWxpY2U6c2VjcmV0"), false);
  assert.match(pubLog, /\*\*\*REDACTED\*\*\*/);
});

test("singbox.sh renderer handles outbound types, QUIC coverage, and ipv4_only without query_type", (t) => {
  const h = createMerlinHarness(t);
  const ovrPath = path.join(h.root, "ovr.json");
  const outPath = path.join(h.root, "out-edge.json");
  const enc = (obj) => Buffer.from(JSON.stringify(obj), "utf8").toString("base64");

  // 1. SOCKS outbound named "direct" must NOT be selected as direct_tag when type="direct" outbound exists under another tag.
  const socksNamedDirectCfg = makeRouterConfig({ dualStack: true });
  socksNamedDirectCfg.outbounds = [
    { type: "socks", tag: "direct", server: "127.0.0.1", server_port: 1080 },
    { type: "direct", tag: "bypass" },
    ...socksNamedDirectCfg.outbounds.filter((o) => o.tag !== "direct"),
  ];
  h.writeConfig(socksNamedDirectCfg);
  fs.writeFileSync(ovrPath, JSON.stringify({ route_mode: "direct" }));
  assert.equal(h.runFn(`build_run_config_to "${outPath}" 1 nat-redirect "${ovrPath}"`).status, 0);
  assert.equal(JSON.parse(fs.readFileSync(outPath, "utf8")).route.final, "bypass");

  // 2. route_mode="direct" adds a direct outbound when the config has none; a direct-only config rejects route_mode="global".
  const noDirectCfg = makeRouterConfig({ dualStack: true });
  noDirectCfg.outbounds = noDirectCfg.outbounds.filter((o) => o.type !== "direct");
  h.writeConfig(noDirectCfg);
  assert.equal(h.runFn(`build_run_config_to "${outPath}" 1 nat-redirect "${ovrPath}"`).status, 0);
  const rNoDirect = JSON.parse(fs.readFileSync(outPath, "utf8"));
  assert.equal(rNoDirect.route.final, "direct");
  assert.deepStrictEqual(rNoDirect.outbounds.filter((o) => o.type === "direct"), [{ type: "direct", tag: "direct" }]);

  const directOnlyCfg = makeRouterConfig({ dualStack: true });
  directOnlyCfg.outbounds = [{ type: "direct", tag: "direct" }];
  directOnlyCfg.route.final = "direct";
  h.writeConfig(directOnlyCfg);
  h.setSettings({ singbox_enable: "1", singbox_ovr: enc({ route_mode: "global" }) });
  assert.notEqual(h.runFn("save_override_setting").status, 0);

  // 3. block_quic: false preserves inverted QUIC rule and extra-key custom QUIC rule.
  const customQuicCfg = makeRouterConfig({ dualStack: true });
  customQuicCfg.route.rules.unshift(
    { protocol: ["quic"], invert: true, action: "reject" },
    { domain: ["keep-quic.example"], protocol: ["quic"], action: "reject" },
  );
  h.writeConfig(customQuicCfg);
  fs.writeFileSync(ovrPath, JSON.stringify({ block_quic: false }));
  assert.equal(h.runFn(`build_run_config_to "${outPath}" 1 nat-redirect "${ovrPath}"`).status, 0);
  const rCustomQuicOff = JSON.parse(fs.readFileSync(outPath, "utf8"));
  assert.equal(rCustomQuicOff.route.rules.some((r) => r.invert === true && r.protocol?.includes("quic")), true);
  assert.equal(rCustomQuicOff.route.rules.some((r) => r.domain?.includes("keep-quic.example")), true);

  // 4. block_quic: true covers omitted-action routes and multiple proxy routes even when a managed or domain-scoped UDP/443 reject exists.
  const partialQuicCfg = makeRouterConfig({ dualStack: true });
  partialQuicCfg.route.rules = [
    { action: "sniff" },
    {
      type: "logical",
      mode: "and",
      rules: [{ domain: ["a.test"] }, { type: "logical", mode: "or", rules: [{ protocol: ["quic"] }, { network: ["udp"], port: [443] }] }],
      action: "reject",
      no_drop: true,
    },
    { domain: ["a.test"], outbound: "Proxy" }, // omitted action defaults to route
    { domain: ["b.test"], action: "route", outbound: "Proxy" },
  ];
  h.writeConfig(partialQuicCfg);
  fs.writeFileSync(ovrPath, JSON.stringify({ block_quic: true }));
  assert.equal(h.runFn(`build_run_config_to "${outPath}" 1 nat-redirect "${ovrPath}"`).status, 0);
  const rPartial = JSON.parse(fs.readFileSync(outPath, "utf8"));
  const qRejects = rPartial.route.rules.filter((r) => r.action === "reject");
  assert.equal(qRejects.length, 3, "must inject QUIC reject for a.test (omitted action), b.test, and final=Proxy");

  // Unrelated domain-scoped UDP/443 custom reject is preserved and does not suppress QUIC injection for proxy routes.
  const customUdp443Cfg = makeRouterConfig({ dualStack: true });
  customUdp443Cfg.route.rules = [
    { action: "sniff" },
    { domain: ["custom-udp.test"], network: ["udp"], port: [443], action: "reject" },
    { domain: ["a.test"], outbound: "Proxy" },
    { domain: ["b.test"], action: "route", outbound: "Proxy" },
  ];
  h.writeConfig(customUdp443Cfg);
  assert.equal(h.runFn(`build_run_config_to "${outPath}" 1 nat-redirect "${ovrPath}"`).status, 0);
  const rCustomUdp = JSON.parse(fs.readFileSync(outPath, "utf8"));
  assert.equal(rCustomUdp.route.rules.some((r) => r.domain?.includes("custom-udp.test") && r.action === "reject"), true);
  assert.equal(rCustomUdp.route.rules.filter((r) => r.action === "reject").length, 4);

  // 5. ipv4_only under ipv6=1 handles Fake-IP rules without query_type.
  const noQtCfg = makeRouterConfig({ dualStack: true });
  noQtCfg.dns.rules.unshift({ domain_suffix: ["noqt.example"], action: "route", server: "dns-fakeip" });
  h.writeConfig(noQtCfg);
  fs.writeFileSync(ovrPath, JSON.stringify({ ipv6_strategy: "ipv4_only" }));
  assert.equal(h.runFn(`build_run_config_to "${outPath}" 1 nat-redirect "${ovrPath}"`).status, 0);
  const rNoQt = JSON.parse(fs.readFileSync(outPath, "utf8"));
  const noQtRules = rNoQt.dns.rules.filter((r) => r.domain_suffix?.includes("noqt.example"));
  assert.deepStrictEqual(noQtRules, [
    { domain_suffix: ["noqt.example"], query_type: ["AAAA"], action: "predefined" },
    { domain_suffix: ["noqt.example"], action: "route", server: "dns-fakeip" },
  ]);

  // 6. all_ipv4 under ipv6=1 blocks ALL AAAA (including domestic/direct), keeps IPv6 inbounds and inet6_range (cache.db safe), and passes save_override_setting.
  const allV4Cfg = makeRouterConfig({ dualStack: true });
  h.writeConfig(allV4Cfg);
  h.setSettings({ singbox_enable: "1", singbox_ipv6: "1", singbox_clients: "aa:bb:cc:dd:ee:ff", singbox_ovr: enc({ ipv6_strategy: "all_ipv4" }) });
  assert.equal(h.runFn("save_override_setting").status, 0);
  assert.equal(JSON.parse(fs.readFileSync(path.join(h.dataDir, "override.json"), "utf8")).ipv6_strategy, "all_ipv4");
  for (const rmode of ["rule", "direct", "global"]) {
    fs.writeFileSync(ovrPath, JSON.stringify({ route_mode: rmode, ipv6_strategy: "all_ipv4" }));
    assert.equal(h.runFn(`build_run_config_to "${outPath}" 1 nat-redirect "${ovrPath}"`).status, 0);
    const rAllV4 = JSON.parse(fs.readFileSync(outPath, "utf8"));
    assert.equal(rAllV4.dns.strategy, "ipv4_only", `${rmode}+all_ipv4 must set dns.strategy=ipv4_only`);
    assert.deepStrictEqual(rAllV4.dns.rules[0], { query_type: ["AAAA"], action: "predefined" }, `${rmode}+all_ipv4 must prepend global AAAA predefined rule`);
    assert.equal(rAllV4.route.default_domain_resolver.strategy, "ipv4_only");
    assert.equal(rAllV4.inbounds.some((i) => i.tag === "tproxy-in-v6"), true, "all_ipv4 under ipv6=1 must keep tproxy-in-v6");
    assert.equal(rAllV4.inbounds.some((i) => i.tag === "dns-in-v6"), true, "all_ipv4 under ipv6=1 must keep dns-in-v6 in nat-redirect");
    assert.equal(rAllV4.dns.servers.find((s) => s.type === "fakeip").inet6_range, "fc00::/18", "all_ipv4 must preserve inet6_range for cache.db stability");
  }
});

test("singbox.asp supports all_ipv4, dynamic hints, disabled selector sync, modeState firewall guard, and mixedDetails collapse cleanly", () => {
  const ui = loadWebUiContext({ singbox_enable: "1", singbox_ipv6: "1", singbox_clients: "aa:bb:cc:dd:ee:ff" });
  ui.elements.get("singbox_enable").checked = true;
  ui.elements.get("singbox_ipv6").checked = true;
  ui.sandbox.applyOverrideStatus({
    log_level: "warn",
    mixed_enable: false,
    mixed_port: 7890,
    mixed_user: "",
    mixed_has_pass: false,
    block_quic: true,
    route_mode: "rule",
    ipv6_strategy: "prefer_ipv6",
  });
  assert.equal(ui.elements.get("ovr_ipv6_strategy").value, "prefer_ipv6");
  assert.equal(ui.elements.get("ovr_ipv6_strategy").disabled, false);
  assert.equal(ui.elements.get("mixedDetails").style.display, "none");

  // Unchecking singbox_ipv6 disables DNS selector, displays all_ipv4 matching the hint, and preserves saved prefer_ipv6 for re-enable.
  ui.elements.get("singbox_ipv6").checked = false;
  ui.sandbox.updateOverrideControls();
  assert.equal(ui.elements.get("ovr_ipv6_strategy").disabled, true);
  assert.equal(ui.elements.get("ovr_ipv6_strategy").value, "all_ipv4");
  assert.match(ui.elements.get("dnsStrategyHint").textContent, /未勾选/);

  ui.elements.get("singbox_ipv6").checked = true;
  ui.sandbox.updateOverrideControls();
  assert.equal(ui.elements.get("ovr_ipv6_strategy").value, "prefer_ipv6");

  // Switching to all_ipv4 via onDnsStrategyChange omits mixed_* fields and updates hint accurately.
  ui.elements.get("ovr_ipv6_strategy").value = "all_ipv4";
  ui.sandbox.onDnsStrategyChange();
  assert.match(ui.elements.get("dnsStrategyHint").textContent, /经 sing-box 处理/);
  ui.sandbox.applySettings();
  assert.equal(ui.alerts.length, 0);
  const posted = JSON.parse(ui.elements.get("amng_custom").value);
  const decoded = JSON.parse(Buffer.from(posted.singbox_ovr, "base64").toString("utf8"));
  assert.equal(decoded.ipv6_strategy, "all_ipv4");
  assert.equal("mixed_enable" in decoded, false, "DNS-only edit must omit mixed_enable");

  // modeState must show DNS 仅 IPv4 when ipv6=1 was requested but ipv6_firewall is false (preflight failed).
  ui.setStatusPayload({
    version: "1.0.0",
    enabled: "1",
    self: "0",
    ipv6: "1",
    ipv6_firewall: false,
    ipv6_dns_mode: "disabled",
    clients: "aa:bb:cc:dd:ee:ff",
    running: true,
    firewall: true,
    connections: 1,
    rss_kb: 10240,
    uptime_s: 60,
    last_error: "缺少 tproxy-in-v6",
    sampled: "2026-11-24 12:10:00",
    singbox_version: "1.14.4",
    config: { sha256: "abcdef0123456789", mtime: "2026-11-24 12:00:00", size: 2048 },
    api: { url: "http://192.0.2.1:9090", ui: true, secret: "legacy" },
    override: {
      log_level: "warn",
      mixed_enable: false,
      mixed_port: 7890,
      mixed_user: "",
      mixed_has_pass: false,
      block_quic: true,
      route_mode: "rule",
      ipv6_strategy: "prefer_ipv6",
    },
  });
  ui.sandbox.sbRefreshStatus();
  assert.equal(ui.elements.get("apiSecret").value, "");
  assert.equal(ui.elements.get("apiLink").value, "http://192.0.2.1:9090/ui/#/setup?hostname=192.0.2.1&port=9090");
  assert.match(ui.elements.get("modeState").textContent, /DNS 仅 IPv4/);
});

test("rmem changes restart the daemon once with the selected value and restore the captured system value", (t) => {
  const h = createMerlinHarness(t);
  h.writeConfig(makeRouterConfig({ dualStack: true }));
  const sysctl = path.join(h.procDir, "sys/net/core/rmem_default");
  fs.mkdirSync(path.dirname(sysctl), { recursive: true });
  fs.writeFileSync(sysctl, "786432\n");
  const select = (rmem) => h.setSettings({ singbox_enable: "1", singbox_rmem: rmem });
  const read = (file) => Number(fs.readFileSync(file, "utf8"));
  const apply = (cmd, bytes, starts) => {
    const result = h.runCmd([cmd]);
    assert.equal(result.status, 0, result.stderr);
    assert.equal(read(sysctl), bytes);
    assert.equal(h.startCount(), starts);
    const status = JSON.parse(fs.readFileSync(path.join(h.webDir, "status.json")));
    assert.equal(status.rmem_bytes, bytes);
    assert.equal(read(path.join(h.procDir, status.pid, "rmem_at_start")), bytes);
  };

  h.setSettings({ singbox_enable: "1" });
  apply("converge", 786432, 1);
  select("4m");
  apply("converge", 4194304, 2);
  apply("converge", 4194304, 2);
  apply("cron", 4194304, 2);
  select("2m");
  apply("converge", 2097152, 3);
  fs.writeFileSync(sysctl, "131072\n");
  apply("cron", 2097152, 4);
  select("1m");
  apply("cron", 1048576, 5);
  select("system");
  apply("converge", 786432, 6);
  apply("cron", 786432, 6);

  fs.writeFileSync(sysctl, "4194304\n");
  select("512k");
  apply("converge", 524288, 7);
  h.setSettings({ singbox_enable: "0", singbox_rmem: "512k" });
  assert.equal(h.runCmd(["converge"]).status, 0);
  assert.equal(read(sysctl), 4194304);
  select("512k");
  apply("converge", 524288, 8);
  assert.equal(h.runCmd(["stop"]).status, 0);
  assert.equal(read(sysctl), 4194304);
  apply("converge", 524288, 9);
  const stamp = path.join(h.runDir, "loaded.sha");
  fs.writeFileSync(stamp, fs.readFileSync(stamp, "utf8").replace(/^\d+ /, "0 "));
  apply("cron", 524288, 10);
  assert.equal(h.runUninstall().status, 0);
  assert.equal(read(sysctl), 4194304);
});

test("rmem errors preserve the baseline for recovery", (t) => {
  const h = createMerlinHarness(t);
  h.writeConfig(makeRouterConfig({ dualStack: true }));
  const sysctl = path.join(h.procDir, "sys/net/core/rmem_default");
  fs.mkdirSync(path.dirname(sysctl), { recursive: true });
  fs.writeFileSync(sysctl, "524288\n");

  h.setSettings({ singbox_enable: "1", singbox_rmem: "4m" });
  assert.notEqual(h.runCmd(["converge"], { STUB_SINGBOX_RUN_FAIL: "1" }).status, 0);
  assert.equal(Number(fs.readFileSync(sysctl)), 524288);
  assert.equal(h.runCmd(["converge"]).status, 0);
  h.setSettings({ singbox_enable: "1", singbox_rmem: "invalid", other_addon: "keep" });
  assert.notEqual(h.runCmd(["converge"]).status, 0);
  assert.equal(Number(fs.readFileSync(sysctl)), 4194304);
  assert.equal(h.startCount(), 1);

  fs.rmSync(sysctl);
  assert.notEqual(h.runUninstall().status, 0);
  fs.writeFileSync(sysctl, "4194304\n");
  fs.rmSync(h.singboxSh);
  assert.equal(h.runUninstall().status, 0);
  assert.equal(Number(fs.readFileSync(sysctl)), 524288);
  assert.equal(fs.readFileSync(h.settingsFile, "utf8"), "other_addon keep\n");
});

test("rmem preserves the active configuration when a rename or sysctl read fails", (t) => {
  const h = createMerlinHarness(t);
  const cfg = makeRouterConfig();
  h.writeConfig(cfg);
  const sysctl = path.join(h.procDir, "sys/net/core/rmem_default");
  fs.mkdirSync(path.dirname(sysctl), { recursive: true });
  fs.writeFileSync(sysctl, "786432\n");
  h.setSettings({ singbox_enable: "1", singbox_rmem: "1m" });
  assert.equal(h.runCmd(["converge"]).status, 0);
  const runtime = path.join(h.runDir, "config.run.json");
  const original = fs.readFileSync(runtime, "utf8");
  const record = path.join(h.runDir, "loaded.sha");
  const stamp = fs.readFileSync(record, "utf8");
  cfg.dns.servers.find((server) => server.type === "hosts").predefined["update.lan"] = "192.0.2.9";
  h.writeConfig(cfg);
  h.setSettings({ singbox_enable: "1", singbox_rmem: "4m" });

  fs.writeFileSync(path.join(h.root, "bin/mv"), [
    "#!/bin/dash",
    '[ "$2" != "${REJECT_MOVE_TO:-}" ] || exit 1',
    'exec /bin/mv "$@"',
  ].join("\n"), { mode: 0o755 });
  assert.notEqual(h.runCmd(["converge"], { REJECT_MOVE_TO: runtime }).status, 0);
  assert.match(fs.readFileSync(path.join(h.runDir, "last_error"), "utf8"), /无法更新运行配置/);
  assert.equal(Number(fs.readFileSync(sysctl)), 1048576);
  assert.equal(fs.readFileSync(record, "utf8"), stamp);
  assert.equal(fs.readFileSync(runtime, "utf8"), original);
  assert.equal(h.startCount(), 1);

  fs.rmSync(sysctl);
  assert.notEqual(h.runCmd(["converge"]).status, 0);
  assert.match(fs.readFileSync(path.join(h.runDir, "last_error"), "utf8"), /无法读取 net.core.rmem_default/);
  assert.equal(fs.readFileSync(record, "utf8"), stamp);
  assert.equal(fs.readFileSync(runtime, "utf8"), original);
  assert.equal(h.startCount(), 1);

  fs.writeFileSync(sysctl, "1048576\n");
  assert.equal(h.runCmd(["converge"]).status, 0);
  assert.equal(h.startCount(), 2);
  assert.equal(Number(fs.readFileSync(sysctl)), 4194304);
  assert.match(fs.readFileSync(runtime, "utf8"), /"update\.lan"/);
});

function singboxStub(version, { checkFail = false, runFail = false } = {}) {
  const swap = (src, from, to) => {
    assert.ok(src.includes(from), `stub has no ${from}`);
    return src.replace(from, to);
  };
  let src = swap(SINGBOX_STUB_SH, 'echo "sing-box version 1.14.4"', `echo "sing-box version ${version}"`);
  if (checkFail) src = swap(src, "  check)\n", '  check)\n    echo "new sing-box rejects config" >&2; exit 1\n');
  if (runFail) src = swap(src, "  run)\n", "  run)\n    exit 1\n");
  return src;
}

function makeSingboxPackage(h, version, opts) {
  const dir = fs.mkdtempSync(path.join(h.root, "pkg-"));
  const name = `sing-box-${version}-linux-arm64-musl`;
  fs.mkdirSync(path.join(dir, name));
  fs.writeFileSync(path.join(dir, name, "sing-box"), singboxStub(version, opts), { mode: 0o755 });
  const tgz = path.join(dir, `${name}.tar.gz`);
  execFileSync("tar", ["-czf", tgz, "-C", dir, name], { env: { ...process.env, COPYFILE_DISABLE: "1" } });
  return tgz;
}

const ARM64_MUSL_URL = (v) => `https://github.com/SagerNet/sing-box/releases/download/v${v}/sing-box-${v}-linux-arm64-musl.tar.gz`;

function releaseJson(version, sha, { musl = true, digest = true } = {}) {
  const asset = (name, url, d) => ({ name, browser_download_url: url, digest: d });
  return JSON.stringify({
    tag_name: `v${version}`,
    prerelease: false,
    assets: [
      asset(`sing-box-${version}-linux-arm64.tar.gz`, "https://example.invalid/glibc.tgz", `sha256:${"1".repeat(64)}`),
      ...(musl ? [asset(`sing-box-${version}-linux-arm64-musl.tar.gz`, ARM64_MUSL_URL(version), digest ? `sha256:${sha}` : null)] : []),
    ],
  });
}

function binVersion(file) {
  return execFileSync(file, ["version"], { encoding: "utf8" }).split(" ")[2].trim();
}

test("sbhelper release picks the arm64-musl asset and rejects a release without it or its digest", () => {
  const sha = "ab".repeat(32);
  const run = (input) => spawnSync(sbhelperBinary(), ["release"], { input, encoding: "utf8" });
  const ok = run(releaseJson("1.14.7", sha));
  assert.equal(ok.status, 0, ok.stderr);
  assert.equal(ok.stdout, `1.14.7 ${ARM64_MUSL_URL("1.14.7")} ${sha}\n`);
  assert.equal(run(releaseJson("1.14.7", sha, { musl: false })).status, 1);
  assert.equal(run(releaseJson("1.14.7", sha, { digest: false })).status, 1);
});

test("upgrade installs a local package, keeps the old binary as sing-box.prev, and leaves no staging dir", (t) => {
  const h = createMerlinHarness(t);
  const bin = path.join(h.dataDir, "bin/sing-box");
  const res = h.runCmd(["upgrade", makeSingboxPackage(h, "1.14.7")]);
  assert.equal(res.status, 0, res.stdout + res.stderr);
  assert.equal(binVersion(bin), "1.14.7");
  assert.equal(binVersion(`${bin}.prev`), "1.14.4");
  assert.equal(fs.existsSync(path.join(h.dataDir, ".upgrade")), false);
  assert.equal(JSON.parse(fs.readFileSync(path.join(h.webDir, "status.json"))).singbox_version, "1.14.7");
});

test("upgrade refuses a binary that rejects the running config and keeps the current one", (t) => {
  const h = createMerlinHarness(t);
  const bin = path.join(h.dataDir, "bin/sing-box");
  fs.writeFileSync(path.join(h.runDir, "config.run.json"), JSON.stringify(makeRouterConfig()));
  const res = h.runCmd(["upgrade", makeSingboxPackage(h, "1.14.7", { checkFail: true })]);
  assert.notEqual(res.status, 0);
  assert.equal(binVersion(bin), "1.14.4");
  assert.equal(fs.existsSync(path.join(h.dataDir, ".upgrade")), false);
});

test("upgrade rolls back to the old binary when the new one fails to start", (t) => {
  const h = createMerlinHarness(t);
  const bin = path.join(h.dataDir, "bin/sing-box");
  h.writeConfig(makeRouterConfig());
  h.setSettings({ singbox_enable: "1" });
  assert.equal(h.runCmd(["converge"]).status, 0);
  const res = h.runCmd(["upgrade", makeSingboxPackage(h, "1.14.7", { runFail: true })]);
  assert.notEqual(res.status, 0);
  assert.equal(binVersion(bin), "1.14.4");
  assert.match(fs.readFileSync(path.join(h.runDir, "last_error"), "utf8"), /已回滚到 1\.14\.4/);
  const status = JSON.parse(fs.readFileSync(path.join(h.webDir, "status.json")));
  assert.equal(status.running, true);
  assert.equal(status.singbox_version, "1.14.4");
});

test("upgrade keeps the new binary when sing-box was not running before, so a fix for a broken start can stay", (t) => {
  const h = createMerlinHarness(t);
  const bin = path.join(h.dataDir, "bin/sing-box");
  h.writeConfig(makeRouterConfig());
  h.setSettings({ singbox_enable: "1" });
  const res = h.runCmd(["upgrade", makeSingboxPackage(h, "1.14.7", { runFail: true })]);
  assert.notEqual(res.status, 0);
  assert.equal(binVersion(bin), "1.14.7");
  assert.doesNotMatch(fs.readFileSync(path.join(h.runDir, "last_error"), "utf8"), /已回滚/);
});

test("upgrade without a package downloads the latest release once, verifies sha256, and skips when already latest", (t) => {
  const h = createMerlinHarness(t);
  const bin = path.join(h.dataDir, "bin/sing-box");
  const tgz = makeSingboxPackage(h, "1.14.7");
  const sha = execFileSync("shasum", ["-a", "256", tgz], { encoding: "utf8" }).split(" ")[0];
  const releaseFile = path.join(h.stateDir, "release.json");
  const curlLog = path.join(h.stateDir, "curl.log");
  fs.writeFileSync(path.join(h.root, "bin/curl"), [
    "#!/bin/dash",
    `echo "$*" >> "${curlLog}"`,
    "out=",
    'while [ $# -gt 0 ]; do case "$1" in -o) out=$2; shift 2 ;; *) url=$1; shift ;; esac; done',
    'case "$url" in',
    `  https://api.github.com/repos/SagerNet/sing-box/releases/latest) cp "${releaseFile}" "$out" ;;`,
    `  ${ARM64_MUSL_URL("1.14.7")}) cp "${tgz}" "$out" ;;`,
    "  *) exit 22 ;;",
    "esac",
  ].join("\n"), { mode: 0o755 });
  const downloads = () => (fs.existsSync(curlLog) ? fs.readFileSync(curlLog, "utf8").split("\n").filter((l) => l.includes(ARM64_MUSL_URL("1.14.7"))).length : 0);

  fs.writeFileSync(releaseFile, releaseJson("1.14.7", "0".repeat(64)));
  assert.notEqual(h.runCmd(["upgrade"]).status, 0);
  assert.equal(binVersion(bin), "1.14.4");

  fs.writeFileSync(releaseFile, releaseJson("1.14.7", sha));
  const first = h.runCmd(["upgrade"]);
  assert.equal(first.status, 0, first.stdout + first.stderr);
  assert.equal(binVersion(bin), "1.14.7");
  assert.equal(downloads(), 2);
  assert.equal(JSON.parse(fs.readFileSync(path.join(h.webDir, "status.json"))).singbox_latest, "1.14.7");

  const second = h.runCmd(["upgrade"]);
  assert.equal(second.status, 0, second.stdout + second.stderr);
  assert.equal(downloads(), 2);
  assert.equal(binVersion(bin), "1.14.7");
  assert.equal(fs.existsSync(path.join(h.dataDir, ".upgrade")), false);
});

test("push.sh requires an explicit SSH target and writes private bundles", (t) => {
  const h = createMerlinHarness(t);
  const rules = path.join(h.root, "local rules");
  const archive = path.join(h.root, "config bundle.tgz");
  const config = path.join(h.root, "input.json");
  const cfg = makeRouterConfig();
  const push = (...args) => spawnSync(path.join(REPO_ROOT, "push.sh"), args, {
    encoding: "utf8", cwd: h.root,
    env: { ...process.env, PATH: path.join(h.root, "bin") + ":" + process.env.PATH, SSH_OPTS: "" },
  });
  const remote = path.join(h.root, "remote");
  const remoteBin = path.join(h.root, "remote-bin");
  const received = path.join(h.root, "received");
  fs.mkdirSync(remote);
  fs.mkdirSync(remoteBin);
  for (const tool of ["mkdir", "rmdir", "cat", "rm", "sh", "cp"]) {
    fs.symlinkSync("/bin/" + tool, path.join(remoteBin, tool));
  }
  // exec preserves the PID used to pre-create the fallback path. The new shell gets its options from push.sh.
  fs.writeFileSync(path.join(h.root, "bin/ssh"), `#!/bin/dash
set -eu
printf '%s' "$1" > target
printf '%s' "$2" | sed -e 's|/tmp/singbox-bundle|./remote/singbox-bundle|g' \\
  -e 's|/jffs/addons/singbox/singbox.sh|./installer|g' > remote.sh
export PATH="$PWD/remote-bin"
if [ -f collision ]; then
  mkdir "remote/singbox-bundle.$$"
  printf 'untouched' > "remote/singbox-bundle.$$/bundle.tgz"
fi
exec /bin/dash remote.sh
`, { mode: 0o755 });
  fs.writeFileSync(path.join(h.root, "installer"), `#!/bin/dash
set -eu
[ "$1" = install-bundle ]
case "$2" in ./remote/singbox-bundle.*/bundle.tgz) ;; *) exit 24 ;; esac
printf '%s' "$2" > package-path
cp -Rp "\${2%/*}" received
if [ -f fail ]; then exit 23; fi
`);
  fs.mkdirSync(rules);
  fs.writeFileSync(path.join(rules, "extra.json"), "private");
  fs.writeFileSync(path.join(rules, "test.json"), '{"version":2,"rules":[{"domain":["example.org"]}]}');
  cfg.route.rule_set = [{ type: "local", tag: "skk-global", path: "rules/test.json", format: "source" }];
  fs.writeFileSync(config, JSON.stringify(cfg));
  for (const args of [[], [config, rules], [config, rules, ""], [config, rules, "-bad"]]) {
    assert.equal(push(...args).status, 2);
  }
  assert.equal(fs.existsSync(path.join(h.root, "target")), false);
  const pack = () => push("--bundle", archive, config, rules);
  for (const replace of [false, true]) {
    if (replace) fs.chmodSync(archive, 0o644);
    const result = pack();
    assert.equal(result.status, 0, result.stderr);
    assert.equal(fs.statSync(archive).mode & 0o777, 0o600);
  }
  const contents = execFileSync("tar", ["-tzf", archive], { encoding: "utf8" });
  assert.ok(!contents.includes("extra.json"));
  const install = h.runCmd(["install-bundle", archive]);
  assert.equal(install.status, 0, install.stdout + install.stderr);
  assert.equal(fs.statSync(path.join(h.dataDir, "config.json")).mode & 0o777, 0o600);
  const send = () => push(config, rules, "user@router.example");
  const mktemp = path.join(remoteBin, "mktemp");
  fs.symlinkSync("/usr/bin/mktemp", mktemp);
  for (const fallback of [false, true]) {
    if (fallback) fs.unlinkSync(mktemp);
    for (const fail of [false, true]) {
      const flag = path.join(h.root, "fail");
      if (fail) fs.writeFileSync(flag, "");
      const result = send();
      assert.equal(result.status, fail ? 23 : 0, result.stderr);
      const dest = fs.readFileSync(path.join(h.root, "package-path"), "utf8");
      assert.match(dest, fallback ? /singbox-bundle\.\d+\/bundle\.tgz$/ : /singbox-bundle\.\w{8}\/bundle\.tgz$/);
      const bundle = path.join(received, "bundle.tgz");
      assert.equal(fs.statSync(received).mode & 0o777, 0o700);
      assert.equal(fs.statSync(bundle).mode & 0o777, 0o600);
      assert.deepEqual(JSON.parse(execFileSync("tar", ["-xzOf", bundle, "config.json"])), cfg);
      assert.deepEqual(fs.readdirSync(remote), []);
      fs.rmSync(received, { recursive: true });
      if (fail) fs.unlinkSync(flag);
    }
  }
  fs.writeFileSync(path.join(h.root, "collision"), "");
  const collision = send();
  assert.equal(collision.status, 1, collision.stderr);
  assert.equal(fs.existsSync(received), false);
  const leftover = fs.readdirSync(remote);
  assert.equal(leftover.length, 1);
  assert.equal(fs.readFileSync(path.join(remote, leftover[0], "bundle.tgz"), "utf8"), "untouched");
  assert.equal(fs.readFileSync(path.join(h.root, "target"), "utf8"), "user@router.example");
  const manifest = path.join(rules, "manifest.json");
  fs.writeFileSync(manifest, "[]");
  assert.notEqual(pack().status, 0);
  fs.copyFileSync(path.join(h.dataDir, "rules", "manifest.json"), manifest);
  assert.equal(pack().status, 0);
  fs.writeFileSync(path.join(rules, "test.json"), "changed");
  const saved = fs.readFileSync(archive);
  assert.notEqual(pack().status, 0);
  fs.rmSync(manifest);
  for (const value of ["../input.json", "rules/../input.json", "rules/manifest.json", "rules/missing.json", "rules/a.json\n"]) {
    cfg.route.rule_set[0].path = value;
    fs.writeFileSync(config, JSON.stringify(cfg));
    assert.notEqual(pack().status, 0, value);
    assert.deepStrictEqual(fs.readFileSync(archive), saved);
  }
  fs.writeFileSync(config, "{}");
  assert.equal(pack().status, 0);
});

test("API keys stay out of status, logs and panel fields after a change", (t) => {
  const h = createMerlinHarness(t);
  const key = "example.key-123";
  h.setSettings({ singbox_secret: key });
  const changed = h.runCmd(["event", "singboxsecret"]);
  assert.equal(changed.status, 0, changed.stderr);
  const file = path.join(h.dataDir, "api.secret");
  assert.equal(fs.readFileSync(file, "utf8").trim(), key);
  assert.equal(fs.statSync(file).mode & 0o777, 0o600);
  assert.ok(!fs.readFileSync(h.settingsFile, "utf8").includes(key));
  fs.writeFileSync(path.join(h.runDir, "last_error"), "error " + key);
  for (const name of ["singbox.log", "addon.log"]) {
    fs.writeFileSync(path.join(h.dataDir, name), "test " + key + "\nAuthorization: Bearer another.example\n");
  }
  assert.equal(h.runCmd(["status"]).status, 0);
  for (const name of ["status.json", "log.htm", "events.htm"]) {
    const data = fs.readFileSync(path.join(h.webDir, name), "utf8");
    assert.ok(!data.includes(key));
    assert.ok(!data.includes("another.example"));
  }
  const ui = loadWebUiContext({});
  ui.elements.get("apiSecret").value = key;
  ui.sandbox.$.ajax = ({ data }) => {
    assert.equal(JSON.parse(data.amng_custom).singbox_secret, key);
    return { done(cb) { cb(); return { fail() {} }; } };
  };
  ui.sandbox.saveSecret();
  assert.equal(ui.elements.get("apiSecret").value, "");
  assert.equal(ui.elements.get("ovr_mixed_enable").checked, false);
});
