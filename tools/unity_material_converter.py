#!/usr/bin/env python3
"""
Unity .mat → Common Material JSON converter for rverter.
Reads Unity material YAML files and produces engine-agnostic material descriptions.
"""
import re, json, sys, os
from typing import Optional


def parse_unity_material(path: str) -> Optional[dict]:
    """Parse a Unity .mat YAML file into structured material data."""
    text = open(path, errors='replace').read()
    name = os.path.basename(path).replace('.mat', '')

    mat = {
        'name': name,
        'source': 'unity_material',
        'shader': '',
        'textures': {},
        'scalars': {},
        'vectors': {},
    }

    # Extract shader name
    m = re.search(r'm_Shader:\s*\{fileID:\s*\d+,\s*guid:\s*([0-9a-f]+)', text)
    if m:
        mat['shader_guid'] = m.group(1)

    m = re.search(r'm_ShaderKeywords:\s*(.+)', text)
    if m:
        mat['shader_keywords'] = m.group(1).strip()

    # Extract texture properties: _MainTex, _BumpMap, _MetallicGlossMap, _EmissionMap, etc.
    # Format: - _MainTex:\n        m_Texture: {fileID: 0, guid: ..., type: 2}
    for tm in re.finditer(
        r'-\s+(\w+):\s*\n\s+m_Texture:\s*\{fileID:\s*(\d+),\s*guid:\s*([0-9a-f]*)',
        text
    ):
        prop_name, file_id, guid = tm.group(1), tm.group(2), tm.group(3)
        if guid and guid != '0' * 32:
            slot = _map_texture_slot(prop_name)
            mat['textures'][slot] = {
                'unity_name': prop_name,
                'guid': guid,
            }

    # Extract float properties: _Metallic, _Glossiness, _BumpScale, _Cutoff, etc.
    for fm in re.finditer(r'-\s+(\w+):\s+([-\d.]+)\s*$', text, re.MULTILINE):
        prop_name, value = fm.group(1), fm.group(2)
        try:
            fval = float(value)
            slot = _map_scalar_slot(prop_name)
            mat['scalars'][slot] = fval
        except ValueError:
            pass

    # Extract color properties: _Color, _EmissionColor, etc.
    for cm in re.finditer(
        r'-\s+(\w+):\s*\{r:\s*([\d.]+),\s*g:\s*([\d.]+),\s*b:\s*([\d.]+),\s*a:\s*([\d.]+)\}',
        text
    ):
        prop_name = cm.group(1)
        r, g, b, a = float(cm.group(2)), float(cm.group(3)), float(cm.group(4)), float(cm.group(5))
        slot = _map_color_slot(prop_name)
        mat['vectors'][slot] = [r, g, b, a]

    return mat


def _map_texture_slot(unity_name: str) -> str:
    """Map Unity texture property name to common PBR slot."""
    mapping = {
        '_MainTex': 'BaseColor',
        '_BumpMap': 'Normal',
        '_MetallicGlossMap': 'MetallicRoughness',
        '_EmissionMap': 'Emission',
        '_OcclusionMap': 'AO',
        '_DetailAlbedoMap': 'DetailAlbedo',
        '_DetailNormalMap': 'DetailNormal',
        '_ParallaxMap': 'Height',
        '_SpecGlossMap': 'SpecularGloss',
        '_Albedo_Map': 'BaseColor',
        '_Normal_Map': 'Normal',
        '_Emission_Map': 'Emission',
    }
    return mapping.get(unity_name, unity_name.strip('_'))


def _map_scalar_slot(unity_name: str) -> str:
    """Map Unity float property name to common PBR slot."""
    mapping = {
        '_Metallic': 'Metallic',
        '_Glossiness': 'Smoothness',
        '_Smoothness': 'Smoothness',
        '_BumpScale': 'NormalScale',
        '_Cutoff': 'AlphaClip',
        '_GlossMapScale': 'SmoothnessScale',
        '_OcclusionStrength': 'AOStrength',
        '_DetailNormalMapScale': 'DetailNormalScale',
        '_EmissionStrength': 'EmissionStrength',
    }
    return mapping.get(unity_name, unity_name.strip('_'))


def _map_color_slot(unity_name: str) -> str:
    """Map Unity color property name to common PBR slot."""
    mapping = {
        '_Color': 'BaseColor',
        '_EmissionColor': 'EmissionColor',
        '_SpecColor': 'SpecularColor',
    }
    return mapping.get(unity_name, unity_name.strip('_'))


def convert_material(path: str, output_dir: str) -> Optional[dict]:
    """Convert a Unity .mat file to common material JSON."""
    mat = parse_unity_material(path)
    if not mat:
        return None

    os.makedirs(output_dir, exist_ok=True)
    out_path = os.path.join(output_dir, mat['name'] + '.material.json')
    with open(out_path, 'w') as f:
        json.dump(mat, f, indent=2)

    return {
        'name': mat['name'],
        'textures': len(mat['textures']),
        'scalars': len(mat['scalars']),
        'vectors': len(mat['vectors']),
        'output': out_path,
    }


def convert_all_materials(mat_dir: str, output_dir: str) -> dict:
    """Batch convert all .mat files."""
    os.makedirs(output_dir, exist_ok=True)
    results = {'converted': 0, 'failed': 0, 'materials': {}}

    for f in sorted(os.listdir(mat_dir)):
        if not f.endswith('.mat'):
            continue
        path = os.path.join(mat_dir, f)
        try:
            info = convert_material(path, output_dir)
            if info:
                results['converted'] += 1
                results['materials'][info['name']] = info
                print(f'  OK: {info["name"]} ({info["textures"]}t {info["scalars"]}s {info["vectors"]}v)')
        except Exception as e:
            results['failed'] += 1
            print(f'  FAIL: {f} ({e})')

    return results


if __name__ == '__main__':
    if len(sys.argv) < 3:
        print('Usage:', file=sys.stderr)
        print('  unity_material_converter.py <file.mat> <output_dir>', file=sys.stderr)
        print('  unity_material_converter.py --batch <mat_dir> <output_dir>', file=sys.stderr)
        sys.exit(1)

    if sys.argv[1] == '--batch':
        results = convert_all_materials(sys.argv[2], sys.argv[3])
        print(json.dumps({k: v for k, v in results.items() if k != 'materials'}, indent=2))
    else:
        info = convert_material(sys.argv[1], sys.argv[2])
        if info:
            print(json.dumps(info, indent=2))
