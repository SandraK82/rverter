"""
Core extraction engine — detects input type and orchestrates extraction.
Works identically on macOS, Windows, and Linux.
"""
import os, sys, tarfile, shutil, json
from pathlib import Path
from typing import Callable, Optional

# Add tools/ to path so we can import them directly
_tools_dir = str(Path(__file__).parent.parent.parent / "tools")
if _tools_dir not in sys.path:
    sys.path.insert(0, _tools_dir)


ProgressCallback = Callable[[float, str], None]


def _noop_progress(pct: float, msg: str):
    pass


def detect_input(path: str) -> Optional[str]:
    """Detect input type: 'unity_package', 'unreal_project', 'zip', or None."""
    p = Path(path)
    if p.suffix == ".unitypackage":
        return "unity_package"
    if p.is_dir():
        if any(p.glob("*.uproject")):
            return "unreal_project"
        if (p / "Content").is_dir():
            return "unreal_project"
    if p.suffix in (".zip", ".7z", ".rar"):
        return "zip"
    return None


def extract(input_path: str, output_dir: str, progress: ProgressCallback = _noop_progress) -> dict:
    """Main entry point: extract any supported input to output_dir."""
    input_type = detect_input(input_path)
    if not input_type:
        raise ValueError(f"Unsupported input: {input_path}")

    os.makedirs(output_dir, exist_ok=True)

    if input_type == "unity_package":
        return extract_unity(input_path, output_dir, progress)
    elif input_type == "unreal_project":
        return extract_unreal(input_path, output_dir, progress)
    elif input_type == "zip":
        return extract_zip(input_path, output_dir, progress)
    return {}


def extract_unity(package_path: str, output_dir: str, progress: ProgressCallback = _noop_progress) -> dict:
    """Extract a .unitypackage: untar, reconstruct paths, convert assets."""
    results = {"engine": "unity", "source": os.path.basename(package_path)}

    # 1. Extract tar.gz
    progress(0.05, "Extracting archive...")
    tmp_dir = os.path.join(output_dir, "_tmp_extract")
    os.makedirs(tmp_dir, exist_ok=True)
    try:
        with tarfile.open(package_path, "r:gz") as tar:
            tar.extractall(tmp_dir)
    except Exception:
        with tarfile.open(package_path, "r") as tar:
            tar.extractall(tmp_dir)

    # 2. Build GUID → pathname map
    progress(0.10, "Mapping assets...")
    guid_to_path = {}
    for entry in os.listdir(tmp_dir):
        pn_file = os.path.join(tmp_dir, entry, "pathname")
        if os.path.isfile(pn_file):
            with open(pn_file, errors="replace") as f:
                path = f.readline().strip().replace("\0", "")
                if path:
                    guid_to_path[entry] = path

    # 3. Reconstruct file structure
    progress(0.15, f"Reconstructing {len(guid_to_path)} assets...")
    counts = {"meshes": 0, "textures": 0, "materials": 0, "shaders": 0, "prefabs": 0, "other": 0}

    for guid, asset_path in guid_to_path.items():
        asset_file = os.path.join(tmp_dir, guid, "asset")
        if not os.path.isfile(asset_file):
            continue
        dest = os.path.join(output_dir, asset_path)
        os.makedirs(os.path.dirname(dest), exist_ok=True)
        if not os.path.exists(dest):
            shutil.copy2(asset_file, dest)

        ext = os.path.splitext(asset_path)[1].lower()
        if ext == ".fbx": counts["meshes"] += 1
        elif ext in (".png", ".tga", ".jpg"): counts["textures"] += 1
        elif ext == ".mat": counts["materials"] += 1
        elif ext in (".shadergraph", ".shadersubgraph", ".shader"): counts["shaders"] += 1
        elif ext == ".prefab": counts["prefabs"] += 1
        else: counts["other"] += 1

    # 4. Convert ShaderGraphs → GLSL
    progress(0.70, "Converting shaders...")
    shader_count = 0
    try:
        from unity_shadergraph_to_glsl import convert_all_shadergraphs
        shader_dirs = _find_files_by_ext(output_dir, (".shadergraph", ".shadersubgraph"))
        if shader_dirs:
            parent = os.path.dirname(shader_dirs[0])
            res = convert_all_shadergraphs(parent, os.path.join(output_dir, "_shaders_glsl"))
            shader_count = res.get("converted", 0)
    except Exception:
        pass

    # 5. Convert .mat → common JSON
    progress(0.85, "Converting materials...")
    mat_json_count = 0
    try:
        from unity_material_converter import convert_all_materials
        mat_dirs = _find_files_by_ext(output_dir, (".mat",))
        if mat_dirs:
            parent = os.path.dirname(mat_dirs[0])
            res = convert_all_materials(parent, os.path.join(output_dir, "_materials_json"))
            mat_json_count = res.get("converted", 0)
    except Exception:
        pass

    # Cleanup tmp
    shutil.rmtree(tmp_dir, ignore_errors=True)

    results.update(counts)
    results["shaders_glsl"] = shader_count
    results["materials_json"] = mat_json_count
    results["total"] = sum(counts.values())

    progress(1.0, f"Done! {results['total']} assets extracted.")
    return results


def extract_unreal(project_dir: str, output_dir: str, progress: ProgressCallback = _noop_progress) -> dict:
    """Extract an Unreal project: parse uassets, extract textures/meshes/materials."""
    results = {"engine": "unreal", "source": os.path.basename(project_dir)}

    # Find Content directory
    content_dir = os.path.join(project_dir, "Content")
    if not os.path.isdir(content_dir):
        for d in os.listdir(project_dir):
            if d.lower() == "content" and os.path.isdir(os.path.join(project_dir, d)):
                content_dir = os.path.join(project_dir, d)
                break

    if not os.path.isdir(content_dir):
        raise FileNotFoundError(f"No Content/ directory in {project_dir}")

    # Find the main game content subfolder
    game_dirs = [os.path.join(content_dir, d) for d in os.listdir(content_dir)
                 if os.path.isdir(os.path.join(content_dir, d)) and d not in ("Collections", "Developers", "Splash")]
    scan_dir = game_dirs[0] if len(game_dirs) == 1 else content_dir

    # 1. Extract textures
    progress(0.10, "Extracting textures...")
    tex_count = 0
    try:
        from uasset_extractor import extract_all_textures
        tex_dir = os.path.join(output_dir, "textures")
        res = extract_all_textures(scan_dir, tex_dir)
        tex_count = res.get("extracted", 0)
    except Exception as e:
        print(f"Texture extraction error: {e}", file=sys.stderr)

    # 2. Extract static meshes
    progress(0.35, "Extracting static meshes...")
    sm_count = 0
    try:
        from uasset_extractor import extract_all_meshes
        sm_dir = os.path.join(output_dir, "static_meshes")
        res = extract_all_meshes(scan_dir, sm_dir)
        sm_count = res.get("extracted", 0)
    except Exception as e:
        print(f"Static mesh extraction error: {e}", file=sys.stderr)

    # 3. Extract skeletal meshes
    progress(0.55, "Extracting skeletal meshes...")
    sk_count = 0
    try:
        from skeletal_mesh_extractor import extract_all_skeletal_meshes
        sk_dir = os.path.join(output_dir, "skeletal_meshes")
        res = extract_all_skeletal_meshes(scan_dir, sk_dir)
        sk_count = res.get("extracted", 0)
    except Exception as e:
        print(f"Skeletal mesh extraction error: {e}", file=sys.stderr)

    # 4. Convert materials → GLSL
    progress(0.75, "Converting materials...")
    mat_count = 0
    try:
        from ue_material_to_glsl import convert_all_materials as ue_convert_mats
        mat_dir = os.path.join(output_dir, "materials_glsl")
        res = ue_convert_mats(scan_dir, mat_dir)
        mat_count = res.get("master_converted", 0) + res.get("instance_converted", 0)
    except Exception as e:
        print(f"Material conversion error: {e}", file=sys.stderr)

    # 5. Extract animations
    progress(0.90, "Extracting animations...")
    anim_count = 0
    try:
        from anim_extractor import extract_all_animations
        anim_dir = os.path.join(output_dir, "animations")
        res = extract_all_animations(scan_dir, anim_dir)
        anim_count = res.get("extracted", 0)
    except Exception as e:
        pass

    results.update({
        "textures": tex_count,
        "static_meshes": sm_count,
        "skeletal_meshes": sk_count,
        "materials_glsl": mat_count,
        "animations": anim_count,
        "total": tex_count + sm_count + sk_count + mat_count + anim_count,
    })

    progress(1.0, f"Done! {results['total']} assets extracted.")
    return results


def extract_zip(zip_path: str, output_dir: str, progress: ProgressCallback = _noop_progress) -> dict:
    """Extract a ZIP and detect contents."""
    import zipfile
    progress(0.05, "Extracting ZIP...")
    tmp = os.path.join(output_dir, "_zip_tmp")
    with zipfile.ZipFile(zip_path) as zf:
        zf.extractall(tmp)

    # Detect what's inside
    for root, dirs, files in os.walk(tmp):
        if any(f.endswith(".uproject") for f in files):
            return extract_unreal(root, output_dir, progress)
        if any(f.endswith(".unitypackage") for f in files):
            pkg = next(os.path.join(root, f) for f in files if f.endswith(".unitypackage"))
            return extract_unity(pkg, output_dir, progress)

    raise ValueError("ZIP contains no recognized Unity/Unreal project")


def _find_files_by_ext(directory: str, extensions: tuple) -> list:
    """Find all files with given extensions recursively."""
    found = []
    for root, dirs, files in os.walk(directory):
        for f in files:
            if any(f.endswith(ext) for ext in extensions):
                found.append(os.path.join(root, f))
    return found
