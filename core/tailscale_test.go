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
	if !res.Available || !res.SharedStateDirConflict || !res.IdentityConflict {
		t.Fatalf("got Available=%v SharedStateDirConflict=%v IdentityConflict=%v, want all true",
			res.Available, res.SharedStateDirConflict, res.IdentityConflict)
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
