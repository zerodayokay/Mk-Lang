// Why: emitting and disassembling SPIR-V 1.6 binaries directly in pure Go
// requires exact Khronos SPIR-V 1.6 + GLSL.std.450 + SPV_KHR_ray_query opcode
// and enum constants with zero external toolchain dependencies.
//
// What: SPIR-V 1.6 magic/version constants, opcodes, capabilities, execution
// models/modes, storage classes, decorations, built-ins, image dims/formats,
// scopes, memory semantics, and GLSL.std.450 instruction numbers.
//
// How: all values match the official Khronos SPIR-V Unified Registry 1.6 and
// std/gpu/spirv.mk's validator tables.

package spirv

const (
	MagicNumber   uint32 = 0x07230203
	Version16     uint32 = 0x00010600
	GeneratorMk   uint32 = 0x00000000
	AddressingLog uint32 = 0 // Logical
	MemoryGLSL450 uint32 = 1 // GLSL450
)

// Core & KHR SPIR-V Opcodes.
const (
	OpNop                  uint16 = 0
	OpName                 uint16 = 5
	OpMemberName           uint16 = 6
	OpExtension            uint16 = 10
	OpExtInstImport        uint16 = 11
	OpExtInst              uint16 = 12
	OpMemoryModel          uint16 = 14
	OpEntryPoint           uint16 = 15
	OpExecutionMode        uint16 = 16
	OpCapability           uint16 = 17
	OpTypeVoid             uint16 = 19
	OpTypeBool             uint16 = 20
	OpTypeInt              uint16 = 21
	OpTypeFloat            uint16 = 22
	OpTypeVector           uint16 = 23
	OpTypeMatrix           uint16 = 24
	OpTypeImage            uint16 = 25
	OpTypeSampler          uint16 = 26
	OpTypeSampledImage     uint16 = 27
	OpTypeArray            uint16 = 28
	OpTypeRuntimeArray     uint16 = 29
	OpTypeStruct           uint16 = 30
	OpTypePointer          uint16 = 32
	OpTypeFunction         uint16 = 33
	OpConstantTrue         uint16 = 41
	OpConstantFalse        uint16 = 42
	OpConstant             uint16 = 43
	OpConstantComposite    uint16 = 44
	OpConstantNull         uint16 = 46
	OpFunction             uint16 = 54
	OpFunctionParameter    uint16 = 55
	OpFunctionEnd          uint16 = 56
	OpFunctionCall         uint16 = 57
	OpVariable             uint16 = 59
	OpLoad                 uint16 = 61
	OpStore                uint16 = 62
	OpAccessChain          uint16 = 65
	OpArrayLength          uint16 = 68
	OpDecorate             uint16 = 71
	OpMemberDecorate       uint16 = 72
	OpVectorExtractDynamic uint16 = 77
	OpVectorShuffle        uint16 = 79
	OpCompositeConstruct   uint16 = 80
	OpCompositeExtract     uint16 = 81
	OpSampledImage         uint16 = 86
	OpImageSampleImplLod   uint16 = 87
	OpImageSampleExplLod   uint16 = 88
	OpImageSampleDrefImpl  uint16 = 89
	OpImageSampleDrefExpl  uint16 = 90
	OpImageFetch           uint16 = 95
	OpImageRead            uint16 = 98
	OpImageWrite           uint16 = 99
	OpImageQuerySizeLod    uint16 = 103
	OpImageQuerySize       uint16 = 104
	OpConvertFToU          uint16 = 109
	OpConvertFToS          uint16 = 110
	OpConvertSToF          uint16 = 111
	OpConvertUToF          uint16 = 112
	OpFConvert             uint16 = 115
	OpBitcast              uint16 = 124
	OpSNegate              uint16 = 126
	OpFNegate              uint16 = 127
	OpIAdd                 uint16 = 128
	OpFAdd                 uint16 = 129
	OpISub                 uint16 = 130
	OpFSub                 uint16 = 131
	OpIMul                 uint16 = 132
	OpFMul                 uint16 = 133
	OpUDiv                 uint16 = 134
	OpSDiv                 uint16 = 135
	OpFDiv                 uint16 = 136
	OpUMod                 uint16 = 137
	OpSRem                 uint16 = 138
	OpFRem                 uint16 = 140
	OpDot                  uint16 = 148
	OpAny                  uint16 = 154
	OpAll                  uint16 = 155
	OpIsNan                uint16 = 156
	OpIsInf                uint16 = 157
	OpLogicalEqual         uint16 = 164
	OpLogicalNotEqual      uint16 = 165
	OpLogicalOr            uint16 = 166
	OpLogicalAnd           uint16 = 167
	OpLogicalNot           uint16 = 168
	OpSelect               uint16 = 169
	OpIEqual               uint16 = 170
	OpINotEqual            uint16 = 171
	OpUGreaterThan         uint16 = 172
	OpSGreaterThan         uint16 = 173
	OpUGreaterThanEqual    uint16 = 174
	OpSGreaterThanEqual    uint16 = 175
	OpULessThan            uint16 = 176
	OpSLessThan            uint16 = 177
	OpULessThanEqual       uint16 = 178
	OpSLessThanEqual       uint16 = 179
	OpFOrdEqual            uint16 = 180
	OpFOrdNotEqual         uint16 = 182
	OpFUnordNotEqual       uint16 = 183
	OpFOrdLessThan         uint16 = 184
	OpFOrdGreaterThan      uint16 = 186
	OpFOrdLessThanEqual    uint16 = 188
	OpFOrdGreaterThanEq    uint16 = 190
	OpShiftRightLogical    uint16 = 194
	OpShiftRightArith      uint16 = 195
	OpShiftLeftLogical     uint16 = 196
	OpBitwiseOr            uint16 = 197
	OpBitwiseXor           uint16 = 198
	OpBitwiseAnd           uint16 = 199
	OpNot                  uint16 = 200
	OpBitReverse           uint16 = 204
	OpBitCount             uint16 = 205
	OpDPdx                 uint16 = 207
	OpDPdy                 uint16 = 208
	OpFwidth               uint16 = 209
	OpDPdxFine             uint16 = 210
	OpDPdyFine             uint16 = 211
	OpFwidthFine           uint16 = 212
	OpDPdxCoarse           uint16 = 213
	OpDPdyCoarse           uint16 = 214
	OpFwidthCoarse         uint16 = 215
	OpControlBarrier       uint16 = 224
	OpMemoryBarrier        uint16 = 225
	OpAtomicExchange       uint16 = 229
	OpAtomicCompareExch    uint16 = 230
	OpAtomicIAdd           uint16 = 234
	OpAtomicISub           uint16 = 235
	OpAtomicSMin           uint16 = 236
	OpAtomicUMin           uint16 = 237
	OpAtomicSMax           uint16 = 238
	OpAtomicUMax           uint16 = 239
	OpAtomicAnd            uint16 = 240
	OpAtomicOr             uint16 = 241
	OpAtomicXor            uint16 = 242
	OpLoopMerge            uint16 = 246
	OpSelectionMerge       uint16 = 247
	OpLabel                uint16 = 248
	OpBranch               uint16 = 249
	OpBranchConditional    uint16 = 250
	OpSwitch               uint16 = 251
	OpReturn               uint16 = 253
	OpReturnValue          uint16 = 254
	OpUnreachable          uint16 = 255
	OpCopyLogical          uint16 = 400
	OpTerminateInvocation  uint16 = 4416
	OpDemoteToHelperInvoc  uint16 = 5380

	// Subgroup (GroupNonUniform) opcodes (SPIR-V 1.3+).
	OpGroupNonUniformElect          uint16 = 333
	OpGroupNonUniformAll            uint16 = 334
	OpGroupNonUniformAny            uint16 = 335
	OpGroupNonUniformAllEqual       uint16 = 336
	OpGroupNonUniformBroadcast      uint16 = 337
	OpGroupNonUniformBroadcastFirst uint16 = 338
	OpGroupNonUniformBallot         uint16 = 339
	OpGroupNonUniformBallotBitCount uint16 = 342
	OpGroupNonUniformBallotFindLSB  uint16 = 343
	OpGroupNonUniformShuffle        uint16 = 345
	OpGroupNonUniformShuffleXor     uint16 = 346
	OpGroupNonUniformShuffleUp      uint16 = 347
	OpGroupNonUniformShuffleDown    uint16 = 348
	OpGroupNonUniformIAdd           uint16 = 349
	OpGroupNonUniformFAdd           uint16 = 350
	OpGroupNonUniformSMin           uint16 = 353
	OpGroupNonUniformUMin           uint16 = 354
	OpGroupNonUniformFMin           uint16 = 355
	OpGroupNonUniformSMax           uint16 = 356
	OpGroupNonUniformUMax           uint16 = 357
	OpGroupNonUniformFMax           uint16 = 358
	OpGroupNonUniformBitwiseAnd     uint16 = 359
	OpGroupNonUniformBitwiseOr      uint16 = 360
	OpGroupNonUniformBitwiseXor     uint16 = 361
	OpGroupNonUniformQuadSwap       uint16 = 366

	// SPV_KHR_ray_query opcodes.
	OpTypeRayQueryKHR                               uint16 = 4472
	OpRayQueryInitializeKHR                         uint16 = 4473
	OpRayQueryTerminateKHR                          uint16 = 4474
	OpRayQueryConfirmIntersectionKHR                uint16 = 4476
	OpRayQueryProceedKHR                            uint16 = 4477
	OpRayQueryGetIntersectionTypeKHR                uint16 = 4479
	OpRayQueryGetIntersectionTKHR                   uint16 = 6018
	OpRayQueryGetIntersectionInstanceCustomIndexKHR uint16 = 6019
	OpRayQueryGetIntersectionInstanceIdKHR          uint16 = 6020
	OpRayQueryGetIntersectionGeometryIndexKHR       uint16 = 6022
	OpRayQueryGetIntersectionPrimitiveIndexKHR      uint16 = 6023
	OpRayQueryGetIntersectionBarycentricsKHR        uint16 = 6024
	OpRayQueryGetIntersectionFrontFaceKHR           uint16 = 6025
	OpRayQueryGetIntersectionObjectToWorldKHR       uint16 = 6031
	OpRayQueryGetIntersectionWorldToObjectKHR       uint16 = 6032
	OpTypeAccelerationStructureKHR                  uint16 = 5341
)

// Capabilities.
const (
	CapShader                         uint32 = 1
	CapFloat16                        uint32 = 9
	CapSampleRateShading              uint32 = 35
	CapSampledCubeArray               uint32 = 45
	CapStorageImageExtendedFormats    uint32 = 49
	CapImageQuery                     uint32 = 50
	CapDerivativeControl              uint32 = 51
	CapGroupNonUniform                uint32 = 61
	CapGroupNonUniformVote            uint32 = 62
	CapGroupNonUniformArithmetic      uint32 = 63
	CapGroupNonUniformBallot          uint32 = 64
	CapGroupNonUniformShuffle         uint32 = 65
	CapGroupNonUniformShuffleRelative uint32 = 66
	CapGroupNonUniformClustered       uint32 = 67
	CapGroupNonUniformQuad            uint32 = 68
	CapDrawParameters                 uint32 = 4427
	CapStorageBuffer16BitAccess       uint32 = 4433
	CapUniformAndStorageBuffer16Bit   uint32 = 4434
	CapSignedZeroInfNanPreserve       uint32 = 4466
	CapRayQueryKHR                    uint32 = 4472
	CapDemoteToHelperInvocation       uint32 = 5379
)

// Execution Models.
const (
	ExecModelVertex    uint32 = 0
	ExecModelFragment  uint32 = 4
	ExecModelGLCompute uint32 = 5
)

// Execution Modes.
const (
	ExecModeOriginUpperLeft         uint32 = 7
	ExecModeDepthReplacing          uint32 = 12
	ExecModeLocalSize               uint32 = 17
	ExecModeSignedZeroInfNanPreserv uint32 = 4461
)

// Storage Classes.
const (
	SCUniformConstant uint32 = 0
	SCInput           uint32 = 1
	SCUniform         uint32 = 2
	SCOutput          uint32 = 3
	SCWorkgroup       uint32 = 4
	SCPrivate         uint32 = 6
	SCFunction        uint32 = 7
	SCPushConstant    uint32 = 9
	SCStorageBuffer   uint32 = 12
)

// Decorations.
const (
	DecBlock         uint32 = 2
	DecArrayStride   uint32 = 6
	DecNoPerspective uint32 = 13
	DecFlat          uint32 = 14
	DecBuiltIn       uint32 = 11
	DecNoContraction uint32 = 42
	DecNonWritable   uint32 = 24
	DecLocation      uint32 = 30
	DecBinding       uint32 = 33
	DecDescriptorSet uint32 = 34
	DecOffset        uint32 = 35
)

// BuiltIns.
const (
	BuiltInPosition             uint32 = 0
	BuiltInFragCoord            uint32 = 15
	BuiltInFrontFacing          uint32 = 17
	BuiltInSampleId             uint32 = 18
	BuiltInFragDepth            uint32 = 22
	BuiltInNumWorkgroups        uint32 = 24
	BuiltInWorkgroupId          uint32 = 26
	BuiltInLocalInvocationId    uint32 = 27
	BuiltInGlobalInvocationId   uint32 = 28
	BuiltInLocalInvocationIndex uint32 = 29
	BuiltInSubgroupSize         uint32 = 36
	BuiltInNumSubgroups         uint32 = 38
	BuiltInSubgroupId           uint32 = 40
	BuiltInSubgroupLocalInvId   uint32 = 41
	BuiltInVertexIndex          uint32 = 42
	BuiltInInstanceIndex        uint32 = 43
	BuiltInBaseVertex           uint32 = 4424
	BuiltInBaseInstance         uint32 = 4425
)

// Image Dimensions & Formats.
const (
	Dim2D   uint32 = 1
	Dim3D   uint32 = 2
	DimCube uint32 = 3

	ImgFmtUnknown  uint32 = 0
	ImgFmtRgba32f  uint32 = 1
	ImgFmtRgba16f  uint32 = 2
	ImgFmtR32f     uint32 = 3
	ImgFmtRgba8    uint32 = 4
	ImgFmtRgba8Sn  uint32 = 5
	ImgFmtRg32f    uint32 = 6
	ImgFmtRgba32i  uint32 = 21
	ImgFmtRgba16i  uint32 = 22
	ImgFmtRgba8i   uint32 = 23
	ImgFmtR32i     uint32 = 24
	ImgFmtRgba32ui uint32 = 30
	ImgFmtRgba16ui uint32 = 31
	ImgFmtRgba8ui  uint32 = 32
	ImgFmtR32ui    uint32 = 33
	ImgFmtRg32ui   uint32 = 35

	ImageOpBias   uint32 = 0x01
	ImageOpLod    uint32 = 0x02
	ImageOpGrad   uint32 = 0x04
	ImageOpSample uint32 = 0x40
)

// Scopes, Memory Semantics, Group Operations.
const (
	ScopeDevice    uint32 = 1
	ScopeWorkgroup uint32 = 2
	ScopeSubgroup  uint32 = 3

	MemSemNone          uint32 = 0x0
	MemSemAcqRel        uint32 = 0x8
	MemSemUniformMemory uint32 = 0x40
	MemSemWorkgroupMem  uint32 = 0x100
	MemSemImageMemory   uint32 = 0x800

	GroupOpReduce        uint32 = 0
	GroupOpInclusiveScan uint32 = 1
	GroupOpExclusiveScan uint32 = 2

	IntersectionCandidate uint32 = 0
	IntersectionCommitted uint32 = 1
)

// GLSL.std.450 Extended Instructions.
const (
	GLSLRound           uint32 = 1
	GLSLRoundEven       uint32 = 2
	GLSLTrunc           uint32 = 3
	GLSLFAbs            uint32 = 4
	GLSLSAbs            uint32 = 5
	GLSLFSign           uint32 = 6
	GLSLFloor           uint32 = 8
	GLSLCeil            uint32 = 9
	GLSLFract           uint32 = 10
	GLSLSin             uint32 = 13
	GLSLCos             uint32 = 14
	GLSLTan             uint32 = 15
	GLSLAsin            uint32 = 16
	GLSLAcos            uint32 = 17
	GLSLAtan            uint32 = 18
	GLSLSinh            uint32 = 19
	GLSLCosh            uint32 = 20
	GLSLTanh            uint32 = 21
	GLSLAtan2           uint32 = 25
	GLSLPow             uint32 = 26
	GLSLExp             uint32 = 27
	GLSLLog             uint32 = 28
	GLSLExp2            uint32 = 29
	GLSLLog2            uint32 = 30
	GLSLSqrt            uint32 = 31
	GLSLInverseSqrt     uint32 = 32
	GLSLFMin            uint32 = 37
	GLSLUMin            uint32 = 38
	GLSLSMin            uint32 = 39
	GLSLFMax            uint32 = 40
	GLSLUMax            uint32 = 41
	GLSLSMax            uint32 = 42
	GLSLFClamp          uint32 = 43
	GLSLUClamp          uint32 = 44
	GLSLSClamp          uint32 = 45
	GLSLFMix            uint32 = 46
	GLSLStep            uint32 = 48
	GLSLSmoothStep      uint32 = 49
	GLSLFma             uint32 = 50
	GLSLPackSnorm4x8    uint32 = 54
	GLSLPackUnorm4x8    uint32 = 55
	GLSLPackSnorm2x16   uint32 = 56
	GLSLPackUnorm2x16   uint32 = 57
	GLSLPackHalf2x16    uint32 = 58
	GLSLUnpackSnorm2x16 uint32 = 60
	GLSLUnpackUnorm2x16 uint32 = 61
	GLSLUnpackHalf2x16  uint32 = 62
	GLSLUnpackSnorm4x8  uint32 = 63
	GLSLUnpackUnorm4x8  uint32 = 64
	GLSLLength          uint32 = 66
	GLSLDistance        uint32 = 67
	GLSLCross           uint32 = 68
	GLSLNormalize       uint32 = 69
	GLSLFaceForward     uint32 = 70
	GLSLReflect         uint32 = 71
	GLSLRefract         uint32 = 72
	GLSLFindILsb        uint32 = 73
	GLSLFindSMsb        uint32 = 74
	GLSLFindUMsb        uint32 = 75
)
