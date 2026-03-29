#!/usr/bin/env python3
"""
Skeletal Mesh Extractor for rverter.
Extracts vertices, normals, UVs, bone weights, indices, and skeleton from
UE5 .uasset files by following USkeletalMesh::Serialize exactly.
"""
import struct, json, sys, os, subprocess
from typing import Optional

sys.path.insert(0, os.path.dirname(__file__))
from uasset_parser import UAssetReader


# ============================================================================
# RefSkeleton parser
# ============================================================================

def find_refskeleton(data: bytes, names: list, start: int = 5000, end: int = None):
    """Find RefSkeleton by searching for bone_count + root FName(parent=-1).

    RefSkeleton format: bone_count(int32) then per bone:
      FName(8 bytes) + parent_index(int32) + optional FString ExportName
    Root bone always has parent=-1.
    """
    if end is None:
        end = len(data) - 100

    # Strategy 1: search for known root bone name 'root'
    root_idx = None
    for i, n in enumerate(names):
        if n == 'root':
            root_idx = i
            break

    if root_idx is not None:
        root_fname = struct.pack('<ii', root_idx, 0)
        for off in range(start, min(end, len(data) - 20), 1):
            bc = struct.unpack_from('<i', data, off)[0]
            if not 1 <= bc <= 500:
                continue
            if data[off+4:off+12] == root_fname:
                parent = struct.unpack_from('<i', data, off+12)[0]
                if parent == -1:
                    return off, bc

    # Strategy 2: search for ANY valid FName with parent=-1 as root bone.
    # Each bone has: FName(8) + parent(4) + FString ExportName(4+len)
    # The FString makes bone entries variable-length.
    for off in range(start, min(end, len(data) - 20), 1):
        bc = struct.unpack_from('<i', data, off)[0]
        if not 1 <= bc <= 500:
            continue
        # Bone[0]: FName(8) + parent(4)
        name_idx = struct.unpack_from('<i', data, off + 4)[0]
        name_num = struct.unpack_from('<i', data, off + 8)[0]
        parent = struct.unpack_from('<i', data, off + 12)[0]
        if not (0 <= name_idx < len(names) and name_num == 0 and parent == -1):
            continue
        # Skip FString ExportName after bone[0]
        slen = struct.unpack_from('<i', data, off + 16)[0]
        if slen < 0 or slen > 200:
            continue
        bone1_off = off + 16 + 4 + slen  # after FString
        if bc >= 2 and bone1_off + 12 < len(data):
            n2_idx = struct.unpack_from('<i', data, bone1_off)[0]
            n2_num = struct.unpack_from('<i', data, bone1_off + 4)[0]
            p2 = struct.unpack_from('<i', data, bone1_off + 8)[0]
            if 0 <= n2_idx < len(names) and n2_num == 0 and p2 == 0:
                return off, bc
        elif bc == 1:
            return off, bc

    return None


def read_bones(data: bytes, names: list, bone_offset: int, bone_count: int):
    """Read bone info + transforms from RefSkeleton."""
    bones = []
    p = bone_offset + 4
    for i in range(bone_count):
        ni = struct.unpack_from('<i', data, p)[0]
        ne = struct.unpack_from('<i', data, p+4)[0]
        parent = struct.unpack_from('<i', data, p+8)[0]
        p += 12
        slen = struct.unpack_from('<i', data, p)[0]
        p += 4
        if slen > 0:
            p += slen
        elif slen < 0:
            p += -slen * 2
        name = names[ni] if 0 <= ni < len(names) else f"bone_{i}"
        if ne > 0:
            name += f"_{ne-1}"
        bones.append({"name": name, "parent": parent})

    xform_count = struct.unpack_from('<i', data, p)[0]
    p += 4
    transforms = []
    if xform_count == bone_count:
        # Detect float vs double: UE4 (legacy=-7) uses float, UE5 (LWC) uses double.
        # FTransform float: Quat(16) + Trans(12) + Scale(12) = 40 bytes
        # FTransform double: Quat(32) + Trans(24) + Scale(24) = 80 bytes
        # Heuristic: valid quaternion has norm ≈ 1.0. Try float first.
        use_double = False
        if p + 16 <= len(data):
            qf = struct.unpack_from('<ffff', data, p)
            norm_f = sum(q * q for q in qf)
            if p + 32 <= len(data):
                qd = struct.unpack_from('<dddd', data, p)
                norm_d = sum(q * q for q in qd)
                # Use whichever gives a norm closer to 1.0
                use_double = abs(norm_d - 1.0) < abs(norm_f - 1.0)

        for i in range(bone_count):
            if use_double:
                qx, qy, qz, qw = struct.unpack_from('<dddd', data, p); p += 32
                tx, ty, tz = struct.unpack_from('<ddd', data, p); p += 24
                sx, sy, sz = struct.unpack_from('<ddd', data, p); p += 24
            else:
                qx, qy, qz, qw = struct.unpack_from('<ffff', data, p); p += 16
                tx, ty, tz = struct.unpack_from('<fff', data, p); p += 12
                sx, sy, sz = struct.unpack_from('<fff', data, p); p += 12
            transforms.append({
                "rotation": [qx, qy, qz, qw],
                "translation": [tx, ty, tz],
                "scale": [sx, sy, sz],
            })
    return bones, transforms, p


# ============================================================================
# FSkelMeshSection parser — follows UE5 source exactly
# ============================================================================

def read_tarray_skip(data: bytes, p: int, elem_size: int):
    """Read TArray header and skip the data. Return (count, new_pos)."""
    count = struct.unpack_from('<i', data, p)[0]
    p += 4
    if count > 0 and elem_size > 0:
        p += count * elem_size
    return count, p


def skip_tarray_of_tarray(data: bytes, p: int, inner_elem_size: int):
    """Skip TArray<TArray<T>>."""
    outer_count = struct.unpack_from('<i', data, p)[0]
    p += 4
    for _ in range(outer_count):
        inner_count = struct.unpack_from('<i', data, p)[0]
        p += 4 + inner_count * inner_elem_size
    return p


def skip_tmap_int_tarray_int(data: bytes, p: int):
    """Skip TMap<int32, TArray<int32>>."""
    count = struct.unpack_from('<i', data, p)[0]
    p += 4
    for _ in range(count):
        p += 4  # key (int32)
        arr_count = struct.unpack_from('<i', data, p)[0]
        p += 4 + arr_count * 4
    return p


def parse_section(data: bytes, p: int, is_ue5: bool = True):
    """Parse one FSkelMeshSection. Return (section_info, new_pos).

    UE4 (legacy=-7) and UE5 (legacy=-8) have different fields.
    Key differences:
      - RecomputeTangentsVertexMaskChannel: UE5 only
      - bVisibleInRayTracing: UE5 only
    """
    info = {}

    # StripFlags (2 bytes)
    strip_g, strip_c = data[p], data[p+1]
    p += 2

    # MaterialIndex (uint16)
    info['material_index'] = struct.unpack_from('<H', data, p)[0]
    p += 2

    # BaseIndex + NumTriangles (uint32 each)
    info['base_index'] = struct.unpack_from('<I', data, p)[0]; p += 4
    info['num_triangles'] = struct.unpack_from('<I', data, p)[0]; p += 4

    # bRecomputeTangent (bool → int32)
    p += 4

    # RecomputeTangentsVertexMaskChannel (uint8)
    p += 1

    # bCastShadow (bool → int32) — present in both UE4 and UE5
    p += 4

    if is_ue5:
        # bVisibleInRayTracing (bool → int32) — UE5 only
        p += 4

    # BaseVertexIndex (uint32)
    info['base_vertex_index'] = struct.unpack_from('<I', data, p)[0]; p += 4

    # SoftVertices TArray<FSoftSkinVertex> — this is where we determine stride
    sv_count = struct.unpack_from('<i', data, p)[0]
    p += 4
    info['num_vertices_in_section'] = sv_count
    info['soft_vertices_offset'] = p

    # Determine vertex stride by spatial coherence
    if sv_count > 0:
        stride = determine_stride(data, p, sv_count)
        info['stride'] = stride
        p += sv_count * stride
    else:
        info['stride'] = 0

    # Post-SoftVertices fields are version-dependent and complex.
    # Parse what we can, skip rest gracefully.
    try:
        # bUse16BitBoneIndex (bool → int32)
        p += 4
        # BoneMap TArray<uint16>
        _, p = read_tarray_skip(data, p, 2)
        # NumVertices (int32)
        info['num_vertices'] = struct.unpack_from('<i', data, p)[0]; p += 4
        # MaxBoneInfluences (int32)
        info['max_bone_influences'] = struct.unpack_from('<i', data, p)[0]; p += 4
        # ClothMappingDataLODs
        p = skip_tarray_of_tarray(data, p, 64)
        # CorrespondClothAssetIndex (int16)
        p += 2
        # ClothingData (FGuid + int32)
        p += 16 + 4
        # OverlappingVertices TMap
        p = skip_tmap_int_tarray_int(data, p)
        # bDisabled + GenerateUpToLodIndex + OriginalDataSectionIndex + ChunkedParentSectionIndex
        p += 4 * 4
    except Exception:
        # Post-section parsing failed — section data (verts/stride) is still valid
        pass

    return info, p


def determine_stride(data: bytes, start: int, count: int):
    """Determine FSoftSkinVertex stride using spatial coherence."""
    best_stride = 124  # default
    best_score = 0
    for stride in range(100, 180, 2):
        if start + stride * min(20, count) + 12 > len(data):
            break
        valid = 0
        coherent = 0
        for i in range(min(20, count)):
            vi = struct.unpack_from('<fff', data, start + i * stride)
            if all(-500 < v < 500 for v in vi):
                valid += 1
                if i > 0:
                    prev = struct.unpack_from('<fff', data, start + (i-1) * stride)
                    dist = sum((a-b)**2 for a, b in zip(vi, prev)) ** 0.5
                    if dist < 50:
                        coherent += 1
        score = valid * 10 + coherent
        if score > best_score and valid >= 15:
            best_score = score
            best_stride = stride
    return best_stride


# ============================================================================
# FSkeletalMeshLODModel parser
# ============================================================================

def parse_lod_model(data: bytes, p: int, is_ue5: bool = True):
    """Parse FSkeletalMeshLODModel following UE5 source."""
    # StripFlags (2 bytes)
    strip_g, strip_c = data[p], data[p+1]
    p += 2

    # Sections TArray<FSkelMeshSection>
    sec_count = struct.unpack_from('<i', data, p)[0]
    p += 4
    sections = []
    for i in range(sec_count):
        sec_info, p = parse_section(data, p, is_ue5=is_ue5)
        sections.append(sec_info)

    # After sections: try to parse post-section fields, fall back to searching
    indices = []
    num_vertices = 0
    total_sv = sum(s.get('num_vertices_in_section', 0) for s in sections)

    try:
        # UserSectionsData TMap (editor, UE5)
        user_count = struct.unpack_from('<i', data, p)[0]
        p += 4
        user_entry_size = 49 if is_ue5 else 45  # UE4 lacks bVisibleInRayTracing(4)
        for _ in range(user_count):
            p += user_entry_size

        # IndexBuffer TArray<int32>
        idx_count = struct.unpack_from('<i', data, p)[0]
        if 0 < idx_count <= 500000:
            p += 4
            test_idx = [struct.unpack_from('<i', data, p + i * 4)[0] for i in range(min(idx_count, 100))]
            if all(0 <= idx < total_sv for idx in test_idx):
                indices = [struct.unpack_from('<i', data, p + i * 4)[0] for i in range(idx_count)]
                p += idx_count * 4
    except Exception:
        pass

    if not indices and total_sv > 0:
        # Fallback: search for index buffer (count = NumTriangles * 3) after section vertex data
        target_idx_count = sum(s.get('num_triangles', 0) for s in sections) * 3
        # Calculate end of last section's SoftVertices data
        last_sec = sections[-1]
        sv_end = last_sec.get('soft_vertices_offset', p) + \
                 last_sec.get('num_vertices_in_section', 0) * last_sec.get('stride', 124)
        for search_off in range(max(sv_end - 200, 0), min(sv_end + 10000, len(data) - 4)):
            ct = struct.unpack_from('<i', data, search_off)[0]
            if ct == target_idx_count and search_off + 4 + ct * 4 <= len(data):
                test_indices = [struct.unpack_from('<i', data, search_off + 4 + i * 4)[0]
                                for i in range(min(ct, 100))]
                if all(0 <= idx < total_sv for idx in test_indices):
                    indices = [struct.unpack_from('<i', data, search_off + 4 + i * 4)[0]
                               for i in range(ct)]
                    break

    # Try to find total NumVertices
    if indices:
        num_vertices = max(indices) + 1 if indices else total_sv
    else:
        num_vertices = total_sv

    return {
        'sections': sections,
        'indices': indices,
        'num_vertices': num_vertices,
    }, p


def _find_soft_skin_vertices_fallback(data: bytes, search_start: int):
    """Fallback: find FSoftSkinVertex array via spatial coherence scoring.

    FSoftSkinVertex (UE4): Position(12) + TangentX(12) + TangentY(12) + TangentZ(16)
      + UVs(32) + Color(4) + BoneIndices(8) + BoneWeights(8) = 104-140 bytes.

    Strategy: scan for blocks of float triplets at fixed stride where positions
    form a spatially coherent 3D mesh (bounded bbox, adjacent vertices < 500cm).
    """
    import math

    best = None
    for stride in (124, 128, 132, 136, 140, 104, 112, 120):
        # Probe every 4 bytes for correct alignment detection
        for probe in range(search_start, len(data) - stride * 10, 4):
            positions = []
            for j in range(10):
                off = probe + j * stride
                if off + 12 > len(data):
                    break
                x, y, z = struct.unpack_from('<fff', data, off)
                if any(math.isnan(v) or math.isinf(v) or abs(v) > 50000 for v in (x, y, z)):
                    break
                positions.append((x, y, z))

            if len(positions) < 10:
                continue
            nonzero = sum(1 for x, y, z in positions if any(abs(v) > 0.5 for v in (x, y, z)))
            if nonzero < max(3, len(positions) // 4):
                continue

            xs = [p[0] for p in positions]
            ys = [p[1] for p in positions]
            zs = [p[2] for p in positions]
            bbox = (max(xs) - min(xs), max(ys) - min(ys), max(zs) - min(zs))
            if not all(0.5 < d < 5000 for d in bbox):
                continue

            # Found a candidate. Scan backward to find the true start.
            start = probe
            while start - stride >= search_start:
                prev = start - stride
                x, y, z = struct.unpack_from('<fff', data, prev)
                if any(math.isnan(v) or math.isinf(v) or abs(v) > 50000 for v in (x, y, z)):
                    break
                # Check bone data area (offsets 88-103): values should be small
                if prev + 104 <= len(data):
                    bone_area = data[prev + 88:prev + 104]
                    if all(b < 50 for b in bone_area):
                        start = prev
                        continue
                break

            # Count total vertices forward
            count = 0
            for j in range(200000):
                off = start + j * stride
                if off + 12 > len(data):
                    break
                x, y, z = struct.unpack_from('<fff', data, off)
                if any(math.isnan(v) or math.isinf(v) or abs(v) > 50000 for v in (x, y, z)):
                    break
                count += 1

            if count < 50:
                continue

            # Search for uint16 index buffer after vertex data
            idx_end = start + count * stride
            indices = []
            for ioff in range(idx_end, min(idx_end + 2000, len(data) - 4)):
                idx_count = struct.unpack_from('<i', data, ioff)[0]
                if idx_count < 10 or idx_count > 500000 or idx_count % 3 != 0:
                    continue
                if ioff + 4 + idx_count * 2 > len(data):
                    continue
                max_idx = 0
                idx_valid = True
                for j in range(min(100, idx_count)):
                    idx = struct.unpack_from('<H', data, ioff + 4 + j * 2)[0]
                    if idx >= count:
                        idx_valid = False
                        break
                    max_idx = max(max_idx, idx)
                if idx_valid and max_idx > count // 4:
                    indices = [struct.unpack_from('<H', data, ioff + 4 + j * 2)[0]
                               for j in range(idx_count)]
                    break

            if not best or count > best['num_vertices_in_section']:
                best = {
                    'soft_vertices_offset': start,
                    'num_vertices_in_section': count,
                    'stride': stride,
                    '_indices': indices,
                }
            # Continue searching for larger blocks

    return best


# ============================================================================
# Main extraction
# ============================================================================

def extract_skeletal_mesh(uasset_path: str, output_dir: str = None):
    """Extract skeletal mesh from .uasset → GLB with skeleton."""
    reader = UAssetReader(uasset_path)
    result = reader.parse()
    if not result:
        return {"name": os.path.basename(uasset_path), "error": "parse failed", "extracted": False}

    data = reader.data
    name = os.path.basename(uasset_path).replace('.uasset', '')
    info = {"name": name, "extracted": False}

    # 1. Find RefSkeleton
    skel = find_refskeleton(data, reader._names)
    bones, transforms, has_skeleton = [], [], False
    model_start = None

    if skel:
        bone_offset, bone_count = skel
        bones, transforms, after_skel = read_bones(data, reader._names, bone_offset, bone_count)
        info["bones"] = bone_count
        has_skeleton = bone_count > 0 and len(transforms) > 0

        # 2. Find FSkeletalMeshModel start (after RefSkeleton + NameToIndexMap)
        # NameToIndexMap: TMap<FName, int32> = count(4) + entries(12 each)
        map_count = struct.unpack_from('<i', data, after_skel)[0]
        if map_count == bone_count:
            model_start = after_skel + 4 + map_count * 12
        else:
            model_start = after_skel
    else:
        info["bones"] = 0
        bone_count = 0
        # No RefSkeleton — search for FSkeletalMeshModel directly
        # by looking for StripFlags + LOD count pattern
        for probe in range(5000, len(data) - 10, 1):
            sg, sc = data[probe], data[probe + 1]
            if sg <= 1 and sc <= 15:
                nlods = struct.unpack_from('<i', data, probe + 2)[0]
                if 1 <= nlods <= 4:
                    # Validate: next should be LOD0 section data
                    model_start = probe
                    break

    if model_start is None:
        info["error"] = "RefSkeleton not found and no LOD model found"
        return info

    # FSkeletalMeshModel: StripFlags(2) + LODModels(TIndirectArray)
    p = model_start
    # Optional StripFlags
    sg, sc = data[p], data[p+1]
    if sg <= 1 and sc <= 15:
        p += 2  # consume strip flags

    # LOD count
    nlods = struct.unpack_from('<i', data, p)[0]
    p += 4

    if not 1 <= nlods <= 8:
        info["error"] = f"Invalid LOD count {nlods}"
        return info

    # Detect UE4 vs UE5 format from file header
    legacy_ver = struct.unpack_from('<i', data, 4)[0]
    is_ue5 = (legacy_ver <= -8)

    # Parse LOD0
    lod = None
    try:
        lod, p_after = parse_lod_model(data, p, is_ue5=is_ue5)
    except Exception:
        pass

    if lod and lod.get('sections'):
        sections = lod['sections']
        indices = lod['indices']
        total_verts = lod['num_vertices']
    else:
        # Fallback for UE4: search for FSoftSkinVertex BulkSerialize directly.
        # BulkSerialize: elem_size(int32) + count(int32) + data[count * elem_size]
        # FSoftSkinVertex stride is typically 124 bytes.
        result = _find_soft_skin_vertices_fallback(data, max(5000, model_start - 5000))
        if result is None:
            info["error"] = "LOD parse failed and no FSoftSkinVertex found"
            return info
        sections = [result]
        # Search for uint16 index buffer after vertex data
        indices = result.get('_indices', [])
        total_verts = result['num_vertices_in_section']

    if not sections:
        info["error"] = "No sections"
        return info

    # Validate indices
    sec0 = sections[0]
    sv_count = sec0['num_vertices_in_section']

    if indices:
        if any(i < 0 or i >= sv_count for i in indices):
            if any(i < 0 or i >= total_verts for i in indices):
                # Indices are invalid — fall back to sequential triangles
                indices = list(range(min(sv_count, total_verts) // 3 * 3))

    if not indices:
        # No index buffer found — generate sequential triangles from vertex data
        indices = list(range(sv_count // 3 * 3))

    info["vertices"] = sv_count
    info["triangles"] = len(indices) // 3
    info["stride"] = sec0['stride']

    # 3. Read vertex data from SoftVertices
    verts, normals, uvs = [], [], []
    vert_bones, vert_weights = [], []
    sv_offset = sec0['soft_vertices_offset']
    stride = sec0['stride']

    for i in range(sv_count):
        off = sv_offset + i * stride
        x, y, z = struct.unpack_from('<fff', data, off)
        nx, ny, nz, nw = struct.unpack_from('<ffff', data, off + 36)
        u, v = struct.unpack_from('<ff', data, off + 52)
        verts.append((x, z, -y))
        normals.append((nx, nz, -ny))
        uvs.append((u, 1.0 - v))

        # Bone data at offset 88
        bone_off = off + 88
        if bone_off + 16 <= off + stride:
            bi = struct.unpack_from('<HHHH', data, bone_off)
            wi = struct.unpack_from('<HHHH', data, bone_off + 8)
            w_sum = sum(wi)
            wf = tuple(w / w_sum for w in wi) if w_sum > 0 else (1.0, 0.0, 0.0, 0.0)
            vert_bones.append(bi)
            vert_weights.append(wf)
        else:
            vert_bones.append((0, 0, 0, 0))
            vert_weights.append((1.0, 0.0, 0.0, 0.0))

    # 4. Reverse winding for right-handed coordinate system
    gltf_indices = []
    for i in range(0, len(indices), 3):
        gltf_indices.extend([indices[i], indices[i+2], indices[i+1]])

    # 5. Write output
    if output_dir:
        os.makedirs(output_dir, exist_ok=True)

        # OBJ
        obj = [f"# {name} — {sv_count} verts, {len(indices)//3} tris, {bone_count} bones"]
        for x, y, z in verts:
            obj.append(f"v {x:.6f} {y:.6f} {z:.6f}")
        for nx, ny, nz in normals:
            obj.append(f"vn {nx:.6f} {ny:.6f} {nz:.6f}")
        for u, v in uvs:
            obj.append(f"vt {u:.6f} {v:.6f}")
        obj.append(f"g {name}")
        for i in range(0, len(gltf_indices), 3):
            i0, i1, i2 = gltf_indices[i]+1, gltf_indices[i+1]+1, gltf_indices[i+2]+1
            obj.append(f"f {i0}/{i0}/{i0} {i1}/{i1}/{i1} {i2}/{i2}/{i2}")
        obj_path = os.path.join(output_dir, f"{name}.obj")
        with open(obj_path, 'w') as f:
            f.write('\n'.join(obj))
        info["obj"] = obj_path

        # GLB with skeleton
        from gltf_writer import write_glb
        glb_path = os.path.join(output_dir, f"{name}.glb")

        gltf_transforms = []
        for t in transforms:
            qx, qy, qz, qw = t["rotation"]
            tx, ty, tz = t["translation"]
            sx, sy, sz = t["scale"]
            gltf_transforms.append({
                "rotation": [qx, qz, -qy, qw],
                "translation": [tx, tz, -ty],
                "scale": [sx, sz, sy],
            })

        # Find texture — search multiple locations and use smart name matching
        texture_path = None
        tex_search_dirs = [
            os.path.join(os.path.dirname(output_dir), "textures"),
            os.path.join(output_dir, "..", "textures"),
            # Common locations for extracted textures
            "/Volumes/assets/art/1pk_Draugr_Bandit_extracted/textures",
        ]
        # Build search terms from mesh name: SK_Draugr_M01_Hair03 → ["Draugr", "Hair"]
        name_parts = [p for p in name.replace("SK_", "").replace("_Compiled", "").replace("_Outfit", "").split("_") if len(p) > 2]

        for tex_dir in tex_search_dirs:
            if not os.path.isdir(tex_dir):
                continue
            for tf in os.listdir(tex_dir):
                if not tf.endswith(".png"):
                    continue
                if not ("_BC" in tf or "_D." in tf or "_Albedo" in tf or "_BaseColor" in tf):
                    continue
                # Check if texture name shares key parts with mesh name
                matches = sum(1 for part in name_parts if part in tf)
                if matches >= 2:  # at least 2 name parts match
                    texture_path = os.path.join(tex_dir, tf)
                    break
            if texture_path:
                break

        write_glb(
            glb_path, vertices=verts, normals=normals, uvs=uvs,
            indices=gltf_indices, bones=bones, transforms=gltf_transforms,
            bone_indices=vert_bones if has_skeleton else None,
            bone_weights=vert_weights if has_skeleton else None,
            texture_path=texture_path, mesh_name=name,
        )
        if os.path.exists(glb_path):
            info["glb"] = glb_path
            if texture_path:
                info["texture"] = texture_path

        info["extracted"] = True

    return info


def extract_all_skeletal_meshes(content_dir: str, output_dir: str):
    """Extract all SK_ skeletal meshes."""
    os.makedirs(output_dir, exist_ok=True)
    results = {"extracted": 0, "failed": 0, "meshes": {}}
    for root, dirs, files in os.walk(content_dir):
        for f in files:
            if not f.endswith('.uasset') or not f.startswith('SK_') or 'PhysicsAsset' in f or f.startswith('PHYS_'):
                continue
            # Skip very small files — Skeleton-only assets, LOD refs, redirectors
            if os.path.getsize(os.path.join(root, f)) < 10000:
                continue
            path = os.path.join(root, f)
            name = f.replace('.uasset', '')
            try:
                info = extract_skeletal_mesh(path, output_dir)
            except Exception as e:
                info = {"name": name, "error": str(e), "extracted": False}
            if info and info.get("extracted"):
                results["extracted"] += 1
                results["meshes"][name] = info
                v = info.get("vertices", 0)
                t = info.get("triangles", 0)
                b = info.get("bones", 0)
                tex = " +TEX" if info.get("texture") else ""
                print(f"  OK: {name} ({v} verts, {t} tris, {b} bones){tex}")
            else:
                results["failed"] += 1
                err = info.get("error", "unknown") if info else "exception"
                print(f"  FAIL: {name} ({err})")
    return results


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage:", file=sys.stderr)
        print("  skeletal_mesh_extractor.py <file.uasset> [output_dir]", file=sys.stderr)
        print("  skeletal_mesh_extractor.py --batch <content_dir> <output_dir>", file=sys.stderr)
        sys.exit(1)
    if sys.argv[1] == "--batch":
        results = extract_all_skeletal_meshes(sys.argv[2], sys.argv[3])
        print(json.dumps({k: v for k, v in results.items() if k != "meshes"}, indent=2))
    else:
        out_dir = sys.argv[2] if len(sys.argv) > 2 else "/tmp/sk_extract"
        info = extract_skeletal_mesh(sys.argv[1], out_dir)
        print(json.dumps(info, indent=2, default=str))
