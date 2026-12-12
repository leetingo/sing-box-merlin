#!/bin/sh
set -eu
cd "$(dirname "$0")/sbhelper"
mkdir -p ../singbox/bin
CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags='-s -w' -o ../singbox/bin/sbhelper .
