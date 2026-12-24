package msgbus

import (
	"context"
	"log/slog"
	"net/http"
	"time"

	"github.com/neochaotic/powerlab/backend/local-storage/codegen/message_bus"
	pkglogging "github.com/neochaotic/powerlab/backend/pkg/logging"
)

// RegisterEventTypesWithRetry calls register up to attempts times, waiting
// between tries, and reports whether the message bus answered 200.
//
// While the message bus is still starting, the client returns a nil
// response together with the connection error. The loop this replaces read
// response.StatusCode() unconditionally and panicked the service on boot
// whenever it came up before the message bus.
func RegisterEventTypesWithRetry(
	ctx context.Context,
	log pkglogging.Logger,
	register func(context.Context) (*message_bus.RegisterEventTypesResponse, error),
	attempts int,
	wait time.Duration,
) bool {
	for i := 0; i < attempts; i++ {
		response, err := register(ctx)
		if err != nil {
			log.Error(ctx, "error when trying to register one or more event types - some event type will not be discoverable", err)
		}
		if response != nil {
			if response.StatusCode() == http.StatusOK {
				return true
			}
			log.Error(ctx, "error when trying to register one or more event types - some event type will not be discoverable", nil,
				slog.String("status", response.Status()),
				slog.String("body", string(response.Body)))
		}
		if i < attempts-1 {
			select {
			case <-ctx.Done():
				return false
			case <-time.After(wait):
			}
		}
	}
	return false
}
