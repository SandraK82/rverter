#!/usr/bin/env python3
"""
UE Material Graph → GLSL transpiler for rverter.
Reads MaterialExpression nodes from UE5 .uasset files and generates
GLSL fragment shader + params.json.
"""
import struct, json, sys, os
from typing import Optional

sys.path.insert(0, os.path.dirname(__file__))
from uasset_parser import UAssetReader
from uasset_extractor import PropertyReader


# Expression type → GLSL code template
EXPR_TO_GLSL = {
    "Multiply": "{a} * {b}",
    "Add": "{a} + {b}",
    "Subtract": "{a} - {b}",
    "Divide": "{a} / {b}",
    "Power": "pow({a}, {b})",
    "Abs": "abs({a})",
    "Saturate": "clamp({a}, 0.0, 1.0)",
    "OneMinus": "(1.0 - {a})",
    "LinearInterpolate": "mix({a}, {b}, {alpha})",
    "Normalize": "normalize({a})",
    "DotProduct": "dot({a}, {b})",
    "CrossProduct": "cross({a}, {b})",
    "SquareRoot": "sqrt({a})",
    "Floor": "floor({a})",
    "Ceil": "ceil({a})",
    "Frac": "fract({a})",
    "Clamp": "clamp({a}, {min}, {max})",
    "Min": "min({a}, {b})",
    "Max": "max({a}, {b})",
    "Sine": "sin({a})",
    "Cosine": "cos({a})",
    "AppendVector": "vec4({a}, {b})",
    "ComponentMask": "{a}",  # with swizzle
    "ChannelMaskParameter": "{a}",
    "TextureCoordinate": "v_TexCoord",
    "Time": "u_Time.x",
    "WorldPosition": "v_WorldPos",
    "VertexNormalWS": "v_WorldNormal",
    "CameraPositionWS": "u_CameraPos",
    "Fresnel": "pow(1.0 - max(dot(v_WorldNormal, normalize(u_CameraPos - v_WorldPos)), 0.0), {exponent})",
    "DepthFade": "1.0",  # approximation
    "Reroute": "{input}",
    "StaticSwitch": "({value} > 0.5 ? {a} : {b})",
    "StaticSwitchParameter": "({value} > 0.5 ? {a} : {b})",
    "If": "({a} > {b} ? {greater} : {less})",
    "Comment": None,  # skip
}


def extract_material_graph(uasset_path: str):
    """Extract the complete Material Expression graph from a .uasset."""
    reader = UAssetReader(uasset_path)
    result = reader.parse()
    if not result:
        return None

    data = reader.data
    name = os.path.basename(uasset_path).replace('.uasset', '')

    # Parse all MaterialExpression exports
    nodes = {}
    textures = {}
    parameters = {"scalars": {}, "vectors": {}, "textures": {}, "bools": {}}

    for i, exp in enumerate(reader._exports):
        cn = exp.get("class_name", "")
        if "MaterialExpression" not in cn:
            continue
        if exp["serial_size"] <= 0 or exp["serial_offset"] <= 0:
            continue
        if exp["serial_offset"] + exp["serial_size"] > len(data):
            continue

        chunk = data[exp["serial_offset"]:exp["serial_offset"] + exp["serial_size"]]
        try:
            pr = PropertyReader(chunk, reader._names, reader._imports, reader._exports)
            props = pr.read_properties()
        except Exception:
            props = {}

        node_type = cn.replace("MaterialExpression", "")
        node_name = exp["object_name"]

        node = {
            "type": node_type,
            "name": node_name,
            "export_idx": i,
        }

        # Extract key properties
        for k, v in props.items():
            val = v.get("value") if isinstance(v, dict) else v
            if k in ("MaterialExpressionEditorX", "MaterialExpressionEditorY",
                     "MaterialExpressionGuid", "Material"):
                continue
            node[k] = val

        nodes[i] = node

        # Collect parameters
        if "ScalarParameter" in node_type:
            pname = node.get("ParameterName", f"scalar_{i}")
            pval = node.get("DefaultValue", 0.0)
            if isinstance(pval, dict):
                pval = pval.get("value", 0.0)
            parameters["scalars"][pname] = pval

        elif "VectorParameter" in node_type:
            pname = node.get("ParameterName", f"vector_{i}")
            pval = node.get("DefaultValue", [0, 0, 0, 1])
            parameters["vectors"][pname] = pval

        elif "TextureObjectParameter" in node_type or "TextureSampleParameter" in node_type:
            pname = node.get("ParameterName", f"texture_{i}")
            tex = node.get("Texture", None)
            parameters["textures"][pname] = tex
            textures[i] = pname

        elif "StaticBoolParameter" in node_type:
            pname = node.get("ParameterName", f"bool_{i}")
            pval = node.get("DefaultValue", False)
            parameters["bools"][pname] = pval

        elif "Constant" in node_type and "Vector" not in node_type:
            node["glsl_value"] = str(node.get("R", 0.0))

        elif "Constant3Vector" in node_type:
            c = node.get("Constant", [0, 0, 0])
            if isinstance(c, list) and len(c) >= 3:
                node["glsl_value"] = f"vec3({c[0]:.4f}, {c[1]:.4f}, {c[2]:.4f})"

    return {
        "name": name,
        "nodes": nodes,
        "parameters": parameters,
        "textures": textures,
    }


def generate_glsl(graph: dict, output_dir: str = None):
    """Generate GLSL fragment shader from material graph."""
    name = graph["name"]
    nodes = graph["nodes"]
    params = graph["parameters"]

    # Build uniform declarations
    uniforms = ["// Material uniforms"]
    for pname, pval in params["scalars"].items():
        safe = pname.replace(" ", "_").replace("-", "_")
        uniforms.append(f"uniform float u_{safe}; // default: {pval}")
    for pname, pval in params["vectors"].items():
        safe = pname.replace(" ", "_").replace("-", "_")
        if isinstance(pval, list) and len(pval) >= 4:
            uniforms.append(f"uniform vec4 u_{safe}; // default: vec4({pval[0]:.3f},{pval[1]:.3f},{pval[2]:.3f},{pval[3]:.3f})")
        else:
            uniforms.append(f"uniform vec4 u_{safe};")
    for pname, tex in params["textures"].items():
        safe = pname.replace(" ", "_").replace("-", "_")
        uniforms.append(f"uniform sampler2D u_{safe}; // {tex}")
    for pname, pval in params["bools"].items():
        safe = pname.replace(" ", "_").replace("-", "_")
        uniforms.append(f"uniform float u_{safe}; // bool, default: {1.0 if pval else 0.0}")

    # Build node GLSL expressions
    node_glsl = {}
    for idx, node in nodes.items():
        ntype = node["type"]
        if ntype == "Comment":
            continue

        if ntype in ("ScalarParameter", "ScalarParameterFromCollection"):
            pname = node.get("ParameterName", f"scalar_{idx}")
            safe = pname.replace(" ", "_").replace("-", "_")
            node_glsl[idx] = f"u_{safe}"

        elif "VectorParameter" in ntype:
            pname = node.get("ParameterName", f"vector_{idx}")
            safe = pname.replace(" ", "_").replace("-", "_")
            node_glsl[idx] = f"u_{safe}"

        elif "TextureObjectParameter" in ntype or "TextureSampleParameter" in ntype:
            pname = node.get("ParameterName", f"texture_{idx}")
            safe = pname.replace(" ", "_").replace("-", "_")
            node_glsl[idx] = f"texture(u_{safe}, v_TexCoord)"

        elif "StaticBoolParameter" in ntype:
            pname = node.get("ParameterName", f"bool_{idx}")
            safe = pname.replace(" ", "_").replace("-", "_")
            node_glsl[idx] = f"u_{safe}"

        elif ntype == "Constant":
            node_glsl[idx] = node.get("glsl_value", "0.0")

        elif ntype == "Constant3Vector":
            node_glsl[idx] = node.get("glsl_value", "vec3(0.0)")

        elif ntype == "TextureCoordinate":
            node_glsl[idx] = "v_TexCoord"

        elif ntype in ("Reroute",):
            node_glsl[idx] = f"node_{idx}_input"

        elif ntype in EXPR_TO_GLSL and EXPR_TO_GLSL[ntype]:
            template = EXPR_TO_GLSL[ntype]
            node_glsl[idx] = template.replace("{a}", f"node_{idx}_a").replace("{b}", f"node_{idx}_b").replace("{alpha}", f"node_{idx}_alpha")

        elif "MaterialFunctionCall" in ntype:
            func = node.get("MaterialFunction", "unknown")
            node_glsl[idx] = f"/* MaterialFunction: {func} */ vec4(0.5)"

        else:
            node_glsl[idx] = f"/* {ntype} */ vec4(0.0)"

    # Generate fragment shader
    frag = f"""#version 330 core
// Auto-generated from UE5 Material: {name}
// {len(nodes)} expression nodes, {len(params['scalars'])} scalar params,
// {len(params['vectors'])} vector params, {len(params['textures'])} textures

in vec3 v_WorldPos;
in vec3 v_WorldNormal;
in vec2 v_TexCoord;

out vec4 FragColor;

// Built-in uniforms
uniform vec4 u_Time;
uniform vec3 u_CameraPos;
uniform vec3 u_LightPos;
uniform vec4 u_LightColor;

{chr(10).join(uniforms)}

void main() {{
    // Material graph evaluation
"""

    # Add node computations
    for idx, glsl in sorted(node_glsl.items()):
        ntype = nodes[idx]["type"]
        nname = nodes[idx]["name"]
        if ntype == "Comment":
            continue
        frag += f"    // [{idx}] {ntype}: {nname}\n"
        frag += f"    vec4 node_{idx} = vec4({glsl});\n\n"

    # Material outputs (approximation — proper graph traversal would resolve connections)
    frag += """
    // Material outputs (approximate — connections not fully resolved)
    vec3 baseColor = vec3(0.8);
    float metallic = 0.0;
    float roughness = 0.5;
    vec3 normal = v_WorldNormal;
    vec3 emissive = vec3(0.0);

    // Simple PBR lighting
    vec3 N = normalize(normal);
    vec3 V = normalize(u_CameraPos - v_WorldPos);
    vec3 L = normalize(u_LightPos - v_WorldPos);
    float NdotL = max(dot(N, L), 0.0);

    vec3 diffuse = baseColor * NdotL * u_LightColor.rgb;
    vec3 ambient = baseColor * 0.15;
    vec3 color = ambient + diffuse + emissive;

    FragColor = vec4(color, 1.0);
}
"""

    result = {
        "name": name,
        "fragment_shader": frag,
        "parameters": params,
        "node_count": len(nodes),
    }

    if output_dir:
        os.makedirs(output_dir, exist_ok=True)
        # Write GLSL
        with open(os.path.join(output_dir, "fragment.glsl"), "w") as f:
            f.write(frag)
        # Write params
        with open(os.path.join(output_dir, "params.json"), "w") as f:
            json.dump(params, f, indent=2, default=str)
        # Write graph description
        graph_desc = {
            "material": name,
            "nodes": {str(k): {"type": v["type"], "name": v["name"]}
                     for k, v in nodes.items() if v["type"] != "Comment"},
        }
        with open(os.path.join(output_dir, "graph.json"), "w") as f:
            json.dump(graph_desc, f, indent=2)

    return result


def generate_mi_glsl(uasset_path: str, output_dir: str = None):
    """Generate GLSL for a MaterialInstance with overridden parameter values."""
    from uasset_extractor import extract_material_values

    name = os.path.basename(uasset_path).replace('.uasset', '')
    vals = extract_material_values(uasset_path)
    if not vals:
        return None

    parent = vals.get("parent", "UE5/Lit")
    params = {
        "scalars": vals.get("scalars", {}),
        "vectors": vals.get("vectors", {}),
        "textures": vals.get("textures", {}),
    }

    # Generate a simple PBR fragment shader with the concrete parameter values
    uniforms = ["// Material Instance parameters (overrides from parent)"]
    for pname, pval in params["scalars"].items():
        safe = pname.replace(" ", "_").replace("-", "_")
        uniforms.append(f"uniform float u_{safe}; // = {pval}")
    for pname, pval in params["vectors"].items():
        safe = pname.replace(" ", "_").replace("-", "_")
        if isinstance(pval, list):
            uniforms.append(f"uniform vec4 u_{safe}; // = vec4({','.join(f'{v:.3f}' for v in pval)})")
        else:
            uniforms.append(f"uniform vec4 u_{safe};")
    for pname, pval in params["textures"].items():
        safe = pname.replace(" ", "_").replace("-", "_")
        uniforms.append(f"uniform sampler2D u_{safe}; // {pval}")

    frag = f"""#version 330 core
// Auto-generated from UE5 MaterialInstance: {name}
// Parent: {parent}
// {len(params['scalars'])} scalar overrides, {len(params['vectors'])} vector overrides, {len(params['textures'])} texture refs

in vec3 v_WorldPos;
in vec3 v_WorldNormal;
in vec2 v_TexCoord;
in vec4 v_ScreenPos;
in mat3 v_TBN;

out vec4 FragColor;

uniform mat4 u_MVP;
uniform mat4 u_Model;
uniform vec4 u_Time;
uniform vec3 u_CameraPos;
uniform vec3 u_LightPos;
uniform vec4 u_LightColor;

{chr(10).join(uniforms)}

void main() {{
    // PBR material from instance parameters
    vec3 baseColor = vec3(0.8);
    float metallic = 0.0;
    float roughness = 0.5;
    vec3 normal = v_WorldNormal;
    vec3 emissive = vec3(0.0);
    float opacity = 1.0;

    // Apply texture samples
"""
    # Add texture sampling for known texture slots
    for pname, pval in params["textures"].items():
        safe = pname.replace(" ", "_").replace("-", "_")
        if any(k in pname.lower() for k in ["albedo", "basecolor", "diffuse", "_bc", "_d"]):
            frag += f"    baseColor = texture(u_{safe}, v_TexCoord).rgb;\n"
        elif any(k in pname.lower() for k in ["normal", "_n"]):
            frag += f"    normal = normalize(v_TBN * (texture(u_{safe}, v_TexCoord).rgb * 2.0 - 1.0));\n"
        elif any(k in pname.lower() for k in ["roughness", "aorm", "_r"]):
            frag += f"    roughness = texture(u_{safe}, v_TexCoord).g; // from AORM green channel\n"
            frag += f"    metallic = texture(u_{safe}, v_TexCoord).b; // from AORM blue channel\n"
        elif any(k in pname.lower() for k in ["emissive", "emission"]):
            frag += f"    emissive = texture(u_{safe}, v_TexCoord).rgb;\n"

    frag += """
    // Simple PBR lighting
    vec3 N = normalize(normal);
    vec3 V = normalize(u_CameraPos - v_WorldPos);
    vec3 L = normalize(u_LightPos - v_WorldPos);
    float NdotL = max(dot(N, L), 0.0);

    vec3 diffuse = baseColor * (1.0 - metallic) * NdotL * u_LightColor.rgb;
    vec3 ambient = baseColor * 0.1;
    vec3 specular = vec3(metallic * pow(max(dot(reflect(-L, N), V), 0.0), mix(8.0, 256.0, 1.0 - roughness)));
    vec3 color = ambient + diffuse + specular + emissive;

    FragColor = vec4(color, opacity);
}
"""

    result = {
        "name": name,
        "parent": parent,
        "fragment_shader": frag,
        "parameters": params,
    }

    if output_dir:
        os.makedirs(output_dir, exist_ok=True)
        with open(os.path.join(output_dir, "fragment.glsl"), "w") as f:
            f.write(frag)
        with open(os.path.join(output_dir, "params.json"), "w") as f:
            json.dump(params, f, indent=2, default=str)

    return result


def convert_all_materials(content_dir: str, output_dir: str):
    """Convert ALL UE materials (master + instances) to GLSL."""
    os.makedirs(output_dir, exist_ok=True)
    results = {"master_converted": 0, "instance_converted": 0, "failed": 0}

    for root, dirs, files in os.walk(content_dir):
        for f in files:
            if not f.endswith('.uasset'):
                continue
            path = os.path.join(root, f)
            name = f.replace('.uasset', '')

            if f.startswith('M_'):
                # Master Material → full graph extraction
                graph = extract_material_graph(path)
                if graph and graph["nodes"]:
                    mat_dir = os.path.join(output_dir, name)
                    result = generate_glsl(graph, mat_dir)
                    if result:
                        results["master_converted"] += 1
                        print(f"  M  {name} ({result['node_count']} nodes, "
                              f"{len(result['parameters']['scalars'])}s "
                              f"{len(result['parameters']['vectors'])}v "
                              f"{len(result['parameters']['textures'])}t)")
                        continue

                # Fallback: generate simple GLSL from property extraction
                result = generate_mi_glsl(path, os.path.join(output_dir, name))
                if result:
                    results["master_converted"] += 1
                    print(f"  M  {name} (simple, parent={result.get('parent', '?')})")
                else:
                    results["failed"] += 1

            elif f.startswith('MI_'):
                # Material Instance → parameter overrides + simple shader
                mat_dir = os.path.join(output_dir, name)
                result = generate_mi_glsl(path, mat_dir)
                if result:
                    results["instance_converted"] += 1
                    p = result["parameters"]
                    print(f"  MI {name} (parent={result.get('parent','?')}, "
                          f"{len(p['scalars'])}s {len(p['vectors'])}v {len(p['textures'])}t)")
                else:
                    results["failed"] += 1

    return results


if __name__ == "__main__":
    if len(sys.argv) < 2:
        print("Usage:", file=sys.stderr)
        print("  ue_material_to_glsl.py <material.uasset> [output_dir]", file=sys.stderr)
        print("  ue_material_to_glsl.py --batch <content_dir> <output_dir>", file=sys.stderr)
        sys.exit(1)

    if sys.argv[1] == "--batch":
        results = convert_all_materials(sys.argv[2], sys.argv[3])
        print(json.dumps(results, indent=2))
    else:
        out = sys.argv[2] if len(sys.argv) > 2 else "/tmp/ue_glsl"
        graph = extract_material_graph(sys.argv[1])
        if graph:
            result = generate_glsl(graph, out)
            print(f"Nodes: {result['node_count']}")
            print(f"Params: {json.dumps(result['parameters'], indent=2, default=str)}")
        else:
            print("Failed to extract material graph")
