package e2e_test

import (
	"testing"

	"github.com/gepheum/skir-go-client"

	enums "e2e-test/skirout/enums"
	methods "e2e-test/skirout/methods"
	structs "e2e-test/skirout/structs"
)

func TestMyProcedure(t *testing.T) {
	m := methods.MyProcedure()
	if got := m.Name(); got != "MyProcedure" {
		t.Errorf("Name() = %q, want MyProcedure", got)
	}
	if got := m.Number(); got != 674706602 {
		t.Errorf("Number() = %d, want 674706602", got)
	}
	if got := m.Doc(); got != "My procedure" {
		t.Errorf("Doc() = %q, want My procedure", got)
	}
}

func TestWithExplicitNumber(t *testing.T) {
	m := methods.WithExplicitNumber()
	if got := m.Name(); got != "WithExplicitNumber" {
		t.Errorf("Name() = %q, want WithExplicitNumber", got)
	}
	if got := m.Number(); got != 3 {
		t.Errorf("Number() = %d, want 3", got)
	}
	if got := m.Doc(); got != "" {
		t.Errorf("Doc() = %q, want empty", got)
	}
}

func TestTrue(t *testing.T) {
	m := methods.True()
	if got := m.Name(); got != "True" {
		t.Errorf("Name() = %q, want True", got)
	}
	if got := m.Number(); got != 78901 {
		t.Errorf("Number() = %d, want 78901", got)
	}
	if got := m.Doc(); got != "" {
		t.Errorf("Doc() = %q, want empty", got)
	}
}

func TestMethod_SerializersAreNonNil(t *testing.T) {
	m := methods.MyProcedure()
	if m.RequestSerializer().TypeDescriptor() == nil {
		t.Error("RequestSerializer().TypeDescriptor() is nil")
	}
	if m.ResponseSerializer().TypeDescriptor() == nil {
		t.Error("ResponseSerializer().TypeDescriptor() is nil")
	}
}

func TestStreamingMethodVariations(t *testing.T) {
	var unary skir_client.Method[structs.Point, enums.JsonValue] = methods.MyProcedure()
	if unary.RequestStream() || unary.ResponseStream() {
		t.Error("MyProcedure should be unary")
	}
	var watch skir_client.ResponseStreamingMethod[string, structs.Point] = methods.WatchPoints()
	if watch.RequestStream() || !watch.ResponseStream() || watch.Number() != 78902 {
		t.Errorf("WatchPoints mismatch: number=%d req=%v res=%v", watch.Number(), watch.RequestStream(), watch.ResponseStream())
	}
	var upload skir_client.RequestStreamingMethod[structs.Point, enums.JsonValue] = methods.UploadPoints()
	if !upload.RequestStream() || upload.ResponseStream() || upload.Number() != 78903 {
		t.Errorf("UploadPoints mismatch: number=%d req=%v res=%v", upload.Number(), upload.RequestStream(), upload.ResponseStream())
	}
	var transform skir_client.BidiStreamingMethod[structs.Point, skir_client.Optional[enums.JsonValue]] = methods.TransformPoints()
	if !transform.RequestStream() || !transform.ResponseStream() || transform.Number() != 78904 {
		t.Errorf("TransformPoints mismatch: number=%d req=%v res=%v", transform.Number(), transform.RequestStream(), transform.ResponseStream())
	}
}
