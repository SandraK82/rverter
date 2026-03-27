"""
UE5 Editor Batch Export Script for rverter.

Run this from within the Unreal Editor Python console:
  1. Open the .uproject in UE5 Editor
  2. Window > Developer Tools > Output Log
  3. Change dropdown to "Python"
  4. Paste the content or run: exec(open('/path/to/ue5_batch_export.py').read())

Exports ALL meshes (FBX), textures (TGA), material info (JSON),
and animations (FBX) to a folder next to the project.
Then drag that folder into rverter.app for conversion.
"""

import unreal
import os
import json


OUTPUT_DIR = os.path.join(
    os.path.dirname(unreal.Paths.project_dir().rstrip("/")),
    os.path.basename(unreal.Paths.project_dir().rstrip("/")) + "_rverter_export"
)

EXPORT_MESHES = True
EXPORT_TEXTURES = True
EXPORT_MATERIALS = True
EXPORT_ANIMATIONS = True


def ensure_dir(path):
    if not os.path.exists(path):
        os.makedirs(path)


def export_assets_by_class(class_path, class_name, output_subdir, extension, exporter_class=None):
    """Generic asset export via AssetExportTask."""
    out_dir = os.path.join(OUTPUT_DIR, output_subdir)
    ensure_dir(out_dir)

    registry = unreal.AssetRegistryHelpers.get_asset_registry()
    top_level = unreal.TopLevelAssetPath(class_path, class_name)
    assets = registry.get_assets_by_class(top_level, True)
    exported = 0

    for asset_data in assets:
        asset_path = str(asset_data.package_name)
        asset_name = str(asset_data.asset_name)

        obj = unreal.EditorAssetLibrary.load_asset(asset_path + "." + asset_name)
        if not obj:
            continue

        out_file = os.path.join(out_dir, asset_name + extension)

        task = unreal.AssetExportTask()
        task.object = obj
        task.filename = out_file
        task.automated = True
        task.prompt = False
        task.replace_identical = True
        if exporter_class:
            task.exporter = exporter_class()

        if unreal.Exporter.run_asset_export_task(task):
            exported += 1

    unreal.log(f"[rverter] Exported {exported} {class_name} to {out_dir}")
    return exported


def export_material_info():
    """Export material instance parameters as JSON in rverter common format."""
    mat_dir = os.path.join(OUTPUT_DIR, "materials")
    ensure_dir(mat_dir)

    registry = unreal.AssetRegistryHelpers.get_asset_registry()
    top_level = unreal.TopLevelAssetPath("/Script/Engine", "MaterialInstanceConstant")
    assets = registry.get_assets_by_class(top_level, True)
    exported = 0

    for asset_data in assets:
        asset_path = str(asset_data.package_name)
        asset_name = str(asset_data.asset_name)

        mat = unreal.EditorAssetLibrary.load_asset(asset_path + "." + asset_name)
        if not mat:
            continue

        mat_info = {
            "version": "1.0",
            "name": asset_name,
            "source": {
                "engine": "unreal",
                "shader": "UE5/Lit",
                "renderPipeline": "UE5",
                "conversionConfidence": 0.9,
                "hasCustomShader": False,
            },
            "pbr": {},
            "rawProperties": {"scalars": {}, "vectors": {}, "textures": {}},
        }

        # Scalar parameters
        try:
            scalar_names = unreal.MaterialEditingLibrary.get_scalar_parameter_names(mat)
            for name in scalar_names:
                value = unreal.MaterialEditingLibrary.get_material_instance_scalar_parameter_value(mat, name)
                mat_info["rawProperties"]["scalars"][str(name)] = float(value)
        except Exception:
            pass

        # Vector parameters
        try:
            vector_names = unreal.MaterialEditingLibrary.get_vector_parameter_names(mat)
            for name in vector_names:
                value = unreal.MaterialEditingLibrary.get_material_instance_vector_parameter_value(mat, name)
                mat_info["rawProperties"]["vectors"][str(name)] = [value.r, value.g, value.b, value.a]
        except Exception:
            pass

        # Texture parameters
        try:
            texture_names = unreal.MaterialEditingLibrary.get_texture_parameter_names(mat)
            for name in texture_names:
                tex = unreal.MaterialEditingLibrary.get_material_instance_texture_parameter_value(mat, name)
                if tex:
                    mat_info["rawProperties"]["textures"][str(name)] = str(tex.get_name())
        except Exception:
            pass

        # Map to PBR
        s = mat_info["rawProperties"]["scalars"]
        v = mat_info["rawProperties"]["vectors"]
        t = mat_info["rawProperties"]["textures"]

        mat_info["pbr"] = {
            "baseColor": v.get("BaseColor", v.get("Base Color", [0.8, 0.8, 0.8, 1.0])),
            "baseColorTexture": t.get("BaseColor", t.get("Base Color Map", t.get("Albedo"))),
            "metallic": s.get("Metallic", 0.0),
            "roughness": s.get("Roughness", 0.5),
            "normalTexture": t.get("Normal", t.get("Normal Map")),
            "normalScale": s.get("Normal Strength", 1.0),
            "occlusionTexture": t.get("AO", t.get("Occlusion")),
            "occlusionStrength": s.get("AO Strength", 1.0),
            "emissiveColor": v.get("Emissive Color", [0, 0, 0, 1])[:3],
            "emissiveTexture": t.get("Emissive", t.get("Emissive Color Map")),
            "alphaMode": "MASK" if s.get("OpacityMaskClipValue") else "OPAQUE",
            "alphaCutoff": s.get("OpacityMaskClipValue", 0.5),
            "doubleSided": False,
        }

        mat_out = os.path.join(mat_dir, asset_name)
        ensure_dir(mat_out)
        with open(os.path.join(mat_out, "material.json"), "w") as f:
            json.dump(mat_info, f, indent=2, default=str)
        exported += 1

    unreal.log(f"[rverter] Exported {exported} material definitions to {mat_dir}")
    return exported


def main():
    unreal.log(f"[rverter] Batch export starting -> {OUTPUT_DIR}")
    ensure_dir(OUTPUT_DIR)

    stats = {}

    if EXPORT_MESHES:
        stats["static_meshes"] = export_assets_by_class(
            "/Script/Engine", "StaticMesh", "meshes/static", ".fbx")
        stats["skeletal_meshes"] = export_assets_by_class(
            "/Script/Engine", "SkeletalMesh", "meshes/skeletal", ".fbx")

    if EXPORT_TEXTURES:
        stats["textures"] = export_assets_by_class(
            "/Script/Engine", "Texture2D", "textures", ".tga")

    if EXPORT_MATERIALS:
        stats["materials"] = export_material_info()

    if EXPORT_ANIMATIONS:
        stats["animations"] = export_assets_by_class(
            "/Script/Engine", "AnimSequence", "animations", ".fbx")

    manifest = {
        "version": "1.0",
        "tool": "rverter/ue5_batch_export",
        "project": str(unreal.Paths.project_dir()),
        "stats": stats,
    }
    with open(os.path.join(OUTPUT_DIR, "export_manifest.json"), "w") as f:
        json.dump(manifest, f, indent=2)

    total = sum(stats.values())
    unreal.log(f"[rverter] Done! {total} assets -> {OUTPUT_DIR}")
    unreal.log(f"[rverter] Now drag the export folder into rverter.app")


main()
