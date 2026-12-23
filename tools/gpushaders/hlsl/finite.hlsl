// Divides pairs of numbers and writes what tests for infinity, NaN and sign
// say of each quotient. Its SPIR-V asks the driver to keep all three.
StructuredBuffer<float2> Pairs : register(t0, space0);
RWStructuredBuffer<uint> Said : register(u1, space0);

#ifdef __spirv__
[[vk::ext_capability(4466)]] // SignedZeroInfNanPreserve
[[vk::ext_extension("SPV_KHR_float_controls")]]
#endif
[numthreads(1, 1, 1)]
void CsMain(uint3 id : SV_DispatchThreadID) {
#ifdef __spirv__
    vk::ext_execution_mode(4461, 32); // SignedZeroInfNanPreserve
#endif
    float q = Pairs[id.x].x / Pairs[id.x].y;
    uint said = 0;
    if (isfinite(q)) said |= 1;
    if (isinf(q)) said |= 2;
    if (isnan(q)) said |= 4;
    if (q - q == 0) said |= 8;
    if (abs(q) < asfloat(0x7f800000)) said |= 16;
    if (q < 0) said |= 32;
    Said[id.x] = said;
}
