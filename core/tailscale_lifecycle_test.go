package core

import (
	"sync/atomic"
	"testing"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

type fakeTailscaleAdapter struct {
	constant.ProxyAdapter
	adapterType constant.AdapterType
	closes      atomic.Int32
}

func newFakeTailscaleAdapter(name string, adapterType constant.AdapterType) *fakeTailscaleAdapter {
	return &fakeTailscaleAdapter{
		ProxyAdapter: outbound.NewRejectWithOption(outbound.RejectOption{Name: name}),
		adapterType:  adapterType,
	}
}

func (f *fakeTailscaleAdapter) Type() constant.AdapterType {
	return f.adapterType
}

func (f *fakeTailscaleAdapter) Close() error {
	f.closes.Add(1)
	return nil
}

func TestCloseActiveTailscaleOutboundsClosesOnlyTailscaleOnce(t *testing.T) {
	tsAdapter := newFakeTailscaleAdapter("ts-main", constant.Tailscale)
	directAdapter := newFakeTailscaleAdapter("direct-node", constant.Direct)

	tunnel.UpdateProxies(
		map[string]constant.Proxy{
			"ts-main":     adapter.NewProxy(tsAdapter),
			"ts-alias":    adapter.NewProxy(tsAdapter),
			"direct-node": adapter.NewProxy(directAdapter),
		},
		nil,
	)
	t.Cleanup(func() { tunnel.UpdateProxies(nil, nil) })

	closed := closeActiveTailscaleOutbounds()

	if closed != 1 {
		t.Fatalf("closed = %d, want 1", closed)
	}
	if got := tsAdapter.closes.Load(); got != 1 {
		t.Errorf("tsAdapter closes = %d, want 1", got)
	}
	if got := directAdapter.closes.Load(); got != 0 {
		t.Errorf("directAdapter closes = %d, want 0", got)
	}
}
