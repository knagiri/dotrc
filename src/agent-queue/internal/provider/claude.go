package provider

import (
	"bufio"
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/label"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
	"github.com/knagiri/dotrc/src/agent-queue/internal/transcript"
)

// ClaudeProvider implements Provider for Claude Code.
type ClaudeProvider struct{}

// NewClaude returns the Claude Code provider.
func NewClaude() *ClaudeProvider { return &ClaudeProvider{} }

func (*ClaudeProvider) Name() string { return Claude }
func (*ClaudeProvider) Tag() string  { return "[C]" }

type claudeHookPayload struct {
	SessionID            string          `json:"session_id"`
	TranscriptPath       string          `json:"transcript_path"`
	Cwd                  string          `json:"cwd"`
	HookEventName        string          `json:"hook_event_name"`
	PermissionMode       string          `json:"permission_mode"`
	ToolName             string          `json:"tool_name,omitempty"`
	ToolInput            json.RawMessage `json:"tool_input,omitempty"`
	Source               string          `json:"source,omitempty"`
	LastAssistantMessage string          `json:"last_assistant_message,omitempty"`
	Reason               string          `json:"reason,omitempty"`
	Error                string          `json:"error,omitempty"`
}

func (*ClaudeProvider) ParseHook(_ string, r io.Reader) (*HookInput, bool, error) {
	var raw claudeHookPayload
	if err := json.NewDecoder(r).Decode(&raw); err != nil {
		return nil, false, fmt.Errorf("decode hook input: %w", err)
	}
	return &HookInput{
		SessionID:            raw.SessionID,
		TranscriptPath:       raw.TranscriptPath,
		Cwd:                  raw.Cwd,
		HookEventName:        raw.HookEventName,
		PermissionMode:       raw.PermissionMode,
		ToolName:             raw.ToolName,
		ToolInput:            raw.ToolInput,
		Source:               raw.Source,
		LastAssistantMessage: raw.LastAssistantMessage,
		Reason:               raw.Reason,
		Error:                raw.Error,
	}, false, nil
}

// KindFromEnv decides how the Claude Code session firing the hook was started:
// sdk-cli entrypoint -> print, CLAUDE_JOB_DIR set -> background, else interactive.
func (*ClaudeProvider) KindFromEnv(getenv func(string) string) string {
	if getenv("CLAUDE_CODE_ENTRYPOINT") == "sdk-cli" {
		return db.KindPrint
	}
	if getenv("CLAUDE_JOB_DIR") != "" {
		return db.KindBackground
	}
	return db.KindInteractive
}

func (*ClaudeProvider) EmitHookOutput(io.Writer) {}
func (*ClaudeProvider) HasSessionEnd() bool      { return true }

func (*ClaudeProvider) List() ([]roster.Agent, error) {
	return roster.List()
}

func (*ClaudeProvider) OwnsRow(transcriptPath string) bool {
	return roster.TranscriptInConfigDir(transcriptPath)
}

func (*ClaudeProvider) StoreHealthy() bool {
	dir, err := roster.ConfigDir()
	if err != nil {
		return false
	}
	fi, err := os.Stat(filepath.Join(dir, "projects"))
	return err == nil && fi.IsDir()
}

func (*ClaudeProvider) NewIndex() Index {
	return &claudeIndex{idx: transcript.NewIndex()}
}

func (*ClaudeProvider) StopBackground(sessionID string) error {
	short := sessionID
	if len(short) > 8 {
		short = short[:8]
	}
	if out, err := exec.Command("claude", "stop", short).CombinedOutput(); err != nil {
		return fmt.Errorf("claude stop %s: %w: %s", short, err, out)
	}
	return nil
}

func (*ClaudeProvider) AttachArgs(shortID string) ([]string, bool) {
	return []string{"claude", "attach", shortID}, true
}

func (*ClaudeProvider) ResumeArgs(sessionID, kind, msg string) ([]string, error) {
	if kind == db.KindBackground || kind == roster.KindBackground {
		if msg != "" {
			return []string{"claude", "--bg", "--resume", sessionID, msg}, nil
		}
		return []string{"claude", "--bg", "--resume", sessionID}, nil
	}
	if msg != "" {
		return []string{"claude", "--resume", sessionID, msg}, nil
	}
	return []string{"claude", "--resume", sessionID}, nil
}

func (*ClaudeProvider) NeedsDaemon(kind string) bool {
	return kind == db.KindBackground || kind == roster.KindBackground
}

func (*ClaudeProvider) RequiresIdleStatus() bool { return true }

func (*ClaudeProvider) LastTurnSendsMessage(transcriptPath string) (bool, error) {
	return ClaudeLastTurnSendsMessage(transcriptPath)
}

type claudeIndex struct {
	idx *transcript.Index
}

func (c *claudeIndex) ResolveResume(recordedTranscript, sessionID string) ResumeLookup {
	l := c.idx.Resolve(recordedTranscript, sessionID)
	return ResumeLookup{
		Status:         l.Status,
		TranscriptPath: l.Path,
		ResumePath:     l.Path,
		Foreign:        l.Path != "" && !roster.TranscriptInConfigDir(l.Path),
		Candidates:     l.Candidates,
		Err:            l.Err,
	}
}

func (c *claudeIndex) DisplayTitle(recordedTranscript, sessionID string, cols int) string {
	path := c.idx.Resolve(recordedTranscript, sessionID).Path
	return label.DisplayTitle(path, cols)
}

func (c *claudeIndex) WindowLabel(recordedTranscript, sessionID string) string {
	path := c.idx.Resolve(recordedTranscript, sessionID).Path
	return label.Resolve(path, sessionID)
}

type claudeTranscriptEntry struct {
	Type        string `json:"type"`
	IsSidechain bool   `json:"isSidechain"`
	IsMeta      bool   `json:"isMeta"`
	Message     struct {
		Content json.RawMessage `json:"content"`
	} `json:"message"`
}

type claudeContentBlock struct {
	Type string `json:"type"`
	Name string `json:"name"`
}

// ClaudeLastTurnSendsMessage reports whether the most recent assistant turn of
// the Claude Code transcript at path issued a SendMessage tool_use.
func ClaudeLastTurnSendsMessage(path string) (bool, error) {
	f, err := os.Open(path)
	if err != nil {
		return false, err
	}
	defer f.Close()
	return claudeLastTurnSendsMessage(f)
}

func claudeLastTurnSendsMessage(r io.Reader) (bool, error) {
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 64*1024*1024)
	sent := false
	for sc.Scan() {
		line := bytes.TrimSpace(sc.Bytes())
		if len(line) == 0 {
			continue
		}
		var e claudeTranscriptEntry
		if err := json.Unmarshal(line, &e); err != nil {
			return false, fmt.Errorf("parse transcript: %w", err)
		}
		if e.IsSidechain {
			continue
		}
		switch e.Type {
		case "user":
			if !e.IsMeta && claudeIsPrompt(e.Message.Content) {
				sent = false
			}
		case "assistant":
			var blocks []claudeContentBlock
			if json.Unmarshal(e.Message.Content, &blocks) != nil {
				var text string
				if json.Unmarshal(e.Message.Content, &text) == nil {
					continue
				}
				return false, fmt.Errorf("parse transcript: assistant content is neither an array nor a string")
			}
			for _, b := range blocks {
				if b.Type == "tool_use" && b.Name == "SendMessage" {
					sent = true
				}
			}
		}
	}
	if err := sc.Err(); err != nil {
		return false, fmt.Errorf("read transcript: %w", err)
	}
	return sent, nil
}

func claudeIsPrompt(content json.RawMessage) bool {
	var s string
	if json.Unmarshal(content, &s) == nil {
		return true
	}
	var blocks []claudeContentBlock
	if json.Unmarshal(content, &blocks) != nil {
		return false
	}
	for _, b := range blocks {
		if b.Type != "tool_result" {
			return true
		}
	}
	return false
}
