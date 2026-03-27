#!/usr/bin/env python3
"""
Unreal Material → common material.json converter for rverter.
Maps UE material properties and texture naming conventions to the same
CommonMaterial format used by the Unity pipeline.
"""
import json, os, re, sys
from dataclasses import dataclass, field, asdict
from typing import Optional

# UE texture naming conventions → PBR slot mapping
TEXTURE_SLOT_PATTERNS = [
    # BaseColor / Albedo / Diffuse
    (r'_(?:BC|BaseColor|Albedo|Diffuse|D)$', 'baseColorTexture'),
    (r'_(?:BC|BaseColor|Albedo|Diffuse|D)_', 'baseColorTexture'),
    # Normal
    (r'_(?:N|Normal|Nrm|NRM)$', 'normalTexture'),
    (r'_(?:N|Normal|Nrm|NRM)_', 'normalTexture'),
    # AORM (packed: AO, Roughness, Metallic in RGB channels)
    (r'_(?:AORM|ORM|ARM|RMA)$', 'occlusionRoughnessMetallic'),
    (r'_(?:AORM|ORM|ARM|RMA)_', 'occlusionRoughnessMetallic'),
    # Roughness
    (r'_(?:R|Roughness|Rough)$', 'roughnessTexture'),
    # Metallic
    (r'_(?:M|Metallic|Metal)$', 'metallicTexture'),
    # Metallic+Smoothness+Roughness packed
    (r'_(?:MSR|MRS)_(?:MSK)?$', 'metallicSmoothnessRoughness'),
    (r'_(?:MSR|MRS)_', 'metallicSmoothnessRoughness'),
    # AO / Occlusion
    (r'_(?:AO|Occlusion|Occ)$', 'occlusionTexture'),
    # Emissive
    (r'_(?:E|Emissive|Emit|Glow)$', 'emissiveTexture'),
    # Opacity / Alpha / Mask
    (r'_(?:Alpha|Opacity|Mask|A)$', 'alphaTexture'),
    (r'_(?:ASAOPMASK|OpacityMask)_', 'alphaTexture'),
    # Detail Normal
    (r'_(?:Detail_N|DetailNormal)$', 'detailNormalTexture'),
    # Displacement / Height
    (r'_(?:H|Height|Displacement|Disp)$', 'heightTexture'),
    # Subsurface
    (r'_(?:SSS|Subsurface|Thickness|Translucency)$', 'subsurfaceTexture'),
    # ID / Color Mask (for tinting/variation)
    (r'_(?:ID|ColorMask|Tint)$', 'colorMaskTexture'),
    # Specular
    (r'_(?:S|Spec|Specular)$', 'specularTexture'),
    # Clear Coat
    (r'_(?:CC|ClearCoat)$', 'clearCoatTexture'),
    # Anisotropy direction
    (r'_(?:Aniso|Direction|Flow)$', 'anisotropyTexture'),
    # Bent Normal
    (r'_(?:BN|BentNormal)$', 'bentNormalTexture'),
    # Tan/Skin tint
    (r'_(?:Tan|SkinTint)$', 'skinTintTexture'),
]


def classify_texture(tex_name: str) -> str:
    """Classify a texture by its name suffix into a PBR slot."""
    for pattern, slot in TEXTURE_SLOT_PATTERNS:
        if re.search(pattern, tex_name, re.IGNORECASE):
            return slot
    return "unknown"


def convert_material(mat_info: dict, all_textures: dict) -> dict:
    """Convert a single Unreal material to CommonMaterial format."""
    params = mat_info.get("params", {})
    refs = mat_info.get("references", [])
    mat_type = mat_info.get("type", "material")

    # Classify textures by their slot
    texture_slots = {}
    for tex_ref in params.get("texture_refs", []):
        tex_name = tex_ref["name"].split("/")[-1]
        slot = classify_texture(tex_name)
        # Resolve to file path
        tex_game_path = None
        for r in refs:
            if tex_name in r:
                tex_game_path = r
                break
        texture_slots[slot] = {
            "name": tex_name,
            "game_path": tex_game_path,
            "file": all_textures.get(tex_game_path, {}).get("file") if tex_game_path else None,
        }

    # Build PBR properties from texture slots and property names
    prop_names = set(params.get("property_names", []))
    scalars = params.get("scalars", {})

    # Base color
    base_color = [0.8, 0.8, 0.8, 1.0]  # default gray
    base_tex = texture_slots.get("baseColorTexture", {}).get("name")

    # Metallic/Roughness
    metallic = scalars.get("Metallic", 0.0)
    roughness = scalars.get("Roughness", 0.5)

    # Check for packed AORM texture
    has_aorm = "occlusionRoughnessMetallic" in texture_slots
    mr_tex = None
    ao_tex = None
    if has_aorm:
        mr_tex = texture_slots["occlusionRoughnessMetallic"]["name"]
        ao_tex = mr_tex  # AO is in same texture (R channel)
    else:
        mr_tex = texture_slots.get("metallicTexture", texture_slots.get("roughnessTexture", {})).get("name")
        ao_tex = texture_slots.get("occlusionTexture", {}).get("name")

    normal_tex = texture_slots.get("normalTexture", {}).get("name")
    emissive_tex = texture_slots.get("emissiveTexture", {}).get("name")

    # Detect alpha mode
    alpha_mode = "OPAQUE"
    if "OpacityMaskClipValue" in prop_names or "OpacityMask" in prop_names:
        alpha_mode = "MASK"
    elif "Opacity" in prop_names:
        alpha_mode = "BLEND"

    alpha_cutoff = scalars.get("OpacityMaskClipValue", 0.5)

    # Detect shader complexity
    is_custom = False
    shader_name = "UE5/Lit"
    confidence = 0.85

    if any(kw in prop_names for kw in ("Subsurface", "SubsurfaceColor")):
        shader_name = "UE5/Subsurface"
        confidence = 0.7
    elif any(kw in prop_names for kw in ("ClearCoat", "ClearCoatRoughness")):
        shader_name = "UE5/ClearCoat"
        confidence = 0.75
    elif any(kw in prop_names for kw in ("Anisotropy",)):
        shader_name = "UE5/Anisotropic"
        confidence = 0.6
        is_custom = True

    # Special materials (hair, eyes, skin)
    parent = params.get("parent_material", "")
    if parent:
        parent_name = parent.split("/")[-1]
        if "Hair" in parent_name or "Hair" in str(prop_names):
            shader_name = "UE5/Hair"
            confidence = 0.4
            is_custom = True
        elif "Skin" in parent_name or "Skin" in str(prop_names):
            shader_name = "UE5/Skin"
            confidence = 0.5
            is_custom = True
        elif "Eye" in parent_name:
            shader_name = "UE5/Eye"
            confidence = 0.3
            is_custom = True

    # Build extended properties
    extended = {}
    if any(kw in prop_names for kw in ("Subsurface", "SubsurfaceColor")):
        extended["subsurface"] = {
            "mask": scalars.get("SubsurfaceMask"),
            "thickness": scalars.get("Thickness"),
            "transmittanceColor": None,
        }
    if any(kw in prop_names for kw in ("ClearCoat", "ClearCoatRoughness")):
        extended["clearCoat"] = {
            "mask": scalars.get("ClearCoat"),
            "smoothness": scalars.get("ClearCoatRoughness"),
        }

    # Build the common material format
    material = {
        "version": "1.0",
        "name": mat_info.get("name", "Unknown"),
        "source": {
            "engine": "unreal",
            "shader": shader_name,
            "shaderFile": None,
            "renderPipeline": "UE5",
            "conversionConfidence": confidence,
            "hasCustomShader": is_custom,
        },
        "pbr": {
            "baseColor": base_color,
            "baseColorTexture": base_tex,
            "metallic": metallic,
            "roughness": roughness,
            "metallicRoughnessTexture": mr_tex,
            "normalTexture": normal_tex,
            "normalScale": scalars.get("NormalStrength", scalars.get("Normal Strength", 1.0)),
            "occlusionTexture": ao_tex,
            "occlusionStrength": 1.0,
            "emissiveColor": [0, 0, 0],
            "emissiveTexture": emissive_tex,
            "alphaMode": alpha_mode,
            "alphaCutoff": alpha_cutoff,
            "doubleSided": False,
        },
        "extended": extended,
        "rawProperties": {
            "floats": scalars,
            "colors": {},
            "textures": {slot: info["name"] for slot, info in texture_slots.items()},
        },
        "textureSlots": {
            slot: {
                "name": info["name"],
                "gamePath": info.get("game_path"),
                "file": info.get("file"),
                "pbrMapping": slot,
            }
            for slot, info in texture_slots.items()
        },
        "parentMaterial": params.get("parent_material"),
    }

    return material


def convert_project(project_data: dict, output_dir: str) -> dict:
    """Convert all materials in a parsed Unreal project to common format."""
    os.makedirs(output_dir, exist_ok=True)

    results = {
        "materials": {},
        "meshGraph": {},
        "stats": {
            "totalMaterials": 0,
            "totalMeshes": 0,
            "totalTextures": 0,
            "avgConfidence": 0,
            "customShaders": 0,
        },
    }

    all_textures = project_data.get("textures", {})
    confidences = []

    # Convert materials
    for game_path, mat_info in project_data.get("materials", {}).items():
        mat_name = game_path.split("/")[-1]
        mat_info["name"] = mat_name

        material = convert_material(mat_info, all_textures)
        results["materials"][game_path] = material
        confidences.append(material["source"]["conversionConfidence"])
        if material["source"]["hasCustomShader"]:
            results["stats"]["customShaders"] += 1

        # Write individual material.json
        mat_dir = os.path.join(output_dir, "materials", mat_name)
        os.makedirs(mat_dir, exist_ok=True)
        with open(os.path.join(mat_dir, "material.json"), "w") as f:
            json.dump(material, f, indent=2)

    # Build mesh → material graph
    for game_path, mesh_info in project_data.get("meshes", {}).items():
        mesh_name = game_path.split("/")[-1]
        mat_names = []
        for mat_ref in mesh_info.get("materials", []):
            mat_name = mat_ref.split("/")[-1]
            mat_names.append(mat_name)
        results["meshGraph"][mesh_name] = {
            "type": mesh_info["type"],
            "materials": mat_names,
            "gamePath": game_path,
        }

    # Stats
    results["stats"]["totalMaterials"] = len(results["materials"])
    results["stats"]["totalMeshes"] = len(project_data.get("meshes", {}))
    results["stats"]["totalTextures"] = len(all_textures)
    results["stats"]["avgConfidence"] = round(
        sum(confidences) / len(confidences) if confidences else 0, 2
    )

    # Write project manifest
    manifest = {
        "version": "1.0",
        "engine": "unreal",
        "stats": results["stats"],
        "meshGraph": results["meshGraph"],
        "materialIndex": {
            gp.split("/")[-1]: {
                "shader": m["source"]["shader"],
                "confidence": m["source"]["conversionConfidence"],
                "textures": list(m["textureSlots"].keys()),
            }
            for gp, m in results["materials"].items()
        },
    }
    with open(os.path.join(output_dir, "manifest.json"), "w") as f:
        json.dump(manifest, f, indent=2)

    return results


if __name__ == "__main__":
    if len(sys.argv) < 3:
        print("Usage: unreal_material_converter.py <project.json> <output_dir>", file=sys.stderr)
        sys.exit(1)

    with open(sys.argv[1]) as f:
        project = json.load(f)

    results = convert_project(project, sys.argv[2])
    print(json.dumps(results["stats"], indent=2))
