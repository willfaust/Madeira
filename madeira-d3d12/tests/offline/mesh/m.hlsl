// Mesh-shader round trip for madeira-d3d12 (tests/offline/mesh/t.mm).
// Two mesh thread groups each draw one half of the target as a quad. The
// colour comes from root constants visible to the MESH stage only, so the test
// also checks that mesh visibility reaches the converter.
struct VOut { float4 pos : SV_Position; float4 col : COLOR0; };
struct Payload { uint flip; };
cbuffer C : register(b0) { float4 tint; };

groupshared Payload s_payload;

[numthreads(1, 1, 1)]
void ASMain(uint gid : SV_GroupID)
{
    s_payload.flip = 1;          // the mesh shader swaps the halves when told to
    DispatchMesh(2, 1, 1, s_payload);
}

void quad(uint tid, uint gid, uint flip, out vertices VOut v[4], out indices uint3 tri[2])
{
    SetMeshOutputCounts(4, 2);
    uint half_ = gid ^ flip;
    float x0 = half_ == 0 ? -1.0 : 0.0;
    float4 c = gid == 0 ? float4(tint.rgb, 1) : float4(tint.bgr, 1);
    if (tid < 4) {
        float x = x0 + ((tid & 1) ? 1.0 : 0.0);
        float y = (tid & 2) ? 1.0 : -1.0;
        v[tid].pos = float4(x, y, 0.5, 1);
        v[tid].col = c;
    }
    if (tid == 0) { tri[0] = uint3(0, 1, 2); tri[1] = uint3(1, 3, 2); }
}

[outputtopology("triangle")]
[numthreads(4, 1, 1)]
void MSPlain(uint tid : SV_GroupThreadID, uint gid : SV_GroupID,
             out vertices VOut v[4], out indices uint3 tri[2])
{
    quad(tid, gid, 0, v, tri);
}

[outputtopology("triangle")]
[numthreads(4, 1, 1)]
void MSMain(uint tid : SV_GroupThreadID, uint gid : SV_GroupID, in payload Payload pl,
            out vertices VOut v[4], out indices uint3 tri[2])
{
    quad(tid, gid, pl.flip, v, tri);
}

float4 PSMain(VOut i) : SV_Target { return i.col; }
