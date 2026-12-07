package hook

import "github.com/knagiri/dotrc/src/agent-queue/internal/provider"

// KindFromEnv decides how the Claude Code session firing the hook was started,
// delegating to the Claude provider implementation.
func KindFromEnv(getenv func(string) string) string {
	return provider.NewClaude().KindFromEnv(getenv)
}
