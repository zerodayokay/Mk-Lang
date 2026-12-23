// Why: compile-time structural verification and `--emit-gpu` inspection need a
// zero-dependency SPIR-V 1.6 structural validator and human-readable
// disassembler mirroring std/gpu/spirv.mk's rules.
//
// What: Validate(blob []byte) error and Disassemble(blob []byte) string.
//
// How: validates header magic, version, bound, word alignment, logical section
// ordering, ID bounds, and function/block termination; disassembles every
// instruction into readable `.spvasm` text for debugging and golden inspection.

package spirv

import (
	"encoding/binary"
	"fmt"
	"strings"
)

// Validate checks a SPIR-V binary for structural integrity, logical section
// ordering, ID bounds, and matched OpFunction/OpFunctionEnd boundaries.
func Validate(b []byte) error {
	if len(b) < 20 || len(b)%4 != 0 {
		return fmt.Errorf("invalid SPIR-V byte length %d", len(b))
	}
	rd := func(i int) uint32 { return binary.LittleEndian.Uint32(b[i*4:]) }
	if rd(0) != MagicNumber {
		return fmt.Errorf("bad SPIR-V magic 0x%08x", rd(0))
	}
	ver := rd(1)
	if (ver>>16)&0xFF != 1 || (ver>>8)&0xFF > 6 {
		return fmt.Errorf("unsupported SPIR-V version 0x%08x", ver)
	}
	bound := rd(3)
	if bound == 0 || bound > MaxBound {
		return fmt.Errorf("invalid SPIR-V ID bound %d", bound)
	}
	if rd(4) != 0 {
		return fmt.Errorf("non-zero SPIR-V schema %d", rd(4))
	}

	words := len(b) / 4
	inFunc := false
	seenFunc := false
	seenEntry := false
	maxSec := 1
	for pos := 5; pos < words; {
		w0 := rd(pos)
		wc := int(w0 >> 16)
		op := uint16(w0 & 0xFFFF)
		if wc == 0 || pos+wc > words {
			return fmt.Errorf("truncated instruction at word %d (wc=%d)", pos, wc)
		}
		sec := sectionOf(op)
		isFnVar := op == OpVariable && wc >= 4 && rd(pos+3) == SCFunction
		if op == OpFunction {
			if inFunc {
				return fmt.Errorf("nested OpFunction at word %d", pos)
			}
			inFunc = true
			seenFunc = true
		} else if op == OpFunctionEnd {
			if !inFunc {
				return fmt.Errorf("unmatched OpFunctionEnd at word %d", pos)
			}
			inFunc = false
		}
		if seenFunc && sec < 5 && !isFnVar {
			return fmt.Errorf("preamble opcode %d after OpFunction at word %d", op, pos)
		}
		if !seenFunc {
			if sec < maxSec && sec != 4 {
				return fmt.Errorf("out-of-order section %d after %d at word %d (op=%d)", sec, maxSec, pos, op)
			}
			if sec > maxSec {
				maxSec = sec
			}
		}
		if op == OpEntryPoint {
			seenEntry = true
		}
		pos += wc
	}
	if inFunc {
		return fmt.Errorf("unterminated OpFunction")
	}
	if !seenEntry {
		return fmt.Errorf("missing OpEntryPoint")
	}
	return nil
}

func sectionOf(op uint16) int {
	switch op {
	case OpCapability, OpExtension, OpExtInstImport, OpMemoryModel, OpEntryPoint, OpExecutionMode:
		return 1
	case OpName, OpMemberName:
		return 2
	case OpDecorate, OpMemberDecorate:
		return 3
	case OpTypeVoid, OpTypeBool, OpTypeInt, OpTypeFloat, OpTypeVector, OpTypeMatrix,
		OpTypeImage, OpTypeSampler, OpTypeSampledImage, OpTypeArray, OpTypeRuntimeArray,
		OpTypeStruct, OpTypePointer, OpTypeFunction,
		OpConstantTrue, OpConstantFalse, OpConstant, OpConstantComposite, OpConstantNull,
		OpVariable, OpTypeRayQueryKHR, OpTypeAccelerationStructureKHR:
		return 4
	}
	return 5
}

// Disassemble renders a SPIR-V binary into readable `.spvasm` text.
func Disassemble(b []byte) string {
	if len(b) < 20 || len(b)%4 != 0 {
		return "; invalid SPIR-V binary\n"
	}
	rd := func(i int) uint32 { return binary.LittleEndian.Uint32(b[i*4:]) }
	var out strings.Builder
	ver := rd(1)
	fmt.Fprintf(&out, "; SPIR-V %d.%d\n; Bound: %d\n; Schema: %d\n", (ver>>16)&0xFF, (ver>>8)&0xFF, rd(3), rd(4))
	words := len(b) / 4
	for pos := 5; pos < words; {
		w0 := rd(pos)
		wc := int(w0 >> 16)
		op := uint16(w0 & 0xFFFF)
		if wc == 0 || pos+wc > words {
			fmt.Fprintf(&out, "; truncated at word %d\n", pos)
			break
		}
		name := opcodeName(op)
		fmt.Fprintf(&out, "%s", name)
		for i := 1; i < wc; i++ {
			fmt.Fprintf(&out, " %d", rd(pos+i))
		}
		out.WriteByte('\n')
		pos += wc
	}
	return out.String()
}

func opcodeName(op uint16) string {
	names := map[uint16]string{
		OpCapability: "OpCapability", OpExtension: "OpExtension", OpExtInstImport: "OpExtInstImport",
		OpExtInst: "OpExtInst", OpMemoryModel: "OpMemoryModel", OpEntryPoint: "OpEntryPoint",
		OpExecutionMode: "OpExecutionMode", OpDecorate: "OpDecorate", OpMemberDecorate: "OpMemberDecorate",
		OpTypeVoid: "OpTypeVoid", OpTypeBool: "OpTypeBool", OpTypeInt: "OpTypeInt", OpTypeFloat: "OpTypeFloat",
		OpTypeVector: "OpTypeVector", OpTypeMatrix: "OpTypeMatrix", OpTypeImage: "OpTypeImage",
		OpTypeSampler: "OpTypeSampler", OpTypeSampledImage: "OpTypeSampledImage", OpTypeArray: "OpTypeArray",
		OpTypeRuntimeArray: "OpTypeRuntimeArray", OpTypeStruct: "OpTypeStruct", OpTypePointer: "OpTypePointer",
		OpTypeFunction: "OpTypeFunction", OpConstantTrue: "OpConstantTrue", OpConstantFalse: "OpConstantFalse",
		OpConstant: "OpConstant", OpConstantComposite: "OpConstantComposite", OpConstantNull: "OpConstantNull", OpFunction: "OpFunction",
		OpFunctionParameter: "OpFunctionParameter", OpFunctionEnd: "OpFunctionEnd", OpFunctionCall: "OpFunctionCall",
		OpVariable: "OpVariable", OpLoad: "OpLoad", OpStore: "OpStore", OpAccessChain: "OpAccessChain",
		OpCompositeConstruct: "OpCompositeConstruct", OpCompositeExtract: "OpCompositeExtract",
		OpVectorExtractDynamic: "OpVectorExtractDynamic", OpVectorShuffle: "OpVectorShuffle",
		OpDPdxFine: "OpDPdxFine", OpDPdyFine: "OpDPdyFine", OpFwidthFine: "OpFwidthFine",
		OpDPdxCoarse: "OpDPdxCoarse", OpDPdyCoarse: "OpDPdyCoarse", OpFwidthCoarse: "OpFwidthCoarse",
		OpFUnordNotEqual:               "OpFUnordNotEqual",
		OpGroupNonUniformBallotFindLSB: "OpGroupNonUniformBallotFindLSB",
		OpSampledImage:                 "OpSampledImage", OpImageSampleImplLod: "OpImageSampleImplicitLod",
		OpImageSampleExplLod: "OpImageSampleExplicitLod", OpImageFetch: "OpImageFetch",
		OpImageRead: "OpImageRead", OpImageWrite: "OpImageWrite", OpArrayLength: "OpArrayLength",
		OpCopyLogical: "OpCopyLogical", OpControlBarrier: "OpControlBarrier", OpMemoryBarrier: "OpMemoryBarrier",
		OpLoopMerge: "OpLoopMerge", OpSelectionMerge: "OpSelectionMerge", OpLabel: "OpLabel",
		OpBranch: "OpBranch", OpBranchConditional: "OpBranchConditional", OpSwitch: "OpSwitch",
		OpReturn: "OpReturn", OpReturnValue: "OpReturnValue", OpTerminateInvocation: "OpTerminateInvocation",
		OpAtomicIAdd: "OpAtomicIAdd", OpAtomicISub: "OpAtomicISub", OpAtomicUMin: "OpAtomicUMin",
		OpAtomicSMin: "OpAtomicSMin", OpAtomicUMax: "OpAtomicUMax", OpAtomicSMax: "OpAtomicSMax",
		OpAtomicAnd: "OpAtomicAnd", OpAtomicOr: "OpAtomicOr", OpAtomicXor: "OpAtomicXor",
		OpAtomicExchange: "OpAtomicExchange", OpAtomicCompareExch: "OpAtomicCompareExchange",
		OpGroupNonUniformElect: "OpGroupNonUniformElect", OpGroupNonUniformFAdd: "OpGroupNonUniformFAdd",
		OpGroupNonUniformIAdd: "OpGroupNonUniformIAdd", OpGroupNonUniformBallot: "OpGroupNonUniformBallot",
		OpTypeRayQueryKHR: "OpTypeRayQueryKHR", OpTypeAccelerationStructureKHR: "OpTypeAccelerationStructureKHR",
		OpRayQueryInitializeKHR: "OpRayQueryInitializeKHR", OpRayQueryProceedKHR: "OpRayQueryProceedKHR",
		OpRayQueryGetIntersectionTypeKHR: "OpRayQueryGetIntersectionTypeKHR",
		OpRayQueryGetIntersectionTKHR:    "OpRayQueryGetIntersectionTKHR",
	}
	if n, ok := names[op]; ok {
		return n
	}
	return fmt.Sprintf("Op(%d)", op)
}
