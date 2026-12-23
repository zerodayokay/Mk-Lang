// Adds an offset to every x, y, z triple of a tightly packed position buffer.
struct Shift {
    float3 By;
    uint Count;
};

RWStructuredBuffer<float> Positions : register(u0, space0);
[[vk::push_constant]] ConstantBuffer<Shift> pc : register(b0, space8);

[numthreads(1, 1, 1)]
void CsMain(uint3 id : SV_DispatchThreadID) {
    if (id.x < pc.Count) {
        Positions[id.x * 3] += pc.By.x;
        Positions[id.x * 3 + 1] += pc.By.y;
        Positions[id.x * 3 + 2] += pc.By.z;
    }
}
