package main

import (
	"encoding/base64"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"slices"
	"strings"
)

type Override struct {
	LogLevel     string `json:"log_level"`
	MixedEnable  bool   `json:"mixed_enable"`
	MixedPort    int    `json:"mixed_port"`
	MixedUser    string `json:"mixed_user"`
	MixedPass    string `json:"mixed_pass"`
	BlockQUIC    bool   `json:"block_quic"`
	RouteMode    string `json:"route_mode"`
	IPv6Strategy string `json:"ipv6_strategy"`
}

func defaultOverride() Override {
	return Override{LogLevel: "warn", MixedPort: 7890, BlockQUIC: true,
		RouteMode: "rule", IPv6Strategy: "prefer_ipv4"}
}

func (o Override) validate() error {
	switch {
	case !slices.Contains([]string{"error", "warn", "info", "debug"}, o.LogLevel):
		return fmt.Errorf("无效的日志级别 %q", o.LogLevel)
	case o.MixedPort < 1 || o.MixedPort > 65535:
		return errors.New("mixed_port 必须是 1-65535")
	case (o.MixedUser == "") != (o.MixedPass == ""):
		return errors.New("mixed_user 与 mixed_pass 必须同时为空或同时非空")
	case strings.Contains(o.MixedUser, ":"):
		// HTTP Basic 认证用第一个冒号分隔用户名和密码。
		return errors.New("mixed_user 不能包含冒号")
	case !slices.Contains([]string{"rule", "direct", "global"}, o.RouteMode):
		return fmt.Errorf("无效的 route_mode %q", o.RouteMode)
	case !slices.Contains([]string{"prefer_ipv4", "prefer_ipv6", "ipv4_only", "all_ipv4"}, o.IPv6Strategy):
		return fmt.Errorf("无效的 ipv6_strategy %q", o.IPv6Strategy)
	}
	return nil
}

func readOverride(path string) (Override, error) {
	o := defaultOverride()
	data, err := os.ReadFile(path)
	if errors.Is(err, fs.ErrNotExist) {
		return o, nil
	}
	if err == nil {
		err = decodeJSON(data, &o)
	}
	if err == nil {
		err = o.validate()
	}
	return o, err
}

// mergeOverride 把页面提交的部分字段合并到已保存的设置上。
// keep 模式不传密码，沿用已保存的密码。
func mergeOverride(prev Override, raw string) (Override, error) {
	data, err := base64.StdEncoding.DecodeString(strings.TrimSpace(raw))
	if err != nil {
		return prev, errors.New("运行覆盖设置不是 base64")
	}
	o := prev
	in := struct {
		*Override
		PassMode string `json:"mixed_pass_mode"`
	}{Override: &o}
	if err := decodeJSON(data, &in); err != nil {
		return prev, fmt.Errorf("运行覆盖设置非法：%v", err)
	}
	switch in.PassMode {
	case "clear":
		o.MixedUser, o.MixedPass = "", ""
	case "keep":
		if prev.MixedPass == "" {
			return prev, errors.New("没有已保存的密码，请重新输入密码")
		}
		o.MixedPass = prev.MixedPass
	}
	if err := o.validate(); err != nil {
		return prev, fmt.Errorf("运行覆盖设置非法：%v", err)
	}
	return o, nil
}

func (o Override) public() M {
	return M{
		"log_level":      o.LogLevel,
		"mixed_enable":   o.MixedEnable,
		"mixed_port":     o.MixedPort,
		"mixed_user":     o.MixedUser,
		"mixed_has_pass": o.MixedPass != "",
		"block_quic":     o.BlockQUIC,
		"route_mode":     o.RouteMode,
		"ipv6_strategy":  o.IPv6Strategy,
	}
}
