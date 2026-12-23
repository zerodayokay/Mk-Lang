// Why: how a program chooses an adapter and configures its device, in
// sealed structs that can grow without breaking callers.
//
// What: Backend, Power, AdapterKind, DebugMode, DeviceOptions,
// DefaultDeviceOptions, Features, NoFeatures, AdapterId, AdapterInfo and its
// Format.
//
// How: plain types and default constants. AdapterInfo keeps the text a Vulkan
// driver gives of itself inline, so it needs no allocation of its own.

import std.gpu.vk

/// Which graphics API a device runs on.
export open enum Backend {
    /// D3D12 first on Windows, then Vulkan; Vulkan elsewhere.
    Auto
    D3d12
    Vulkan
}

/// Which adapter Open prefers when several qualify.
export open enum Power {
    Default
    HighPerformance
    LowPower
}

/// What kind of processor an adapter is.
export open enum AdapterKind {
    Discrete
    Integrated
    /// WARP on D3D12; a CPU device on Vulkan.
    Software
    Other
}

/// What the device checks beyond the portable layer's own validation,
/// which is always on.
export open enum DebugMode {
    /// Portable validation only.
    Off
    /// Also the D3D12 debug layer or the Vulkan validation layers when
    /// present; their errors become the device's sticky error.
    Validate
    /// As Validate, the layer required (Missing(DebugLayer) without it), and
    /// warnings outside the documented performance-only filter fail too.
    Strict
}

/// Optional capabilities, each false unless asked for and present.
/// Start from NoFeatures and set fields.
export struct Features {
    export texture_compression_bc: bool
    export depth_clip_control: bool
    export float32_filterable: bool
    export sampler_anisotropy: bool
    /// Acceleration structures, and ray queries on them in compute shaders.
    /// Requires Vulkan ray queries or Direct3D 12 with DXR Tier 1.1.
    export ray_query: bool
    /// Infinities, NaN and the sign of zero keep their meaning in 32-bit
    /// arithmetic, in shaders whose SPIR-V declares the execution mode
    /// SignedZeroInfNanPreserve for 32 bits. Without it a driver may take
    /// them to be absent, and then a test for them says what it likes.
    /// Vulkan only: D3D12 has nothing to ask and reports it missing.
    export float32_inf_nan: bool
    /// Buffers shared with another device of the same adapter
    /// (Device.NewSharedBuffer, Device.OpenSharedBuffer); both devices ask
    /// for it. Vulkan on Windows and Linux only today: everything else
    /// reports it missing.
    export shared_buffers: bool
    /// Native 16-bit floating-point arithmetic (`f16`, `Vec2h`, `Vec3h`, `Vec4h`).
    export shader_f16: bool
    /// 16-bit scalar/vector loads and stores in storage and uniform buffers.
    export storage_16bit: bool
    /// Basic subgroup / wave identity and barriers.
    export subgroup_basic: bool
    /// Subgroup / wave vote operations (`WaveAll`, `WaveAny`, `WaveAllEq`).
    export subgroup_vote: bool
    /// Subgroup / wave arithmetic reductions and prefix scans.
    export subgroup_arithmetic: bool
    /// Subgroup / wave ballot and broadcast operations.
    export subgroup_ballot: bool
    /// Subgroup / wave general shuffle operations.
    export subgroup_shuffle: bool
    /// Subgroup / wave relative shuffle operations.
    export subgroup_shuffle_relative: bool
    /// Subgroup / wave clustered operations.
    export subgroup_clustered: bool
    /// Subgroup / wave quad operations.
    export subgroup_quad: bool
    sealed: u8
}

/// No optional feature.
export const NoFeatures: Features = Zero[Features]()

/// Names one adapter across runs while it is present: its backend and its
/// LUID (DXGI's AdapterLuid, Vulkan's deviceLUID).
export struct AdapterId {
    export backend: Backend
    export luid: u64
}

/// One adapter Adapters found. Its Format line, for logs, names the adapter,
/// the backend with its version, and the driver:
/// "GeForce RTX 5080, Vulkan 1.4.325, driver NVIDIA 591.44".
export struct AdapterInfo {
    export id: AdapterId
    export name: str
    export vendor: u32
    export device: u32
    export kind: AdapterKind
    export limits: DeviceLimits
    export features: Features
    /// The driver's number as the backend gives it: Vulkan's driverVersion,
    /// which every vendor packs in its own way, or the four 16-bit parts of
    /// the D3D12 driver's version. Equal numbers of one backend and vendor
    /// are the same driver; 0 when the driver tells none.
    export driver_version: u64
    /// Vulkan's apiVersion, or the highest D3D12 feature level, 0xc100 for
    /// 12_1.
    export api_version: u32
    driver_text: vk.DriverText
}

impl Format for AdapterInfo {
    Format(&self, w: mut Writer): WriteError!void {
        api := self.api_version
        try w.Str(self.name)
        match self.id.backend {
            .D3d12 {
                try Print(w, ", Direct3D 12 feature level {major}_{minor}", (
                    major: api >> 12,
                    minor: (api >> 8) & 0xF,
                ))
            }
            .Vulkan {
                try Print(w, ", Vulkan {major}.{minor}.{patch}", (
                    major: (api >> 22) & 0x7F,
                    minor: (api >> 12) & 0x3FF,
                    patch: api & 0xFFF,
                ))
            }
            .Auto {}
        }
        try w.Str(", driver ")
        if self.driver_text.len > 0 {
            try w.Bytes(self.driver_text.bytes[0..self.driver_text.len])
            return
        }
        v := self.driver_version
        try Print(w, "{a}.{b}.{c}.{d}", (
            a: v >> 48,
            b: (v >> 32) & 0xFFFF,
            c: (v >> 16) & 0xFFFF,
            d: v & 0xFFFF,
        ))
    }
}

/// How Open chooses and makes a device. Start from DefaultDeviceOptions
/// and assign the fields you change.
export struct DeviceOptions {
    export backend: Backend
    export power: Power
    /// Only a software adapter qualifies.
    export software: bool
    /// some: exactly this adapter (from Adapters); NoAdapter when it is gone.
    export adapter: ?AdapterId
    export debug: DebugMode
    /// Frames the CPU may record ahead of the GPU before Acquire waits: 1 to 3.
    export frames_in_flight: int
    /// Optional features; Open fails with Missing when the adapter lacks one.
    export features: Features
    /// Shader-visible CBV/SRV/UAV descriptors the device reserves (D3D12)
    /// or sizes its pools for (Vulkan).
    export descriptors: int
    sealed: u8
}

/// Auto backend, default power, no software, DebugMode.Off, two frames in
/// flight, no optional features, 65,536 descriptors.
export const DefaultDeviceOptions: DeviceOptions = DeviceOptions(
    backend: Backend.Auto,
    power: Power.Default,
    software: false,
    adapter: none,
    debug: DebugMode.Off,
    frames_in_flight: 2,
    features: NoFeatures,
    descriptors: 65536,
    sealed: 0,
)
