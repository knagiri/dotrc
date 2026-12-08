package provider

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"time"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/label"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
	"github.com/knagiri/dotrc/src/agent-queue/internal/transcript"
)

// AgyProvider implements Provider for Antigravity CLI (`agy`).
type AgyProvider struct {
	// listTitles overrides `agy conversations list --limit 0` in tests.
	listTitles func() (string, error)
}

// NewAgy returns the Antigravity CLI provider.
func NewAgy() *AgyProvider { return &AgyProvider{} }

// NewAgyWithTitleLister returns an Antigravity CLI provider whose title listing
// is supplied by fn instead of invoking `agy conversations list --limit 0`.
// Intended for hermetic tests.
func NewAgyWithTitleLister(fn func() (string, error)) *AgyProvider {
	return &AgyProvider{listTitles: fn}
}

func isValidAgySessionID(id string) bool {
	if id == "" || id == "." || id == ".." {
		return false
	}
	if strings.ContainsAny(id, "/\\") {
		return false
	}
	return filepath.Base(id) == id
}

func (*AgyProvider) Name() string { return Agy }
func (*AgyProvider) Tag() string  { return "[G]" }

// AgyAppDataDir returns Antigravity CLI's data directory:
// $ANTIGRAVITY_APP_DATA_DIR when set and non-empty, ~/.gemini/antigravity-cli
// otherwise.
func AgyAppDataDir() (string, error) {
	if dir := os.Getenv("ANTIGRAVITY_APP_DATA_DIR"); dir != "" {
		return dir, nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", err
	}
	return filepath.Join(home, ".gemini", "antigravity-cli"), nil
}

type agyHookPayload struct {
	ConversationID     string   `json:"conversationId"`
	RootConversationID string   `json:"rootConversationId"`
	TranscriptPath     string   `json:"transcriptPath"`
	Cwd                string   `json:"cwd"`
	WorkspacePaths     []string `json:"workspacePaths"`
	HookEventName      string   `json:"hookEventName"`
	LastUserInput      string   `json:"lastUserInput"`
	ToolCall           *struct {
		ID   string          `json:"id"`
		Name string          `json:"name"`
		Args json.RawMessage `json:"args"`
	} `json:"toolCall"`
	TerminationReason string `json:"terminationReason"`
	Error             string `json:"error"`
}

func (*AgyProvider) ParseHook(_ string, r io.Reader) (*HookInput, bool, error) {
	var raw agyHookPayload
	if err := json.NewDecoder(r).Decode(&raw); err != nil {
		return nil, false, fmt.Errorf("decode agy hook input: %w", err)
	}
	// Subagent hook events carry a child conversationId different from
	// rootConversationId; ignore them so only root conversations enter the queue.
	if raw.RootConversationID != "" && raw.RootConversationID != raw.ConversationID {
		return nil, true, nil
	}
	if raw.ConversationID == "" {
		return nil, false, errors.New("agy hook payload missing conversationId")
	}
	cwd := raw.Cwd
	if cwd == "" && len(raw.WorkspacePaths) > 0 {
		cwd = raw.WorkspacePaths[0]
	}
	in := &HookInput{
		SessionID:      raw.ConversationID,
		TranscriptPath: raw.TranscriptPath,
		Cwd:            cwd,
		HookEventName:  raw.HookEventName,
		Error:          raw.Error,
	}
	if raw.ToolCall != nil {
		in.ToolName = raw.ToolCall.Name
		in.ToolInput = raw.ToolCall.Args
	}
	return in, false, nil
}

// KindFromEnv always reports interactive for agy (non-interactive `-p` runs
// are isolated via AGENT_QUEUE_IGNORE=1 before reaching the ledger).
func (*AgyProvider) KindFromEnv(func(string) string) string {
	return db.KindInteractive
}

// EmitHookOutput satisfies Antigravity CLI's hook stdout JSON contract.
func (*AgyProvider) EmitHookOutput(w io.Writer) {
	_, _ = io.WriteString(w, "{}\n")
}

func (*AgyProvider) HasSessionEnd() bool { return false }

func (*AgyProvider) List() ([]roster.Agent, error) {
	appDir, err := AgyAppDataDir()
	if err != nil {
		return nil, fmt.Errorf("resolve agy app data dir: %w", err)
	}
	return listAgyAgents("/proc", appDir)
}

// listAgyAgents scans procRoot for live `agy` processes (`comm == "agy"`) and
// maps each process to its conversation id(s) by inspecting open file
// descriptors under `<appDataDir>/presence/<id>.lock`, falling back to
// `--conversation` / `--resume` flags in `/proc/<pid>/cmdline`.
//
// Failure to read procRoot itself is returned as an error (never an empty list)
// so reconcile will not terminate tracked agy sessions when /proc is unreadable.
func listAgyAgents(procRoot, appDataDir string) ([]roster.Agent, error) {
	entries, err := os.ReadDir(procRoot)
	if err != nil {
		return nil, fmt.Errorf("read %s: %w", procRoot, err)
	}
	presenceDir := filepath.Clean(filepath.Join(appDataDir, "presence"))
	resolvedPresenceDir := presenceDir
	if r, err := filepath.EvalSymlinks(presenceDir); err == nil {
		resolvedPresenceDir = filepath.Clean(r)
	}

	var agents []roster.Agent
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		pid, err := strconv.Atoi(entry.Name())
		if err != nil || pid <= 0 {
			continue
		}
		pdir := filepath.Join(procRoot, entry.Name())
		comm, err := os.ReadFile(filepath.Join(pdir, "comm"))
		if err != nil || strings.TrimSpace(string(comm)) != "agy" {
			continue
		}
		ids := agyIDsFromFDs(filepath.Join(pdir, "fd"), presenceDir, resolvedPresenceDir)
		if len(ids) == 0 {
			if id := agyIDFromCmdline(filepath.Join(pdir, "cmdline")); id != "" {
				ids = []string{id}
			}
		}
		for _, id := range ids {
			agents = append(agents, roster.Agent{
				SessionID: id,
				PID:       pid,
				Kind:      roster.KindInteractive,
				Status:    roster.StatusIdle,
			})
		}
	}
	return agents, nil
}

func agyIDsFromFDs(fdDir, presenceDir, resolvedPresenceDir string) []string {
	fds, err := os.ReadDir(fdDir)
	if err != nil {
		return nil
	}
	seen := map[string]bool{}
	var ids []string
	for _, fd := range fds {
		target, err := os.Readlink(filepath.Join(fdDir, fd.Name()))
		if err != nil {
			continue
		}
		// Linux marks unlinked open files with a " (deleted)" suffix.
		target = strings.TrimSuffix(target, " (deleted)")
		id, ok := presenceLockID(target, presenceDir)
		if !ok && resolvedPresenceDir != presenceDir {
			id, ok = presenceLockID(target, resolvedPresenceDir)
		}
		if ok && !seen[id] {
			seen[id] = true
			ids = append(ids, id)
		}
	}
	return ids
}

func presenceLockID(target, presenceDir string) (string, bool) {
	clean := filepath.Clean(target)
	if filepath.Dir(clean) != presenceDir {
		return "", false
	}
	base := filepath.Base(clean)
	if !strings.HasSuffix(base, ".lock") {
		return "", false
	}
	id := strings.TrimSuffix(base, ".lock")
	if !isValidAgySessionID(id) {
		return "", false
	}
	return id, true
}

func agyIDFromCmdline(path string) string {
	data, err := os.ReadFile(path)
	if err != nil || len(data) == 0 {
		return ""
	}
	args := strings.Split(strings.TrimRight(string(data), "\x00"), "\x00")
	for i := 1; i < len(args); i++ {
		a := args[i]
		if v, ok := strings.CutPrefix(a, "--conversation="); ok && v != "" {
			return v
		}
		if v, ok := strings.CutPrefix(a, "--resume="); ok && v != "" {
			return v
		}
		if (a == "--conversation" || a == "--resume") && i+1 < len(args) && args[i+1] != "" && !strings.HasPrefix(args[i+1], "-") {
			return args[i+1]
		}
	}
	return ""
}

func (*AgyProvider) OwnsRow(transcriptPath string) bool {
	if transcriptPath == "" {
		return false
	}
	dir, err := AgyAppDataDir()
	if err != nil {
		return false
	}
	return pathUnder(dir, transcriptPath)
}

func pathUnder(root, target string) bool {
	rel, err := filepath.Rel(root, target)
	if err != nil {
		return false
	}
	return rel != "." && rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator))
}

func (*AgyProvider) StoreHealthy() bool {
	dir, err := AgyAppDataDir()
	if err != nil {
		return false
	}
	fi, err := os.Stat(filepath.Join(dir, "conversations"))
	return err == nil && fi.IsDir()
}

func (a *AgyProvider) NewIndex() Index {
	dir, err := AgyAppDataDir()
	lister := a.listTitles
	if lister == nil {
		lister = runAgyConversationsList
	}
	return &agyIndex{
		appDataDir: dir,
		dirErr:     err,
		listTitles: lister,
	}
}

func (*AgyProvider) StopBackground(string) error {
	return errors.New("agy does not support background daemon sessions")
}

func (*AgyProvider) AttachArgs(string) ([]string, bool) {
	return nil, false
}

func (*AgyProvider) ResumeArgs(sessionID, _, msg string) ([]string, error) {
	if msg != "" {
		return []string{"agy", "--resume", sessionID, "-i", msg}, nil
	}
	return []string{"agy", "--resume", sessionID}, nil
}

func (*AgyProvider) NeedsDaemon(string) bool { return false }

func (*AgyProvider) RequiresIdleStatus() bool { return false }

func (*AgyProvider) LastTurnSendsMessage(transcriptPath string) (bool, error) {
	return AgyLastTurnSendsMessage(transcriptPath)
}

type agyIndex struct {
	appDataDir string
	dirErr     error
	listTitles func() (string, error)

	titlesLoaded bool
	titles       map[string]string
}

func (x *agyIndex) ResolveResume(recordedTranscript, sessionID string) ResumeLookup {
	res := ResumeLookup{
		Status:         transcript.Missing,
		TranscriptPath: recordedTranscript,
	}
	dbName := sessionID + ".db"
	if !isValidAgySessionID(sessionID) || filepath.Base(dbName) != dbName {
		res.Status = transcript.Unknown
		res.Err = fmt.Errorf("session id %q cannot name an agy conversation file", sessionID)
		return res
	}
	if x.dirErr != nil {
		res.Status = transcript.Unknown
		res.Err = x.dirErr
		return res
	}
	if x.appDataDir == "" {
		res.Status = transcript.Unknown
		res.Err = errors.New("agy app data dir is empty")
		return res
	}
	dbPath := filepath.Join(x.appDataDir, "conversations", dbName)
	res.ResumePath = dbPath
	ok, err := regularFileExists(dbPath)
	if err != nil {
		res.Status = transcript.Unknown
		res.Err = err
		return res
	}
	if !ok {
		res.Status = transcript.Missing
		return res
	}
	res.Status = transcript.Found
	if recordedTranscript == "" {
		candidate := filepath.Join(x.appDataDir, "brain", sessionID, ".system_generated", "logs", "transcript.jsonl")
		if exists, err := regularFileExists(candidate); err == nil && exists {
			res.TranscriptPath = candidate
		}
	}
	return res
}

func (x *agyIndex) DisplayTitle(recordedTranscript, sessionID string, cols int) string {
	return label.FlattenTitle(x.rawTitle(recordedTranscript, sessionID, true), cols)
}

func (x *agyIndex) WindowLabel(recordedTranscript, sessionID string) string {
	return label.FormatWindowName(x.rawTitle(recordedTranscript, sessionID, true), sessionID)
}

// WindowLabelFromTranscript derives a tmux window name from the transcript
// alone (without invoking `agy conversations list`), used on hot hook paths
// such as PreInvocation.
func AgyWindowLabelFromTranscript(transcriptPath, sessionID string) string {
	return label.FormatWindowName(extractAgyTranscriptTitle(transcriptPath), sessionID)
}

func (x *agyIndex) rawTitle(recordedTranscript, sessionID string, allowCLI bool) string {
	if allowCLI && sessionID != "" {
		if title := x.cliTitle(sessionID); title != "" {
			return title
		}
	}
	tp := recordedTranscript
	if tp == "" && x.appDataDir != "" && isValidAgySessionID(sessionID) {
		tp = filepath.Join(x.appDataDir, "brain", sessionID, ".system_generated", "logs", "transcript.jsonl")
	}
	return extractAgyTranscriptTitle(tp)
}

func (x *agyIndex) cliTitle(sessionID string) string {
	if !x.titlesLoaded {
		x.titlesLoaded = true
		if x.listTitles != nil {
			if out, err := x.listTitles(); err == nil {
				x.titles = parseAgyConversationsList(out)
			}
		}
	}
	return x.titles[sessionID]
}

const agyListTimeout = 2 * time.Second

func runAgyConversationsList() (string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), agyListTimeout)
	defer cancel()
	out, err := exec.CommandContext(ctx, "agy", "conversations", "list", "--limit", "0").Output()
	if err != nil {
		return "", err
	}
	return string(out), nil
}

// parseAgyConversationsList parses the fixed-column table produced by
// `agy conversations list --limit 0`:
//
//	ID                                    SIZE      MODIFIED          STATUS  TITLE
//	aaaa1111-bbbb-4ccc-8ddd-eeeeeeee0001  33.5 MB   2026-12-07 21:35  active  Some Title
//
// Entries titled "(untitled)" or empty are omitted so callers fall back to the
// first user prompt in transcript.jsonl.
func parseAgyConversationsList(out string) map[string]string {
	titles := map[string]string{}
	titleCol := -1
	for _, line := range strings.Split(out, "\n") {
		line = strings.TrimRight(line, "\r")
		if titleCol < 0 {
			if strings.HasPrefix(line, "ID") {
				if idx := strings.Index(line, "TITLE"); idx > 0 {
					titleCol = idx
				}
			}
			continue
		}
		trimmed := strings.TrimSpace(line)
		if trimmed == "" || strings.HasPrefix(trimmed, "Showing ") {
			continue
		}
		fields := strings.Fields(trimmed)
		if len(fields) == 0 {
			continue
		}
		id := fields[0]
		if len(line) <= titleCol {
			continue
		}
		title := strings.TrimSpace(line[titleCol:])
		if title == "" || title == "(untitled)" {
			continue
		}
		titles[id] = title
	}
	return titles
}

// extractAgyTranscriptTitle reads the first USER_INPUT record from an agy
// transcript.jsonl and returns the first non-empty line inside <USER_REQUEST>
// (or the first non-empty line of content when the tag is absent).
func extractAgyTranscriptTitle(path string) string {
	if path == "" {
		return ""
	}
	f, err := os.Open(path)
	if err != nil {
		return ""
	}
	defer f.Close()
	return scanAgyTranscriptTitle(f)
}

type agyTranscriptLine struct {
	Type      string `json:"type"`
	Content   string `json:"content"`
	ToolCalls []struct {
		Name string `json:"name"`
	} `json:"tool_calls"`
}

func scanAgyTranscriptTitle(r io.Reader) string {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 4*1024*1024)
	for sc.Scan() {
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 {
			continue
		}
		var rec agyTranscriptLine
		if err := json.Unmarshal(line, &rec); err != nil {
			continue
		}
		if rec.Type != "USER_INPUT" {
			continue
		}
		if t := firstRequestLine(rec.Content); t != "" {
			return t
		}
	}
	return ""
}

func firstRequestLine(content string) string {
	const openTag = "<USER_REQUEST>"
	const closeTag = "</USER_REQUEST>"
	if start := strings.Index(content, openTag); start >= 0 {
		body := content[start+len(openTag):]
		if end := strings.Index(body, closeTag); end >= 0 {
			body = body[:end]
		}
		content = body
	}
	for _, line := range strings.Split(content, "\n") {
		line = strings.TrimSpace(line)
		if line != "" {
			return line
		}
	}
	return ""
}

// AgyLastTurnSendsMessage reports whether the most recent model turn (after
// the last USER_INPUT) in an agy transcript.jsonl called `send_message`.
// Unreadable or malformed transcripts return an error so hibernation errs on
// the side of not stopping the session.
func AgyLastTurnSendsMessage(path string) (bool, error) {
	f, err := os.Open(path)
	if err != nil {
		return false, err
	}
	defer f.Close()
	return agyLastTurnSendsMessage(f)
}

func agyLastTurnSendsMessage(r io.Reader) (bool, error) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 64*1024*1024)
	sent := false
	for sc.Scan() {
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 {
			continue
		}
		var rec agyTranscriptLine
		if err := json.Unmarshal(line, &rec); err != nil {
			return false, fmt.Errorf("parse agy transcript: %w", err)
		}
		switch rec.Type {
		case "USER_INPUT":
			sent = false
		case "PLANNER_RESPONSE":
			for _, tc := range rec.ToolCalls {
				if tc.Name == "send_message" {
					sent = true
				}
			}
		}
	}
	if err := sc.Err(); err != nil {
		return false, fmt.Errorf("read agy transcript: %w", err)
	}
	return sent, nil
}

func regularFileExists(path string) (bool, error) {
	fi, err := os.Stat(path)
	if err != nil {
		if errors.Is(err, fs.ErrNotExist) || errors.Is(err, syscall.ENOTDIR) {
			return false, nil
		}
		return false, err
	}
	return fi.Mode().IsRegular(), nil
}
