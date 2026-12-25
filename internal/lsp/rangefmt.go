// Why: formatting a selection must change only the selection, even when the
// formatter would also change text outside it.
//
// What: rangeFormatting.
//
// How: format.LayoutRange lays out the whole buffer and gives the parts of the
// change that lie in the range. The short forms are left to formatting the
// document: half of a rewrite, a `try {` whose brace closes outside the range,
// would not parse.

package lsp

import (
	"errors"
	"strings"

	"mk/internal/format"
)

type rangeFormattingParams struct {
	TextDocument textDocumentIdentifier `json:"textDocument"`
	Range        Range                  `json:"range"`
}

func (s *Server) rangeFormatting(p rangeFormattingParams) (any, *rpcError) {
	path, ok := uriPath(p.TextDocument.URI)
	if !ok {
		return nil, invalid(errors.New("not a file URI: " + p.TextDocument.URI))
	}
	raw, err := s.bufferText(path)
	if err != nil {
		return nil, invalid(err)
	}
	from, to := p.Range.Start.Line, p.Range.End.Line
	if p.Range.End.Character == 0 && to > from {
		to-- // a range ending at a line's start does not take that line
	}
	edits := []textEdit{}
	parts, err := format.LayoutRange(path, raw, from, to)
	if err != nil {
		return edits, nil
	}
	crlf := strings.Contains(string(raw), "\r\n")
	for _, q := range parts {
		if crlf {
			q.Text = strings.ReplaceAll(q.Text, "\n", "\r\n")
		}
		edits = append(edits, textEdit{Range: Range{Start: Position{Line: q.From}, End: Position{Line: q.To}}, NewText: q.Text})
	}
	return edits, nil
}
