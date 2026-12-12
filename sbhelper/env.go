package main

import (
	"crypto/rand"
	"encoding/hex"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

type Ports struct{ API, TProxy, TProxy6, DNS, DNS6 int }

// Env 来自 singbox.sh 的 sbh()，路径和端口只在 singbox.sh 里定义。
type Env struct {
	DataDir, RunDir, WebDir, Settings, ProcDir, Leases string
	Ports                                              Ports
}

func loadEnv() (Env, error) {
	var e Env
	var missing []string
	get := func(k string) string {
		v := os.Getenv(k)
		if v == "" {
			missing = append(missing, k)
		}
		return v
	}
	port := func(k string) int {
		n, _ := strconv.Atoi(get(k))
		return n
	}
	e.DataDir, e.RunDir, e.WebDir = get("SB_DATA_DIR"), get("SB_RUN_DIR"), get("SB_WEB_DIR")
	e.Settings, e.ProcDir, e.Leases = get("SB_SETTINGS"), get("SB_PROC_DIR"), get("SB_LEASES")
	e.Ports = Ports{port("SB_API_PORT"), port("SB_TPROXY_PORT"), port("SB_TPROXY_PORT6"), port("SB_DNS_PORT"), port("SB_DNS_PORT6")}
	if len(missing) > 0 {
		return e, fmt.Errorf("缺少环境变量 %s（请通过 singbox.sh 调用）", strings.Join(missing, " "))
	}
	return e, nil
}

func (e Env) path(name string) string { return filepath.Join(e.DataDir, name) }

func (e Env) setting(key string) string {
	data, _ := os.ReadFile(e.Settings)
	for _, line := range strings.Split(string(data), "\n") {
		if v, ok := strings.CutPrefix(line, key+" "); ok {
			return v
		}
	}
	return ""
}

func (e Env) secret() (string, error) {
	file := e.path("api.secret")
	data, err := os.ReadFile(file)
	if err == nil {
		if s := strings.TrimSpace(string(data)); s != "" {
			return s, nil
		}
	} else if !os.IsNotExist(err) {
		return "", err
	}
	buf := make([]byte, 16)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	s := hex.EncodeToString(buf)
	if err := os.MkdirAll(e.DataDir, 0o755); err != nil {
		return "", err
	}
	return s, writeFileAtomic(file, []byte(s+"\n"), 0o600)
}

func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	// 临时文件必须独占创建。已有文件的权限可能比目标权限宽。
	tmp, err := os.CreateTemp(filepath.Dir(path), "."+filepath.Base(path)+".*")
	if err != nil {
		return err
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.Write(data)
	if err == nil && perm != 0o600 {
		err = tmp.Chmod(perm)
	}
	if closeErr := tmp.Close(); err == nil {
		err = closeErr
	}
	if err != nil {
		return err
	}
	return os.Rename(tmp.Name(), path)
}

func readTrimmed(path string) string {
	data, _ := os.ReadFile(path)
	return strings.TrimSpace(string(data))
}

func (e Env) apiURL(host string) string { return fmt.Sprintf("http://%s:%d", host, e.Ports.API) }

func (e Env) callAPI(host, method, path string, body io.Reader, timeout time.Duration) ([]byte, error) {
	req, err := http.NewRequest(method, e.apiURL(host)+path, body)
	if err != nil {
		return nil, err
	}
	secret, err := e.secret()
	if err != nil {
		return nil, err
	}
	req.Header.Set("Authorization", "Bearer "+secret)
	req.Header.Set("Content-Type", "application/json")
	resp, err := (&http.Client{Timeout: timeout}).Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	data, err := io.ReadAll(resp.Body)
	if err == nil && resp.StatusCode/100 != 2 {
		err = fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return data, err
}
