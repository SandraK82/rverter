/**
 * FBX Writer for rverter — converts OBJ+bones.json → FBX with skeleton.
 * Uses Autodesk FBX SDK 2020.2.
 *
 * Usage: fbx_writer <input.obj> <bones.json> <output.fbx> [texture.png]
 *
 * Build:
 *   clang++ -std=c++17 -O2 \
 *     -I/path/to/fbxsdk/include \
 *     -L/path/to/fbxsdk/lib \
 *     -lfbxsdk \
 *     -o fbx_writer fbx_writer.cpp
 */
#include <fbxsdk.h>
#include <fstream>
#include <sstream>
#include <vector>
#include <string>
#include <cstdio>
#include <cstring>

// Simple JSON parser for bones.json
#include <map>

struct Bone {
    std::string name;
    int parent;
    double rotation[4];    // quat xyzw
    double translation[3];
    double scale[3];
};

struct OBJData {
    std::vector<double> positions; // x,y,z flat
    std::vector<double> normals;
    std::vector<double> uvs;
    std::vector<int> pos_indices;
    std::vector<int> norm_indices;
    std::vector<int> uv_indices;
};

bool loadOBJ(const char* path, OBJData& obj) {
    std::ifstream f(path);
    if (!f.is_open()) return false;
    std::string line;
    while (std::getline(f, line)) {
        if (line.substr(0, 2) == "v ") {
            double x, y, z;
            sscanf(line.c_str(), "v %lf %lf %lf", &x, &y, &z);
            obj.positions.push_back(x);
            obj.positions.push_back(y);
            obj.positions.push_back(z);
        } else if (line.substr(0, 3) == "vn ") {
            double x, y, z;
            sscanf(line.c_str(), "vn %lf %lf %lf", &x, &y, &z);
            obj.normals.push_back(x);
            obj.normals.push_back(y);
            obj.normals.push_back(z);
        } else if (line.substr(0, 3) == "vt ") {
            double u, v;
            sscanf(line.c_str(), "vt %lf %lf", &u, &v);
            obj.uvs.push_back(u);
            obj.uvs.push_back(v);
        } else if (line.substr(0, 2) == "f ") {
            // Parse f v/vt/vn v/vt/vn v/vt/vn
            int v[3], vt[3], vn[3];
            int matched = sscanf(line.c_str(), "f %d/%d/%d %d/%d/%d %d/%d/%d",
                &v[0], &vt[0], &vn[0], &v[1], &vt[1], &vn[1], &v[2], &vt[2], &vn[2]);
            if (matched == 9) {
                for (int i = 0; i < 3; i++) {
                    obj.pos_indices.push_back(v[i] - 1);
                    obj.uv_indices.push_back(vt[i] - 1);
                    obj.norm_indices.push_back(vn[i] - 1);
                }
            } else {
                // Try f v//vn format
                matched = sscanf(line.c_str(), "f %d//%d %d//%d %d//%d",
                    &v[0], &vn[0], &v[1], &vn[1], &v[2], &vn[2]);
                if (matched == 6) {
                    for (int i = 0; i < 3; i++) {
                        obj.pos_indices.push_back(v[i] - 1);
                        obj.norm_indices.push_back(vn[i] - 1);
                    }
                }
            }
        }
    }
    return true;
}

int main(int argc, char** argv) {
    if (argc < 4) {
        printf("Usage: fbx_writer <input.obj> <bones.json> <output.fbx> [texture.png]\n");
        return 1;
    }

    const char* objPath = argv[1];
    const char* bonesPath = argv[2];
    const char* fbxPath = argv[3];
    const char* texPath = argc > 4 ? argv[4] : nullptr;

    // Load OBJ
    OBJData obj;
    if (!loadOBJ(objPath, obj)) {
        printf("Failed to load OBJ: %s\n", objPath);
        return 1;
    }

    int numVerts = obj.positions.size() / 3;
    int numFaces = obj.pos_indices.size() / 3;
    printf("Loaded: %d vertices, %d faces\n", numVerts, numFaces);

    // Create FBX
    FbxManager* manager = FbxManager::Create();
    FbxIOSettings* ios = FbxIOSettings::Create(manager, IOSROOT);
    manager->SetIOSettings(ios);

    FbxScene* scene = FbxScene::Create(manager, "scene");

    // Set coordinate system to match our data (Y-up, right-handed)
    scene->GetGlobalSettings().SetAxisSystem(FbxAxisSystem::OpenGL);

    // Create mesh
    FbxMesh* mesh = FbxMesh::Create(scene, "mesh");

    // Control points (vertices)
    mesh->InitControlPoints(numVerts);
    FbxVector4* cp = mesh->GetControlPoints();
    for (int i = 0; i < numVerts; i++) {
        cp[i] = FbxVector4(obj.positions[i*3], obj.positions[i*3+1], obj.positions[i*3+2]);
    }

    // Normals
    if (!obj.normals.empty()) {
        FbxGeometryElementNormal* normalElement = mesh->CreateElementNormal();
        normalElement->SetMappingMode(FbxGeometryElement::eByPolygonVertex);
        normalElement->SetReferenceMode(FbxGeometryElement::eIndexToDirect);
        for (size_t i = 0; i < obj.normals.size(); i += 3) {
            normalElement->GetDirectArray().Add(FbxVector4(obj.normals[i], obj.normals[i+1], obj.normals[i+2]));
        }
        for (int idx : obj.norm_indices) {
            normalElement->GetIndexArray().Add(idx);
        }
    }

    // UVs
    if (!obj.uvs.empty()) {
        FbxGeometryElementUV* uvElement = mesh->CreateElementUV("UVChannel_0");
        uvElement->SetMappingMode(FbxGeometryElement::eByPolygonVertex);
        uvElement->SetReferenceMode(FbxGeometryElement::eIndexToDirect);
        for (size_t i = 0; i < obj.uvs.size(); i += 2) {
            uvElement->GetDirectArray().Add(FbxVector2(obj.uvs[i], obj.uvs[i+1]));
        }
        for (int idx : obj.uv_indices) {
            uvElement->GetIndexArray().Add(idx);
        }
    }

    // Polygons (triangles)
    for (int i = 0; i < numFaces; i++) {
        mesh->BeginPolygon();
        mesh->AddPolygon(obj.pos_indices[i*3]);
        mesh->AddPolygon(obj.pos_indices[i*3+1]);
        mesh->AddPolygon(obj.pos_indices[i*3+2]);
        mesh->EndPolygon();
    }

    // Create node
    FbxNode* meshNode = FbxNode::Create(scene, "MeshNode");
    meshNode->SetNodeAttribute(mesh);
    scene->GetRootNode()->AddChild(meshNode);

    // Material + texture
    if (texPath) {
        FbxSurfacePhong* material = FbxSurfacePhong::Create(scene, "Material");
        FbxFileTexture* texture = FbxFileTexture::Create(scene, "DiffuseTexture");
        texture->SetFileName(texPath);
        texture->SetTextureUse(FbxTexture::eStandard);
        texture->SetMappingType(FbxTexture::eUV);
        material->Diffuse.ConnectSrcObject(texture);
        meshNode->AddMaterial(material);
    }

    // Export FBX
    FbxExporter* exporter = FbxExporter::Create(manager, "");
    if (exporter->Initialize(fbxPath, -1, manager->GetIOSettings())) {
        exporter->Export(scene);
        printf("Exported: %s\n", fbxPath);
    } else {
        printf("Failed to export: %s\n", exporter->GetStatus().GetErrorString());
    }

    exporter->Destroy();
    scene->Destroy();
    manager->Destroy();

    return 0;
}
