# USkeletalMesh .uasset Serialization — Loading Path

Source: `Engine/Source/Runtime/Engine/Private/SkeletalMesh.cpp:1908`

## Overview

When UE5 Editor loads a SK_*.uasset, this is the EXACT sequence:

```
USkeletalMesh::Serialize(FArchive& Ar)
  1. Super::Serialize(Ar)                    → UObject tagged properties
  2. FStripDataFlags StripFlags(Ar)          → 2 bytes (global + class strip flags)
  3. Ar << ImportedBounds                     → FBoxSphereBounds (28 bytes)
  4. Ar << Materials                          → TArray<FSkeletalMaterial>
  5. Ar << RefSkeleton                        → FReferenceSkeleton (BONE HIERARCHY)
  6. IF editor data not stripped:
       ImportedModel->Serialize(Ar, this)     → FSkeletalMeshModel (LOD source data)
  7. Ar << bCooked (bool as int32)
  8. IF bCooked or duplicating:
       SkeletalMeshRenderData->Serialize()    → FSkeletalMeshRenderData (GPU buffers)
  9. Ar << RefBasesInvMatrix                  → TArray<FMatrix44f> (inverse bind poses)
```

## Step-by-Step Field Layout

### 1. UObject Tagged Properties
- Standard tagged property loop until "None" FName terminator
- Properties include: LODInfo, Materials, Skeleton reference, import settings
- Ends with FName "None" (2x int32)

### 2. FStripDataFlags (2 bytes)
Source: `Engine/Source/Runtime/CoreUObject/Public/Serialization/ArchiveReplaceObjectRef.h`
```
uint8 GlobalStripFlags    → bit 0: editor data stripped
uint8 ClassStripFlags     → class-specific strip flags
```
For editor assets: GlobalStripFlags = 0 (editor data present)
For cooked assets: GlobalStripFlags = 1 (editor data stripped)

### 3. FBoxSphereBounds (28 bytes)
Source: `Engine/Source/Runtime/Core/Public/Math/BoxSphereBounds.h`
```
FVector3f Origin     → 3 x float (12 bytes)
FVector3f BoxExtent  → 3 x float (12 bytes)
float SphereRadius   → 1 x float (4 bytes)
```

### 4. Materials — TArray<FSkeletalMaterial>
Source: `Engine/Source/Runtime/Engine/Classes/Engine/SkeletalMesh.h`
```
int32 Count
for each:
  FName MaterialSlotName           → FName (2x int32 = 8 bytes)
  FMeshUVChannelInfo UVChannelData → 4 x float (16 bytes)
  TObjectPtr<UMaterialInterface>   → FPackageIndex (int32)
```
Note: the exact fields depend on UE version — older versions had fewer fields.

### 5. FReferenceSkeleton (BONE HIERARCHY) ★★★
Source: `Engine/Source/Runtime/Engine/Public/ReferenceSkeleton.h`
```
FReferenceSkeleton::Serialize:
  TArray<FMeshBoneInfo> RawRefBoneInfo:
    int32 Count
    for each bone:
      FName Name             → 2x int32 (name index + extra)
      int32 ParentIndex      → -1 for root, else parent bone index
      // Note: older versions had FName ExportName here too

  TArray<FTransform> RawRefBonePose:
    int32 Count (same as bone count)
    for each bone:
      FQuat4f Rotation       → 4 x float (16 bytes) [x, y, z, w]
      FVector3f Translation  → 3 x float (12 bytes)
      FVector3f Scale3D      → 3 x float (12 bytes)
      Total per bone: 40 bytes

  TArray<FName> RawNameToIndexMap → used for fast lookup, serialized as TMap
```

### 6. FSkeletalMeshModel (Editor Source Data)
Source: `Engine/Source/Runtime/Engine/Private/SkeletalMeshModel.cpp`
Only present if `!StripFlags.IsEditorDataStripped()`

```
FSkeletalMeshModel::Serialize:
  TArray<FSkeletalMeshLODModel> LODModels:
    int32 NumLODs
    for each LOD:
      FSkeletalMeshLODModel::Serialize(Ar)
```

FSkeletalMeshLODModel contains:
- Sections (material assignments)
- NumVertices, NumTexCoords
- RawSkeletalMeshBulkData or MeshDescriptionBulkData
- IndexBuffer, RequiredBones, ActiveBoneIndices

### 7. bCooked (int32)
```
int32 bCooked → 0 for editor assets, 1 for cooked
```

### 8. FSkeletalMeshRenderData (if cooked/duplicated)
Source: `Engine/Source/Runtime/Engine/Private/SkeletalMeshRenderData.cpp:542`

Only present if `bCooked || bIsDuplicating`

```
FSkeletalMeshRenderData::Serialize:
  LODRenderData.Serialize(Ar, Owner)  → TIndirectArray<FSkeletalMeshLODRenderData>
  NaniteResources
  NumInlinedLODs, NumNonOptionalLODs
```

LODRenderData serialization:
```
TIndirectArray serialization:
  int32 NumElements
  for each LOD:
    FSkeletalMeshLODRenderData::Serialize(Ar, Owner, LODIdx)
```

### 8a. FSkeletalMeshLODRenderData::Serialize
Source: `Engine/Source/Runtime/Engine/Private/SkeletalMeshLODRenderData.cpp:937`
```
  FStripDataFlags (2 bytes)
  bool bIsLODCookedOut (int32)
  bool bInlined (int32)
  TArray<uint16> RequiredBones

  IF NOT stripped AND NOT cookedOut:
    TArray<FSkelMeshRenderSection> RenderSections
    TArray<uint16> ActiveBoneIndices
    int32 BuffersSize

    IF bInlined:
      SerializeStreamedData(Ar, ...)    → ACTUAL VERTEX/INDEX DATA
    ELSE:
      StreamingBulkData.Serialize(...)   → FByteBulkData pointing to .ubulk or inline
```

### 8b. SerializeStreamedData (THE VERTEX BUFFERS) ★★★
Source: `Engine/Source/Runtime/Engine/Private/SkeletalMeshLODRenderData.cpp:740`
```
  FStripDataFlags (2 bytes)

  MultiSizeIndexContainer.Serialize(Ar)     → TRIANGLE INDICES
  PositionVertexBuffer.Serialize(Ar)        → VERTEX POSITIONS
  StaticMeshVertexBuffer.Serialize(Ar)      → TANGENTS + UVs
  SkinWeightVertexBuffer << Ar              → BONE WEIGHTS
  [optional] ColorVertexBuffer.Serialize    → VERTEX COLORS
  [optional] ClothVertexBuffer << Ar        → CLOTH DATA
  SkinWeightProfilesData << Ar
  RayTracingGeometry
  [optional] MorphTargets
```

### Buffer Serialization Formats

#### MultiSizeIndexContainer (Triangle Indices)
Source: `Engine/Source/Runtime/Engine/Private/Rendering/MultiSizeIndexContainer.cpp:153`
```
uint8 DataTypeSize    → 2 (uint16) or 4 (uint32)
IndexBuffer.Serialize → TResourceArray:
  BulkSerialize:
    int32 ElementSize → 2 or 4
    int32 Count       → number of indices
    raw data          → Count * ElementSize bytes
```

#### FPositionVertexBuffer (Vertex Positions)
Source: `Engine/Source/Runtime/Engine/Private/PositionVertexBuffer.cpp:162`
```
SerializeMetaData:
  uint32 Stride       → 12 (sizeof FVector3f)
  uint32 NumVertices

VertexData->Serialize → TStaticMeshVertexData<FPositionVertex>::Serialize
  → BulkSerialize:
    int32 ElementSize → 12
    int32 Count       → NumVertices
    raw data          → Count * 12 bytes (3 x float per vertex)
```

#### FStaticMeshVertexBuffer (Tangents + UVs)
Source: `Engine/Source/Runtime/Engine/Private/Rendering/StaticMeshVertexBuffer.cpp`
```
SerializeMetaData:
  int32 NumTexCoords
  uint32 NumVertices
  bool bUseFullPrecisionUVs
  bool bUseHighPrecisionTangentBasis

TangentData → TStaticMeshVertexData<uint16[4] or uint32[4]>
  → BulkSerialize: ElementSize(int32) + Count(int32) + raw data

TexCoordData → TStaticMeshVertexData<FVector2f or FVector2DHalf>
  → BulkSerialize: ElementSize(int32) + Count(int32) + raw data
```

#### FSkinWeightVertexBuffer (Bone Weights)
Source: `Engine/Source/Runtime/Engine/Public/Rendering/SkinWeightVertexBuffer.h`
```
operator<<:
  bool bNewWeightFormat (UE5+)
  bool bExtraBoneInfluences
  uint32 NumVertices
  uint32 MaxBoneInfluences
  bool bUse16BitBoneIndex
  bool bVariableBonesPerVertex (UE5.1+)

  DataVertexBuffer → BulkSerialize:
    Per vertex: MaxBoneInfluences x (BoneIndex + BoneWeight)
    BoneIndex: uint8 or uint16 (if bUse16BitBoneIndex)
    BoneWeight: uint8 (normalized 0-255)

  LookupVertexBuffer → (if bVariableBonesPerVertex)
```

## Key Decisions When Parsing

1. **Is editor data stripped?** → Check StripFlags byte 0, bit 0
   - If NOT stripped: LOD source model is present (FMeshDescription format)
   - If stripped: only render data (if cooked)

2. **Is the asset cooked?** → Read bCooked int32
   - If cooked: FSkeletalMeshRenderData follows with GPU-ready buffers
   - If not cooked: render data is NOT serialized (only editor source model)

3. **Is LOD data inlined?** → Read bInlined int32
   - If inlined: vertex buffers follow directly (SerializeStreamedData)
   - If not inlined: data is in FByteBulkData (potentially .ubulk file)

4. **BulkSerialize format**: Always `int32 ElementSize + int32 Count + raw_data`
   - Never confused with regular TArray serialize (which is just `int32 Count + per-element`)
