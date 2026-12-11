#!/usr/bin/env python3
"""Read-only player activity and state summary for Minecraft 26.3 (stdlib only).

Usage: inspect-player.py <MCID>
Reads MC_RUNTIME_DIR, MC_STATE_DIR, and AI_STATS_BASELINE_SECS from environment.
"""
import gzip
import json
import os
import re
import struct
import sys
import time

RUNTIME_DIR = os.environ.get("MC_RUNTIME_DIR", "/home/hatch/pdata/mc-fabric/runtime")
STATE_DIR = os.environ.get("MC_STATE_DIR", "/home/hatch/pdata/mc-fabric/state")
BASELINE_SECS = int(os.environ.get("AI_STATS_BASELINE_SECS", "600"))


def find_uuid(name):
    if not re.fullmatch(r"[A-Za-z0-9_]{1,16}", name or ""):
        return None
    cache_path = os.path.join(RUNTIME_DIR, "usercache.json")
    try:
        with open(cache_path, "r", encoding="utf-8") as f:
            entries = json.load(f)
        for entry in entries:
            if entry.get("name", "").lower() == name.lower():
                uuid = entry.get("uuid", "")
                if re.fullmatch(r"[0-9a-fA-F-]{32,36}", uuid):
                    return uuid
    except Exception:
        pass
    return None


def top_diff(cur, prev, n):
    items = [(k.replace("minecraft:", ""), cur[k] - prev.get(k, 0)) for k in cur]
    items = [(k, v) for k, v in items if isinstance(v, (int, float)) and v > 0]
    items.sort(key=lambda x: -x[1])
    return " ".join(f"{k}+{v}" for k, v in items[:n])


def stats_summary(uuid):
    stats_path = os.path.join(RUNTIME_DIR, f"world/players/stats/{uuid}.json")
    with open(stats_path, "r", encoding="utf-8") as f:
        cur = json.load(f).get("stats", {})

    os.makedirs(STATE_DIR, exist_ok=True)
    base_path = os.path.join(STATE_DIR, f"stats-baseline-{uuid}.json")
    prev = {}
    if os.path.exists(base_path):
        try:
            with open(base_path, "r", encoding="utf-8") as f:
                prev = json.load(f)
        except Exception:
            prev = {}

    parts = []
    for cat, label, n in [
        ("minecraft:mined", "採掘", 4),
        ("minecraft:used", "使用/設置", 3),
        ("minecraft:picked_up", "拾得", 3),
        ("minecraft:crafted", "作成", 2),
    ]:
        diff = top_diff(cur.get(cat, {}), prev.get(cat, {}), n)
        if diff:
            parts.append(f"{label}: {diff}")

    cur_custom = cur.get("minecraft:custom", {})
    prev_custom = prev.get("minecraft:custom", {})
    deaths = cur_custom.get("minecraft:deaths", 0) - prev_custom.get("minecraft:deaths", 0)
    if deaths > 0:
        parts.append(f"死亡+{deaths}")
    walk = cur_custom.get("minecraft:walk_one_cm", 0) - prev_custom.get("minecraft:walk_one_cm", 0)
    if walk > 0:
        parts.append(f"歩行+{walk // 100}m")

    if not os.path.exists(base_path) or (time.time() - os.path.getmtime(base_path)) >= BASELINE_SECS:
        tmp_path = f"{base_path}.tmp.{os.getpid()}"
        with open(tmp_path, "w", encoding="utf-8") as f:
            json.dump(cur, f)
        os.replace(tmp_path, base_path)

    return " / ".join(parts) if parts else "直近の行動差分なし"


class NBT:
    """Minimal big-endian gzipped NBT reader supporting tags 0..12."""

    def __init__(self, data):
        self.d = data
        self.i = 0

    def read(self, fmt):
        size = struct.calcsize(fmt)
        val = struct.unpack_from(fmt, self.d, self.i)[0]
        self.i += size
        return val

    def name(self):
        n = self.read(">H")
        s = self.d[self.i : self.i + n].decode("utf-8", "replace")
        self.i += n
        return s

    def payload(self, tag_type):
        if tag_type == 1:
            return self.read(">b")
        if tag_type == 2:
            return self.read(">h")
        if tag_type == 3:
            return self.read(">i")
        if tag_type == 4:
            return self.read(">q")
        if tag_type == 5:
            return self.read(">f")
        if tag_type == 6:
            return self.read(">d")
        if tag_type == 7:
            n = self.read(">i")
            val = self.d[self.i : self.i + n]
            self.i += n
            return val
        if tag_type == 8:
            return self.name()
        if tag_type == 9:
            elem_type = self.read(">b")
            n = self.read(">i")
            if elem_type == 0 or n <= 0:
                return []
            return [self.payload(elem_type) for _ in range(n)]
        if tag_type == 10:
            out = {}
            while True:
                ct = self.read(">b")
                if ct == 0:
                    break
                key = self.name()
                out[key] = self.payload(ct)
            return out
        if tag_type == 11:
            n = self.read(">i")
            return [self.read(">i") for _ in range(n)]
        if tag_type == 12:
            n = self.read(">i")
            return [self.read(">q") for _ in range(n)]
        raise ValueError(f"Unsupported NBT tag: {tag_type}")

    def root(self):
        tag_type = self.read(">b")
        if tag_type == 0:
            return {}
        self.name()
        return self.payload(tag_type)


def player_summary(uuid):
    dat_path = os.path.join(RUNTIME_DIR, f"world/players/data/{uuid}.dat")
    with gzip.open(dat_path, "rb") as f:
        raw = f.read()
    root = NBT(raw).root()

    dim = str(root.get("Dimension", "?")).replace("minecraft:", "")
    pos = root.get("Pos", [0, 0, 0])
    y = int(pos[1]) if isinstance(pos, list) and len(pos) > 1 else 0

    hp_raw = root.get("Health", "?")
    hp = f"{hp_raw:.2f}" if isinstance(hp_raw, float) else str(hp_raw)
    food = root.get("foodLevel", "?")

    sel = root.get("SelectedItem", {})
    hand = str(sel.get("id", "素手")).replace("minecraft:", "") if isinstance(sel, dict) else "素手"

    inv = {}
    for item in root.get("Inventory", []):
        if isinstance(item, dict) and "id" in item:
            key = str(item["id"]).replace("minecraft:", "")
            inv[key] = inv.get(key, 0) + int(item.get("count", item.get("Count", 1)))
    top = " ".join(f"{k}x{v}" for k, v in sorted(inv.items(), key=lambda x: -x[1])[:3])

    return f"{dim} Y={y} HP={hp} 空腹={food} 手持ち={hand} 所持上位: {top or 'なし'}"


def main():
    name = sys.argv[1] if len(sys.argv) > 1 else ""
    uuid = find_uuid(name)
    if not uuid:
        print(f"{name}: UUID不明")
        return

    lines = [f"プレイヤー {name} の状況:"]
    try:
        lines.append(f"行動差分(直近{BASELINE_SECS // 60}分): " + stats_summary(uuid))
    except Exception as e:
        lines.append(f"行動差分: 取得失敗({type(e).__name__})")

    try:
        lines.append("現在状態: " + player_summary(uuid))
    except Exception as e:
        lines.append(f"現在状態: 取得失敗({type(e).__name__})")

    print("\n".join(lines[:10]))


if __name__ == "__main__":
    main()
