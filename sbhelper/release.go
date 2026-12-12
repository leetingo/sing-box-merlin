package main

import (
	"fmt"
	"regexp"
	"strings"
)

var (
	releaseVersion = regexp.MustCompile(`^[0-9A-Za-z.+-]+$`)
	sha256Hex      = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

// parseRelease 从 GitHub releases/latest 的 JSON 中取出路由器用的安装包，返回 "<版本> <下载地址> <sha256>"。
// 结果按空格切分给 shell 用，所以每个字段都不能含空白。
func parseRelease(data []byte) (string, error) {
	var r struct {
		TagName string `json:"tag_name"`
		Assets  []struct {
			Name   string `json:"name"`
			URL    string `json:"browser_download_url"`
			Digest string `json:"digest"`
		} `json:"assets"`
	}
	if err := decodeJSON(data, &r); err != nil {
		return "", fmt.Errorf("发布信息不是 JSON：%v", err)
	}
	ver := strings.TrimPrefix(r.TagName, "v")
	if !releaseVersion.MatchString(ver) {
		return "", fmt.Errorf("发布信息的 tag_name %q 非法", r.TagName)
	}
	name := "sing-box-" + ver + "-linux-arm64-musl.tar.gz"
	for _, a := range r.Assets {
		if a.Name != name {
			continue
		}
		if !strings.HasPrefix(a.URL, "https://") || strings.ContainsAny(a.URL, " \t\r\n") {
			return "", fmt.Errorf("%s 的下载地址 %q 非法", name, a.URL)
		}
		sum := strings.TrimPrefix(a.Digest, "sha256:")
		if !strings.HasPrefix(a.Digest, "sha256:") || !sha256Hex.MatchString(sum) {
			return "", fmt.Errorf("%s 没有 sha256 摘要", name)
		}
		return ver + " " + a.URL + " " + sum, nil
	}
	return "", fmt.Errorf("发布 %s 中没有 %s", r.TagName, name)
}
