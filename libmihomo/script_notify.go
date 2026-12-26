package libmihomo

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"slices"
	"sync"
	"time"

	"github.com/metacubex/mihomo/component/scriptjob"
	"github.com/metacubex/mihomo/rewrite"
)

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

// RichScriptNotifier accepts a single JSON payload. Keep ScriptNotifier for
// embedders which only support the original title/body pair.
type RichScriptNotifier interface {
	Post(payload string) bool
}

type scriptNotice struct {
	rewrite.ScriptNotification
	Token string `json:"token"`
}

type notificationTap struct {
	id      string
	module  string
	input   string
	expires time.Time
}

var notificationTaps struct {
	sync.Mutex
	entries []notificationTap
}

func SetRichScriptNotifier(notifier RichScriptNotifier) {
	if notifier == nil {
		rewrite.SetRichScriptNotifier(nil)
		notificationTaps.Lock()
		notificationTaps.entries = nil
		notificationTaps.Unlock()
		return
	}
	rewrite.SetRichScriptNotifier(func(note rewrite.ScriptNotification) bool {
		id := rand.Text()
		data, err := json.Marshal(scriptNotice{note, id})
		if err != nil || !notifier.Post(string(data)) {
			return false
		}
		if note.ModuleID == "" {
			return true
		}
		// Keep only bounded text in the tunnel. Taps carry a random receipt,
		// never a caller-selected module ID, script name or executable content.
		note.MediaBase64 = ""
		input, _ := json.Marshal(map[string]any{"event": "notification", "notification": note})
		notificationTaps.Lock()
		defer notificationTaps.Unlock()
		q := notificationTaps.entries
		if len(q) >= 64 {
			q = q[1:]
		}
		notificationTaps.entries = append(q, notificationTap{id, note.ModuleID, string(input), time.Now().Add(24 * time.Hour)})
		return true
	})
}

func consumeNotificationTap(ctx context.Context, id string) error {
	notificationTaps.Lock()
	var tap notificationTap
	if i := slices.IndexFunc(notificationTaps.entries, func(item notificationTap) bool { return item.id == id }); i >= 0 {
		tap = notificationTaps.entries[i]
		notificationTaps.entries = slices.Delete(notificationTaps.entries, i, i+1)
	}
	notificationTaps.Unlock()
	if tap.module == "" || time.Now().After(tap.expires) {
		return scriptjob.ErrUnavailable
	}
	return scriptjob.Active.RunNotification(ctx, tap.module, tap.input)
}
