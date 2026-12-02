package picker

import (
	"fmt"
	"os"

	"github.com/knagiri/dotrc/src/claude-queue/internal/db"
	"github.com/knagiri/dotrc/src/claude-queue/internal/transcript"
)

// resolveRow is transcript.Index.Resolve for a ledger row.
func resolveRow(x *transcript.Index, row db.Row) transcript.Lookup {
	return x.Resolve(rowTranscript(row), row.SessionID)
}

// reportLookupError notes on stderr that a transcript lookup could not be
// completed, once per caller. The rows it affects are kept rather than judged.
func reportLookupError(err error) {
	fmt.Fprintf(os.Stderr, "claude-queue: transcript lookup failed: %v\n", err)
}
