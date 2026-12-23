// Traces one inline ray per group and writes its nearest opaque hit.
struct Ray {
    float3 Origin;
    float TMin;
    float3 Dir;
    float TMax;
    uint Mask;
    uint3 Pad;
};

struct Hit {
    uint Kind;
    float T;
    float2 Bary;
    uint Index;
    uint Geometry;
    uint Face;
    uint Front;
};

RaytracingAccelerationStructure Scene : register(t0, space0);
StructuredBuffer<Ray> Rays : register(t1, space0);
RWStructuredBuffer<Hit> Hits : register(u2, space0);

[numthreads(1, 1, 1)]
void CsMain(uint3 id : SV_DispatchThreadID) {
    Ray r = Rays[id.x];
    RayDesc d;
    d.Origin = r.Origin;
    d.TMin = r.TMin;
    d.Direction = r.Dir;
    d.TMax = r.TMax;
    RayQuery<RAY_FLAG_NONE> q;
    q.TraceRayInline(Scene, RAY_FLAG_NONE, r.Mask, d);
    q.Proceed();
    Hit h = (Hit)0;
    if (q.CommittedStatus() == COMMITTED_TRIANGLE_HIT) {
        h.Kind = 1;
        h.T = q.CommittedRayT();
        h.Bary = q.CommittedTriangleBarycentrics();
        h.Index = q.CommittedInstanceID();
        h.Geometry = q.CommittedGeometryIndex();
        h.Face = q.CommittedPrimitiveIndex();
        h.Front = q.CommittedTriangleFrontFace() ? 1 : 0;
    }
    Hits[id.x] = h;
}
