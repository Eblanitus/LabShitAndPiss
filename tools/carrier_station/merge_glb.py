"""Merge static GLB parts by (animation_group, material) to stay well under Roblox's 60-MeshPart budget.

Preserves original unmerged .glb files for CAD/preview and emits:
  - Модели/CarrierStation/carrier_station_opt.glb
  - Модели/CarrierStation/carrier_drone_opt.glb
"""

from __future__ import annotations

import json
import struct
from pathlib import Path
from typing import Callable

import numpy as np

ROOT = Path(__file__).resolve().parents[2]
MODEL_DIR = ROOT / "Модели" / "CarrierStation"

COMPONENT_DTYPES = {
    5120: np.int8,
    5121: np.uint8,
    5122: np.int16,
    5123: np.uint16,
    5125: np.uint32,
    5126: np.float32,
}
TYPE_COUNTS = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}


def load_glb(path: Path) -> tuple[dict, bytes]:
    data = path.read_bytes()
    magic, version, length = struct.unpack_from("<III", data, 0)
    assert magic == 0x46546C67 and version == 2, f"Bad GLB header in {path}"
    pos = 12
    j = None
    bin_data = b""
    while pos < len(data):
        chunk_len, chunk_type = struct.unpack_from("<II", data, pos)
        pos += 8
        chunk = data[pos : pos + chunk_len]
        pos += chunk_len
        if chunk_type == 0x4E4F534A:
            j = json.loads(chunk.decode("utf-8"))
        elif chunk_type == 0x004E4942:
            bin_data = chunk
    assert j is not None, "Missing JSON chunk"
    return j, bin_data


def read_accessor(j: dict, bin_data: bytes, idx: int) -> np.ndarray:
    acc = j["accessors"][idx]
    bv = j["bufferViews"][acc["bufferView"]]
    dtype = np.dtype(COMPONENT_DTYPES[acc["componentType"]])
    n_comp = TYPE_COUNTS[acc["type"]]
    count = acc["count"]
    offset = bv.get("byteOffset", 0) + acc.get("byteOffset", 0)
    stride = bv.get("byteStride", 0)
    item_bytes = dtype.itemsize * n_comp
    if stride and stride != item_bytes:
        raw = np.frombuffer(bin_data, dtype=np.uint8, count=stride * count, offset=offset)
        raw = raw.reshape(count, stride)[:, :item_bytes]
        arr = np.frombuffer(raw.tobytes(), dtype=dtype).reshape(count, n_comp)
    else:
        arr = np.frombuffer(bin_data, dtype=dtype, count=count * n_comp, offset=offset)
        if n_comp > 1:
            arr = arr.reshape(count, n_comp)
    return arr.copy()


def quat_to_mat4(q: list[float]) -> np.ndarray:
    x, y, z, w = q
    m = np.eye(4, dtype=np.float64)
    m[0, 0] = 1 - 2 * (y * y + z * z)
    m[0, 1] = 2 * (x * y - z * w)
    m[0, 2] = 2 * (x * z + y * w)
    m[1, 0] = 2 * (x * y + z * w)
    m[1, 1] = 1 - 2 * (x * x + z * z)
    m[1, 2] = 2 * (y * z - x * w)
    m[2, 0] = 2 * (x * z - y * w)
    m[2, 1] = 2 * (y * z + x * w)
    m[2, 2] = 1 - 2 * (x * x + y * y)
    return m


def node_local_matrix(node: dict) -> np.ndarray:
    if "matrix" in node:
        return np.array(node["matrix"], dtype=np.float64).reshape(4, 4).T
    t = np.eye(4, dtype=np.float64)
    if "translation" in node:
        t[:3, 3] = node["translation"]
    r = quat_to_mat4(node["rotation"]) if "rotation" in node else np.eye(4, dtype=np.float64)
    s = np.eye(4, dtype=np.float64)
    if "scale" in node:
        s[0, 0], s[1, 1], s[2, 2] = node["scale"]
    return t @ r @ s


def material_role(mat_name: str) -> str:
    low = (mat_name or "Default").lower()
    if "glow" in low:
        return "Glow_White"
    if "glass" in low:
        return "Glass"
    if "panel_light" in low:
        return "Panel_Light"
    if "plastic_black" in low:
        return "Plastic_Black"
    if "steel_dark" in low:
        return "Steel_Dark"
    if "steel_mid" in low:
        return "Steel_Mid"
    if "steel_light" in low:
        return "Steel_Light"
    if "cargo" in low:
        return "Cargo"
    return mat_name or "Default"


def collect_world_nodes(j: dict) -> list[tuple[dict, np.ndarray]]:
    nodes = j.get("nodes", [])
    result: list[tuple[dict, np.ndarray]] = []

    def visit(idx: int, parent_m: np.ndarray) -> None:
        node = nodes[idx]
        wm = parent_m @ node_local_matrix(node)
        if "mesh" in node:
            result.append((node, wm))
        for ch in node.get("children", []):
            visit(ch, wm)

    scene = j["scenes"][j.get("scene", 0)]
    for root_idx in scene.get("nodes", []):
        visit(root_idx, np.eye(4, dtype=np.float64))
    return result


def pad4(b: bytearray) -> None:
    while len(b) % 4 != 0:
        b.append(0)


def merge_glb(
    src: Path,
    dst: Path,
    group_fn: Callable[[str, str], str],
    keep_exact_nodes: set[str] | None = None,
) -> tuple[int, int, int]:
    j, bin_data = load_glb(src)
    orig_mats = j.get("materials", [])
    orig_nodes = collect_world_nodes(j)

    # Deduplicate materials by canonical role (keep first representative material dict).
    role_to_mat_idx: dict[str, int] = {}
    new_mats: list[dict] = []
    for m in orig_mats:
        role = material_role(m.get("name", ""))
        if role not in role_to_mat_idx:
            mc = json.loads(json.dumps(m))
            mc["name"] = role
            role_to_mat_idx[role] = len(new_mats)
            new_mats.append(mc)

    buckets: dict[tuple[str, str], dict] = {}
    keep_exact_nodes = keep_exact_nodes or set()

    for node, wm in orig_nodes:
        name = node.get("name", "part")
        mesh = j["meshes"][node["mesh"]]
        nmat = np.linalg.inv(wm[:3, :3]).T
        for prim in mesh["primitives"]:
            mat_name = orig_mats[prim["material"]].get("name", "") if "material" in prim else "Default"
            role = material_role(mat_name)
            group = name if name in keep_exact_nodes else group_fn(name, role)
            key = (group, role)

            pos = read_accessor(j, bin_data, prim["attributes"]["POSITION"]).astype(np.float64)
            pos_w = (pos @ wm[:3, :3].T + wm[:3, 3]).astype(np.float32)

            if "NORMAL" in prim["attributes"]:
                nrm = read_accessor(j, bin_data, prim["attributes"]["NORMAL"]).astype(np.float64)
                nrm_w = nrm @ nmat.T
                lens = np.linalg.norm(nrm_w, axis=1, keepdims=True)
                lens[lens < 1e-8] = 1.0
                nrm_w = (nrm_w / lens).astype(np.float32)
            else:
                nrm_w = np.zeros_like(pos_w)

            if "indices" in prim:
                idx_arr = read_accessor(j, bin_data, prim["indices"]).astype(np.uint32).reshape(-1)
            else:
                idx_arr = np.arange(len(pos_w), dtype=np.uint32)

            if key not in buckets:
                buckets[key] = {"pos": [], "nrm": [], "idx": [], "vcount": 0}
            bk = buckets[key]
            bk["pos"].append(pos_w)
            bk["nrm"].append(nrm_w)
            bk["idx"].append(idx_arr + bk["vcount"])
            bk["vcount"] += len(pos_w)

    # Pack merged GLB
    out_bin = bytearray()
    buffer_views: list[dict] = []
    accessors: list[dict] = []
    new_meshes: list[dict] = []
    new_nodes: list[dict] = []
    total_tris = 0

    for (group, role), bk in sorted(buckets.items()):
        pos = np.concatenate(bk["pos"], axis=0).astype(np.float32)
        nrm = np.concatenate(bk["nrm"], axis=0).astype(np.float32)
        idx = np.concatenate(bk["idx"], axis=0).astype(np.uint32)
        total_tris += len(idx) // 3

        pad4(out_bin)
        pos_off = len(out_bin)
        out_bin.extend(pos.tobytes())
        bv_pos = len(buffer_views)
        buffer_views.append({"buffer": 0, "byteOffset": pos_off, "byteLength": pos.nbytes, "target": 34962})
        acc_pos = len(accessors)
        accessors.append({
            "bufferView": bv_pos,
            "componentType": 5126,
            "count": int(len(pos)),
            "type": "VEC3",
            "min": [float(v) for v in pos.min(axis=0)],
            "max": [float(v) for v in pos.max(axis=0)],
        })

        pad4(out_bin)
        nrm_off = len(out_bin)
        out_bin.extend(nrm.tobytes())
        bv_nrm = len(buffer_views)
        buffer_views.append({"buffer": 0, "byteOffset": nrm_off, "byteLength": nrm.nbytes, "target": 34962})
        acc_nrm = len(accessors)
        accessors.append({
            "bufferView": bv_nrm,
            "componentType": 5126,
            "count": int(len(nrm)),
            "type": "VEC3",
        })

        pad4(out_bin)
        idx_off = len(out_bin)
        out_bin.extend(idx.tobytes())
        bv_idx = len(buffer_views)
        buffer_views.append({"buffer": 0, "byteOffset": idx_off, "byteLength": idx.nbytes, "target": 34963})
        acc_idx = len(accessors)
        accessors.append({
            "bufferView": bv_idx,
            "componentType": 5125,
            "count": int(len(idx)),
            "type": "SCALAR",
        })

        out_name = group if group in keep_exact_nodes else f"{group}_{role}"
        if group == "Static" and role in ("Glow_White", "Glass", "Panel_Light"):
            out_name = f"Static_{role}"

        mesh_idx = len(new_meshes)
        new_meshes.append({
            "name": out_name,
            "primitives": [{
                "attributes": {"POSITION": acc_pos, "NORMAL": acc_nrm},
                "indices": acc_idx,
                "material": role_to_mat_idx[role],
            }],
        })
        new_nodes.append({"name": out_name, "mesh": mesh_idx})

    out_json: dict = {
        "asset": {"version": "2.0", "generator": "merge_glb.py"},
        "scene": 0,
        "scenes": [{"nodes": list(range(len(new_nodes)))}],
        "nodes": new_nodes,
        "meshes": new_meshes,
        "materials": new_mats,
        "buffers": [{"byteLength": len(out_bin)}],
        "bufferViews": buffer_views,
        "accessors": accessors,
    }
    if "extensionsUsed" in j:
        out_json["extensionsUsed"] = j["extensionsUsed"]

    json_bytes = bytearray(json.dumps(out_json, separators=(",", ":")).encode("utf-8"))
    while len(json_bytes) % 4 != 0:
        json_bytes.append(0x20)
    pad4(out_bin)

    total_len = 12 + 8 + len(json_bytes) + 8 + len(out_bin)
    header = struct.pack("<III", 0x46546C67, 2, total_len)
    j_hdr = struct.pack("<II", len(json_bytes), 0x4E4F534A)
    b_hdr = struct.pack("<II", len(out_bin), 0x004E4942)
    dst.write_bytes(header + j_hdr + bytes(json_bytes) + b_hdr + bytes(out_bin))
    return len(orig_nodes), len(new_nodes), total_tris


def station_group(name: str, _role: str) -> str:
    if name in ("Door_L", "Glow_door_L"):
        return "DoorL"
    if name in ("Door_R", "Glow_door_R"):
        return "DoorR"
    return "Static"


def drone_group(name: str, _role: str) -> str:
    if name.startswith("Cab_"):
        return "Cab"
    if name.startswith("Boom_"):
        return "Boom"
    if name.startswith("Rake_"):
        return "Rake"
    if name in ("Pusher_s1", "Pusher_s2", "Pusher_s3", "Pusher_s4"):
        return name
    if name.startswith("Pusher_"):
        return "Pusher"
    if name == "Cargo":
        return "Cargo"
    return "Chassis"


if __name__ == "__main__":
    s_in = MODEL_DIR / "carrier_station.glb"
    s_out = MODEL_DIR / "carrier_station_opt.glb"
    o, n, t = merge_glb(
        s_in,
        s_out,
        station_group,
        keep_exact_nodes={"Door_L", "Door_R", "Glow_door_L", "Glow_door_R"},
    )
    print(f"carrier_station_opt.glb: {o} -> {n} parts, {t} tris ({s_out.stat().st_size} bytes)")

    d_in = MODEL_DIR / "carrier_drone.glb"
    d_out = MODEL_DIR / "carrier_drone_opt.glb"
    o, n, t = merge_glb(
        d_in,
        d_out,
        drone_group,
        keep_exact_nodes={"Pusher_s1", "Pusher_s2", "Pusher_s3", "Pusher_s4", "Cargo"},
    )
    print(f"carrier_drone_opt.glb: {o} -> {n} parts, {t} tris ({d_out.stat().st_size} bytes)")
