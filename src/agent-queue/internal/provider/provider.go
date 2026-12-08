// Package provider isolates agent-CLI-specific behaviour (Claude Code vs
// Antigravity CLI) behind a narrow interface so hook ingestion, reconcile,
// picker, hibernation and PR watch share one ledger and lifecycle model.
package provider

import (
	"encoding/json"
	"fmt"
	"io"

	"github.com/knagiri/dotrc/src/agent-queue/internal/db"
	"github.com/knagiri/dotrc/src/agent-queue/internal/roster"
	"github.com/knagiri/dotrc/src/agent-queue/internal/transcript"
)

// Agent names, mirroring db.Agent* so callers can reference either package.
const (
	Claude = db.AgentClaude
	Agy    = db.AgentAgy
)

// HookInput is the normalized hook payload handed to internal/hook.Dispatch.
type HookInput struct {
	SessionID            string
	TranscriptPath       string
	Cwd                  string
	HookEventName        string
	PermissionMode       string
	ToolName             string
	ToolInput            json.RawMessage
	Source               string
	LastAssistantMessage string
	Reason               string
	Error                string
}

// ResumeLookup is the outcome of checking whether a session's backing
// conversation store exists on disk and can be resumed under the current
// environment. It reuses transcript.Status so callers handle Found / Missing /
// Ambiguous / Unknown uniformly across providers.
type ResumeLookup struct {
	Status         transcript.Status
	TranscriptPath string   // resolved transcript path, when available
	ResumePath     string   // file proving resumability (claude: .jsonl, agy: conversations/<id>.db)
	Foreign        bool     // outside current config dir (claude only)
	Candidates     []string // Ambiguous matches
	Err            error    // Unknown lookup failure
}

// Index caches per-pass filesystem or CLI lookups (e.g. Claude's projects/
// directory scan or agy's conversation title table). It is meant for one pass
// and never refreshes.
type Index interface {
	ResolveResume(recordedTranscript, sessionID string) ResumeLookup
	DisplayTitle(recordedTranscript, sessionID string, cols int) string
	WindowLabel(recordedTranscript, sessionID string) string
}

// Provider encapsulates every agent-CLI-specific contract.
type Provider interface {
	Name() string
	Tag() string

	// Hook handling.
	ParseHook(event string, r io.Reader) (in *HookInput, ignore bool, err error)
	KindFromEnv(getenv func(string) string) string
	// EmitHookOutput writes any stdout contract the host CLI expects from a
	// hook command (no-op for Claude Code; "{}\n" for Antigravity CLI).
	EmitHookOutput(w io.Writer)
	// HasSessionEnd reports whether the CLI emits a SessionEnd hook on exit.
	HasSessionEnd() bool

	// Live roster & reconcile boundaries.
	List() ([]roster.Agent, error)
	OwnsRow(transcriptPath string) bool
	StoreHealthy() bool
	NewIndex() Index

	// Process control & session launch.
	StopBackground(sessionID string) error
	AttachArgs(shortID string) ([]string, bool)
	ResumeArgs(sessionID, kind, msg string) ([]string, error)
	NeedsDaemon(kind string) bool

	// Hibernation.
	RequiresIdleStatus() bool
	LastTurnSendsMessage(transcriptPath string) (bool, error)
}

// Registry holds the configured providers in deterministic registration order.
type Registry struct {
	order []string
	byID  map[string]Provider
}

// NewRegistry builds a Registry from providers in order.
func NewRegistry(providers ...Provider) *Registry {
	r := &Registry{byID: make(map[string]Provider, len(providers))}
	for _, p := range providers {
		name := p.Name()
		if _, exists := r.byID[name]; !exists {
			r.order = append(r.order, name)
		}
		r.byID[name] = p
	}
	return r
}

// DefaultRegistry returns the registry of providers active in this build.
func DefaultRegistry() *Registry {
	return NewRegistry(NewClaude(), NewAgy())
}

// Get returns the provider registered for name. An empty name normalizes to
// Claude so pre-multi-agent rows and callers omitting --agent resolve cleanly.
func (r *Registry) Get(name string) (Provider, bool) {
	p, ok := r.byID[db.NormalizeAgent(name)]
	return p, ok
}

// All returns all registered providers in deterministic order.
func (r *Registry) All() []Provider {
	out := make([]Provider, 0, len(r.order))
	for _, name := range r.order {
		out = append(out, r.byID[name])
	}
	return out
}

// Lookup returns the provider for name or an error when unknown.
func (r *Registry) Lookup(name string) (Provider, error) {
	p, ok := r.Get(name)
	if !ok {
		return nil, fmt.Errorf("unknown agent provider %q", name)
	}
	return p, nil
}
