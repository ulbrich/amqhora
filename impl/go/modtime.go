package amqhora

import (
	"math"
	"time"
)

// The earliest and latest times UnixNano holds: 1677-09-21 00:12:43.145224192
// and 2262-04-11 23:47:16.854775807 UTC.
var earliestUnixNano, latestUnixNano = time.Unix(0, math.MinInt64), time.Unix(0, math.MaxInt64)

// clampToUnixNano returns t, or the nearest time UnixNano holds (the range
// os.Chtimes covers on systems other than Unix).
func clampToUnixNano(t time.Time) time.Time {
	if t.Before(earliestUnixNano) {
		return earliestUnixNano
	}
	if t.After(latestUnixNano) {
		return latestUnixNano
	}
	return t
}
