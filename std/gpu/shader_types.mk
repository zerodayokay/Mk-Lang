// Why: Mk shaders declare their stage, bindings, vertex inputs, push
// immediates, workgroup memory, and hardware capabilities through plain
// standard-library types so signatures remain the complete contract.
//
// What: CompiledShader, reflection metadata, ShaderOf / BytesOf / SliceBytes /
// VertexLayoutOf compiler intrinsics, resource binding handles (Uniform,
// DynamicUniform, Storage, StorageMut, Immediate, Workgroup, AccelStruct,
// sampled and storage textures, samplers), inline RayQuery types, stage
// built-ins, capability tokens (ComputeCtx, FragmentCtx, VertexCtx, WaveCtx,
// IeeeFloatCtx), vertex wrappers, and indirect command argument structs.
//
// How: GPU-only handles and capability tokens carry private sealed fields so
// CPU code cannot forge them; device-only methods trap if ever reached on CPU
// and lower directly to SPIR-V 1.6 / HLSL SM 6.0+ in the GPU compiler.

// --- Subgroup capability bitmask flags (mirrored in CompiledShader.subgroup_ops) ---

export const SubgroupOpBasic: u32 = 1 << 0
export const SubgroupOpVote: u32 = 1 << 1
export const SubgroupOpArithmetic: u32 = 1 << 2
export const SubgroupOpBallot: u32 = 1 << 3
export const SubgroupOpShuffle: u32 = 1 << 4
export const SubgroupOpShuffleRelative: u32 = 1 << 5
export const SubgroupOpClustered: u32 = 1 << 6
export const SubgroupOpQuad: u32 = 1 << 7

// --- Binding kind tags for static shader reflection ---

export const ShaderBindUniform: u8 = 1
export const ShaderBindStorage: u8 = 2
export const ShaderBindTexture: u8 = 3
export const ShaderBindSampler: u8 = 4
export const ShaderBindTopLevel: u8 = 5
export const ShaderBindStorageTexture: u8 = 6

/// One reflected resource binding of a compiled Mk shader.
export struct ShaderBindingInfo {
    export group: u32
    export binding: u32
    export kind: u8
    export read_only: bool
    export dynamic: bool
    export comparison: bool
    export multisampled: bool
    export min_size: u32
    export stride: u32
    export sample_type: SampleType
    export dimension: ViewDimension
    export storage_format: TextureFormat
}

/// One reflected vertex attribute input of a compiled Mk vertex shader.
export struct ShaderVertexInputInfo {
    export location: u32
    export slot: u32
    export format: VertexFormat
    export offset: u32
}

/// A compiler-built Mk shader: SPIR-V + DXIL bytecode plus exact reflection
/// and minimal required hardware capability metadata. Pass `.code` straight to
/// `Device.NewShader`, or use `Device.NewShaderFrom(&compiled, label)`.
export struct CompiledShader {
    export code: ShaderCode
    export stage: Stage
    export entry: str
    export workgroup_size: [3]u32
    export workgroup_bytes: u32
    export immediate_size: u32
    export bindings: []ShaderBindingInfo
    export vertex_inputs: []ShaderVertexInputInfo
    export uses_draw_parameters: bool
    export uses_ray_query: bool
    export uses_inf_nan: bool
    export uses_f16_arith: bool
    export uses_f16_storage: bool
    export uses_f16_uniform: bool
    export uses_storage_texture: bool
    export uses_texture_3d: bool
    export subgroup_ops: u32
    sealed: u8
}

// --- Compiler intrinsics (host-side) ---

/// Compiles a `shader compute`, `shader vertex`, or `shader fragment` entry
/// point (including const-generic instantiations) into a static CompiledShader
/// containing verified SPIR-V 1.6 and DXIL bytecode plus reflection metadata.
export ShaderOf[F](entry: F): CompiledShader

/// Reinterprets a plain, zero-padded value as a read-only byte slice for GPU
/// upload. Checked at compile time: types with implicit padding are E1302.
export BytesOf[T: Plain](v: &T): []u8 from v

/// Reinterprets a slice of plain, zero-padded elements as raw bytes for GPU
/// upload. Checked at compile time: element types with padding are E1302.
export SliceBytes[T: Plain](xs: []T): []u8 from xs

/// Reinterprets a mutable slice of plain, zero-padded elements as mutable raw
/// bytes for GPU readback. Checked at compile time: element types with padding
/// are E1302.
export SliceBytesMut[T: Plain](xs: mut []T): mut []u8 from xs

/// Derives a VertexLayout from a struct whose fields use `Attr[Loc, T]`.
export VertexLayoutOf[V](step: StepMode): VertexLayout

/// Advises the GPU backend compiler not to unroll the immediately enclosing
/// loop (emits SPIR-V `LoopControl.DontUnroll` and HLSL `[loop]`). No-op on CPU.
export gpu DontUnroll() {}

/// Compile-time conditional value or shader resource binding.
/// When `Enabled` is `false`, occupies 0 bytes (align 1) in structs and is
/// completely omitted from shader bindings, SPIR-V, and HLSL.
/// When `Enabled` is `true`, has the exact layout and behavior of `T`.
export struct When[const Enabled: bool, T] {
    val: T
}

export gpu When[Enabled, T].Some(v: T): When[Enabled, T] from v
export gpu When[Enabled, T].None(): When[Enabled, T]
export gpu When[Enabled, T].Get(&self): T from self
export gpu When[Enabled, T].Set(mut self, v: T into self)
export gpu When[Enabled, T].IsPresent(&self): bool

// --- Indirect draw and dispatch command records ---
// Exact binary match for Vulkan VkDraw*/VkDispatch* and D3D12 D3D12_DRAW*/DISPATCH*.

export struct DrawIndirectArgs {
    export vertex_count: u32
    export instance_count: u32
    export first_vertex: u32
    export first_instance: u32
}

export struct DrawIndexedIndirectArgs {
    export index_count: u32
    export instance_count: u32
    export first_index: u32
    export base_vertex: i32
    export first_instance: u32
}

export struct DispatchIndirectArgs {
    export x: u32
    export y: u32
    export z: u32
}

// --- Stage built-in inputs ---

export struct GlobalId {
    export xyz: Vec3u
}

export gpu GlobalId.X(self): u32 {
    return self.xyz.x
}

export gpu GlobalId.Y(self): u32 {
    return self.xyz.y
}

export gpu GlobalId.Z(self): u32 {
    return self.xyz.z
}

export struct LocalId {
    export xyz: Vec3u
}

export struct WorkgroupId {
    export xyz: Vec3u
}

export struct NumWorkgroups {
    export xyz: Vec3u
}

export struct LocalIndex {
    export value: u32
}

export struct VertexId {
    export value: u32
}

export struct InstanceId {
    export value: u32
}

/// Fragment screen-space position: (pixel_x + 0.5, pixel_y + 0.5, depth, clip_w).
/// Both Vulkan and D3D12 supply clip_w in `.w` (Vulkan 1/w is reciprocated).
export struct FragCoord {
    export xyzw: Vec4f
}

export struct FrontFacing {
    export value: bool
}

export struct SampleIndex {
    export value: u32
}

// --- Stage & feature capability tokens (privately sealed, unforgeable on CPU) ---

export struct ComputeCtx {
    sealed: u8
}

export gpu ComputeCtx.WorkgroupBarrier(self) {
    _ = self
    Panic("gpu: WorkgroupBarrier is device-only")
}

export gpu ComputeCtx.StorageBarrier(self) {
    _ = self
    Panic("gpu: StorageBarrier is device-only")
}

export gpu ComputeCtx.MemoryBarrier(self) {
    _ = self
    Panic("gpu: MemoryBarrier is device-only")
}

export struct VertexCtx {
    sealed: u8
}

export struct FragmentCtx {
    sealed: u8
}

export gpu FragmentCtx.Discard(self): never {
    _ = self
    Panic("gpu: Discard is device-only")
}

export gpu FragmentCtx.Dpdx(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: Dpdx is device-only")
}

export gpu FragmentCtx.Dpdy(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: Dpdy is device-only")
}

export gpu FragmentCtx.Fwidth(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: Fwidth is device-only")
}

export gpu FragmentCtx.DpdxFine(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: DpdxFine is device-only")
}

export gpu FragmentCtx.DpdyFine(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: DpdyFine is device-only")
}

export gpu FragmentCtx.FwidthFine(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: FwidthFine is device-only")
}

export gpu FragmentCtx.DpdxCoarse(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: DpdxCoarse is device-only")
}

export gpu FragmentCtx.DpdyCoarse(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: DpdyCoarse is device-only")
}

export gpu FragmentCtx.FwidthCoarse(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: FwidthCoarse is device-only")
}

export gpu FragmentCtx.Dpdx2(self, v: Vec2f): Vec2f {
    _ = self
    _ = v
    Panic("gpu: Dpdx2 is device-only")
}

export gpu FragmentCtx.Dpdy2(self, v: Vec2f): Vec2f {
    _ = self
    _ = v
    Panic("gpu: Dpdy2 is device-only")
}

export gpu FragmentCtx.Dpdx3(self, v: Vec3f): Vec3f {
    _ = self
    _ = v
    Panic("gpu: Dpdx3 is device-only")
}

export gpu FragmentCtx.Dpdy3(self, v: Vec3f): Vec3f {
    _ = self
    _ = v
    Panic("gpu: Dpdy3 is device-only")
}

/// Opts this shader entry point into IEEE-754 32-bit Inf/NaN/signed-zero
/// preservation (`SignedZeroInfNanPreserve`), requiring `Features.float32_inf_nan`.
export struct IeeeFloatCtx {
    sealed: u8
}

/// Subgroup / wave capability token. Each method records only the exact
/// subgroup capability class it requires (`Basic`, `Vote`, `Arithmetic`,
/// `Ballot`, `Shuffle`, `ShuffleRelative`, `Quad`).
export struct WaveCtx {
    sealed: u8
}

// Subgroup Basic
export gpu WaveCtx.Size(self): u32 {
    _ = self
    Panic("gpu: WaveCtx.Size is device-only")
}

export gpu WaveCtx.LaneIndex(self): u32 {
    _ = self
    Panic("gpu: WaveCtx.LaneIndex is device-only")
}

export gpu WaveCtx.IsFirst(self): bool {
    _ = self
    Panic("gpu: WaveCtx.IsFirst is device-only")
}

export gpu WaveCtx.Barrier(self) {
    _ = self
    Panic("gpu: WaveCtx.Barrier is device-only")
}

// Genuine hardware subgroup identity in compute shaders (SPIR-V SubgroupId /
// NumSubgroups). For cross-backend portable workgroup reductions that do not
// rely on SubgroupId, prefer WaveCtx.IsFirst() + a workgroup atomic slot or
// WaveReduceAddF32.
export gpu WaveCtx.SubgroupId(self): u32 {
    _ = self
    Panic("gpu: WaveCtx.SubgroupId is device-only")
}

export gpu WaveCtx.NumSubgroups(self): u32 {
    _ = self
    Panic("gpu: WaveCtx.NumSubgroups is device-only")
}

// Subgroup Vote
export gpu WaveCtx.All(self, cond: bool): bool {
    _ = self
    _ = cond
    Panic("gpu: WaveCtx.All is device-only")
}

export gpu WaveCtx.Any(self, cond: bool): bool {
    _ = self
    _ = cond
    Panic("gpu: WaveCtx.Any is device-only")
}

export gpu WaveCtx.AllEqualU32(self, v: u32): bool {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.AllEqualU32 is device-only")
}

// Subgroup Ballot
export gpu WaveCtx.Ballot(self, cond: bool): Vec4u {
    _ = self
    _ = cond
    Panic("gpu: WaveCtx.Ballot is device-only")
}

export gpu WaveCtx.BallotBitCount(self, mask: Vec4u): u32 {
    _ = self
    _ = mask
    Panic("gpu: WaveCtx.BallotBitCount is device-only")
}

export gpu WaveCtx.BallotFindLsb(self, mask: Vec4u): u32 {
    _ = self
    _ = mask
    Panic("gpu: WaveCtx.BallotFindLsb is device-only")
}

export gpu WaveCtx.BroadcastFirstF32(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.BroadcastFirstF32 is device-only")
}

export gpu WaveCtx.BroadcastFirstU32(self, v: u32): u32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.BroadcastFirstU32 is device-only")
}

export gpu WaveCtx.BroadcastF32(self, v: f32, lane: u32): f32 {
    _ = self
    _ = v
    _ = lane
    Panic("gpu: WaveCtx.BroadcastF32 is device-only")
}

export gpu WaveCtx.BroadcastU32(self, v: u32, lane: u32): u32 {
    _ = self
    _ = v
    _ = lane
    Panic("gpu: WaveCtx.BroadcastU32 is device-only")
}

// Subgroup Arithmetic
export gpu WaveCtx.AddF32(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.AddF32 is device-only")
}

export gpu WaveCtx.AddU32(self, v: u32): u32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.AddU32 is device-only")
}

export gpu WaveCtx.AddI32(self, v: i32): i32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.AddI32 is device-only")
}

export gpu WaveCtx.MinF32(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.MinF32 is device-only")
}

export gpu WaveCtx.MaxF32(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.MaxF32 is device-only")
}

export gpu WaveCtx.MinU32(self, v: u32): u32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.MinU32 is device-only")
}

export gpu WaveCtx.MaxU32(self, v: u32): u32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.MaxU32 is device-only")
}

export gpu WaveCtx.MinI32(self, v: i32): i32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.MinI32 is device-only")
}

export gpu WaveCtx.MaxI32(self, v: i32): i32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.MaxI32 is device-only")
}

export gpu WaveCtx.BitAndU32(self, v: u32): u32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.BitAndU32 is device-only")
}

export gpu WaveCtx.BitOrU32(self, v: u32): u32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.BitOrU32 is device-only")
}

export gpu WaveCtx.BitXorU32(self, v: u32): u32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.BitXorU32 is device-only")
}

export gpu WaveCtx.PrefixAddF32(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.PrefixAddF32 is device-only")
}

export gpu WaveCtx.PrefixAddU32(self, v: u32): u32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.PrefixAddU32 is device-only")
}

export gpu WaveCtx.PrefixCountBits(self, cond: bool): u32 {
    _ = self
    _ = cond
    Panic("gpu: WaveCtx.PrefixCountBits is device-only")
}

// Subgroup Shuffle & ShuffleRelative
export gpu WaveCtx.ShuffleF32(self, v: f32, lane: u32): f32 {
    _ = self
    _ = v
    _ = lane
    Panic("gpu: WaveCtx.ShuffleF32 is device-only")
}

export gpu WaveCtx.ShuffleU32(self, v: u32, lane: u32): u32 {
    _ = self
    _ = v
    _ = lane
    Panic("gpu: WaveCtx.ShuffleU32 is device-only")
}

export gpu WaveCtx.ShuffleXorF32(self, v: f32, mask: u32): f32 {
    _ = self
    _ = v
    _ = mask
    Panic("gpu: WaveCtx.ShuffleXorF32 is device-only")
}

export gpu WaveCtx.ShuffleXorU32(self, v: u32, mask: u32): u32 {
    _ = self
    _ = v
    _ = mask
    Panic("gpu: WaveCtx.ShuffleXorU32 is device-only")
}

export gpu WaveCtx.ShuffleDownF32(self, v: f32, delta: u32): f32 {
    _ = self
    _ = v
    _ = delta
    Panic("gpu: WaveCtx.ShuffleDownF32 is device-only")
}

export gpu WaveCtx.ShuffleUpF32(self, v: f32, delta: u32): f32 {
    _ = self
    _ = v
    _ = delta
    Panic("gpu: WaveCtx.ShuffleUpF32 is device-only")
}

// Subgroup Quad
export gpu WaveCtx.QuadSwapX(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.QuadSwapX is device-only")
}

export gpu WaveCtx.QuadSwapY(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.QuadSwapY is device-only")
}

export gpu WaveCtx.QuadSwapDiagonal(self, v: f32): f32 {
    _ = self
    _ = v
    Panic("gpu: WaveCtx.QuadSwapDiagonal is device-only")
}

// --- Resource binding handles ---

export struct Uniform[const G: int, const B: int, T: Plain] {
    sealed: u8
}

export gpu Uniform[G, B, T].Get(&self): T {
    _ = self
    Panic("gpu: Uniform.Get is device-only")
}

export struct DynamicUniform[const G: int, const B: int, T: Plain] {
    sealed: u8
}

export gpu DynamicUniform[G, B, T].Get(&self): T {
    _ = self
    Panic("gpu: DynamicUniform.Get is device-only")
}

export struct Storage[const G: int, const B: int, T: Plain] {
    sealed: u8
}

export gpu Storage[G, B, T].Len(&self): u32 {
    _ = self
    Panic("gpu: Storage.Len is device-only")
}

export gpu Storage[G, B, T].Get(&self, idx: u32): T {
    _ = self
    _ = idx
    Panic("gpu: Storage.Get is device-only")
}

export struct StorageMut[const G: int, const B: int, T: Plain] {
    sealed: u8
}

export gpu StorageMut[G, B, T].Len(&self): u32 {
    _ = self
    Panic("gpu: StorageMut.Len is device-only")
}

export gpu StorageMut[G, B, T].Get(&self, idx: u32): T {
    _ = self
    _ = idx
    Panic("gpu: StorageMut.Get is device-only")
}

export gpu StorageMut[G, B, T].Set(self, idx: u32, val: T) {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: StorageMut.Set is device-only")
}

export gpu StorageMut[G, B, T].AtomicAdd(self, idx: u32, val: T): T {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: StorageMut.AtomicAdd is device-only")
}

export gpu StorageMut[G, B, T].AtomicSub(self, idx: u32, val: T): T {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: StorageMut.AtomicSub is device-only")
}

export gpu StorageMut[G, B, T].AtomicMin(self, idx: u32, val: T): T {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: StorageMut.AtomicMin is device-only")
}

export gpu StorageMut[G, B, T].AtomicMax(self, idx: u32, val: T): T {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: StorageMut.AtomicMax is device-only")
}

export gpu StorageMut[G, B, T].AtomicAnd(self, idx: u32, val: T): T {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: StorageMut.AtomicAnd is device-only")
}

export gpu StorageMut[G, B, T].AtomicOr(self, idx: u32, val: T): T {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: StorageMut.AtomicOr is device-only")
}

export gpu StorageMut[G, B, T].AtomicXor(self, idx: u32, val: T): T {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: StorageMut.AtomicXor is device-only")
}

export gpu StorageMut[G, B, T].AtomicExchange(self, idx: u32, val: T): T {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: StorageMut.AtomicExchange is device-only")
}

export gpu StorageMut[G, B, T].AtomicCompareExchange(self, idx: u32, cmp: T, val: T): T {
    _ = self
    _ = idx
    _ = cmp
    _ = val
    Panic("gpu: StorageMut.AtomicCompareExchange is device-only")
}

export struct Immediate[T: Plain] {
    sealed: u8
}

export gpu Immediate[T].Get(&self): T {
    _ = self
    Panic("gpu: Immediate.Get is device-only")
}

export struct Workgroup[T: Plain] {
    sealed: u8
}

export gpu Workgroup[T].Get(&self): T {
    _ = self
    Panic("gpu: Workgroup.Get is device-only")
}

export gpu Workgroup[T].Set(mut self, val: T) {
    _ = self
    _ = val
    Panic("gpu: Workgroup.Set is device-only")
}

export gpu Workgroup[T].GetAt[E: Plain](&self, idx: u32): E {
    _ = self
    _ = idx
    Panic("gpu: Workgroup.GetAt is device-only")
}

export gpu Workgroup[T].SetAt[E: Plain](mut self, idx: u32, val: E) {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: Workgroup.SetAt is device-only")
}

export gpu Workgroup[T].AtomicAdd(mut self, val: T): T {
    _ = self
    _ = val
    Panic("gpu: Workgroup.AtomicAdd is device-only")
}

export gpu Workgroup[T].AtomicSub(mut self, val: T): T {
    _ = self
    _ = val
    Panic("gpu: Workgroup.AtomicSub is device-only")
}

export gpu Workgroup[T].AtomicMin(mut self, val: T): T {
    _ = self
    _ = val
    Panic("gpu: Workgroup.AtomicMin is device-only")
}

export gpu Workgroup[T].AtomicMax(mut self, val: T): T {
    _ = self
    _ = val
    Panic("gpu: Workgroup.AtomicMax is device-only")
}

export gpu Workgroup[T].AtomicAnd(mut self, val: T): T {
    _ = self
    _ = val
    Panic("gpu: Workgroup.AtomicAnd is device-only")
}

export gpu Workgroup[T].AtomicOr(mut self, val: T): T {
    _ = self
    _ = val
    Panic("gpu: Workgroup.AtomicOr is device-only")
}

export gpu Workgroup[T].AtomicXor(mut self, val: T): T {
    _ = self
    _ = val
    Panic("gpu: Workgroup.AtomicXor is device-only")
}

export gpu Workgroup[T].AtomicExchange(mut self, val: T): T {
    _ = self
    _ = val
    Panic("gpu: Workgroup.AtomicExchange is device-only")
}

export gpu Workgroup[T].AtomicCompareExchange(mut self, cmp: T, val: T): T {
    _ = self
    _ = cmp
    _ = val
    Panic("gpu: Workgroup.AtomicCompareExchange is device-only")
}

export gpu Workgroup[T].AtomicAddAt[E: Plain](mut self, idx: u32, val: E): E {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: Workgroup.AtomicAddAt is device-only")
}

export gpu Workgroup[T].AtomicSubAt[E: Plain](mut self, idx: u32, val: E): E {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: Workgroup.AtomicSubAt is device-only")
}

export gpu Workgroup[T].AtomicMinAt[E: Plain](mut self, idx: u32, val: E): E {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: Workgroup.AtomicMinAt is device-only")
}

export gpu Workgroup[T].AtomicMaxAt[E: Plain](mut self, idx: u32, val: E): E {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: Workgroup.AtomicMaxAt is device-only")
}

export gpu Workgroup[T].AtomicAndAt[E: Plain](mut self, idx: u32, val: E): E {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: Workgroup.AtomicAndAt is device-only")
}

export gpu Workgroup[T].AtomicOrAt[E: Plain](mut self, idx: u32, val: E): E {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: Workgroup.AtomicOrAt is device-only")
}

export gpu Workgroup[T].AtomicXorAt[E: Plain](mut self, idx: u32, val: E): E {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: Workgroup.AtomicXorAt is device-only")
}

export gpu Workgroup[T].AtomicExchangeAt[E: Plain](mut self, idx: u32, val: E): E {
    _ = self
    _ = idx
    _ = val
    Panic("gpu: Workgroup.AtomicExchangeAt is device-only")
}

export gpu Workgroup[T].AtomicCompareExchangeAt[E: Plain](mut self, idx: u32, cmp: E, val: E): E {
    _ = self
    _ = idx
    _ = cmp
    _ = val
    Panic("gpu: Workgroup.AtomicCompareExchangeAt is device-only")
}

// 2D workgroup array helpers (`Workgroup[[R][C]E]`) for zero-copy indexed access
// and atomics without loading an entire row.
export gpu Workgroup[T].GetAt2[E: Plain](&self, i: u32, j: u32): E {
    _ = self
    _ = i
    _ = j
    Panic("gpu: Workgroup.GetAt2 is device-only")
}

export gpu Workgroup[T].SetAt2[E: Plain](mut self, i: u32, j: u32, val: E) {
    _ = self
    _ = i
    _ = j
    _ = val
    Panic("gpu: Workgroup.SetAt2 is device-only")
}

export gpu Workgroup[T].AtomicAddAt2[E: Plain](mut self, i: u32, j: u32, val: E): E {
    _ = self
    _ = i
    _ = j
    _ = val
    Panic("gpu: Workgroup.AtomicAddAt2 is device-only")
}

export gpu Workgroup[T].AtomicMinAt2[E: Plain](mut self, i: u32, j: u32, val: E): E {
    _ = self
    _ = i
    _ = j
    _ = val
    Panic("gpu: Workgroup.AtomicMinAt2 is device-only")
}

export gpu Workgroup[T].AtomicMaxAt2[E: Plain](mut self, i: u32, j: u32, val: E): E {
    _ = self
    _ = i
    _ = j
    _ = val
    Panic("gpu: Workgroup.AtomicMaxAt2 is device-only")
}

export gpu Workgroup[T].AtomicExchangeAt2[E: Plain](mut self, i: u32, j: u32, val: E): E {
    _ = self
    _ = i
    _ = j
    _ = val
    Panic("gpu: Workgroup.AtomicExchangeAt2 is device-only")
}

export gpu Workgroup[T].AtomicCompareExchangeAt2[E: Plain](
    mut self,
    i: u32,
    j: u32,
    cmp: E,
    val: E,
): E {
    _ = self
    _ = i
    _ = j
    _ = cmp
    _ = val
    Panic("gpu: Workgroup.AtomicCompareExchangeAt2 is device-only")
}

// --- Hardware inline ray queries (Vulkan RayQueryKHR / HLSL RayQuery) ---

export const RayFlagNone: u32 = 0
export const RayFlagOpaque: u32 = 1
export const RayFlagNoOpaque: u32 = 2
export const RayFlagTerminateOnFirstHit: u32 = 4
export const RayFlagSkipClosestHit: u32 = 8
export const RayFlagCullBackFacing: u32 = 16
export const RayFlagCullFrontFacing: u32 = 32
export const RayFlagCullOpaque: u32 = 64
export const RayFlagCullNoOpaque: u32 = 128

export struct RayDesc {
    export origin: Vec3f
    export t_min: f32
    export direction: Vec3f
    export t_max: f32
}

/// Result of a committed triangle ray query intersection.
export struct RayHit {
    export found: bool
    /// User-assigned custom instance ID (`TopLevelInstance.custom_id` /
    /// HLSL `CommittedInstanceID()`).
    export instance: u32
    /// Zero-based instance index in the top-level acceleration structure
    /// (HLSL `CommittedInstanceIndex()`).
    export instance_index: u32
    /// Geometry index within the hit bottom-level acceleration structure.
    export geometry: u32
    /// Triangle primitive index within the hit geometry.
    export primitive: u32
    /// Hit distance along the ray direction.
    export t: f32
    /// Barycentric weights of the second and third triangle corners.
    export barycentrics: Vec2f
    /// True when the ray hit the triangle's front face.
    export front_face: bool
    /// 3x4 row-major object-to-world instance transform.
    export object_to_world: Mat3x4f
    /// 3x4 row-major world-to-object instance transform.
    export world_to_object: Mat3x4f
}

/// Top-level acceleration structure bound at `(group G, binding B)`.
/// Compute-only; requires `Features.ray_query`.
export struct AccelStruct[const G: int, const B: int] {
    sealed: u8
}

/// Traces an opaque ray and returns the nearest committed triangle hit.
export gpu AccelStruct[G, B].TraceNearest(self, ray: RayDesc, mask: u32, flags: u32): RayHit {
    _ = self
    _ = ray
    _ = mask
    _ = flags
    Panic("gpu: AccelStruct.TraceNearest is device-only")
}

/// Traces an opaque ray with TerminateOnFirstHit and returns true if any
/// triangle lies within `[ray.t_min, ray.t_max]`.
export gpu AccelStruct[G, B].TraceAny(self, ray: RayDesc, mask: u32, flags: u32): bool {
    _ = self
    _ = ray
    _ = mask
    _ = flags
    Panic("gpu: AccelStruct.TraceAny is device-only")
}

/// Low-level inline ray query state for custom candidate / alpha-test loops.
export struct RayQuery {
    sealed: u8
}

export gpu RayQuery.TraceInline[const G: int, const B: int](
    accel: AccelStruct[G, B],
    flags: u32,
    mask: u32,
    ray: RayDesc,
): RayQuery {
    _ = accel
    _ = flags
    _ = mask
    _ = ray
    Panic("gpu: RayQuery.TraceInline is device-only")
}

export gpu RayQuery.Proceed(mut self): bool {
    _ = self
    Panic("gpu: RayQuery.Proceed is device-only")
}

export gpu RayQuery.ConfirmTriangle(mut self) {
    _ = self
    Panic("gpu: RayQuery.ConfirmTriangle is device-only")
}

export gpu RayQuery.Terminate(mut self) {
    _ = self
    Panic("gpu: RayQuery.Terminate is device-only")
}

export gpu RayQuery.CandidateHit(&self): bool {
    _ = self
    Panic("gpu: RayQuery.CandidateHit is device-only")
}

export gpu RayQuery.CandidateT(&self): f32 {
    _ = self
    Panic("gpu: RayQuery.CandidateT is device-only")
}

export gpu RayQuery.CandidateInstance(&self): u32 {
    _ = self
    Panic("gpu: RayQuery.CandidateInstance is device-only")
}

export gpu RayQuery.CandidateGeometry(&self): u32 {
    _ = self
    Panic("gpu: RayQuery.CandidateGeometry is device-only")
}

export gpu RayQuery.CandidatePrimitive(&self): u32 {
    _ = self
    Panic("gpu: RayQuery.CandidatePrimitive is device-only")
}

export gpu RayQuery.CandidateBarycentrics(&self): Vec2f {
    _ = self
    Panic("gpu: RayQuery.CandidateBarycentrics is device-only")
}

export gpu RayQuery.CandidateFrontFace(&self): bool {
    _ = self
    Panic("gpu: RayQuery.CandidateFrontFace is device-only")
}

export gpu RayQuery.CandidateInstanceIndex(&self): u32 {
    _ = self
    Panic("gpu: RayQuery.CandidateInstanceIndex is device-only")
}

export gpu RayQuery.CandidateObjectToWorld(&self): Mat3x4f {
    _ = self
    Panic("gpu: RayQuery.CandidateObjectToWorld is device-only")
}

export gpu RayQuery.CandidateWorldToObject(&self): Mat3x4f {
    _ = self
    Panic("gpu: RayQuery.CandidateWorldToObject is device-only")
}

export gpu RayQuery.Committed(&self): RayHit {
    _ = self
    Panic("gpu: RayQuery.Committed is device-only")
}

// --- Samplers & sampled textures ---

export struct SamplerBind[const G: int, const B: int] {
    sealed: u8
}

export struct CompareSamplerBind[const G: int, const B: int] {
    sealed: u8
}

export struct Texture2D[const G: int, const B: int, T] {
    sealed: u8
}

export gpu Texture2D[G, B, T].Sample[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
): Vec4f {
    _ = self
    _ = ctx
    _ = smp
    _ = uv
    Panic("gpu: Texture2D.Sample is device-only")
}

export gpu Texture2D[G, B, T].SampleBias[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
    bias: f32,
): Vec4f {
    _ = self
    _ = ctx
    _ = smp
    _ = uv
    _ = bias
    Panic("gpu: Texture2D.SampleBias is device-only")
}

export gpu Texture2D[G, B, T].SampleLevel[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
    lod: f32,
): Vec4f {
    _ = self
    _ = smp
    _ = uv
    _ = lod
    Panic("gpu: Texture2D.SampleLevel is device-only")
}

export gpu Texture2D[G, B, T].SampleGrad[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
    ddx: Vec2f,
    ddy: Vec2f,
): Vec4f {
    _ = self
    _ = smp
    _ = uv
    _ = ddx
    _ = ddy
    Panic("gpu: Texture2D.SampleGrad is device-only")
}

export gpu Texture2D[G, B, T].Load(self, coord: Vec2i, mip: i32): Vec4f {
    _ = self
    _ = coord
    _ = mip
    Panic("gpu: Texture2D.Load is device-only")
}

export gpu Texture2D[G, B, T].LoadU32(self, coord: Vec2i, mip: i32): Vec4u {
    _ = self
    _ = coord
    _ = mip
    Panic("gpu: Texture2D.LoadU32 is device-only")
}

export gpu Texture2D[G, B, T].LoadI32(self, coord: Vec2i, mip: i32): Vec4i {
    _ = self
    _ = coord
    _ = mip
    Panic("gpu: Texture2D.LoadI32 is device-only")
}

export gpu Texture2D[G, B, T].Dimensions(self): Vec2u {
    _ = self
    Panic("gpu: Texture2D.Dimensions is device-only")
}

export struct Texture2DArray[const G: int, const B: int, T] {
    sealed: u8
}

export gpu Texture2DArray[G, B, T].Sample[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
    layer: u32,
): Vec4f {
    _ = self
    _ = ctx
    _ = smp
    _ = uv
    _ = layer
    Panic("gpu: Texture2DArray.Sample is device-only")
}

export gpu Texture2DArray[G, B, T].SampleLevel[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
    layer: u32,
    lod: f32,
): Vec4f {
    _ = self
    _ = smp
    _ = uv
    _ = layer
    _ = lod
    Panic("gpu: Texture2DArray.SampleLevel is device-only")
}

export gpu Texture2DArray[G, B, T].Load(self, coord: Vec2i, layer: i32, mip: i32): Vec4f {
    _ = self
    _ = coord
    _ = layer
    _ = mip
    Panic("gpu: Texture2DArray.Load is device-only")
}

export gpu Texture2DArray[G, B, T].LoadU32(self, coord: Vec2i, layer: i32, mip: i32): Vec4u {
    _ = self
    _ = coord
    _ = layer
    _ = mip
    Panic("gpu: Texture2DArray.LoadU32 is device-only")
}

export gpu Texture2DArray[G, B, T].LoadI32(self, coord: Vec2i, layer: i32, mip: i32): Vec4i {
    _ = self
    _ = coord
    _ = layer
    _ = mip
    Panic("gpu: Texture2DArray.LoadI32 is device-only")
}

export gpu Texture2DArray[G, B, T].Dimensions(self): Vec3u {
    _ = self
    Panic("gpu: Texture2DArray.Dimensions is device-only")
}

export struct Texture3D[const G: int, const B: int, T] {
    sealed: u8
}

export gpu Texture3D[G, B, T].Sample[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: SamplerBind[SG, SB],
    uvw: Vec3f,
): Vec4f {
    _ = self
    _ = ctx
    _ = smp
    _ = uvw
    Panic("gpu: Texture3D.Sample is device-only")
}

export gpu Texture3D[G, B, T].SampleLevel[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    uvw: Vec3f,
    lod: f32,
): Vec4f {
    _ = self
    _ = smp
    _ = uvw
    _ = lod
    Panic("gpu: Texture3D.SampleLevel is device-only")
}

export gpu Texture3D[G, B, T].Load(self, coord: Vec3i, mip: i32): Vec4f {
    _ = self
    _ = coord
    _ = mip
    Panic("gpu: Texture3D.Load is device-only")
}

export gpu Texture3D[G, B, T].LoadU32(self, coord: Vec3i, mip: i32): Vec4u {
    _ = self
    _ = coord
    _ = mip
    Panic("gpu: Texture3D.LoadU32 is device-only")
}

export gpu Texture3D[G, B, T].LoadI32(self, coord: Vec3i, mip: i32): Vec4i {
    _ = self
    _ = coord
    _ = mip
    Panic("gpu: Texture3D.LoadI32 is device-only")
}

export gpu Texture3D[G, B, T].Dimensions(self): Vec3u {
    _ = self
    Panic("gpu: Texture3D.Dimensions is device-only")
}

export struct TextureCube[const G: int, const B: int, T] {
    sealed: u8
}

export gpu TextureCube[G, B, T].Sample[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: SamplerBind[SG, SB],
    dir: Vec3f,
): Vec4f {
    _ = self
    _ = ctx
    _ = smp
    _ = dir
    Panic("gpu: TextureCube.Sample is device-only")
}

export gpu TextureCube[G, B, T].SampleLevel[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    dir: Vec3f,
    lod: f32,
): Vec4f {
    _ = self
    _ = smp
    _ = dir
    _ = lod
    Panic("gpu: TextureCube.SampleLevel is device-only")
}

export struct TextureCubeArray[const G: int, const B: int, T] {
    sealed: u8
}

export gpu TextureCubeArray[G, B, T].SampleLevel[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    dir: Vec3f,
    layer: u32,
    lod: f32,
): Vec4f {
    _ = self
    _ = smp
    _ = dir
    _ = layer
    _ = lod
    Panic("gpu: TextureCubeArray.SampleLevel is device-only")
}

export struct Texture2DMS[const G: int, const B: int, T] {
    sealed: u8
}

export gpu Texture2DMS[G, B, T].Load(self, coord: Vec2i, sample: i32): Vec4f {
    _ = self
    _ = coord
    _ = sample
    Panic("gpu: Texture2DMS.Load is device-only")
}

export struct DepthTexture2D[const G: int, const B: int] {
    sealed: u8
}

export gpu DepthTexture2D[G, B].SampleCmp[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: CompareSamplerBind[SG, SB],
    uv: Vec2f,
    ref_depth: f32,
): f32 {
    _ = self
    _ = ctx
    _ = smp
    _ = uv
    _ = ref_depth
    Panic("gpu: DepthTexture2D.SampleCmp is device-only")
}

export gpu DepthTexture2D[G, B].SampleCmpLevelZero[const SG: int, const SB: int](
    self,
    smp: CompareSamplerBind[SG, SB],
    uv: Vec2f,
    ref_depth: f32,
): f32 {
    _ = self
    _ = smp
    _ = uv
    _ = ref_depth
    Panic("gpu: DepthTexture2D.SampleCmpLevelZero is device-only")
}

export gpu DepthTexture2D[G, B].Load(self, coord: Vec2i, mip: i32): f32 {
    _ = self
    _ = coord
    _ = mip
    Panic("gpu: DepthTexture2D.Load is device-only")
}

export gpu DepthTexture2D[G, B].Dimensions(self): Vec2u {
    _ = self
    Panic("gpu: DepthTexture2D.Dimensions is device-only")
}

export struct DepthTexture2DArray[const G: int, const B: int] {
    sealed: u8
}

export gpu DepthTexture2DArray[G, B].SampleCmpLevelZero[const SG: int, const SB: int](
    self,
    smp: CompareSamplerBind[SG, SB],
    uv: Vec2f,
    layer: u32,
    ref_depth: f32,
): f32 {
    _ = self
    _ = smp
    _ = uv
    _ = layer
    _ = ref_depth
    Panic("gpu: DepthTexture2DArray.SampleCmpLevelZero is device-only")
}

export gpu DepthTexture2DArray[G, B].Load(self, coord: Vec2i, layer: i32, mip: i32): f32 {
    _ = self
    _ = coord
    _ = layer
    _ = mip
    Panic("gpu: DepthTexture2DArray.Load is device-only")
}

export gpu DepthTexture2DArray[G, B].Dimensions(self): Vec3u {
    _ = self
    Panic("gpu: DepthTexture2DArray.Dimensions is device-only")
}

export struct DepthTextureCube[const G: int, const B: int] {
    sealed: u8
}

export gpu DepthTextureCube[G, B].SampleCmpLevelZero[const SG: int, const SB: int](
    self,
    smp: CompareSamplerBind[SG, SB],
    dir: Vec3f,
    ref_depth: f32,
): f32 {
    _ = self
    _ = smp
    _ = dir
    _ = ref_depth
    Panic("gpu: DepthTextureCube.SampleCmpLevelZero is device-only")
}

// --- Storage textures & format tags ---

export struct FmtRgba8Unorm {
    sealed: u8
}

export struct FmtRgba8Snorm {
    sealed: u8
}

export struct FmtRgba8Uint {
    sealed: u8
}

export struct FmtRgba8Sint {
    sealed: u8
}

export struct FmtRgba16Float {
    sealed: u8
}

export struct FmtRgba16Uint {
    sealed: u8
}

export struct FmtRgba16Sint {
    sealed: u8
}

export struct FmtRgba32Float {
    sealed: u8
}

export struct FmtRgba32Uint {
    sealed: u8
}

export struct FmtR32Float {
    sealed: u8
}

export struct FmtR32Uint {
    sealed: u8
}

export struct FmtR32Sint {
    sealed: u8
}

export struct FmtRg32Float {
    sealed: u8
}

export struct FmtRg32Uint {
    sealed: u8
}

export struct StorageTex2D[const G: int, const B: int, Fmt] {
    sealed: u8
}

export gpu StorageTex2D[G, B, Fmt].Load(self, coord: Vec2i): Vec4f {
    _ = self
    _ = coord
    Panic("gpu: StorageTex2D.Load is device-only")
}

export gpu StorageTex2D[G, B, Fmt].LoadU32(self, coord: Vec2i): Vec4u {
    _ = self
    _ = coord
    Panic("gpu: StorageTex2D.LoadU32 is device-only")
}

export gpu StorageTex2D[G, B, Fmt].LoadI32(self, coord: Vec2i): Vec4i {
    _ = self
    _ = coord
    Panic("gpu: StorageTex2D.LoadI32 is device-only")
}

export gpu StorageTex2D[G, B, Fmt].Dimensions(self): Vec2u {
    _ = self
    Panic("gpu: StorageTex2D.Dimensions is device-only")
}

export struct StorageTex2DMut[const G: int, const B: int, Fmt] {
    sealed: u8
}

export gpu StorageTex2DMut[G, B, Fmt].Load(self, coord: Vec2i): Vec4f {
    _ = self
    _ = coord
    Panic("gpu: StorageTex2DMut.Load is device-only")
}

export gpu StorageTex2DMut[G, B, Fmt].LoadU32(self, coord: Vec2i): Vec4u {
    _ = self
    _ = coord
    Panic("gpu: StorageTex2DMut.LoadU32 is device-only")
}

export gpu StorageTex2DMut[G, B, Fmt].LoadI32(self, coord: Vec2i): Vec4i {
    _ = self
    _ = coord
    Panic("gpu: StorageTex2DMut.LoadI32 is device-only")
}

export gpu StorageTex2DMut[G, B, Fmt].Store(self, coord: Vec2i, val: Vec4f) {
    _ = self
    _ = coord
    _ = val
    Panic("gpu: StorageTex2DMut.Store is device-only")
}

export gpu StorageTex2DMut[G, B, Fmt].StoreU32(self, coord: Vec2i, val: Vec4u) {
    _ = self
    _ = coord
    _ = val
    Panic("gpu: StorageTex2DMut.StoreU32 is device-only")
}

export gpu StorageTex2DMut[G, B, Fmt].StoreI32(self, coord: Vec2i, val: Vec4i) {
    _ = self
    _ = coord
    _ = val
    Panic("gpu: StorageTex2DMut.StoreI32 is device-only")
}

export gpu StorageTex2DMut[G, B, Fmt].Dimensions(self): Vec2u {
    _ = self
    Panic("gpu: StorageTex2DMut.Dimensions is device-only")
}

export struct StorageTex2DArray[const G: int, const B: int, Fmt] {
    sealed: u8
}

export gpu StorageTex2DArray[G, B, Fmt].Load(self, coord: Vec2i, layer: i32): Vec4f {
    _ = self
    _ = coord
    _ = layer
    Panic("gpu: StorageTex2DArray.Load is device-only")
}

export gpu StorageTex2DArray[G, B, Fmt].Dimensions(self): Vec3u {
    _ = self
    Panic("gpu: StorageTex2DArray.Dimensions is device-only")
}

export struct StorageTex2DArrayMut[const G: int, const B: int, Fmt] {
    sealed: u8
}

export gpu StorageTex2DArrayMut[G, B, Fmt].Load(self, coord: Vec2i, layer: i32): Vec4f {
    _ = self
    _ = coord
    _ = layer
    Panic("gpu: StorageTex2DArrayMut.Load is device-only")
}

export gpu StorageTex2DArrayMut[G, B, Fmt].Store(self, coord: Vec2i, layer: i32, val: Vec4f) {
    _ = self
    _ = coord
    _ = layer
    _ = val
    Panic("gpu: StorageTex2DArrayMut.Store is device-only")
}

export gpu StorageTex2DArrayMut[G, B, Fmt].Dimensions(self): Vec3u {
    _ = self
    Panic("gpu: StorageTex2DArrayMut.Dimensions is device-only")
}

export struct StorageTex3D[const G: int, const B: int, Fmt] {
    sealed: u8
}

export gpu StorageTex3D[G, B, Fmt].Load(self, coord: Vec3i): Vec4f {
    _ = self
    _ = coord
    Panic("gpu: StorageTex3D.Load is device-only")
}

export gpu StorageTex3D[G, B, Fmt].Dimensions(self): Vec3u {
    _ = self
    Panic("gpu: StorageTex3D.Dimensions is device-only")
}

export struct StorageTex3DMut[const G: int, const B: int, Fmt] {
    sealed: u8
}

export gpu StorageTex3DMut[G, B, Fmt].Load(self, coord: Vec3i): Vec4f {
    _ = self
    _ = coord
    Panic("gpu: StorageTex3DMut.Load is device-only")
}

export gpu StorageTex3DMut[G, B, Fmt].Store(self, coord: Vec3i, val: Vec4f) {
    _ = self
    _ = coord
    _ = val
    Panic("gpu: StorageTex3DMut.Store is device-only")
}

export gpu StorageTex3DMut[G, B, Fmt].Dimensions(self): Vec3u {
    _ = self
    Panic("gpu: StorageTex3DMut.Dimensions is device-only")
}

// --- Vertex & fragment stage I/O wrappers ---

export struct Vertex[const Slot: int, V] {
    export val: V
}

export struct InstanceVertex[const Slot: int, V] {
    export val: V
}

export struct Attr[const Loc: int, T] {
    export val: T
}

export struct ClipPos {
    export xyzw: Vec4f
}

export struct VertexOut[V] {
    export pos: Vec4f
    export out: V
}

export struct Flat[T] {
    export val: T
}

export struct NoPerspective[T] {
    export val: T
}

export struct FragDepth {
    export val: f32
}

// --- Compact packed vertex attribute types (GPU hardware unpacks on fetch) ---

export struct Unorm8x2 {
    export r: u8
    export g: u8
}

export struct Unorm8x4 {
    export r: u8
    export g: u8
    export b: u8
    export a: u8
}

export struct Snorm8x2 {
    export r: i8
    export g: i8
}

export struct Snorm8x4 {
    export r: i8
    export g: i8
    export b: i8
    export a: i8
}

export struct Uint8x2 {
    export x: u8
    export y: u8
}

export struct Uint8x4 {
    export x: u8
    export y: u8
    export z: u8
    export w: u8
}

export struct Sint8x2 {
    export x: i8
    export y: i8
}

export struct Sint8x4 {
    export x: i8
    export y: i8
    export z: i8
    export w: i8
}

export struct Unorm16x2 {
    export r: u16
    export g: u16
}

export struct Unorm16x4 {
    export r: u16
    export g: u16
    export b: u16
    export a: u16
}

export struct Snorm16x2 {
    export r: i16
    export g: i16
}

export struct Snorm16x4 {
    export r: i16
    export g: i16
    export b: i16
    export a: i16
}

export struct Float16x2 {
    export x: F16
    export y: F16
}

export struct Float16x4 {
    export x: F16
    export y: F16
    export z: F16
    export w: F16
}

export gpu Unorm8x4.ToVec4f(self): Vec4f {
    return V4(
        Cast[f32](self.r) / 255.0,
        Cast[f32](self.g) / 255.0,
        Cast[f32](self.b) / 255.0,
        Cast[f32](self.a) / 255.0,
    )
}

export gpu Unorm8x2.ToVec2f(self): Vec2f {
    return V2(Cast[f32](self.r) / 255.0, Cast[f32](self.g) / 255.0)
}

export gpu Float16x2.ToVec2f(self): Vec2f {
    return V2(self.x.ToF32(), self.y.ToF32())
}

export gpu Float16x4.ToVec4f(self): Vec4f {
    return V4(self.x.ToF32(), self.y.ToF32(), self.z.ToF32(), self.w.ToF32())
}
