package msgbus

import (
	"context"
	"errors"
	"io"
	"net/http"
	"testing"
	"time"

	"github.com/neochaotic/powerlab/backend/local-storage/codegen/message_bus"
	pkglogging "github.com/neochaotic/powerlab/backend/pkg/logging"
)

func discardLogger(t *testing.T) pkglogging.Logger {
	t.Helper()
	l, err := pkglogging.New(pkglogging.Config{Level: "error", Format: "json", Writer: io.Discard})
	if err != nil {
		t.Fatal(err)
	}
	return l
}

func okResponse(code int) *message_bus.RegisterEventTypesResponse {
	return &message_bus.RegisterEventTypesResponse{HTTPResponse: &http.Response{StatusCode: code, Status: http.StatusText(code)}}
}

// Regression: the message bus not being up yet makes the client return
// (nil, err). That used to panic with a nil pointer dereference.
func TestRegisterEventTypesWithRetry_NilResponseDoesNotPanic(t *testing.T) {
	calls := 0
	register := func(context.Context) (*message_bus.RegisterEventTypesResponse, error) {
		calls++
		return nil, errors.New("dial tcp: connection refused")
	}
	if RegisterEventTypesWithRetry(context.Background(), discardLogger(t), register, 3, time.Millisecond) {
		t.Fatal("expected false when the message bus never answers")
	}
	if calls != 3 {
		t.Fatalf("expected 3 attempts, got %d", calls)
	}
}

func TestRegisterEventTypesWithRetry_SucceedsAfterBusComesUp(t *testing.T) {
	calls := 0
	register := func(context.Context) (*message_bus.RegisterEventTypesResponse, error) {
		calls++
		switch calls {
		case 1:
			return nil, errors.New("dial tcp: connection refused")
		case 2:
			return okResponse(http.StatusServiceUnavailable), nil
		default:
			return okResponse(http.StatusOK), nil
		}
	}
	if !RegisterEventTypesWithRetry(context.Background(), discardLogger(t), register, 10, time.Millisecond) {
		t.Fatal("expected true once the message bus answers 200")
	}
	if calls != 3 {
		t.Fatalf("expected to stop after the first 200 (3 calls), got %d", calls)
	}
}
