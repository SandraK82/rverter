#!/usr/bin/env python3
"""
Unity ShaderGraph → GLSL transpiler for rverter.
Reads .shadergraph files (multi-document JSON) and produces PBR GLSL fragment shaders.
"""
import json, sys, os
from typing import Optional


def parse_shadergraph(path: str) -> dict:
    """Parse a Unity .shadergraph file into structured data."""
    data = open(path).read()

    # Unity ShaderGraph: multiple JSON objects concatenated
    objects = []
    depth = 0
    start = None
    for i, ch in enumerate(data):
        if ch == '{':
            if depth == 0:
                start = i
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0 and start is not None:
                try:
                    objects.append(json.loads(data[start:i + 1]))
                except Exception:
                    pass
                start = None

    # Index by object ID
    by_id = {}
    for obj in objects:
        oid = obj.get('m_ObjectId', '')
        if oid:
            by_id[oid] = obj

    # Find the graph data
    graph = None
    for obj in objects:
        if obj.get('m_Type') == 'UnityEditor.ShaderGraph.GraphData':
            graph = obj
            break

    if not graph:
        return None

    # Collect properties
    properties = []
    for prop_ref in graph.get('m_Properties', []):
        pid = prop_ref.get('m_Id', '')
        prop = by_id.get(pid, {})
        if prop:
            ptype = prop.get('m_Type', '')
            name = prop.get('m_Name', prop.get('m_DisplayName', f'prop_{pid[:8]}'))
            value = prop.get('m_Value', {})
            default_val = prop.get('m_DefaultReferenceName', '')
            properties.append({
                'name': name,
                'type': ptype,
                'value': value,
                'ref_name': default_val,
                'id': pid,
            })

    # Collect nodes
    nodes = []
    for node_ref in graph.get('m_Nodes', []):
        nid = node_ref.get('m_Id', '')
        node = by_id.get(nid, {})
        if node:
            nodes.append(node)

    # Collect edges
    edges = graph.get('m_Edges', [])

    return {
        'properties': properties,
        'nodes': nodes,
        'edges': edges,
        'all_objects': by_id,
        'name': os.path.basename(path).replace('.shadergraph', ''),
    }


def shadergraph_to_glsl(sg: dict) -> str:
    """Convert parsed ShaderGraph to GLSL fragment shader."""
    name = sg['name']
    props = sg['properties']

    # Map property types to GLSL types
    type_map = {
        'Texture2DShaderProperty': 'sampler2D',
        'Vector1ShaderProperty': 'float',
        'ColorShaderProperty': 'vec4',
        'BooleanShaderProperty': 'float',
        'Vector2ShaderProperty': 'vec2',
        'Vector3ShaderProperty': 'vec3',
        'Vector4ShaderProperty': 'vec4',
    }

    # Build GLSL
    lines = [
        f'// {name} — converted from Unity ShaderGraph by rverter',
        '#version 300 es',
        'precision highp float;',
        '',
        '// Inputs',
        'in vec2 v_uv;',
        'in vec3 v_normal;',
        'in vec3 v_worldPos;',
        '',
        '// Outputs (PBR)',
        'out vec4 fragColor;',
        '',
        '// Material properties',
    ]

    # Uniforms from properties
    uniform_names = {}
    for prop in props:
        ptype_parts = prop['type'].split('.')
        ptype_short = ptype_parts[-1] if len(ptype_parts) > 1 else prop['type']
        glsl_type = type_map.get(ptype_short, 'float')
        safe_name = 'u_' + prop['name'].replace(' ', '_').replace('-', '_')
        uniform_names[prop['id']] = safe_name
        lines.append(f'uniform {glsl_type} {safe_name};')

        # Add default value as comment
        val = prop.get('value', {})
        if isinstance(val, dict) and val:
            defaults = ', '.join(f'{k}={v}' for k, v in val.items() if v)
            if defaults:
                lines[-1] += f'  // default: {defaults}'

    lines.append('')

    # Analyze node graph to determine PBR slot connections
    # Find BlockNodes which represent the shader output slots
    block_slots = {}
    for node in sg['nodes']:
        ntype = node.get('m_Type', '')
        if 'BlockNode' in ntype:
            # Block nodes have a descriptor with RegisterName
            desc = node.get('m_SerializedDescriptor', '')
            if desc:
                block_slots[node.get('m_ObjectId', '')] = desc

    # Build a simple PBR shader
    # Identify which properties connect to which PBR slots
    has_albedo_tex = any('Albedo' in p['name'] or 'BaseColor' in p['name'] or 'Color' in p['name']
                         for p in props if 'Texture' in p['type'])
    has_normal_tex = any('Normal' in p['name'] for p in props if 'Texture' in p['type'])
    has_emission_tex = any('Emission' in p['name'] and 'Map' in p['name']
                           for p in props if 'Texture' in p['type'])
    has_metallic = any('Metallic' in p['name'] for p in props if 'Vector1' in p['type'])
    has_smoothness = any('Smoothness' in p['name'] for p in props if 'Vector1' in p['type'])
    has_base_color = any('BaseColor' in p['name'] or 'Color' in p['name']
                         for p in props if 'Color' in p['type'])

    # Generate main function
    lines.append('void main() {')

    # Base color
    if has_albedo_tex:
        tex_name = next(('u_' + p['name'].replace(' ', '_') for p in props
                         if ('Albedo' in p['name'] or 'BaseColor' in p['name']) and 'Texture' in p['type']),
                        'u_Albedo_Map')
        lines.append(f'    vec4 albedo = texture({tex_name}, v_uv);')
    elif has_base_color:
        color_name = next(('u_' + p['name'].replace(' ', '_') for p in props
                           if ('BaseColor' in p['name'] or 'Color' in p['name']) and 'Color' in p['type']),
                          'u_BaseColor')
        lines.append(f'    vec4 albedo = {color_name};')
    else:
        lines.append('    vec4 albedo = vec4(1.0);')

    # Normal mapping
    if has_normal_tex:
        tex_name = next(('u_' + p['name'].replace(' ', '_') for p in props
                         if 'Normal' in p['name'] and 'Texture' in p['type']), 'u_Normal_Map')
        amount_name = next(('u_' + p['name'].replace(' ', '_') for p in props
                            if 'Normal Amount' in p['name']), None)
        lines.append(f'    vec3 normalMap = texture({tex_name}, v_uv).xyz * 2.0 - 1.0;')
        if amount_name:
            lines.append(f'    normalMap.xy *= {amount_name};')
        lines.append('    vec3 N = normalize(v_normal + normalMap);')
    else:
        lines.append('    vec3 N = normalize(v_normal);')

    # Metallic / Smoothness
    if has_metallic:
        met_name = next(('u_' + p['name'].replace(' ', '_') for p in props if 'Metallic' in p['name']), 'u_Metallic')
        lines.append(f'    float metallic = {met_name};')
    else:
        lines.append('    float metallic = 0.0;')

    if has_smoothness:
        sm_name = next(('u_' + p['name'].replace(' ', '_') for p in props if 'Smoothness' in p['name']), 'u_Smoothness')
        lines.append(f'    float roughness = 1.0 - {sm_name};')
    else:
        lines.append('    float roughness = 0.5;')

    # Emission
    if has_emission_tex:
        tex_name = next(('u_' + p['name'].replace(' ', '_') for p in props
                         if 'Emission' in p['name'] and 'Map' in p['name'] and 'Texture' in p['type']),
                        'u_Emission_Map')
        enable_name = next(('u_' + p['name'].replace(' ', '_') for p in props
                            if 'Enable' in p['name'] and 'Emission' in p['name']), None)
        color_name = next(('u_' + p['name'].replace(' ', '_') for p in props
                           if 'Emission' in p['name'] and 'Color' in p['type']), None)
        lines.append(f'    vec3 emission = texture({tex_name}, v_uv).rgb;')
        if color_name:
            lines.append(f'    emission *= {color_name}.rgb;')
        if enable_name:
            lines.append(f'    emission *= {enable_name};')
    else:
        lines.append('    vec3 emission = vec3(0.0);')

    # Simple PBR lighting
    lines.extend([
        '',
        '    // Simple PBR output',
        '    vec3 lightDir = normalize(vec3(1.0, 1.0, 0.5));',
        '    float NdotL = max(dot(N, lightDir), 0.0);',
        '    vec3 diffuse = albedo.rgb * NdotL;',
        '    vec3 ambient = albedo.rgb * 0.15;',
        '    vec3 color = diffuse + ambient + emission;',
        '',
        '    fragColor = vec4(color, albedo.a);',
        '}',
    ])

    return '\n'.join(lines)


def shadergraph_to_params(sg: dict) -> dict:
    """Extract material parameters as common JSON format."""
    props = sg['properties']
    params = {
        'name': sg['name'],
        'source': 'unity_shadergraph',
        'textures': {},
        'scalars': {},
        'vectors': {},
    }

    for prop in props:
        name = prop['name']
        ptype = prop['type']
        val = prop.get('value', {})

        if 'Texture' in ptype:
            params['textures'][name] = val.get('m_Guid', '') if isinstance(val, dict) else ''
        elif 'Vector1' in ptype or 'Boolean' in ptype:
            params['scalars'][name] = float(val) if isinstance(val, (int, float)) else 0.0
        elif 'Color' in ptype:
            if isinstance(val, dict):
                params['vectors'][name] = [val.get('r', 0), val.get('g', 0), val.get('b', 0), val.get('a', 1)]
            else:
                params['vectors'][name] = [1, 1, 1, 1]

    return params


def convert_shadergraph(path: str, output_dir: str) -> Optional[dict]:
    """Convert a .shadergraph file to GLSL + params.json."""
    sg = parse_shadergraph(path)
    if not sg:
        return None

    name = sg['name']
    out = os.path.join(output_dir, name)
    os.makedirs(out, exist_ok=True)

    # Write GLSL
    glsl = shadergraph_to_glsl(sg)
    glsl_path = os.path.join(out, 'fragment.glsl')
    with open(glsl_path, 'w') as f:
        f.write(glsl)

    # Write params
    params = shadergraph_to_params(sg)
    params_path = os.path.join(out, 'params.json')
    with open(params_path, 'w') as f:
        json.dump(params, f, indent=2)

    return {
        'name': name,
        'properties': len(sg['properties']),
        'nodes': len(sg['nodes']),
        'glsl': glsl_path,
        'params': params_path,
    }


def convert_all_shadergraphs(shader_dir: str, output_dir: str) -> dict:
    """Batch convert all .shadergraph files."""
    os.makedirs(output_dir, exist_ok=True)
    results = {'converted': 0, 'failed': 0, 'shaders': {}}

    for f in sorted(os.listdir(shader_dir)):
        if not (f.endswith('.shadergraph') or f.endswith('.shadersubgraph')):
            continue
        path = os.path.join(shader_dir, f)
        try:
            info = convert_shadergraph(path, output_dir)
            if info:
                results['converted'] += 1
                results['shaders'][info['name']] = info
                print(f'  OK: {info["name"]} ({info["properties"]} props, {info["nodes"]} nodes)')
            else:
                results['failed'] += 1
                print(f'  FAIL: {f}')
        except Exception as e:
            results['failed'] += 1
            print(f'  FAIL: {f} ({e})')

    return results


if __name__ == '__main__':
    if len(sys.argv) < 3:
        print('Usage:', file=sys.stderr)
        print('  unity_shadergraph_to_glsl.py <file.shadergraph> <output_dir>', file=sys.stderr)
        print('  unity_shadergraph_to_glsl.py --batch <shader_dir> <output_dir>', file=sys.stderr)
        sys.exit(1)

    if sys.argv[1] == '--batch':
        results = convert_all_shadergraphs(sys.argv[2], sys.argv[3])
        print(json.dumps({k: v for k, v in results.items() if k != 'shaders'}, indent=2))
    else:
        info = convert_shadergraph(sys.argv[1], sys.argv[2])
        if info:
            print(json.dumps(info, indent=2))
        else:
            print('Failed to convert')
