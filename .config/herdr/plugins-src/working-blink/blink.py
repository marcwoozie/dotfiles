"""エージェント行の状態アイコンを出し、working の間は点滅させる herdr プラグイン

herdr 標準の state_icon / state_text / workspace / tab / agent / terminal_title_stripped の代わりに使う。
agent.list で全エージェントの状態を拾い、pane.report_metadata で次のトークンを書く。
  $status: 「○ idle」のような記号と状態名。working だけは記号を「●」と「○」に交互に書き換える
  $space / $tab / $agent / $title: 先頭に Nerd Font のアイコンを付けた各項目
同じ行に複数のトークンを並べると間に herdr の区切り「 · 」が入るため、
サイドバー側（config.toml の [ui.sidebar.agents] rows）では1行に1トークンずつ表示する。
"""

import fcntl
import json
import os
import socket
import sys
import time

SOURCE = "custom:working-blink"
# 空白だけの値は未報告扱いで列ごと消え、行がずれるので幅の同じ記号で交互にする
WORKING_FRAMES = ["●", "○"]
# working 以外の状態の記号（色は config.toml 側で状態名ごとに付ける）
ICONS = {"blocked": "▲", "done": "✔", "idle": "○"}
UNKNOWN_ICON = "?"
# 各項目の先頭に付ける Nerd Font のアイコン
SPACE_ICON = "\uf07b"  # nf-fa-folder
TAB_ICON = "\U000f04e9"  # nf-md-tab
AGENT_ICON = "\U000f06a9"  # nf-md-robot
TITLE_ICON = "\uf075"  # nf-fa-comment
INTERVAL = 0.5
# このプロセスが落ちても目印が残らないよう、短い TTL で報告し続ける
TTL_MS = 1500
# サーバーに連続でつながらなければ終了する
MAX_FAILURES = 10

socket_path = os.environ.get("HERDR_SOCKET_PATH")
state_dir = os.environ.get("HERDR_PLUGIN_STATE_DIR") or "/tmp"


def call(method, params):
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(1.0)
        client.connect(socket_path)
        request = {"id": f"{SOURCE}:{time.time_ns()}", "method": method, "params": params}
        client.sendall((json.dumps(request) + "\n").encode())
        buf = b""
        while not buf.endswith(b"\n"):
            chunk = client.recv(65536)
            if not chunk:
                break
            buf += chunk
    return json.loads(buf or b"{}")


def report(pane_id, tokens):
    call(
        "pane.report_metadata",
        {"pane_id": pane_id, "source": SOURCE, "tokens": tokens, "ttl_ms": TTL_MS},
    )


def with_icon(icon, value):
    """値の先頭にアイコンを付ける。値が空なら None（トークンを消す）"""
    return f"{icon} {value}" if value else None


def labels(method, key, id_field):
    items = call(method, {}).get("result", {}).get(key, [])
    return {item[id_field]: item.get("label") or "" for item in items}


def main():
    if not socket_path:
        sys.exit("HERDR_SOCKET_PATH is not set")

    # live handoff などで二重に起動されたら後から来た方は抜ける
    lock = open(os.path.join(state_dir, "blink.lock"), "w")
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        return

    frame = 0
    failures = 0
    while failures < MAX_FAILURES:
        try:
            agents = call("agent.list", {}).get("result", {}).get("agents", [])
            workspaces = labels("workspace.list", "workspaces", "workspace_id")
            tabs = labels("tab.list", "tabs", "tab_id")
            # TTL が切れないよう、状態が変わらないペインにも毎回報告し直す
            for agent in agents:
                status = agent.get("agent_status") or "unknown"
                if status == "working":
                    icon = WORKING_FRAMES[frame]
                else:
                    icon = ICONS.get(status, UNKNOWN_ICON)
                report(
                    agent["pane_id"],
                    {
                        "status": f"{icon} {status}",
                        "space": with_icon(SPACE_ICON, workspaces.get(agent.get("workspace_id"))),
                        "tab": with_icon(TAB_ICON, tabs.get(agent.get("tab_id"))),
                        "agent": with_icon(AGENT_ICON, agent.get("agent")),
                        "title": with_icon(TITLE_ICON, agent.get("terminal_title_stripped")),
                    },
                )
            failures = 0
        except (OSError, ValueError):
            failures += 1
        frame = (frame + 1) % len(WORKING_FRAMES)
        time.sleep(INTERVAL)


if __name__ == "__main__":
    main()
