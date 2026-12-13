package core

import (
	"context"
	"net"
	"net/netip"
	"sort"
	"strings"
	"time"

	"github.com/metacubex/mihomo/adapter/outbound"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/tunnel"
)

type TailscaleStatusParams struct {
	ProxyName string `json:"proxyName,omitempty"`
}

type TailscalePingParams struct {
	ProxyName string `json:"proxyName,omitempty"`
	TargetIP  string `json:"targetIp"`
	TimeoutMs int    `json:"timeoutMs,omitempty"`
}

const (
	TailscaleAuthUnknown          = "unknown"
	TailscaleAuthOffline          = "offline"
	TailscaleAuthNeedsLogin       = "needsLogin"
	TailscaleAuthAuthorizing      = "authorizing"
	TailscaleAuthAuthorized       = "authorized"
	TailscaleAuthIdentityConflict = "identityConflict"
)

type TailscaleStatusResult struct {
	Available              bool                             `json:"available"`
	ProxyName              string                           `json:"proxyName"`
	ProxyNames             []string                         `json:"proxyNames"`
	Started                bool                             `json:"started"`
	BackendState           string                           `json:"backendState"`
	AuthState              string                           `json:"authState"`
	NeedsLogin             bool                             `json:"needsLogin"`
	AuthURL                string                           `json:"authUrl"`
	StateDir               string                           `json:"stateDir"`
	SelfIPs                []string                         `json:"selfIps"`
	Health                 []string                         `json:"health"`
	SharedStateDirConflict bool                             `json:"sharedStateDirConflict"`
	IdentityConflict       bool                             `json:"identityConflict"`
	IdentityConflictReason string                           `json:"identityConflictReason"`
	Peers                  []outbound.TailscalePeerSnapshot `json:"peers"`
}

type TailscalePingResult struct {
	ProxyName         string  `json:"proxyName"`
	IP                string  `json:"ip"`
	Endpoint          string  `json:"endpoint"`
	IsIPv6Endpoint    bool    `json:"isIpv6Endpoint"`
	DERPRegionID      int     `json:"derpRegionId"`
	DERPRegionCode    string  `json:"derpRegionCode"`
	LatencyMs         float64 `json:"latencyMs"`
	IsDirectCandidate bool    `json:"isDirectCandidate"`
	Err               string  `json:"err"`
}

type innerAdapterProvider interface {
	InnerAdapter() outbound.ProxyAdapter
}

type tailscaleInspector interface {
	StateDir() string
	InspectStatus(ctx context.Context) (outbound.TailscaleStatusSnapshot, error)
	InspectPing(ctx context.Context, targetIP string) (outbound.TailscalePingSnapshot, error)
}

type tailscaleEntry struct {
	name      string
	inspector tailscaleInspector
}

func unwrapTailscaleInspector(proxy constant.Proxy) (tailscaleInspector, bool) {
	if proxy == nil || proxy.Type() != constant.Tailscale {
		return nil, false
	}
	var current any = proxy.Adapter()
	for {
		if inspector, ok := current.(tailscaleInspector); ok {
			return inspector, true
		}
		wrapper, ok := current.(innerAdapterProvider)
		if !ok {
			return nil, false
		}
		current = wrapper.InnerAdapter()
	}
}

func collectTailscaleEntries() []tailscaleEntry {
	seen := make(map[tailscaleInspector]struct{})
	var entries []tailscaleEntry

	visit := func(proxy constant.Proxy) {
		inspector, ok := unwrapTailscaleInspector(proxy)
		if !ok {
			return
		}
		if _, exists := seen[inspector]; exists {
			return
		}
		seen[inspector] = struct{}{}
		entries = append(entries, tailscaleEntry{
			name:      proxy.Name(),
			inspector: inspector,
		})
	}

	for _, proxy := range tunnel.AllProxies() {
		visit(proxy)
	}
	for _, provider := range tunnel.ProvidersSnapshot() {
		for _, proxy := range provider.Proxies() {
			visit(proxy)
		}
	}

	sort.Slice(entries, func(i, j int) bool {
		return entries[i].name < entries[j].name
	})
	return entries
}

func detectIdentityConflict(sharedStateDir bool, health []string) (bool, string) {
	if sharedStateDir {
		return true, "multiple tailscale outbounds share the same state-dir"
	}
	for _, item := range health {
		lower := strings.ToLower(item)
		if strings.Contains(lower, "duplicate node key") ||
			strings.Contains(lower, "node key") && strings.Contains(lower, "conflict") {
			return true, item
		}
	}
	return false, ""
}

func classifyAuthState(started bool, backendState string, authURL string, identityConflict bool) (string, bool) {
	if identityConflict {
		return TailscaleAuthIdentityConflict, false
	}
	if !started {
		return TailscaleAuthOffline, false
	}
	trimmedState := strings.TrimSpace(backendState)
	trimmedURL := strings.TrimSpace(authURL)
	switch {
	case strings.EqualFold(trimmedState, "Running"):
		return TailscaleAuthAuthorized, false
	case strings.EqualFold(trimmedState, "NeedsLogin"):
		return TailscaleAuthNeedsLogin, true
	case strings.EqualFold(trimmedState, "NeedsMachineAuth"):
		return TailscaleAuthAuthorizing, true
	case strings.EqualFold(trimmedState, "Starting"):
		if trimmedURL != "" {
			return TailscaleAuthAuthorizing, true
		}
		return TailscaleAuthOffline, false
	case trimmedState == "" ||
		strings.EqualFold(trimmedState, "Stopped") ||
		strings.EqualFold(trimmedState, "NoState"):
		if trimmedURL != "" {
			return TailscaleAuthNeedsLogin, true
		}
		return TailscaleAuthOffline, false
	default:
		if trimmedURL != "" {
			return TailscaleAuthNeedsLogin, true
		}
		return TailscaleAuthUnknown, false
	}
}

func isIPv6Endpoint(endpoint string) bool {
	trimmed := strings.TrimSpace(endpoint)
	if trimmed == "" {
		return false
	}
	if addrPort, err := netip.ParseAddrPort(trimmed); err == nil {
		return addrPort.Addr().Is6()
	}
	host, _, err := net.SplitHostPort(trimmed)
	if err != nil {
		return false
	}
	addr, err := netip.ParseAddr(host)
	return err == nil && addr.Is6()
}

func selectTailscaleEntry(entries []tailscaleEntry, proxyName string) (tailscaleEntry, bool) {
	if len(entries) == 0 {
		return tailscaleEntry{}, false
	}
	if proxyName == "" {
		return entries[0], true
	}
	for _, entry := range entries {
		if entry.name == proxyName {
			return entry, true
		}
	}
	return tailscaleEntry{}, false
}

func handleTailscaleStatus(params TailscaleStatusParams) (TailscaleStatusResult, error) {
	entries := collectTailscaleEntries()
	result := TailscaleStatusResult{
		ProxyNames: make([]string, 0, len(entries)),
		AuthState:  TailscaleAuthOffline,
		SelfIPs:    []string{},
		Health:     []string{},
		Peers:      []outbound.TailscalePeerSnapshot{},
	}
	stateDirs := make(map[string]int)
	for _, entry := range entries {
		result.ProxyNames = append(result.ProxyNames, entry.name)
		if dir := strings.TrimSpace(entry.inspector.StateDir()); dir != "" {
			stateDirs[dir]++
			if stateDirs[dir] > 1 {
				result.SharedStateDirConflict = true
			}
		}
	}

	selected, ok := selectTailscaleEntry(entries, params.ProxyName)
	if !ok {
		return result, nil
	}
	result.Available = true
	result.ProxyName = selected.name

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	snapshot, err := selected.inspector.InspectStatus(ctx)
	if err != nil {
		return result, err
	}
	result.Started = snapshot.Started
	result.BackendState = snapshot.BackendState
	result.AuthURL = strings.TrimSpace(snapshot.AuthURL)
	result.StateDir = snapshot.StateDir
	if len(snapshot.SelfIPs) > 0 {
		result.SelfIPs = snapshot.SelfIPs
	}
	if len(snapshot.Health) > 0 {
		result.Health = snapshot.Health
	}
	if len(snapshot.Peers) > 0 {
		result.Peers = snapshot.Peers
	}
	result.IdentityConflict, result.IdentityConflictReason = detectIdentityConflict(
		result.SharedStateDirConflict,
		result.Health,
	)
	result.AuthState, result.NeedsLogin = classifyAuthState(
		result.Started,
		result.BackendState,
		result.AuthURL,
		result.IdentityConflict,
	)
	return result, nil
}

func handleTailscalePing(params TailscalePingParams) (TailscalePingResult, error) {
	entries := collectTailscaleEntries()
	selected, ok := selectTailscaleEntry(entries, params.ProxyName)
	if !ok {
		return TailscalePingResult{
			IP:  params.TargetIP,
			Err: "tailscale outbound not found",
		}, nil
	}

	timeout := 3 * time.Second
	if params.TimeoutMs >= 1000 && params.TimeoutMs <= 10000 {
		timeout = time.Duration(params.TimeoutMs) * time.Millisecond
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	ping, err := selected.inspector.InspectPing(ctx, params.TargetIP)
	if err != nil {
		return TailscalePingResult{
			ProxyName: selected.name,
			IP:        params.TargetIP,
			Err:       err.Error(),
		}, nil
	}
	ipv6 := isIPv6Endpoint(ping.Endpoint)
	return TailscalePingResult{
		ProxyName:         selected.name,
		IP:                ping.IP,
		Endpoint:          ping.Endpoint,
		IsIPv6Endpoint:    ipv6,
		DERPRegionID:      ping.DERPRegionID,
		DERPRegionCode:    ping.DERPRegionCode,
		LatencyMs:         ping.LatencyMs,
		IsDirectCandidate: ping.Err == "" && ping.DERPRegionID == 0 && ipv6,
		Err:               ping.Err,
	}, nil
}
