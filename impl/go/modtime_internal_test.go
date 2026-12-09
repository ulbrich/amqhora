package amqhora

import (
	"math"
	"testing"
	"time"
)

// The clamp for os.Chtimes ends exactly where UnixNano does.
func TestClampToUnixNanoEndsWhereUnixNanoDoes(t *testing.T) {
	for _, tc := range []struct {
		in   time.Time
		want int64
	}{
		{time.Unix(0, math.MinInt64), math.MinInt64},
		{time.Unix(0, math.MaxInt64), math.MaxInt64},
		{time.Unix(0, math.MinInt64).Add(-time.Nanosecond), math.MinInt64},
		{time.Unix(0, math.MaxInt64).Add(time.Nanosecond), math.MaxInt64},
		{time.Date(1, 1, 1, 0, 0, 0, 0, time.UTC), math.MinInt64},
		{time.Date(9999, 12, 31, 0, 0, 0, 0, time.UTC), math.MaxInt64},
		{time.Unix(-9223372036, 0), -9223372036 * int64(time.Second)},
		{time.UnixMilli(1704067200000), 1704067200000 * int64(time.Millisecond)},
	} {
		got := clampToUnixNano(tc.in)
		if got.UnixNano() != tc.want {
			t.Errorf("%v: %d, want %d", tc.in, got.UnixNano(), tc.want)
		}
	}
	if got := earliestUnixNano.UTC().Format(time.RFC3339Nano); got != "1677-09-21T00:12:43.145224192Z" {
		t.Errorf("earliest %s", got)
	}
}
