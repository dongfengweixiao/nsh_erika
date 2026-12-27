#!/usr/bin/env bash
# 生成 Linux 编译 erika 需要的**本机前置**（放在 .vendor/，不进 git）：补丁版 libass。
#
#   补丁版 libass 0.17.5 —— `erika/build.rs` 断言 `ERIKA_LIBASS_DIR`（或默认 dist 路径）下
#   存在 `lib/libass.a`，因为系统 libass 缺"有序内存字体回退"那个补丁。由 liberika 仓里的
#   `scripts/build_linux_libass.sh` 生成（meson/ninja/patch）。
#   顺带把 `.cargo/config.toml`（也不进 git）写出来，只放 `ERIKA_LIBASS_DIR`。
#
# 打补丁的 `wgpu-hal` 有**两份**，原因见 `.cargo/config.toml` 里的长注释：
#   - `Cargo.toml` 的 `[patch.crates-io]`（git 指向同一个 tag）：给 `cargo` / `cargo run` /
#     外部消费者用，跟着仓库走；
#   - 本脚本生成 `.vendor/wgpu-hal` + `.cargo/config.toml` 的 `paths`：**只给 `nsh run`**。
#     nsh 0.5.0 把生成的 `.nsh/rust/Cargo.toml` 当 workspace 根，而 cargo 只认根 manifest 里的
#     `[patch]` —— 应用自己那份会被忽略，`nsh run` 于是拿不到补丁版 HAL。
# 代价是 `paths` 会带一条 "path override … has altered the original list of dependencies" 警告；
# 等 nsh 支持带 patch 之后，第二份就可以删。
#
# 用法：
#   bash scripts/prepare-linux-deps.sh           # 幂等，已就绪就跳过
#   bash scripts/prepare-linux-deps.sh --force   # 强制重建
#
# 幂等依据是 `.vendor/erika-deps.stamp`（tag + libass 补丁集 hash）：
# **libass 的补丁集会随 erika 版本变**（v0.3.6 侧是 288cd48…，v0.3.7 是 c55e80b4…），
# 复用旧 `.a` 能编过但会静默退回旧行为 —— 所以 patch hash 变了必须重建。
#
# 需要：bash、meson、ninja、patch、pkg-config、curl、sha256sum、
# freetype2/harfbuzz/fribidi/fontconfig 的开发包（`pkg-config --exists` 要能过）。
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$root"

force=0
for arg in "$@"; do
  case "$arg" in
    --force) force=1 ;;
    -h | --help) awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0 ;;
    *) echo "未知参数：$arg（只支持 --force）" >&2; exit 2 ;;
  esac
done

vendor="$root/.vendor"
stamp="$vendor/erika-deps.stamp"
cfg="$root/.cargo/config.toml"

say() { printf '==> %s\n' "$*"; }
die() {
  printf '错误：%s\n' "$*" >&2
  exit 1
}

# ── 0. 依赖坐标的唯一事实来源：Cargo.toml 里的 erika 或 [patch.crates-io] wgpu-hal ──
erika_block=$(awk '/^erika[[:space:]]*=/ { cap = 1 } cap { print; if (/}/) exit }' "$root/Cargo.toml")
erika_uses_vendor=0
if printf '%s\n' "$erika_block" | grep -q '\.vendor/liberika'; then
  erika_uses_vendor=1
fi
patch_line=$(awk '/^\[patch\.crates-io\]/ { seen = 1 } seen && /^wgpu-hal/ { print; exit }' "$root/Cargo.toml")

tag=$(printf '%s\n' "$erika_block" | sed -n 's/.*tag[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
branch=$(printf '%s\n' "$erika_block" | sed -n 's/.*branch[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
if [ -z "$tag" ] && [ -z "$branch" ]; then
  tag=$(printf '%s\n' "$patch_line" | sed -n 's/.*tag[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
  branch=$(printf '%s\n' "$patch_line" | sed -n 's/.*branch[[:space:]]*=[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
fi
ref_kind=""
ref_val=""
if [ -n "$tag" ]; then
  ref_kind="tag"
  ref_val="$tag"
elif [ -n "$branch" ]; then
  ref_kind="branch"
  ref_val="$branch"
else
  die "Cargo.toml 里没找到 erika 或 wgpu-hal 的 tag/branch"
fi
say "erika $ref_kind: $ref_val (vendor_erika=$erika_uses_vendor)"

patch_ref=$(printf '%s\n' "$patch_line" | sed -n "s/.*${ref_kind}[[:space:]]*=[[:space:]]*\"\([^\"]*\)\".*/\1/p")
if [ -z "$patch_ref" ]; then
  die "Cargo.toml 的 [patch.crates-io] 里没有 wgpu-hal = { git = …, $ref_kind = … }；
       Linux 的 Vulkan 直接导入需要它（见 liberika docs/linux.zh.md）"
fi
[ "$patch_ref" = "$ref_val" ] || die "wgpu-hal 的 $ref_kind（$patch_ref）必须和 erika 的 $ref_kind（$ref_val）一致"
say "wgpu-hal patch: $ref_kind=$patch_ref（一致，OK）"
tag="$ref_val"

# ── 1. 找到 cargo 给 erika 拉的 git checkout ────────────────────────────────
# 不用 `cargo metadata`：它会把所有平台的依赖都下载/解析一遍（CI 里多一层失败面）。
# 改成读 Cargo.lock 里的 commit，再去 cargo 的 checkouts 目录里对号；对不上就退回
# "workspace 版本号等于 tag" 的兜底匹配（多版本并存时取最新的那个）。
cargo_home=${CARGO_HOME:-$HOME/.cargo}
rev=""
if [ "$ref_kind" = "branch" ]; then
  rev=$(awk '/^name = "erika"$/ { seen = 1 } seen && /^source = "git\+/ { sub(/.*#/, ""); gsub(/"/, ""); print; exit }' \
    "$root/Cargo.lock")
  if [ -z "$rev" ]; then
    rev=$(awk '/^name = "wgpu-hal"$/ { seen = 1 } seen && /^source = "git\+https:\/\/github\.com\/AimesSoft\/liberika/ { sub(/.*#/, ""); gsub(/"/, ""); print; exit }' \
      "$root/Cargo.lock")
  fi
fi
rev_short=${rev:0:7}
version=${tag#v}
say "erika rev: ${rev:-按 $ref_kind=$ref_val 匹配}"

find_checkout() {
  local dir best=""
  shopt -s nullglob
  for dir in "$vendor/liberika-src" "$cargo_home"/git/checkouts/liberika-*/*; do
    [ -f "$dir/scripts/build_linux_libass.sh" ] || continue
    if [ -n "$rev_short" ] && [ "$(basename "$dir")" = "$rev_short" ]; then
      printf '%s\n' "$dir"
      return 0
    fi
    if [ "$ref_kind" = "tag" ]; then
      if [ "$(git -C "$dir" describe --tags --exact-match 2>/dev/null || true)" = "$ref_val" ]; then
        printf '%s\n' "$dir"
        return 0
      fi
      continue
    fi
    if grep -qxF "version = \"$version\"" "$dir/Cargo.toml"; then
      if [ -z "$best" ] || [ "$dir" -nt "$best" ]; then best=$dir; fi
    fi
  done
  [ -n "$best" ] && printf '%s\n' "$best"
}

checkout=$(find_checkout || true)
if [ -z "$checkout" ]; then
  if [ "$erika_uses_vendor" -eq 1 ]; then
    say "还没拉过 liberika，临时浅克隆 AimesSoft/liberika ($ref_val) 到 .vendor/liberika-src"
    mkdir -p "$vendor"
    rm -rf "$vendor/liberika-src"
    git clone --depth 1 --branch "$ref_val" https://github.com/AimesSoft/liberika "$vendor/liberika-src"
    checkout="$vendor/liberika-src"
  else
    say "还没拉过 erika，先 cargo fetch 一次"
    cargo fetch --manifest-path "$root/Cargo.toml" || die "cargo fetch 失败（网络或镜像问题）"
    checkout=$(find_checkout || true)
  fi
fi
[ -n "$checkout" ] || die "在 $cargo_home/git/checkouts/liberika-*/ 下找不到 erika $tag 的 checkout"
say "checkout: $checkout"

# ── 2. .cargo/config.toml（不进 git）─────────────────────────────────────
want_cfg="# 由 scripts/prepare-linux-deps.sh 生成：本机构建前置，不进 git。
#
# 使用 [patch.crates-io] 按 semver 精确替换 wgpu-hal 29.x（不干扰 NSH 0.11+ 的 wgpu-hal 30.x）。
[patch.crates-io]
wgpu-hal = { path = \"$vendor/wgpu-hal\" }

[env]
ERIKA_LIBASS_DIR = { value = \"$vendor/libass\" }"
say "写 .cargo/config.toml"
mkdir -p "$root/.cargo"
printf '%s\n' "$want_cfg" >"$cfg"

# ── 3. 幂等判据：tag + libass 补丁集 hash + pipewire 补丁 hash ────────────────
erika_patches_hash="none"
shopt -s nullglob
erika_patches=("$root"/patches/liberika-*.patch)
shopt -u nullglob
if [ "${#erika_patches[@]}" -gt 0 ]; then
  erika_patches_hash=$(cat "${erika_patches[@]}" | sha256sum | cut -d' ' -f1)
fi
patch_hash=$(cat "$checkout"/third_party/patches/libass-*/*.patch | sha256sum | cut -d' ' -f1)
want="$tag $patch_hash $erika_patches_hash"
vendor_erika_ok=1
if [ "$erika_uses_vendor" -eq 1 ] && [ ! -f "$vendor/liberika/crates/erika/Cargo.toml" ]; then
  vendor_erika_ok=0
fi
if [ "$force" -eq 0 ] && [ "$vendor_erika_ok" -eq 1 ] && [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$want" ] &&
  [ -f "$vendor/libass/lib/libass.a" ] && [ -f "$vendor/wgpu-hal/Cargo.toml" ]; then
  say "已是最新（$want），跳过；要重建加 --force"
  exit 0
fi

mkdir -p "$vendor"

# ── 3.5 .vendor/liberika（兼容 NSH wasm-bindgen = 0.2.129 + PipeWire 音频补丁）──
if [ "$erika_uses_vendor" -eq 1 ]; then
  say "准备补丁版 liberika → .vendor/liberika"
  rm -rf "$vendor/liberika.new"
  cp -a "$checkout" "$vendor/liberika.new"
  rm -rf "$vendor/liberika.new/.git"
  # 放宽 wasm-bindgen = "=0.2.130" 以兼容 NSH 0.10/0.11 (`nsh-gpu` 锁定 `=0.2.129`)
  sed -i 's/wasm-bindgen = "=0.2.130"/wasm-bindgen = "0.2.129"/' \
    "$vendor/liberika.new/crates/erika/Cargo.toml"
  for p in "${erika_patches[@]}"; do
    say "应用 liberika 补丁：$(basename "$p")"
    patch --directory="$vendor/liberika.new" --strip=1 --forward --input="$p"
  done
  rm -rf "$vendor/liberika"
  mv "$vendor/liberika.new" "$vendor/liberika"
fi

# ── 4. .vendor/wgpu-hal（供 [patch.crates-io] 精确替换 29.x）─────────────────
say "拷贝补丁版 wgpu-hal → .vendor/wgpu-hal"
rm -rf "$vendor/wgpu-hal.new"
cp -a "$checkout/third_party/wgpu-hal" "$vendor/wgpu-hal.new"
# 对齐 crates.io 的 29.0.4 补丁号，避免 lockfile 已锁定 29.0.4 时 `[patch.crates-io]` 跳过 29.0.3。
sed -i 's/^version = "29\.0\.3"$/version = "29.0.4"/' "$vendor/wgpu-hal.new/Cargo.toml"
rm -rf "$vendor/wgpu-hal"
mv "$vendor/wgpu-hal.new" "$vendor/wgpu-hal"

# ── 5. .vendor/libass ────────────────────────────────────────────────────
# 上游脚本按 <ROOT>/scripts 与 <ROOT>/third_party 的相对布局工作，所以给它一个
# scratch 根：脚本、补丁、可选缓存都拷进去，产物再搬回 .vendor/。
scratch="${NSH_ERIKA_DEPS_DIR:-${CARGO_TARGET_DIR:-$root/target}}/erika-deps/libass-$tag"
say "在 $scratch 构建补丁版 libass"
mkdir -p "$scratch/scripts" "$scratch/third_party/cache" "$scratch/third_party/patches"
cp "$checkout/scripts/build_linux_libass.sh" "$scratch/scripts/"
cp -a "$checkout"/third_party/patches/libass-* "$scratch/third_party/patches/"
# 有源码缓存就直接用，省一次下载（cargo 的 checkout 里通常没有，无所谓）
for cached in "$checkout"/third_party/cache/libass-*.tar.xz; do
  [ -f "$cached" ] && cp -n "$cached" "$scratch/third_party/cache/"
done

if ! bash "$scratch/scripts/build_linux_libass.sh" >"$scratch/build.log" 2>&1; then
  echo "---- $scratch/build.log（末尾 40 行）----" >&2
  tail -40 "$scratch/build.log" >&2
  die "libass 构建失败（完整日志见上面路径）"
fi

dist=$(ls -d "$scratch"/third_party/dist/*/system/libass 2>/dev/null | head -1)
[ -n "$dist" ] || die "构建完但没找到 $scratch/third_party/dist/*/system/libass"
say "安装补丁版 libass → .vendor/libass（来自 $dist）"
rm -rf "$vendor/libass.new"
cp -a "$dist" "$vendor/libass.new"
rm -rf "$vendor/libass"
mv "$vendor/libass.new" "$vendor/libass"

# ── 6. 收尾 ───────────────────────────────────────────────────────────────
printf '%s\n' "$want" >"$stamp"
say "完成："
printf '    libass    %s\n' "$(du -h "$vendor/libass/lib/libass.a" | cut -f1)"
printf '    wgpu-hal  %s（nsh run 用 .vendor 这份；cargo 用 [patch.crates-io]）\n' \
  "$(sed -n 's/^version = "\(.*\)"/\1/p' "$vendor/wgpu-hal/Cargo.toml" | head -1)"
printf '    stamp     %s\n' "$want"
printf '\n现在可以：cargo check --all-targets\n'
