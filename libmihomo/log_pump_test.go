package libmihomo

import (
	"context"
	"testing"
	"testing/synctest"

	"github.com/metacubex/mihomo/common/observable"
	"github.com/metacubex/mihomo/log"
)

func TestSafeHandleLogEventRecoversPerEvent(t *testing.T) {
	calls := 0
	safeHandleLogEvent(func(log.Event) {
		calls++
		panic("callback failed")
	}, log.Event{LogLevel: log.INFO, Payload: "first"})

	safeHandleLogEvent(func(log.Event) {
		calls++
	}, log.Event{LogLevel: log.INFO, Payload: "second"})

	if calls != 2 {
		t.Fatalf("handler calls = %d, want 2", calls)
	}
}

func TestCanceledLogReadersAllowUnsubscribeDuringBurst(t *testing.T) {
	for _, reader := range []string{"file", "stream"} {
		t.Run(reader, func(t *testing.T) {
			synctest.Test(t, func(t *testing.T) {
				input := make(chan log.Event)
				source := observable.NewObservable[log.Event](input)
				sub, err := source.Subscribe()
				if err != nil {
					t.Fatal(err)
				}
				if reader == "file" {
					pump := &logPump{sub: sub, stop: make(chan struct{}), done: make(chan struct{})}
					close(pump.stop)
					go pump.run(func(log.Event) { t.Error("wrote a log after cancellation") })
				} else {
					ctx, cancel := context.WithCancel(context.Background())
					cancel()
					go drainLogSubscription(ctx, sub, make(chan stampedLogEvent, 1))
				}
				synctest.Wait()

				// Mihomo holds its observable lock while delivering this last
				// event if the canceled reader abandoned its full buffer.
				for i := 0; i <= cap(sub); i++ {
					input <- log.Event{}
				}
				synctest.Wait()
				if len(sub) == cap(sub) {
					t.Error("canceled reader left the dispatcher blocked on its full buffer")
					<-sub // Let the dispatcher release the lock for cleanup.
				}
				source.UnSubscribe(sub)
				close(input)
			})
		})
	}
}
