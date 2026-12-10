package amqhora

import (
	"errors"
	"os"
	"testing"
)

// A signed attribute whose value set is empty is outside the profile
// (README 2.10: each of these attributes has exactly one value), not a
// panic: the checks read the first value only after counting them.
func TestCMSAttributeWithoutValuesIsOutsideTheProfile(t *testing.T) {
	der, err := os.ReadFile("../../spec/fixtures/cms/signatures/container.der")
	if err != nil {
		t.Fatal(err)
	}
	for _, oid := range []string{
		oidContentType.String(), oidMessageDigest.String(), oidSigningCertV2.String(), oidSigningTime.String(),
	} {
		sd, err := decodeContentInfo(der, false)
		if err != nil {
			t.Fatal(err)
		}
		si := sd.signers[0]
		found := false
		for i := range si.signed {
			if si.signed[i].oid.String() == oid {
				si.signed[i].values, found = nil, true
			}
		}
		if !found {
			// the fixture has no signing time: add one without values
			if oid != oidSigningTime.String() {
				t.Fatalf("the fixture lacks %s", oid)
			}
			si.signed = append(si.signed, cmsAttribute{oid: oidSigningTime})
		}
		func() {
			defer func() {
				if r := recover(); r != nil {
					t.Errorf("%s without values: panic %v", oid, r)
				}
			}()
			if _, err := checkProfile(sd, false); !errors.Is(err, errProfile) {
				t.Errorf("%s without values: %v", oid, err)
			}
		}()
	}
}
