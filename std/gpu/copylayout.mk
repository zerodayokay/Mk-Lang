// Why: buffer-to-texture and texture-to-buffer copies must satisfy both
// D3D12's 256-byte row pitch and 512-byte offset alignment, Vulkan's texel
// block alignment, and depth24plus depth-copy restrictions.
//
// What: CopyFootprint, ComputeCopyFootprint, ValidateCopyRegion,
// ValidateBufferCopy, and MipDimension.
//
// How: pure checked i64 arithmetic with explicit refusals before overflow.

struct CopyFootprint {
    block_bytes: int
    block_w: int
    block_h: int
    blocks_x: int
    blocks_y: int
    row_bytes: int
    total_bytes: int
}

MipDim(base: int, mip: int): int {
    var v := base >> mip
    if v < 1 {
        return 1
    }
    return v
}

ComputeCopyFootprint(
    format: TextureFormat,
    aspect: Aspect,
    layout: DataLayout,
    size: Extent,
    buf_size: int,
): Invalid!CopyFootprint {
    if size.width <= 0 || size.height <= 0 || size.layers <= 0 {
        fail Invalid(misuse: Misuse.ExtentMismatch, at: -1)
    }
    row := RowOf(format)
    var block_bytes := int(row.block_bytes)
    match format {
        .Depth24PlusStencil8 {
            match aspect {
                .Stencil { block_bytes = 1 }
                _ { fail Invalid(misuse: Misuse.BadCopyAspect, at: -1) }
            }
        }
        .Depth32FloatStencil8 {
            match aspect {
                .Depth { block_bytes = 4 }
                .Stencil { block_bytes = 1 }
                _ { fail Invalid(misuse: Misuse.BadCopyAspect, at: -1) }
            }
        }
        .Depth16Unorm | .Depth32Float {
            match aspect {
                .All | .Depth {}
                _ { fail Invalid(misuse: Misuse.BadCopyAspect, at: -1) }
            }
        }
        _ {
            match aspect {
                .All {}
                _ { fail Invalid(misuse: Misuse.BadCopyAspect, at: -1) }
            }
        }
    }
    bw := int(row.block_w)
    bh := int(row.block_h)
    blocks_x := (size.width - 1) / bw + 1
    blocks_y := (size.height - 1) / bh + 1
    if blocks_x > 0x7FFFFFFF_FFFFFFFF / block_bytes {
        fail Invalid(misuse: Misuse.RangeOutOfBounds, at: -1)
    }
    row_bytes := blocks_x * block_bytes

    if layout.offset < 0 || layout.offset % 512 != 0 {
        fail Invalid(misuse: Misuse.AlignmentOffset, at: -1)
    }
    if layout.bytes_per_row < row_bytes || layout.bytes_per_row % 256 != 0 {
        fail Invalid(misuse: Misuse.AlignmentRowPitch, at: -1)
    }
    if layout.rows_per_layer < 0 {
        fail Invalid(misuse: Misuse.ExtentMismatch, at: -1)
    }
    rows_per_layer := if layout.rows_per_layer == 0 { blocks_y } else { layout.rows_per_layer }
    if rows_per_layer < blocks_y {
        fail Invalid(misuse: Misuse.ExtentMismatch, at: -1)
    }

    // Reserve the last row before counting full pitches. Never form an
    // unused layer stride or add an untrusted span to the start offset.
    if layout.offset > buf_size || row_bytes > buf_size - layout.offset {
        fail Invalid(misuse: Misuse.RangeOutOfBounds, at: -1)
    }
    pitches := (buf_size - layout.offset - row_bytes) / layout.bytes_per_row
    last := blocks_y - 1
    if last > pitches || size.layers - 1 > (pitches - last) / rows_per_layer {
        fail Invalid(misuse: Misuse.RangeOutOfBounds, at: -1)
    }
    span := ((size.layers - 1) * rows_per_layer + last) * layout.bytes_per_row + row_bytes
    return CopyFootprint(
        block_bytes,
        block_w: bw,
        block_h: bh,
        blocks_x,
        blocks_y,
        row_bytes,
        total_bytes: span,
    )
}

ValidateTexRegion(
    tex_fmt: TextureFormat,
    tex_w: int,
    tex_h: int,
    tex_layers: int,
    tex_mips: int,
    tex_samples: int,
    reg: TextureRegion,
    size: Extent,
): Invalid!void {
    if tex_samples != 1 {
        fail Invalid(misuse: Misuse.SamplesMismatch, at: -1)
    }
    if size.width <= 0 || size.height <= 0 || size.layers <= 0 {
        fail Invalid(misuse: Misuse.ExtentMismatch, at: -1)
    }
    if reg.mip < 0 || reg.mip >= tex_mips || reg.layer < 0 || reg.layer > tex_layers || size.layers > tex_layers - reg.layer {
        fail Invalid(misuse: Misuse.RangeOutOfBounds, at: -1)
    }
    mw := MipDim(tex_w, reg.mip)
    mh := MipDim(tex_h, reg.mip)
    if reg.x < 0 || reg.y < 0 || size.width > mw - reg.x || size.height > mh - reg.y {
        fail Invalid(misuse: Misuse.RangeOutOfBounds, at: -1)
    }
    row := RowOf(tex_fmt)
    bw := int(row.block_w)
    bh := int(row.block_h)
    if bw > 1 || bh > 1 {
        if reg.x % bw != 0 || reg.y % bh != 0 {
            fail Invalid(misuse: Misuse.AlignmentOffset, at: -1)
        }
        if (size.width % bw != 0 && reg.x + size.width != mw) || (size.height % bh != 0 && reg.y + size.height != mh) {
            fail Invalid(misuse: Misuse.ExtentMismatch, at: -1)
        }
    }
}
