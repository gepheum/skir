package skirrpc

import (
	"context"
	"io"
	"iter"
	"sync"

	skir "github.com/gepheum/skir-go-client"
)

// StreamReader reads a sequence of typed messages from an RPC stream.
//
// Call [StreamReader.Recv] in a loop until it returns [io.EOF] (clean end of
// stream) or a non-EOF error (typically [*skir.RpcError]). Alternatively, use
// [StreamReader.All] with Go's range-over-func syntax:
//
//	for msg, err := range stream.All() {
//		if err != nil {
//			return err
//		}
//		// handle msg
//	}
type StreamReader[T any] struct {
	recv func() (T, error)
}

// NewStreamReader constructs a [StreamReader] backed by recv.
func NewStreamReader[T any](recv func() (T, error)) *StreamReader[T] {
	return &StreamReader[T]{recv: recv}
}

// Recv reads the next message from the stream. Returns [io.EOF] when the peer
// has cleanly finished sending messages.
func (r *StreamReader[T]) Recv() (T, error) {
	return r.recv()
}

// All returns a Go iterator yielding (message, err) pairs until [io.EOF].
// On error, it yields (zero, err) once and stops iteration.
func (r *StreamReader[T]) All() iter.Seq2[T, error] {
	return func(yield func(T, error) bool) {
		for {
			msg, err := r.recv()
			if err == io.EOF {
				return
			}
			if err != nil {
				var zero T
				yield(zero, err)
				return
			}
			if !yield(msg, nil) {
				return
			}
		}
	}
}

// Collect reads all remaining messages from the stream into a slice.
func (r *StreamReader[T]) Collect() ([]T, error) {
	var out []T
	for {
		msg, err := r.recv()
		if err == io.EOF {
			return out, nil
		}
		if err != nil {
			return nil, err
		}
		out = append(out, msg)
	}
}

// ServerStreamWriter writes outbound response messages from a server-streaming
// or bidirectional-streaming handler.
type ServerStreamWriter[T any] struct {
	send func(T) error
}

// NewServerStreamWriter creates a [ServerStreamWriter] backed by send.
func NewServerStreamWriter[T any](send func(T) error) *ServerStreamWriter[T] {
	return &ServerStreamWriter[T]{send: send}
}

// Write serializes, frames, and flushes msg to the client immediately.
func (w *ServerStreamWriter[T]) Write(msg T) error {
	return w.send(msg)
}

// UsingStreamWriter adapts a push-based streaming handler
// `func(input Input, writer *ServerStreamWriter[Response], ctx *ServerCallContext[AuthMeta]) error`
// for use with [AddResponseStreamingMethod] or [AddBidiStreamingMethod].
//
// In Go, [AddResponseStreamingMethod] and [AddBidiStreamingMethod] accept this
// signature directly; UsingStreamWriter additionally provides a bounded
// asynchronous buffer (highWaterMark, default 16) so producers pushing from
// callbacks or goroutines don't block on network writes until the buffer fills.
func UsingStreamWriter[Input, Response, AuthMeta any](
	handler func(input Input, writer *ServerStreamWriter[Response], ctx *ServerCallContext[AuthMeta]) error,
	highWaterMark ...int,
) func(input Input, stream *ServerStreamWriter[Response], ctx *ServerCallContext[AuthMeta]) error {
	hwm := 16
	if len(highWaterMark) > 0 && highWaterMark[0] > 0 {
		hwm = highWaterMark[0]
	}
	return func(input Input, stream *ServerStreamWriter[Response], ctx *ServerCallContext[AuthMeta]) error {
		ch := make(chan Response, hwm)
		done := make(chan struct{})
		var closeOnce sync.Once
		closeDone := func() { closeOnce.Do(func() { close(done) }) }

		var writeErr error
		var writeErrMu sync.Mutex
		setWriteErr := func(err error) {
			writeErrMu.Lock()
			if writeErr == nil {
				writeErr = err
			}
			writeErrMu.Unlock()
		}
		getWriteErr := func() error {
			writeErrMu.Lock()
			defer writeErrMu.Unlock()
			return writeErr
		}

		// Consumer goroutine drains buffered messages to the underlying stream.
		var wg sync.WaitGroup
		wg.Add(1)
		go func() {
			defer wg.Done()
			for msg := range ch {
				if err := stream.Write(msg); err != nil {
					setWriteErr(err)
					closeDone()
					return
				}
			}
		}()

		bufferedWriter := &ServerStreamWriter[Response]{
			send: func(msg Response) error {
				select {
				case <-done:
					if err := getWriteErr(); err != nil {
						return err
					}
					return skir.NewRpcError(skir.RpcErrorCodeCancelled, "stream closed")
				case <-ctx.Context().Done():
					return contextToRpcError(ctx.Context().Err())
				case ch <- msg:
					return nil
				}
			},
		}

		handlerErr := handler(input, bufferedWriter, ctx)
		close(ch)
		wg.Wait()
		if handlerErr != nil {
			return handlerErr
		}
		return getWriteErr()
	}
}

func contextToRpcError(err error) *skir.RpcError {
	if err == nil {
		return nil
	}
	if err == context.DeadlineExceeded {
		return skir.NewRpcError(skir.RpcErrorCodeDeadlineExceeded, "deadline exceeded").WithCause(err)
	}
	return skir.NewRpcError(skir.RpcErrorCodeCancelled, "call cancelled").WithCause(err)
}
