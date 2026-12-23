// Why: a picture or a timing is only comparable with another when both say
// which driver made them.
//
// What: AdapterVersions and ReadVersions.
//
// How: DXGI answers the version of the user mode driver when it is asked for
// the interfaces of Direct3D 10, and the device names the best feature level of
// those it is given. Neither is needed to open a device, so a failure is 0.

import c.d3d12
import c.dxgi
import c.windows
import std.raw

/// What an adapter says of its driver.
export struct AdapterVersions {
    /// Four 16-bit parts, the first one highest.
    export driver: u64
    /// D3D_FEATURE_LEVEL, 0xc100 for 12_1.
    export feature_level: u32
}

ReadVersions(ad: *dxgi.IdxgiAdapter1, dev: *d3d12.ID3D12Device): AdapterVersions {
    var out := Zero[AdapterVersions]()
    if Target.os != Os.Windows || raw.IsNull(ad) || raw.IsNull(dev) {
        return out
    }
    unsafe "ad and dev are live, and levels outlives the query that reads it" {
        var v := Zero[windows.LargeInteger]()
        if (*ad).CheckInterfaceSupport(raw.Of(&dxgi.IidIdxgiDevice), raw.OfMut(mut v)) >= 0 {
            out.driver = Trunc[u64](v.QuadPart())
        }
        levels := [
            d3d12.D3dFeatureLevel110,
            d3d12.D3dFeatureLevel111,
            d3d12.D3dFeatureLevel120,
            d3d12.D3dFeatureLevel121,
            d3d12.D3dFeatureLevel122,
        ]
        var fl := Zero[d3d12.D3d12FeatureDataFeatureLevels]()
        fl.num_feature_levels = Cast[windows.Uint](levels.Len())
        fl.p_feature_levels_requested = raw.Data(&levels)
        if (*dev).CheckFeatureSupport(
            d3d12.D3d12FeatureFeatureLevels,
            raw.PtrCast[d3d12.D3d12FeatureDataFeatureLevels, void](raw.OfMut(mut fl)),
            Cast[windows.Uint](SizeOf[d3d12.D3d12FeatureDataFeatureLevels]()),
        ) >= 0 {
            out.feature_level = Cast[u32](fl.max_supported_feature_level)
        }
    }
    return out
}
