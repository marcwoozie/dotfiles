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
  4. エージェント検出ルールのローカル上書きを生成
       herdr 配布の最新ルール + <repo>/.config/herdr/agent-detection/<agent>.extra.toml
       herdr 側のルール更新を取り込むには、このスクリプトを再実行する
  5. <repo>/.config/herdr/plugins-src/ 以下のプラグインをリンク（herdr plugin link）
       herdr が起動中なら、start アクションを持つプラグインをその場で起動する
  6. 起動中の herdr サーバーに設定と検出ルールをリロード

Options:
  --dry-run               実行せずコマンドだけ表示
  --skip-install          herdr 自体のインストールを行わない
  --skip-integrations     エージェント連携のインストールを行わない
  --skip-detection        検出ルールの上書きを生成しない
  --skip-plugins          プラグインをリンクしない
  --skip-reload           起動中の herdr をリロードしない
  -h, --help              このヘルプ
EOF
}

dry_run=0
skip_install=0
skip_integrations=0
skip_detection=0
skip_plugins=0
skip_reload=0

while [ "${1:-}" != "" ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --dry-run) dry_run=1 ;;
    --skip-install) skip_install=1 ;;
    --skip-integrations) skip_integrations=1 ;;
    --skip-detection) skip_detection=1 ;;
    --skip-plugins) skip_plugins=1 ;;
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

DETECTION_SRC_DIR="$ROOT/.config/herdr/agent-detection"
DETECTION_DEST_DIR="${HOME:?}/.config/herdr/agent-detection"
# herdr が herdr.dev から取得して置く検出ルールのキャッシュ
DETECTION_REMOTE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/herdr/agent-detection/remote"

PLUGINS_SRC_DIR="$ROOT/.config/herdr/plugins-src"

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

# 起動中の herdr サーバーがあるか（status は停止中でも exit 0 なので出力で判定）
# pipefail 下で grep -q にパイプすると herdr 側が SIGPIPE で失敗しうるため、出力を一度変数に受ける
herdr_server_running() {
  command -v herdr >/dev/null 2>&1 || return 1
  local status
  status="$(herdr status server 2>/dev/null || true)"
  printf '%s\n' "$status" | grep -q '^status: running'
}

install_detection_overrides() {
  local extra agent base dest
  for extra in "$DETECTION_SRC_DIR"/*.extra.toml; do
    [ -f "$extra" ] || continue
    agent="$(basename "$extra" .extra.toml)"
    base="$DETECTION_REMOTE_DIR/$agent.toml"
    dest="$DETECTION_DEST_DIR/$agent.toml"

    # 上書きは herdr 側の更新より常に優先されるため、毎回最新のルールを土台に作り直す
    if herdr_server_running; then
      run herdr server update-agent-manifests >/dev/null || warn "failed to update agent manifests"
    fi
    if [ ! -f "$base" ]; then
      warn "missing base manifest: $base (start herdr once, then rerun); skipping $agent"
      continue
    fi

    run mkdir -p "$DETECTION_DEST_DIR"
    if [ "$dry_run" -eq 1 ]; then
      log "+ cat $base $extra > $dest"
    else
      { cat "$base"; printf '\n'; cat "$extra"; } >"$dest"
    fi
    log "generated: $dest ($base + $extra)"
  done
}

link_plugins() {
  if ! command -v herdr >/dev/null 2>&1; then
    warn "herdr not found; skipping plugins"
    return 0
  fi

  local manifest dir
  for manifest in "$PLUGINS_SRC_DIR"/*/herdr-plugin.toml; do
    [ -f "$manifest" ] || continue
    dir="$(dirname "$manifest")"
    # link は登録し直すだけなので何度実行してもよい
    # startup フックは次の herdr サーバー起動時から走る
    run herdr plugin link "$dir" >/dev/null
    log "linked plugin: $dir"
  done
}

# startup フックはサーバー起動時にしか走らないため、起動中のサーバーには start アクションで立ち上げる
start_plugins_if_running() {
  herdr_server_running || return 0

  local manifest id
  for manifest in "$PLUGINS_SRC_DIR"/*/herdr-plugin.toml; do
    [ -f "$manifest" ] || continue
    grep -q '^id = "start"$' "$manifest" || continue
    id="$(sed -n 's/^id = "\(.*\)"$/\1/p' "$manifest" | head -1)"
    if run herdr plugin action invoke "$id.start" >/dev/null; then
      log "started plugin: $id"
    else
      warn "failed to start plugin: $id (you can run: herdr plugin action invoke $id.start)"
    fi
  done
}

reload_herdr_if_running() {
  if [ "$skip_reload" -eq 1 ] || ! command -v herdr >/dev/null 2>&1; then
    return 0
  fi
  # サーバーが起動していなければ何もしない
  herdr_server_running || return 0

  if run herdr server reload-config >/dev/null; then
    log "reloaded: herdr server config"
  else
    warn "failed to reload herdr config (you can run: herdr server reload-config)"
  fi

  if [ "$skip_detection" -eq 0 ]; then
    if run herdr server reload-agent-manifests >/dev/null; then
      log "reloaded: herdr agent detection manifests"
    else
      warn "failed to reload agent manifests (you can run: herdr server reload-agent-manifests)"
    fi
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
  if [ "$skip_detection" -eq 0 ]; then
    install_detection_overrides
  fi
  if [ "$skip_plugins" -eq 0 ]; then
    link_plugins
  fi
  reload_herdr_if_running
  if [ "$skip_plugins" -eq 0 ]; then
    start_plugins_if_running
  fi
}

main
