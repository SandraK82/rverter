#!/usr/bin/env python3
"""
UE5 Animation Extractor for rverter.
Reads FRawAnimSequenceTrack data from AnimSequence .uasset files.
Each track = 1 bone with Position + Rotation + Scale keyframes.
"""
import struct, json, sys, os
from typing import Optional


def extract_animation(uasset_path: str, output_dir: str = None, fps: float = 30.0):
    """Extract animation tracks from a UAnimSequence .uasset."""
    data = open(uasset_path, 'rb').read()
    name = os.path.basename(uasset_path).replace('.uasset', '')

    # Try decompressing zlib BulkData first (UE4/UE5 assets may compress anim data)
    try:
        import sys
        sys.path.insert(0, os.path.dirname(__file__))
        from uasset_extractor import decompress_zlib_bulkdata
        raw = decompress_zlib_bulkdata(data)
        if raw and len(raw) > len(data) // 2:
            data = raw  # Use decompressed data for track search
    except Exception:
        pass

    # Find all animation tracks by BulkSerialize pattern:
    # PosKeys: ElementSize(12) + Count + N×12 bytes
    # RotKeys: ElementSize(16) + Count + N×16 bytes
    # ScaleKeys: ElementSize(12) + Count + N×12 bytes
    tracks = []
    off = 0
    while off < len(data) - 30:
        pos_es = struct.unpack_from('<i', data, off)[0]
        if pos_es != 12:
            off += 1
            continue

        pos_ct = struct.unpack_from('<i', data, off + 4)[0]
        if not 1 <= pos_ct <= 10000:
            off += 1
            continue

        rot_off = off + 8 + pos_ct * 12
        if rot_off + 8 > len(data):
            off += 1
            continue

        rot_es = struct.unpack_from('<i', data, rot_off)[0]
        rot_ct = struct.unpack_from('<i', data, rot_off + 4)[0]
        if rot_es != 16 or rot_ct < 1:
            off += 1
            continue

        scale_off = rot_off + 8 + rot_ct * 16
        if scale_off + 8 > len(data):
            off += 1
            continue

        scale_es = struct.unpack_from('<i', data, scale_off)[0]
        scale_ct = struct.unpack_from('<i', data, scale_off + 4)[0]
        if scale_es != 12:
            off += 1
            continue

        # Read keyframes
        pos_keys = []
        for k in range(pos_ct):
            x, y, z = struct.unpack_from('<fff', data, off + 8 + k * 12)
            pos_keys.append([x, z, -y])  # UE Z-up → Y-up

        rot_keys = []
        for k in range(rot_ct):
            qx, qy, qz, qw = struct.unpack_from('<ffff', data, rot_off + 8 + k * 16)
            rot_keys.append([qx, qz, -qy, qw])  # UE Z-up → Y-up

        scale_keys = []
        for k in range(scale_ct):
            sx, sy, sz = struct.unpack_from('<fff', data, scale_off + 8 + k * 12)
            scale_keys.append([sx, sz, sy])

        tracks.append({
            "pos_keys": pos_keys,
            "rot_keys": rot_keys,
            "scale_keys": scale_keys,
        })

        # Advance past this track
        off = scale_off + 8 + scale_ct * 12

    if not tracks:
        return None

    num_keys = len(tracks[0]["pos_keys"])
    duration = num_keys / fps

    info = {
        "name": name,
        "tracks": len(tracks),
        "keys_per_track": num_keys,
        "duration": round(duration, 3),
        "fps": fps,
    }

    if output_dir:
        os.makedirs(output_dir, exist_ok=True)

        # Write animation as JSON (can be imported by glTF tools)
        anim_json = {
            "name": name,
            "fps": fps,
            "duration": duration,
            "num_tracks": len(tracks),
            "num_keys": num_keys,
            "tracks": [],
        }
        for i, track in enumerate(tracks):
            anim_json["tracks"].append({
                "bone_index": i,
                "position_keys": track["pos_keys"],
                "rotation_keys": track["rot_keys"],
                "scale_keys": track["scale_keys"],
            })

        json_path = os.path.join(output_dir, f"{name}.anim.json")
        with open(json_path, 'w') as f:
            json.dump(anim_json, f)
        info["json"] = json_path
        info["json_size"] = os.path.getsize(json_path)

    return info


def extract_all_animations(content_dir: str, output_dir: str):
    """Extract all animations from UE project."""
    os.makedirs(output_dir, exist_ok=True)
    results = {"extracted": 0, "failed": 0, "animations": {}}

    # Filter: AnimSequence files (not AnimBP or BlendSpace)
    skip_prefixes = ("ABP_", "BS_", "ThirdPerson_AnimBP", "CR_", "IK_")

    for root, dirs, files in os.walk(content_dir):
        for f in files:
            if not f.endswith('.uasset'):
                continue
            name = f.replace('.uasset', '')
            if any(name.startswith(p) for p in skip_prefixes):
                continue
            # Check if it's likely an animation by file size and content
            path = os.path.join(root, f)
            sz = os.path.getsize(path)
            if sz < 30000:  # animations are usually > 30KB
                continue

            try:
                info = extract_animation(path, output_dir)
            except Exception as e:
                info = None

            if info and info["tracks"] > 0:
                results["extracted"] += 1
                results["animations"][name] = info
                print(f"  OK: {name} ({info['tracks']} tracks, {info['keys_per_track']} keys, {info['duration']:.1f}s)")
            # Don't count non-animation files as failures

    return results


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage:", file=sys.stderr)
        print("  anim_extractor.py <file.uasset> [output_dir]", file=sys.stderr)
        print("  anim_extractor.py --batch <content_dir> <output_dir>", file=sys.stderr)
        sys.exit(1)

    if sys.argv[1] == "--batch":
        results = extract_all_animations(sys.argv[2], sys.argv[3])
        print(json.dumps({k: v for k, v in results.items() if k != "animations"}, indent=2))
    else:
        out = sys.argv[2] if len(sys.argv) > 2 else "/tmp/anims"
        info = extract_animation(sys.argv[1], out)
        if info:
            print(json.dumps(info, indent=2))
        else:
            print("No animation data found")
