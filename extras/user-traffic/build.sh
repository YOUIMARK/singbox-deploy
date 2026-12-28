#!/usr/bin/env bash
# 在临时副本中构建，绝不写入输入源码、正式安装路径或现有服务。
set -euo pipefail
umask 077
if [[ $# != 3 || ( $1 != 1.14.10 && $1 != 1.15.0-beta.4 ) ]]; then
    echo '用法: build.sh 版本 上游源码.tar.gz 新输出文件' >&2
    exit 2
fi
version=$1
archive=$(realpath -e -- "$2")
out=$(realpath -m -- "$3")
[[ ! -e $3 && ! -L $3 && -d $(dirname -- "$out") ]] || { echo '输出文件须不存在，父目录须存在' >&2; exit 1; }
base=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
for tool in go git protoc protoc-gen-go; do command -v "$tool" >/dev/null; done
case $version in
    1.14.10) sha=c7c296e8fd4dea034a05faf1e6b745bf7fb3575558fdf8c76924e9113a8b7056 ;;
    1.15.0-beta.4) sha=2799fadc8875dffbcdf1c4d860d00ed241a4e0eff3154101524c206332b95b44 ;;
esac
[[ $(sha256sum < "$archive") == "$sha  -" ]] || { echo '上游源码包摘要不匹配' >&2; exit 1; }
work=$(mktemp -d "${TMPDIR:-/tmp}/sbd-counter.XXXXXXXX")
trap 'rm -rf -- "$work"' EXIT
work=$(realpath -e -- "$work")
tar -xzf "$archive" --strip-components=1 -C "$work"
cd "$work"
# TMPDIR 位于另一仓库时，git apply 会跳过子目录外的所有路径并返回成功。
export GIT_CEILING_DIRECTORIES="${work%/*}"
git apply --check "$base/user-totals.patch"
git apply "$base/user-totals.patch"
test -s daemon/user_totals.go
protoc -I daemon --go_out=paths=source_relative:daemon daemon/started_service.proto
# 采用上游 Linux 构建标记，不改变部署器的正式下载渠道。
export CGO_ENABLED=0
go build -mod=readonly -buildvcs=false -tags "$(cat release/DEFAULT_BUILD_TAGS),with_purego" \
    -ldflags "-X github.com/sagernet/sing-box/constant.Version=$version $(cat release/LDFLAGS) -s -w -buildid=" \
    -o "$work/meter-core" ./cmd/sing-box
"$work/meter-core" version
( set -o noclobber; cat "$work/meter-core" > "$out" )
chmod 700 "$out"
sha256sum "$out"
