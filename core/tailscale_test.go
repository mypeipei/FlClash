package core

import (
	"context"
	"testing"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

type fakeTailscaleInspectorAdapter struct {
	outbound.ProxyAdapter
	stateDir string
	status   outbound.TailscaleStatusSnapshot
	ping     outbound.TailscalePingSnapshot
}

func newFakeTailscaleInspectorAdapter(name, stateDir string) *fakeTailscaleInspectorAdapter {
	return &fakeTailscaleInspectorAdapter{
		ProxyAdapter: outbound.NewRejectWithOption(outbound.RejectOption{Name: name}),
		stateDir:     stateDir,
	}
}

func (f *fakeTailscaleInspectorAdapter) Type() constant.AdapterType {
	return constant.Tailscale
}

func (f *fakeTailscaleInspectorAdapter) StateDir() string {
	return f.stateDir
}

func (f *fakeTailscaleInspectorAdapter) InspectStatus(context.Context) (outbound.TailscaleStatusSnapshot, error) {
	return f.status, nil
}

func (f *fakeTailscaleInspectorAdapter) InspectPing(context.Context, string) (outbound.TailscalePingSnapshot, error) {
	return f.ping, nil
}

func TestHandleTailscaleStatusDetectsDuplicateNodeKeyAndSharedStateDir(t *testing.T) {
	first := newFakeTailscaleInspectorAdapter("ts-1", "/data/tailscale")
	first.status = outbound.TailscaleStatusSnapshot{
		Started:      true,
		BackendState: "Running",
		StateDir:     "/data/tailscale",
		Health:       []string{"Duplicate node key detected"},
	}
	second := newFakeTailscaleInspectorAdapter("ts-2", "/data/tailscale")

	tunnel.UpdateProxies(map[string]constant.Proxy{
		"ts-1": adapter.NewProxy(outbound.NewAutoCloseProxyAdapter(first)),
		"ts-2": adapter.NewProxy(outbound.NewAutoCloseProxyAdapter(second)),
	}, nil)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	res, err := handleTailscaleStatus(TailscaleStatusParams{ProxyName: "ts-1"})
	if err != nil {
		t.Fatalf("handleTailscaleStatus error = %v", err)
	}
	if !res.Available || !res.SharedStateDirConflict || !res.IdentityConflict ||
		res.AuthState != TailscaleAuthIdentityConflict {
		t.Fatalf("got Available=%v SharedStateDirConflict=%v IdentityConflict=%v AuthState=%q",
			res.Available, res.SharedStateDirConflict, res.IdentityConflict, res.AuthState)
	}
}

func TestHandleTailscaleStatusClassifiesAuthStatesWithoutConfusingNeedsLogin(t *testing.T) {
	node := newFakeTailscaleInspectorAdapter("ts-auth", "/data/tailscale")
	tunnel.UpdateProxies(map[string]constant.Proxy{
		"ts-auth": adapter.NewProxy(outbound.NewAutoCloseProxyAdapter(node)),
	}, nil)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	cases := []struct {
		name           string
		snapshot       outbound.TailscaleStatusSnapshot
		wantAuthState  string
		wantNeedsLogin bool
		wantAuthURL    string
		wantConflict   bool
	}{
		{
			name: "NeedsLogin is not an identity conflict",
			snapshot: outbound.TailscaleStatusSnapshot{
				Started:      true,
				BackendState: "NeedsLogin",
				AuthURL:      "https://login.tailscale.com/a/example123",
				StateDir:     "/data/tailscale",
			},
			wantAuthState:  TailscaleAuthNeedsLogin,
			wantNeedsLogin: true,
			wantAuthURL:    "https://login.tailscale.com/a/example123",
			wantConflict:   false,
		},
		{
			name: "NeedsMachineAuth maps to authorizing",
			snapshot: outbound.TailscaleStatusSnapshot{
				Started:      true,
				BackendState: "NeedsMachineAuth",
				AuthURL:      "https://login.tailscale.com/a/pending",
				StateDir:     "/data/tailscale",
			},
			wantAuthState:  TailscaleAuthAuthorizing,
			wantNeedsLogin: true,
			wantAuthURL:    "https://login.tailscale.com/a/pending",
			wantConflict:   false,
		},
		{
			name: "Running maps to authorized",
			snapshot: outbound.TailscaleStatusSnapshot{
				Started:      true,
				BackendState: "Running",
				StateDir:     "/data/tailscale",
			},
			wantAuthState:  TailscaleAuthAuthorized,
			wantNeedsLogin: false,
			wantConflict:   false,
		},
		{
			name: "Stopped maps to offline",
			snapshot: outbound.TailscaleStatusSnapshot{
				Started:      false,
				BackendState: "Stopped",
				StateDir:     "/data/tailscale",
			},
			wantAuthState:  TailscaleAuthOffline,
			wantNeedsLogin: false,
			wantConflict:   false,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			node.status = tc.snapshot
			res, err := handleTailscaleStatus(TailscaleStatusParams{ProxyName: "ts-auth"})
			if err != nil {
				t.Fatalf("handleTailscaleStatus error = %v", err)
			}
			if res.AuthState != tc.wantAuthState ||
				res.NeedsLogin != tc.wantNeedsLogin ||
				res.AuthURL != tc.wantAuthURL ||
				res.IdentityConflict != tc.wantConflict {
				t.Fatalf("got AuthState=%q NeedsLogin=%v AuthURL=%q Conflict=%v, want %q %v %q %v",
					res.AuthState, res.NeedsLogin, res.AuthURL, res.IdentityConflict,
					tc.wantAuthState, tc.wantNeedsLogin, tc.wantAuthURL, tc.wantConflict)
			}
		})
	}
}

func TestHandleTailscalePingClassifiesIPv6DirectAndDERP(t *testing.T) {
	node := newFakeTailscaleInspectorAdapter("ts-main", "/data/tailscale")
	node.ping = outbound.TailscalePingSnapshot{
		IP:           "100.100.168.78",
		Endpoint:     "[2408:8453:3468:fa29:2d8c:5bc4:23c1:d3df]:53601",
		DERPRegionID: 0,
		LatencyMs:    18.5,
	}

	tunnel.UpdateProxies(map[string]constant.Proxy{
		"ts-main": adapter.NewProxy(outbound.NewAutoCloseProxyAdapter(node)),
	}, nil)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	direct, err := handleTailscalePing(TailscalePingParams{TargetIP: "100.100.168.78"})
	if err != nil {
		t.Fatalf("handleTailscalePing direct error = %v", err)
	}
	if !direct.IsIPv6Endpoint || !direct.IsDirectCandidate {
		t.Fatalf("direct = %+v, want IsIPv6Endpoint=true and IsDirectCandidate=true", direct)
	}

	node.ping = outbound.TailscalePingSnapshot{
		IP:             "100.100.168.78",
		Endpoint:       "",
		DERPRegionID:   21,
		DERPRegionCode: "hkg",
		LatencyMs:      85.0,
	}
	derp, err := handleTailscalePing(TailscalePingParams{TargetIP: "100.100.168.78"})
	if err != nil {
		t.Fatalf("handleTailscalePing derp error = %v", err)
	}
	if derp.IsIPv6Endpoint || derp.IsDirectCandidate {
		t.Fatalf("derp = %+v, want IsIPv6Endpoint=false and IsDirectCandidate=false", derp)
	}
}

func TestHandleStopListenerStopsRunningWithoutDestroyingTailscaleIdentity(t *testing.T) {
	node := newFakeTailscaleInspectorAdapter("ts-stop", "/data/tailscale")
	node.status = outbound.TailscaleStatusSnapshot{
		Started:      true,
		BackendState: "Running",
		StateDir:     "/data/tailscale",
		SelfIPs:      []string{"100.100.168.78"},
	}
	tunnel.UpdateProxies(map[string]constant.Proxy{
		"ts-stop": adapter.NewProxy(outbound.NewAutoCloseProxyAdapter(node)),
	}, nil)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	setRunning(true)
	handleStopListener()
	if isRunning.Load() {
		t.Fatal("expected isRunning to be false after handleStopListener")
	}

	res, err := handleTailscaleStatus(TailscaleStatusParams{ProxyName: "ts-stop"})
	if err != nil {
		t.Fatalf("handleTailscaleStatus after stop error = %v", err)
	}
	if res.StateDir != "/data/tailscale" || len(res.SelfIPs) != 1 || res.SelfIPs[0] != "100.100.168.78" {
		t.Fatalf("tailscale identity changed across stop: %+v", res)
	}
}
