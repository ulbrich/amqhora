package amqhora

import (
	"bytes"
	"crypto/rand"
	"sync"
	"time"
)

// Clock is where a container gets the current time from. The container stores
// milliseconds; finer parts are dropped. Replaceable so tests can expect exact
// results (requirement I3, SPECIFICATION section 8.3): amqhoratest.WithClock.
type Clock interface {
	Now() time.Time
}

// SystemClock is the system clock.
type SystemClock struct{}

func (SystemClock) Now() time.Time { return time.Now().UTC() }

// IDSource is where a container gets new IDs from. Replaceable so tests can
// expect exact results (requirement I3, SPECIFICATION section 8.3):
// amqhoratest.WithIDSource.
type IDSource interface {
	NextID() ID
}

// UUIDv7Source makes UUIDv7 IDs (RFC 9562): 48 bits of Unix milliseconds,
// then random bits. Its IDs only grow: within one millisecond, or if the clock
// goes back, the next ID is the last one plus one (RFC 9562, section 6.2), so
// IDs sort in the order they were made. Make one with NewUUIDv7Source; the
// zero value uses SystemClock.
type UUIDv7Source struct {
	clock Clock
	mu    sync.Mutex
	last  ID
}

// NewUUIDv7Source returns a UUIDv7Source that reads the time from clock
// (SystemClock if nil).
func NewUUIDv7Source(clock Clock) *UUIDv7Source {
	if clock == nil {
		clock = SystemClock{}
	}
	return &UUIDv7Source{clock: clock}
}

func (s *UUIDv7Source) NextID() ID {
	clock := s.clock
	if clock == nil {
		clock = SystemClock{}
	}
	ms := uint64(clock.Now().UnixMilli())
	var id ID
	for i := 0; i < 6; i++ {
		id[i] = byte(ms >> (8 * (5 - i)))
	}
	rand.Read(id[6:])         // never fails
	id[6] = 0x70 | id[6]&0x0f // version 7
	id[8] = 0x80 | id[8]&0x3f // variant 10
	s.mu.Lock()
	defer s.mu.Unlock()
	if bytes.Compare(id[:], s.last[:]) <= 0 {
		id = s.last.next()
	}
	s.last = id
	return id
}

// next returns the UUIDv7 after id: one more in the random bits, carrying
// into the timestamp; the version and variant bits stay.
func (id ID) next() ID {
	for i := 15; i >= 0; i-- {
		free := byte(0xff)
		switch i {
		case 6:
			free = 0x0f
		case 8:
			free = 0x3f
		}
		if id[i]&free != free {
			id[i] = id[i]&^free | (id[i]&free + 1)
			return id
		}
		id[i] &^= free // wrapped: zero the free bits and carry on
	}
	return id
}
