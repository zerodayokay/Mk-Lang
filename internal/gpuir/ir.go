// Why: SPIR-V 1.6 and HLSL SM 6.0+ share identical shader semantics (types,
// resource bindings, stage I/O, structured control flow, uniformity, bounds
// guards, inline ray queries, wave ops, and capability requirements) that
// should be lowered once from monomorphized MIR and emitted to both backends.
//
// What: the structured GPU IR data model (Module, TypeTable, Binding, StageIO,
// ImmediateVar, WorkgroupVar, Capabilities, Func, Local, Stmt, LValue, Expr)
// and SubgroupOp / VertexFormat / StorageTexFmt enums matching std.gpu.
//
// How: all GPU types are interned in a deterministic TypeTable per Module.
// Matrices (Mat2f/3f/3x4f/4f) stay explicit row-major structs of Vec*f rows so
// CPU, SPIR-V, and HLSL layouts match byte-for-byte with zero transpose quirks.

package gpuir

import (
	"fmt"
	"math"

	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// Stage identifies a shader execution stage.
type Stage uint8

const (
	StageCompute Stage = iota + 1
	StageVertex
	StageFragment
)

func (s Stage) String() string {
	switch s {
	case StageCompute:
		return "compute"
	case StageVertex:
		return "vertex"
	case StageFragment:
		return "fragment"
	default:
		return "unknown"
	}
}

// Subgroup capability bitmask flags (must match std/gpu/shader_types.mk).
const (
	SubgroupOpBasic           uint32 = 1 << 0
	SubgroupOpVote            uint32 = 1 << 1
	SubgroupOpArithmetic      uint32 = 1 << 2
	SubgroupOpBallot          uint32 = 1 << 3
	SubgroupOpShuffle         uint32 = 1 << 4
	SubgroupOpShuffleRelative uint32 = 1 << 5
	SubgroupOpClustered       uint32 = 1 << 6
	SubgroupOpQuad            uint32 = 1 << 7
)

// TypeID indexes Module.Types.List.
type TypeID uint32

const NoType TypeID = math.MaxUint32

// TypeKind discriminates GPU IR types.
type TypeKind uint8

const (
	TyVoid TypeKind = iota
	TyBool
	TyI32
	TyU32
	TyF32
	TyF16
	TyVec
	TyArray
	TyStruct
	TyRayQuery
)

// StructField is one field of a GPUIR struct.
type StructField struct {
	Name   string
	Type   TypeID
	Offset uint32
}

// Type describes a concrete GPU type.
type Type struct {
	Kind   TypeKind
	Elem   TypeID        // TyVec, TyArray
	Len    uint32        // TyVec (2..4), TyArray
	Stride uint32        // TyArray element stride in bytes
	Name   string        // TyStruct
	Fields []StructField // TyStruct
	Size   uint32
	Align  uint32
	HasF16 bool // transitively contains TyF16
}

// TypeTable interns concrete GPU types in deterministic creation order.
type TypeTable struct {
	List []Type
	// Pre-interned scalar IDs.
	Void     TypeID
	Bool     TypeID
	I32      TypeID
	U32      TypeID
	F32      TypeID
	F16      TypeID
	RayQuery TypeID

	vecs   map[[2]uint32]TypeID
	arrays map[[3]uint32]TypeID
}

// NewTypeTable initializes a TypeTable with the scalar primitives pre-interned.
func NewTypeTable() *TypeTable {
	tt := &TypeTable{
		vecs:   map[[2]uint32]TypeID{},
		arrays: map[[3]uint32]TypeID{},
	}
	tt.Void = tt.add(Type{Kind: TyVoid, Size: 0, Align: 1})
	tt.Bool = tt.add(Type{Kind: TyBool, Size: 1, Align: 1})
	tt.I32 = tt.add(Type{Kind: TyI32, Size: 4, Align: 4})
	tt.U32 = tt.add(Type{Kind: TyU32, Size: 4, Align: 4})
	tt.F32 = tt.add(Type{Kind: TyF32, Size: 4, Align: 4})
	tt.F16 = tt.add(Type{Kind: TyF16, Size: 2, Align: 2, HasF16: true})
	tt.RayQuery = tt.add(Type{Kind: TyRayQuery, Size: 0, Align: 1})
	return tt
}

func (tt *TypeTable) add(t Type) TypeID {
	id := TypeID(len(tt.List))
	tt.List = append(tt.List, t)
	return id
}

func (tt *TypeTable) Get(id TypeID) Type {
	return tt.List[id]
}

// Vec interns a 2..4 component vector of scalar elem.
func (tt *TypeTable) Vec(elem TypeID, n uint32) TypeID {
	k := [2]uint32{uint32(elem), n}
	if id, ok := tt.vecs[k]; ok {
		return id
	}
	et := tt.List[elem]
	sz := et.Size * n
	al := et.Align
	if n == 2 {
		al = et.Align * 2
	} else if n >= 3 {
		al = et.Align * 4
	}
	// Note: Vec3f in Mk has size 12, align 4 (packed scalar struct layout).
	// Keep GPUIR Size = et.Size*n and Align = et.Align to match Mk CPU layout!
	al = et.Align
	id := tt.add(Type{
		Kind:   TyVec,
		Elem:   elem,
		Len:    n,
		Size:   sz,
		Align:  al,
		HasF16: et.HasF16,
	})
	tt.vecs[k] = id
	return id
}

// Array interns a fixed-length array [n]elem with explicit byte stride.
func (tt *TypeTable) Array(elem TypeID, n, stride uint32) TypeID {
	et := tt.List[elem]
	if stride == 0 {
		stride = et.Size
	}
	k := [3]uint32{uint32(elem), n, stride}
	if id, ok := tt.arrays[k]; ok {
		return id
	}
	id := tt.add(Type{
		Kind:   TyArray,
		Elem:   elem,
		Len:    n,
		Stride: stride,
		Size:   stride * n,
		Align:  et.Align,
		HasF16: et.HasF16,
	})
	tt.arrays[k] = id
	return id
}

// Struct adds a named struct type.
func (tt *TypeTable) Struct(name string, fields []StructField, size, align uint32) TypeID {
	hasF16 := false
	for _, f := range fields {
		if tt.List[f.Type].HasF16 {
			hasF16 = true
		}
	}
	return tt.add(Type{
		Kind:   TyStruct,
		Name:   name,
		Fields: fields,
		Size:   size,
		Align:  align,
		HasF16: hasF16,
	})
}

func (tt *TypeTable) IsFloat(id TypeID) bool {
	t := tt.List[id]
	if t.Kind == TyVec {
		t = tt.List[t.Elem]
	}
	return t.Kind == TyF32 || t.Kind == TyF16
}

func (tt *TypeTable) IsSignedInt(id TypeID) bool {
	t := tt.List[id]
	if t.Kind == TyVec {
		t = tt.List[t.Elem]
	}
	return t.Kind == TyI32
}

func (tt *TypeTable) IsUnsignedInt(id TypeID) bool {
	t := tt.List[id]
	if t.Kind == TyVec {
		t = tt.List[t.Elem]
	}
	return t.Kind == TyU32
}

func (tt *TypeTable) IsInt(id TypeID) bool {
	return tt.IsSignedInt(id) || tt.IsUnsignedInt(id)
}

func (tt *TypeTable) IsBool(id TypeID) bool {
	t := tt.List[id]
	if t.Kind == TyVec {
		t = tt.List[t.Elem]
	}
	return t.Kind == TyBool
}

// BindKind classifies a shader resource binding.
type BindKind uint8

const (
	BindUniform BindKind = iota + 1
	BindDynamicUniform
	BindStorageRO
	BindStorageRW
	BindSampler
	BindCompareSampler
	BindTexture
	BindStorageTexRO
	BindStorageTexRW
	BindAccelStruct
)

// TexDim matches std.gpu ViewDimension.
type TexDim uint8

const (
	Dim2D TexDim = iota
	Dim2DArray
	DimCube
	DimCubeArray
	Dim2DMS
	Dim3D
)

// TexSampleKind matches std.gpu SampleType.
type TexSampleKind uint8

const (
	SampleFloat TexSampleKind = iota
	SampleUint
	SampleSint
	SampleDepth
)

// StorageTexFmt identifies a storage texture image format.
type StorageTexFmt uint8

// SampleKind is the numeric component type of image loads and stores.
func (f StorageTexFmt) SampleKind() TexSampleKind {
	switch f {
	case FmtRgba8Uint, FmtRgba16Uint, FmtRgba32Uint, FmtR32Uint, FmtRg32Uint:
		return SampleUint
	case FmtRgba8Sint, FmtRgba16Sint, FmtR32Sint:
		return SampleSint
	default:
		return SampleFloat
	}
}

const (
	FmtNone StorageTexFmt = iota
	FmtRgba8Unorm
	FmtRgba8Snorm
	FmtRgba8Uint
	FmtRgba8Sint
	FmtRgba16Float
	FmtRgba16Uint
	FmtRgba16Sint
	FmtRgba32Float
	FmtRgba32Uint
	FmtR32Float
	FmtR32Uint
	FmtR32Sint
	FmtRg32Float
	FmtRg32Uint
)

// Binding describes one descriptor binding at (Group, Slot).
type Binding struct {
	ID         uint32
	Name       string
	Group      uint32
	Slot       uint32
	Kind       BindKind
	ElemType   TypeID // buffer element / uniform struct type; NoType for samplers/accel
	MinSize    uint32
	Stride     uint32
	Dim        TexDim
	SampleKind TexSampleKind
	StorageFmt StorageTexFmt
	ReadOnly   bool
}

// ImmediateVar describes the shader's single push-immediate block (<= 128 bytes).
type ImmediateVar struct {
	Name string
	Type TypeID
	Size uint32
}

// WorkgroupVar describes one compute-shader groupshared variable.
type WorkgroupVar struct {
	ID   uint32
	Name string
	Type TypeID
	Size uint32
}

// PrivateVar describes one module-level `gpu var` (invocation-private global).
type PrivateVar struct {
	ID   uint32
	Name string
	Type TypeID
	Init *Expr
}

// BuiltinKind identifies hardware stage built-in variables.
type BuiltinKind uint8

const (
	BuiltinNone BuiltinKind = iota
	BuiltinGlobalId
	BuiltinLocalId
	BuiltinWorkgroupId
	BuiltinNumWorkgroups
	BuiltinLocalIndex
	BuiltinVertexId
	BuiltinInstanceId
	BuiltinPosition
	BuiltinFragCoord
	BuiltinFrontFacing
	BuiltinSampleIndex
	BuiltinFragDepth
)

// InterpKind identifies fragment varying interpolation mode.
type InterpKind uint8

const (
	InterpPerspective InterpKind = iota
	InterpFlat
	InterpNoPerspective
)

// VertexFormat matches std.gpu.VertexFormat tags for reflection.
type VertexFormat uint8

const (
	VtxFmtNone VertexFormat = iota
	VtxFmtFloat32
	VtxFmtFloat32x2
	VtxFmtFloat32x3
	VtxFmtFloat32x4
	VtxFmtSint32
	VtxFmtSint32x2
	VtxFmtSint32x3
	VtxFmtSint32x4
	VtxFmtUint32
	VtxFmtUint32x2
	VtxFmtUint32x3
	VtxFmtUint32x4
	VtxFmtUnorm8x2
	VtxFmtUnorm8x4
	VtxFmtSnorm8x2
	VtxFmtSnorm8x4
	VtxFmtUint8x2
	VtxFmtUint8x4
	VtxFmtSint8x2
	VtxFmtSint8x4
	VtxFmtUnorm16x2
	VtxFmtUnorm16x4
	VtxFmtSnorm16x2
	VtxFmtSnorm16x4
	VtxFmtFloat16x2
	VtxFmtFloat16x4
)

// StageIO describes one shader stage input or output variable.
type StageIO struct {
	ID           uint32
	Name         string
	Type         TypeID
	Builtin      BuiltinKind
	Location     uint32 // valid when Builtin == BuiltinNone
	Slot         uint32 // vertex buffer slot (vertex inputs only)
	Offset       uint32 // byte offset in vertex struct (vertex inputs only)
	VertexFormat VertexFormat
	Interp       InterpKind
}

// Capabilities records the exact minimal hardware capabilities inferred from
// the compiled shader's actual types, bindings, and instructions.
type Capabilities struct {
	UsesDrawParams bool
	UsesRayQuery   bool
	UsesInfNan     bool
	UsesF16Arith   bool
	UsesF16Storage bool
	UsesF16Uniform bool
	UsesStorageTex bool
	UsesTex3D      bool
	SubgroupOps    uint32
	WorkgroupSize  [3]uint32
	WorkgroupBytes uint32
	ImmediateSize  uint32
}

// LocalID indexes Func.Locals.
type LocalID uint32

// Local is one function-scope variable or parameter.
type Local struct {
	Name       string
	Type       TypeID
	IsParam    bool
	IsRayQuery bool
}

// Func is a GPUIR function (either the shader entry point or a pure helper).
type Func struct {
	Name    string
	Params  []LocalID
	RetType TypeID
	Locals  []Local
	Body    []Stmt
}

// LValueStep indexes into a local composite for assignment.
type LValueStep struct {
	IsIndex bool
	Field   uint32 // constant field/component/element index when !IsIndex
	Index   *Expr  // dynamic array index when IsIndex
}

// LValue is the destination of StAssign.
type LValue struct {
	Local     LocalID
	IsPrivate bool
	PrivateID uint32
	Steps     []LValueStep
}

// BarrierKind selects memory/execution barrier semantics.
type BarrierKind uint8

const (
	BarrierWorkgroup BarrierKind = iota + 1
	BarrierStorage
	BarrierMemory
	BarrierSubgroup
)

// AtomicSpace selects storage buffer vs workgroup shared memory atomics.
type AtomicSpace uint8

const (
	AtomicStorage AtomicSpace = iota + 1
	AtomicWorkgroup
)

// AtomicOp identifies an integer atomic read-modify-write operation.
type AtomicOp uint8

const (
	AtomicAdd AtomicOp = iota + 1
	AtomicSub
	AtomicMin
	AtomicMax
	AtomicAnd
	AtomicOr
	AtomicXor
	AtomicExchange
	AtomicCompareExchange
)

// StmtKind tags a structured GPUIR statement.
type StmtKind uint8

const (
	StAssign         StmtKind = iota + 1
	StStore                   // StorageMut write (bounds-checked)
	StWorkgroupStore          // Workgroup scalar or array write (array bounds-checked)
	StAtomic                  // StorageMut or Workgroup atomic (bounds-checked)
	StTexStore                // StorageTex*Mut write
	StBarrier
	StRayQueryInit
	StRayQueryProceed
	StRayQueryConfirm
	StRayQueryTerminate
	StCall
	StIf
	StSwitch
	StLoop
	StBreak
	StContinue
	StReturn
	StDiscard
	StStageOut // writes stage output StageIO[Target] = Value
	StLoopHint // DontUnroll() marker attached to enclosing StLoop by opt.go
)

// SwitchCase is one case branch of StSwitch.
type SwitchCase struct {
	Value int64
	Body  []Stmt
}

// Stmt is one structured GPUIR statement.
type Stmt struct {
	Kind StmtKind
	Span source.Span

	// StAssign
	LHS LValue
	RHS *Expr

	// StStore / StWorkgroupStore / StTexStore / StStageOut / StAtomic / StCall
	Target   uint32 // binding ID, workgroup var ID, StageIO ID, or func index
	Index    *Expr  // buffer/array element index or tex coord
	Index2   *Expr  // optional second index for 2D Workgroup[[R][C]E] store/atomic
	Layer    *Expr  // optional 2DArray layer for StTexStore
	Value    *Expr
	Cmp      *Expr // AtomicCompareExchange expected value
	Dest     LocalID
	HasDest  bool
	Space    AtomicSpace
	AtomicOp AtomicOp
	ElemType TypeID
	Args     []*Expr

	// StBarrier
	Barrier BarrierKind

	// StRayQuery*
	RQVar   LocalID
	AccelID uint32
	RQFlags *Expr
	RQMask  *Expr
	RQOrig  *Expr
	RQTMin  *Expr
	RQDir   *Expr
	RQTMax  *Expr

	// StIf / StSwitch / StLoop
	Cond       *Expr
	Then       []Stmt
	Else       []Stmt
	Cases      []SwitchCase
	Default    []Stmt
	Body       []Stmt
	DontUnroll bool // LoopControl.DontUnroll (SPIR-V) / [loop] (HLSL)

	// StReturn
	HasVal bool
}

// ExprKind tags a GPUIR expression.
type ExprKind uint8

const (
	ExZero ExprKind = iota + 1
	ExConst
	ExLocal
	ExPrivate
	ExStageIn
	ExUniformLoad
	ExImmediateLoad
	ExStorageLoad
	ExStorageLen
	ExWorkgroupLoad
	ExField
	ExIndex
	ExConstruct
	ExSwizzle
	ExUnary
	ExBinary
	ExCast
	ExSelect
	ExMath
	ExTexOp
	ExWaveOp
	ExRayQueryGet
	ExCall
)

// UnOp tags ExUnary.
type UnOp uint8

const (
	UnNeg UnOp = iota + 1
	UnNot
	UnBitNot
)

// BinOp tags ExBinary.
type BinOp uint8

const (
	BinAdd BinOp = iota + 1
	BinSub
	BinMul
	BinDiv
	BinRem
	BinBitAnd
	BinBitOr
	BinBitXor
	BinShl
	BinShr
	BinEq
	BinNe
	BinLt
	BinLe
	BinGt
	BinGe
	BinLogAnd
	BinLogOr
)

// CastOp tags ExCast.
type CastOp uint8

const (
	CastF32ToI32 CastOp = iota + 1
	CastF32ToU32
	CastI32ToF32
	CastU32ToF32
	CastI32ToU32
	CastU32ToI32
	CastF32ToF16
	CastF16ToF32
	BitcastF32ToU32
	BitcastU32ToF32
	BitcastI32ToU32
	BitcastU32ToI32
	BitcastF16ToU16
	BitcastU16ToF16
	MaskU8
	MaskU16
	SextI8
	SextI16
)

// MathOp tags ExMath.
type MathOp uint8

const (
	MathAbs MathOp = iota + 1
	MathMin
	MathMax
	MathClamp
	MathMix
	MathStep
	MathSmoothStep
	MathSign
	MathFloor
	MathCeil
	MathTrunc
	MathRoundEven
	MathFract
	MathSqrt
	MathInvSqrt
	MathFma
	MathPow
	MathExp
	MathExp2
	MathLog
	MathLog2
	MathSin
	MathCos
	MathTan
	MathAsin
	MathAcos
	MathAtan
	MathAtan2
	MathSinh
	MathCosh
	MathTanh
	MathDot
	MathCross
	MathLength
	MathDistance
	MathNormalize
	MathReflect
	MathRefract
	MathFaceForward
	MathIsNan
	MathIsInf
	MathIsFinite
	MathCountOnes
	MathLeadingZeros
	MathTrailingZeros
	MathReverseBits
	MathFirstBitHigh
	MathFirstBitLow
	MathPackHalf2x16
	MathUnpackHalf2x16
	MathF32ToF16Bits
	MathF16BitsToF32
	MathUnpackUnorm2x16
	MathUnpackSnorm2x16
	MathUnpackUnorm4x8
	MathUnpackSnorm4x8
	MathDpdx
	MathDpdy
	MathFwidth
	MathDpdxFine
	MathDpdyFine
	MathFwidthFine
	MathDpdxCoarse
	MathDpdyCoarse
	MathFwidthCoarse
	MathVecAll
	MathVecAny
)

// TexOp tags ExTexOp.
type TexOp uint8

const (
	TexSample TexOp = iota + 1
	TexSampleBias
	TexSampleLevel
	TexSampleGrad
	TexSampleCmp
	TexSampleCmpLevelZero
	TexLoad
	TexLoadMS
	TexDimensions
	StorageTexLoad
	StorageTexDimensions
)

// WaveOp tags ExWaveOp.
type WaveOp uint8

const (
	WaveSize WaveOp = iota + 1
	WaveLaneIndex
	WaveIsFirst
	WaveSubgroupId
	WaveNumSubgroups
	WaveAll
	WaveAny
	WaveAllEqualU32
	WaveBallot
	WaveBallotCount
	WaveBallotFindLsb
	WaveBroadcastFirst
	WaveBroadcast
	WaveAdd
	WaveMin
	WaveMax
	WavePrefixAdd
	WavePrefixCountBits
	WaveBitOr
	WaveBitAnd
	WaveBitXor
	WaveShuffle
	WaveShuffleXor
	WaveShuffleDown
	WaveShuffleUp
	WaveQuadSwapX
	WaveQuadSwapY
	WaveQuadSwapDiag
)

// RayQueryGetOp tags ExRayQueryGet.
type RayQueryGetOp uint8

const (
	RQCandidateHit RayQueryGetOp = iota + 1
	RQCandidateT
	RQCandidateInstance
	RQCandidateInstanceIndex
	RQCandidateGeometry
	RQCandidatePrimitive
	RQCandidateBarycentrics
	RQCandidateFrontFace
	RQCandidateObjectToWorld
	RQCandidateWorldToObject
	RQCommittedHit
	RQCommittedT
	RQCommittedInstance
	RQCommittedInstanceIndex
	RQCommittedGeometry
	RQCommittedPrimitive
	RQCommittedBarycentrics
	RQCommittedFrontFace
	RQCommittedObjectToWorld
	RQCommittedWorldToObject
)

// Expr is one typed GPUIR expression.
type Expr struct {
	Kind    ExprKind
	Type    TypeID
	Precise bool // NoContraction (SPIR-V) / precise (HLSL)

	// ExConst
	Bits uint64 // bool (0/1), i32/u32 bits, f32 IEEE bits, f16 IEEE bits

	// ExLocal / ExRayQueryGet
	Local LocalID

	// ExStageIn / ExUniformLoad / ExStorageLoad / ExStorageLen / ExWorkgroupLoad / ExTexOp / ExCall
	Target  uint32 // StageIO ID, Binding ID, WorkgroupVar ID, or Func index
	Sampler uint32 // Sampler binding ID for ExTexOp

	// ExField / ExSwizzle
	Field   uint32
	Swizzle []uint32

	// Operands
	A, B, C, D *Expr
	Args       []*Expr

	// Op selectors
	UnOp   UnOp
	BinOp  BinOp
	CastOp CastOp
	MathOp MathOp
	TexOp  TexOp
	WaveOp WaveOp
	RQOp   RayQueryGetOp
}

// Module is one compiled shader entry point + its helper functions in GPUIR.
type Module struct {
	Name       string
	Entry      string
	Stage      Stage
	Span       source.Span
	Types      *TypeTable
	Bindings   []Binding
	Immediate  *ImmediateVar
	Workgroups []WorkgroupVar
	Privates   []PrivateVar
	Inputs     []StageIO
	Outputs    []StageIO
	Funcs      []*Func
	EntryFunc  uint32
	Caps       Capabilities
}

// Instance is one monomorphized MIR function passed by the caller (e.g. driver
// bridging mono.Instances) into gpuir.Compile.
type Instance struct {
	Item   types.ItemID
	Args   []types.GenericArg
	Body   *mir.Body
	Symbol string
	Name   string
}

// Env supplies compiler tables and monomorphized instance lookup to gpuir.
type Env interface {
	Table() *types.Table
	Items() *types.Items
	Consts() *types.ConstTable
	Interner() *source.Interner
	Layout(types.TypeID) *types.Layout
	LookupInstance(item types.ItemID, args []types.GenericArg) (*Instance, bool)
}

// TypeName renders a concise readable GPUIR type name for diagnostics/dumps.
func (tt *TypeTable) TypeName(id TypeID) string {
	if id == NoType || int(id) >= len(tt.List) {
		return "<none>"
	}
	t := tt.List[id]
	switch t.Kind {
	case TyVoid:
		return "void"
	case TyBool:
		return "bool"
	case TyI32:
		return "i32"
	case TyU32:
		return "u32"
	case TyF32:
		return "f32"
	case TyF16:
		return "f16"
	case TyRayQuery:
		return "ray_query"
	case TyVec:
		return fmt.Sprintf("vec%d<%s>", t.Len, tt.TypeName(t.Elem))
	case TyArray:
		if elem := tt.Get(t.Elem); t.Stride != 0 && t.Stride != elem.Size {
			return fmt.Sprintf("[%d;stride=%d]%s", t.Len, t.Stride, tt.TypeName(t.Elem))
		}
		return fmt.Sprintf("[%d]%s", t.Len, tt.TypeName(t.Elem))
	case TyStruct:
		return t.Name
	default:
		return "?"
	}
}
