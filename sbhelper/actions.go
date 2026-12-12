package main

import (
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"fmt"
	"io"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

func selectProxy(env Env, host, raw string) string {
	var req struct{ G, N string }
	data, err := base64.StdEncoding.DecodeString(raw)
	if err != nil || decodeJSON(data, &req) != nil || req.G == "" || req.N == "" {
		return "忽略无法解析的节点切换请求"
	}
	body := encodeJSON(M{"name": req.N})
	if _, err := env.callAPI(host, "PUT", "/proxies/"+url.PathEscape(req.G), bytes.NewReader(body), 5*time.Second); err != nil {
		return fmt.Sprintf("错误：策略组 %s 切换到 %s 失败", req.G, req.N)
	}
	return fmt.Sprintf("策略组 %s 切换到 %s", req.G, req.N)
}

// delayTest 不带 url 参数，sing-box 用策略组自己的测速地址或默认地址。
func delayTest(env Env, host, raw string) string {
	data, err := base64.StdEncoding.DecodeString(raw)
	g := string(data)
	if err != nil || g == "" {
		return ""
	}
	if _, err := env.callAPI(host, "GET", "/group/"+url.PathEscape(g)+"/delay?timeout=5000", nil, 15*time.Second); err != nil {
		return fmt.Sprintf("策略组 %s 测速失败（测速地址不可达或全部超时）", g)
	}
	return fmt.Sprintf("策略组 %s 测速完成", g)
}

func (e Env) writeUploadState(id string, received, total int, state, msg string) error {
	return writeFileAtomic(filepath.Join(e.WebDir, "upload.json"), encodeJSON(M{
		"id": id, "received": received, "total": total, "state": state, "message": msg,
		"at": time.Now().Format(timeLayout),
	}), 0o644)
}

// uploadChunk 保存一块 "<id>:<序号>:<总数>:<gz|raw>:<sha256>:<base64>"。
// 收齐后校验并写出 new.json，返回它的路径；未收齐或被拒绝时返回空串。
func uploadChunk(env Env, raw string) (string, error) {
	f := strings.SplitN(raw, ":", 6)
	if len(f) < 6 || f[0] == "" {
		return "", fmt.Errorf("上传分块格式非法")
	}
	id, enc, sum, data := f[0], f[3], f[4], f[5]
	seq, err1 := strconv.Atoi(f[1])
	total, err2 := strconv.Atoi(f[2])
	// 页面最多分 400 块，限制总数防止写满存储。
	if err1 != nil || err2 != nil || seq < 0 || total < 1 || total > 400 || seq >= total {
		return "", env.writeUploadState(id, 0, 0, "rejected", "分块编号非法")
	}

	dir := env.path("upload")
	if readTrimmed(filepath.Join(dir, "id")) != id {
		os.RemoveAll(dir)
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(dir, "id"), []byte(id), 0o600); err != nil {
		return "", err
	}
	if err := os.WriteFile(filepath.Join(dir, strconv.Itoa(seq)+".part"), []byte(data), 0o600); err != nil {
		return "", err
	}
	parts, _ := filepath.Glob(filepath.Join(dir, "*.part"))
	if len(parts) < total {
		return "", env.writeUploadState(id, len(parts), total, "receiving", "")
	}

	var all bytes.Buffer
	for i := 0; i < total; i++ {
		part, _ := os.ReadFile(filepath.Join(dir, strconv.Itoa(i)+".part"))
		all.Write(part)
	}
	content, err := decodeUpload(all.String(), enc == "gz")
	got := sha256.Sum256(content)
	if err != nil || hex.EncodeToString(got[:]) != sum {
		return "", env.writeUploadState(id, len(parts), total, "rejected", "sha256 不一致，文件损坏")
	}
	out := filepath.Join(dir, "new.json")
	return out, os.WriteFile(out, content, 0o600)
}

func decodeUpload(b64 string, gz bool) ([]byte, error) {
	data, err := base64.StdEncoding.DecodeString(b64)
	if err != nil || !gz {
		return data, err
	}
	zr, err := gzip.NewReader(bytes.NewReader(data))
	if err != nil {
		return nil, err
	}
	return io.ReadAll(zr)
}

func manifestCheck(dir string) error {
	var entries []struct{ File, Sha256 string }
	if err := readJSON(filepath.Join(dir, "manifest.json"), &entries); err != nil {
		return fmt.Errorf("rules/manifest.json 无法读取：%v", err)
	}
	var bad []string
	for _, e := range entries {
		data, err := os.ReadFile(filepath.Join(dir, filepath.Base(e.File)))
		sum := sha256.Sum256(data)
		if err != nil || !strings.EqualFold(hex.EncodeToString(sum[:]), e.Sha256) {
			bad = append(bad, e.File)
		}
	}
	if len(bad) > 0 {
		return fmt.Errorf("规则集文件与 manifest 的 sha256 不一致：%s", strings.Join(bad, " "))
	}
	return nil
}
