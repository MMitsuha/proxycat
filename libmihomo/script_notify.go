package libmihomo

import "github.com/metacubex/mihomo/rewrite"

// ScriptNotifier receives script-authored local notifications in the tunnel
// process. Enqueue must return promptly; the OS delivers asynchronously.
type ScriptNotifier interface {
	Enqueue(title, body string) bool
}

func SetScriptNotifier(notifier ScriptNotifier) {
	if notifier == nil {
		rewrite.SetScriptNotifier(nil)
		return
	}
	rewrite.SetScriptNotifier(notifier.Enqueue)
}
