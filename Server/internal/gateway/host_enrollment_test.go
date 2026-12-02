package gateway

import (
	"errors"
	"testing"
)

func TestInstalledMacRegistersWithoutAnEnvironmentFlag(t *testing.T) {
	if !SelfRegistrationAllowed("", false) || !SelfRegistrationAllowed("1", true) || SelfRegistrationAllowed("0", true) || SelfRegistrationAllowed("", true) {
		t.Fatal("self-registration default changed")
	}
}
func TestHostRequiresManualApprovalAndProvesItsExistingKey(t *testing.T) {
	s := fixture(t)
	s.AllowHostRequests = true
	d, key := identity(t, "")
	request := auth(t, d, key, "fresh-challenge", "desktop", "")
	if _, err := s.authenticate(request, "fresh-challenge"); !errors.Is(err, ErrHostPending) {
		t.Fatalf("expected pending: %v", err)
	}
	if _, err := s.Store.Device(d.ID); err == nil {
		t.Fatal("pending device already authorized")
	}
	hosts, err := s.Store.PendingHosts()
	if err != nil || len(hosts) != 1 || hosts[0].ID != d.ID {
		t.Fatalf("missing request: %v %v", hosts, err)
	}
	if _, err = s.authenticate(request, "different-challenge"); err == nil {
		t.Fatal("challenge replay accepted")
	}
	if err = s.Store.ApproveHost(d.ID); err != nil {
		t.Fatal(err)
	}
	if _, err = s.authenticate(auth(t, d, key, "after-approval", "desktop", ""), "after-approval"); err != nil {
		t.Fatal("approved key rejected", err)
	}
	hosts, err = s.Store.PendingHosts()
	if err != nil || len(hosts) != 0 {
		t.Fatal("approved request remains pending")
	}
	other, otherKey := identity(t, "")
	forged := d
	forged.PublicKey = other.PublicKey
	if _, err = s.authenticate(auth(t, forged, otherKey, "forged", "desktop", ""), "forged"); err == nil {
		t.Fatal("known device ID bypassed key proof")
	}
	var bootstrap int
	if err = s.Store.db.QueryRow("SELECT count(*) FROM settings WHERE key='bootstrapped'").Scan(&bootstrap); err != nil || bootstrap != 0 {
		t.Fatal("approval consumed bootstrap")
	}
}
func TestClientCannotUseHostEnrollmentAndFeatureIsOptIn(t *testing.T) {
	s := fixture(t)
	d, key := identity(t, "")
	if _, err := s.authenticate(auth(t, d, key, "n", "desktop", ""), "n"); err == nil {
		t.Fatal("unconfigured enrollment allowed")
	}
	s.AllowHostRequests = true
	client, clientKey := identity(t, d.ID)
	if _, err := s.authenticate(auth(t, client, clientKey, "n", "desktop", ""), "n"); err == nil {
		t.Fatal("unpaired client allowed")
	}
	if err := s.Store.ApproveHost(client.ID); err == nil {
		t.Fatal("client approved without request")
	}
	if _, err := s.authenticate(auth(t, d, key, "debug", "debug", ""), "debug"); err == nil {
		t.Fatal("debug endpoint initiated host approval")
	}
	hosts, err := s.Store.PendingHosts()
	if err != nil || len(hosts) != 0 {
		t.Fatal("unauthorized request queued")
	}
	// Existing one-time pair invitations still authorize Client without accounts.
	if err = s.Store.Claim(d, "", true); err != nil {
		t.Fatal(err)
	}
	token := "test-pairing-token-with-at-least-32-characters"
	if err = s.Store.Invite(d.ID, token); err != nil {
		t.Fatal(err)
	}
	if _, err = s.authenticate(auth(t, client, clientKey, "paired", "desktop", token), "paired"); err != nil {
		t.Fatal("paired client requires unwanted manual approval", err)
	}
}

func TestSelfRegistrationStillRequiresPairingAndFreshProof(t *testing.T) {
	s := fixture(t)
	s.AllowSelfHostRegistration = true
	h, k := identity(t, "")
	request := auth(t, h, k, "fresh", "desktop", "")
	if _, err := s.authenticate(request, "wrong"); err == nil {
		t.Fatal("replayed challenge registered Host")
	}
	if _, err := s.authenticate(request, "fresh"); err != nil {
		t.Fatal(err)
	}
	other, okey := identity(t, "")
	if _, err := s.authenticate(auth(t, other, okey, "n", "desktop", ""), "n"); err != nil {
		t.Fatal(err)
	}
	if s.Store.Allowed(h, other) {
		t.Fatal("unpaired Hosts can route to each other")
	}
	c, ck := identity(t, h.ID)
	if _, err := s.authenticate(auth(t, c, ck, "n", "desktop", ""), "n"); err == nil {
		t.Fatal("uninvited Client registered")
	}
	token := "self-registration-single-use-pairing-invitation"
	if err := s.Store.Invite(h.ID, token); err != nil {
		t.Fatal(err)
	}
	if _, err := s.authenticate(auth(t, c, ck, "n", "desktop", token), "n"); err != nil {
		t.Fatal(err)
	}
	d, dk := identity(t, h.ID)
	if _, err := s.authenticate(auth(t, d, dk, "n", "desktop", token), "n"); err == nil {
		t.Fatal("invitation reused")
	}
	unknown, uk := identity(t, "")
	if _, err := s.authenticate(auth(t, unknown, uk, "n", "debug", ""), "n"); err == nil {
		t.Fatal("debug endpoint registered Host")
	}
}
