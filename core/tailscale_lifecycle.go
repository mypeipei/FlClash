package core

import (
	"io"

	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
	"github.com/metacubex/mihomo/tunnel/statistic"
)

type tailscaleCloser struct {
	name   string
	closer io.Closer
}

// closeActiveTailscaleOutbounds synchronously closes active Tailscale outbounds
// before hub.ApplyConfig replaces tunnel.proxies, preventing an old tsnet.Server
// held alive by GC finalizer delay or connection refs from overlapping with a
// newly created outbound sharing the same StateDir and NodeKey.
func closeActiveTailscaleOutbounds() int {
	seen := make(map[io.Closer]struct{})
	names := make(map[string]struct{})
	var targets []tailscaleCloser

	collect := func(proxy constant.Proxy) {
		if proxy == nil || proxy.Type() != constant.Tailscale {
			return
		}
		closer, ok := proxy.Adapter().(io.Closer)
		if !ok {
			return
		}
		if _, exists := seen[closer]; exists {
			return
		}
		seen[closer] = struct{}{}
		names[proxy.Name()] = struct{}{}
		targets = append(targets, tailscaleCloser{
			name:   proxy.Name(),
			closer: closer,
		})
	}

	for _, proxy := range tunnel.AllProxies() {
		collect(proxy)
	}
	for _, provider := range tunnel.ProvidersSnapshot() {
		for _, proxy := range provider.Proxies() {
			collect(proxy)
		}
	}

	if len(targets) == 0 {
		return 0
	}

	statistic.DefaultManager.Range(func(c statistic.Tracker) bool {
		for _, chain := range c.Chains() {
			if _, ok := names[chain]; ok {
				_ = c.Close()
				break
			}
		}
		return true
	})

	for _, target := range targets {
		log.Infoln("[Tailscale] Closing previous outbound [%s] before applying config", target.name)
		if err := target.closer.Close(); err != nil {
			log.Warnln("[Tailscale] Error closing previous outbound [%s]: %v", target.name, err)
		} else {
			log.Infoln("[Tailscale] Closed previous outbound [%s] cleanly", target.name)
		}
	}
	return len(targets)
}
