package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"os"
)

type M = map[string]any

func decodeJSON(data []byte, v any) error {
	// Windows 编辑器保存的文件常带 UTF-8 BOM，encoding/json 遇到它会报错。
	dec := json.NewDecoder(bytes.NewReader(bytes.TrimPrefix(data, []byte("\xef\xbb\xbf"))))
	dec.UseNumber()
	if err := dec.Decode(v); err != nil {
		return err
	}
	if dec.More() {
		return errors.New("JSON 值之后还有多余内容")
	}
	return nil
}

func readJSON(path string, v any) error {
	data, err := os.ReadFile(path)
	if err != nil {
		return err
	}
	return decodeJSON(data, v)
}

func encodeJSON(v any) []byte {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	enc.SetIndent("", "  ")
	if err := enc.Encode(v); err != nil {
		panic(err)
	}
	return b.Bytes()
}

func obj(v any) M {
	m, _ := v.(M)
	return m
}

func arr(v any) []any {
	a, _ := v.([]any)
	return a
}

func str(v any) string {
	s, _ := v.(string)
	return s
}

// sing-box 的列表字段也接受单个值。
func list(v any) []any {
	if a, ok := v.([]any); ok {
		return a
	}
	if v == nil {
		return nil
	}
	return []any{v}
}

func is(v any, want string) bool {
	l := list(v)
	return len(l) == 1 && fmt.Sprint(l[0]) == want
}

func child(m M, k string) M {
	c := obj(m[k])
	if c == nil {
		c = M{}
		m[k] = c
	}
	return c
}
