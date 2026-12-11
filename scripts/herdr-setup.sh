#!/usr/bin/env bash
set -euo pipefail

log() { printf '%s\n' "$*"; }
warn() { printf 'warn: %s\n' "$*" >&2; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
Usage: scripts/herdr-setup.sh [options]

このリポジトリの herdr 設定を新しいマシンへ展開する。

  1. herdr を Homebrew でインストール（未インストール時のみ）
  2. ~/.config/herdr/config.toml を <repo>/.config/herdr/config.toml へシンボリックリンク
  3. AI エージェント連携をインストール（herdr integration install）
       claude, codex のうちコマンドがあるもの
  4. 起動中の herdr サーバーに設定をリロード

Options:
  --dry-run               実行せずコマンドだけ表示
  --skip-install          herdr 自体のインストールを行わない
  --skip-integrations     エージェント連携のインストールを行わない
  --skip-reload           起動中の herdr をリロードしない
  -h, --help              このヘルプ
EOF
}

dry_run=0
skip_install=0
skip_integrations=0
skip_reload=0

while [ "${1:-}" != "" ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --dry-run) dry_run=1 ;;
    --skip-install) skip_install=1 ;;
    --skip-integrations) skip_integrations=1 ;;
    --skip-reload) skip_reload=1 ;;
    *) die "unknown arg: $1 (use --help)" ;;
  esac
  shift
done

run() {
  if [ "$dry_run" -eq 1 ]; then
    printf '+ %q' "$1"
    shift
    for arg in "$@"; do printf ' %q' "$arg"; done
    printf '\n'
    return 0
  fi
  "$@"
}

repo_root() {
  local script_dir root
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

  if command -v git >/dev/null 2>&1; then
    root="$(git -C "$script_dir" rev-parse --show-toplevel 2>/dev/null || true)"
    if [ -n "${root:-}" ]; then
      printf '%s\n' "$root"
      return 0
    fi
  fi

  (cd "$script_dir/.." && pwd -P)
}

ROOT="$(repo_root)"
SRC="$ROOT/.config/herdr/config.toml"
DEST="${HOME:?}/.config/herdr/config.toml"

# 連携をインストールする対象（herdr integration install の TARGET 名 = 各 CLI のコマンド名）
INTEGRATIONS=(claude codex)

[ -f "$SRC" ] || die "missing herdr config: $SRC"

install_herdr() {
  if command -v herdr >/dev/null 2>&1; then
    log "ok: herdr already installed ($(command -v herdr))"
    return 0
  fi
  command -v brew >/dev/null 2>&1 || die "Homebrew not found; install it first"
  run brew install herdr
  log "installed: herdr"
}

link_config() {
  run mkdir -p "$(dirname "$DEST")"

  if [ -L "$DEST" ]; then
    local current
    current="$(readlink "$DEST" || true)"
    if [ "$current" = "$SRC" ]; then
      log "ok: $DEST -> $SRC"
      return 0
    fi
    run rm "$DEST"
  elif [ -e "$DEST" ]; then
    local backup
    backup="${DEST}.bak.$(date +%Y%m%d%H%M%S)"
    run mv "$DEST" "$backup"
    warn "moved existing $DEST to $backup"
  fi

  run ln -s "$SRC" "$DEST"
  log "linked: $DEST -> $SRC"
}

install_integrations() {
  if ! command -v herdr >/dev/null 2>&1; then
    warn "herdr not found; skipping integrations"
    return 0
  fi

  local target
  for target in "${INTEGRATIONS[@]}"; do
    # エージェント本体が無いマシンでは連携を入れない
    if ! command -v "$target" >/dev/null 2>&1; then
      log "skip: $target not found"
      continue
    fi
    # install は冪等で、herdr 更新後に実行すればフックも最新版に上書きされる
    run herdr integration install "$target"
  done
}

reload_herdr_if_running() {
  if [ "$skip_reload" -eq 1 ] || ! command -v herdr >/dev/null 2>&1; then
    return 0
  fi
  # サーバーが起動していなければ何もしない（status は停止中でも exit 0 なので出力で判定）
  if ! herdr status server 2>/dev/null | grep -q '^status: running'; then
    return 0
  fi

  if run herdr server reload-config >/dev/null; then
    log "reloaded: herdr server config"
  else
    warn "failed to reload herdr config (you can run: herdr server reload-config)"
  fi
}

main() {
  if [ "$skip_install" -eq 0 ]; then
    install_herdr
  fi
  link_config
  if [ "$skip_integrations" -eq 0 ]; then
    install_integrations
  fi
  reload_herdr_if_running
}

main
