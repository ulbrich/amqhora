package amqhora

import "testing"

func TestNextIDCarriesIntoTheTimestamp(t *testing.T) {
	id := MustParseID("000000000001" + "7fff" + "bfff" + "ffffffffffff")
	if got, want := id.next().Hex(), "000000000002"+"7000"+"8000"+"000000000000"; got != want {
		t.Fatalf("got %s, want %s", got, want)
	}
	id = MustParseID("000000000001" + "7000" + "8000" + "0000000000ff")
	if got, want := id.next().Hex(), "000000000001"+"7000"+"8000"+"000000000100"; got != want {
		t.Fatalf("got %s, want %s", got, want)
	}
}
