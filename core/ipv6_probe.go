package core

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"runtime"
	"sort"
	"strings"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/iface/anet"
)

const (
	IPv6EnvUnknown         = "unknown"
	IPv6EnvAvailable       = "available"
	IPv6EnvDisabled        = "ipv6Disabled"
	IPv6EnvNoPublicAddress = "noPublicAddress"
	IPv6EnvNoDefaultRoute  = "noDefaultRoute"
	IPv6EnvUdpUnreachable  = "udpUnreachable"
	IPv6EnvTimeout         = "timeout"
)

type IPv6CheckParams struct {
	TimeoutMs int `json:"timeoutMs,omitempty"`
}

type IPv6EnvironmentResult struct {
	Status                   string   `json:"status"`
	HasSystemIPv6            bool     `json:"hasSystemIpv6"`
	HasPublicIPv6            bool     `json:"hasPublicIpv6"`
	HasDefaultRoute          bool     `json:"hasDefaultRoute"`
	UDPReachable             bool     `json:"udpReachable"`
	PublicAddresses          []string `json:"publicAddresses"`
	PhysicalInterfaces       []string `json:"physicalInterfaces"`
	IgnoredVirtualInterfaces []string `json:"ignoredVirtualInterfaces"`
	LatencyMs                float64  `json:"latencyMs,omitempty"`
	Detail                   string   `json:"detail,omitempty"`
}

type interfaceSnapshot struct {
	Name  string
	Flags net.Flags
	Addrs []netip.Addr
}

var (
	ipv6ListInterfaces = defaultListInterfaces
	ipv6CheckRoute     = defaultCheckIPv6Route
	ipv6ProbeUDP       = defaultProbeIPv6UDP

	ipv6GlobalUnicastPrefix = netip.MustParsePrefix("2000::/3")
	ipv6DocumentationPrefix = netip.MustParsePrefix("2001:db8::/32")
	ipv6TeredoPrefix        = netip.MustParsePrefix("2001::/32")
	ipv6ProbeTargets        = []string{
		"[2606:4700:4700::1111]:53",
		"[2001:4860:4860::8888]:53",
	}
)

var virtualInterfaceTokens = []string{
	"tun",
	"utun",
	"tap",
	"wintun",
	"tailscale",
	"flclash",
	"mihomo",
	"clash",
	"docker",
	"veth",
	"virbr",
	"vmnet",
	"vboxnet",
	"vethernet",
	"teredo",
	"isatap",
	"6to4",
	"loopback",
	"dummy",
	"awdl",
	"llw",
	"anpi",
	"ipsec",
	"bridge",
}

func isVirtualInterfaceName(name string) bool {
	lower := strings.ToLower(strings.TrimSpace(name))
	if lower == "" {
		return true
	}
	if lower == "lo" || strings.HasPrefix(lower, "lo") && len(lower) <= 3 {
		return true
	}
	if strings.HasPrefix(lower, "wg") || strings.HasPrefix(lower, "br-") {
		return true
	}
	for _, token := range virtualInterfaceTokens {
		if strings.Contains(lower, token) {
			return true
		}
	}
	return false
}

func isPublicGlobalIPv6(addr netip.Addr) bool {
	if !addr.IsValid() || !addr.Is6() || addr.Is4In6() {
		return false
	}
	unscoped := addr.WithZone("")
	if unscoped.IsLoopback() ||
		unscoped.IsUnspecified() ||
		unscoped.IsMulticast() ||
		unscoped.IsLinkLocalUnicast() ||
		unscoped.IsLinkLocalMulticast() ||
		unscoped.IsPrivate() {
		return false
	}
	if !ipv6GlobalUnicastPrefix.Contains(unscoped) {
		return false
	}
	if ipv6DocumentationPrefix.Contains(unscoped) || ipv6TeredoPrefix.Contains(unscoped) {
		return false
	}
	return true
}

func defaultListInterfaces() ([]interfaceSnapshot, error) {
	var (
		ifaces []net.Interface
		err    error
	)
	if runtime.GOOS == "android" {
		ifaces, err = anet.Interfaces()
	} else {
		ifaces, err = net.Interfaces()
	}
	if err != nil {
		return nil, err
	}
	out := make([]interfaceSnapshot, 0, len(ifaces))
	for _, iff := range ifaces {
		var rawAddrs []net.Addr
		if runtime.GOOS == "android" {
			rawAddrs, err = anet.InterfaceAddrsByInterface(&iff)
		} else {
			rawAddrs, err = iff.Addrs()
		}
		if err != nil {
			continue
		}
		addrs := make([]netip.Addr, 0, len(rawAddrs))
		for _, raw := range rawAddrs {
			if addr, ok := parseNetAddr(raw); ok {
				addrs = append(addrs, addr)
			}
		}
		out = append(out, interfaceSnapshot{
			Name:  iff.Name,
			Flags: iff.Flags,
			Addrs: addrs,
		})
	}
	return out, nil
}

func parseNetAddr(raw net.Addr) (netip.Addr, bool) {
	switch v := raw.(type) {
	case *net.IPNet:
		addr, ok := netip.AddrFromSlice(v.IP)
		return addr.Unmap(), ok
	case *net.IPAddr:
		addr, ok := netip.AddrFromSlice(v.IP)
		return addr.Unmap(), ok
	default:
		text := strings.Split(raw.String(), "/")[0]
		addr, err := netip.ParseAddr(text)
		return addr.Unmap(), err == nil
	}
}

func protectedUDP6Dialer(timeout time.Duration) net.Dialer {
	d := net.Dialer{Timeout: timeout}
	if hook := dialer.DefaultSocketHook; hook != nil {
		d.Control = func(network, address string, c syscall.RawConn) error {
			return hook(network, address, c)
		}
	}
	return d
}

func defaultCheckIPv6Route(ctx context.Context) (netip.Addr, error) {
	d := protectedUDP6Dialer(1500 * time.Millisecond)
	conn, err := d.DialContext(ctx, "udp6", ipv6ProbeTargets[0])
	if err != nil {
		return netip.Addr{}, err
	}
	defer func() { _ = conn.Close() }()
	localAddr, ok := conn.LocalAddr().(*net.UDPAddr)
	if !ok || localAddr == nil {
		return netip.Addr{}, errors.New("unable to determine local IPv6 route address")
	}
	addr, ok := netip.AddrFromSlice(localAddr.IP)
	if !ok {
		return netip.Addr{}, errors.New("invalid local IPv6 route address")
	}
	return addr.Unmap(), nil
}

// Minimal RFC 1035 DNS root NS query (17 bytes, read-only UDP6 liveness probe).
var minimalDNSRootQuery = []byte{
	0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00,
	0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00,
	0x01,
}

func defaultProbeIPv6UDP(ctx context.Context) (float64, error) {
	deadline, hasDeadline := ctx.Deadline()
	if !hasDeadline {
		deadline = time.Now().Add(3 * time.Second)
	}
	var lastErr error
	for _, target := range ipv6ProbeTargets {
		if ctx.Err() != nil {
			return 0, ctx.Err()
		}
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return 0, context.DeadlineExceeded
		}
		perTarget := remaining
		if len(ipv6ProbeTargets) > 1 && perTarget > 1500*time.Millisecond {
			perTarget = 1500 * time.Millisecond
		}
		d := protectedUDP6Dialer(perTarget)
		start := time.Now()
		conn, err := d.DialContext(ctx, "udp6", target)
		if err != nil {
			lastErr = err
			continue
		}
		_ = conn.SetDeadline(time.Now().Add(perTarget))
		if _, err = conn.Write(minimalDNSRootQuery); err != nil {
			_ = conn.Close()
			lastErr = err
			continue
		}
		buf := make([]byte, 512)
		n, err := conn.Read(buf)
		_ = conn.Close()
		if err == nil && n >= 12 {
			return float64(time.Since(start).Microseconds()) / 1000.0, nil
		}
		lastErr = err
	}
	if lastErr == nil {
		lastErr = context.DeadlineExceeded
	}
	return 0, lastErr
}

func isTimeoutError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, context.DeadlineExceeded) {
		return true
	}
	var netErr net.Error
	return errors.As(err, &netErr) && netErr.Timeout()
}

func isIPv6UnsupportedError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, syscall.EAFNOSUPPORT) || errors.Is(err, syscall.EPROTONOSUPPORT) {
		return true
	}
	lower := strings.ToLower(err.Error())
	return strings.Contains(lower, "address family not supported") ||
		strings.Contains(lower, "protocol not supported")
}

func handleNetworkIPv6Check(params IPv6CheckParams) (IPv6EnvironmentResult, error) {
	timeout := 3 * time.Second
	if params.TimeoutMs >= 1000 && params.TimeoutMs <= 8000 {
		timeout = time.Duration(params.TimeoutMs) * time.Millisecond
	}
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()

	result := IPv6EnvironmentResult{
		Status:                   IPv6EnvUnknown,
		PublicAddresses:          []string{},
		PhysicalInterfaces:       []string{},
		IgnoredVirtualInterfaces: []string{},
	}

	ifaces, err := ipv6ListInterfaces()
	if err != nil {
		result.Detail = err.Error()
		return result, nil
	}

	physSet := make(map[string]struct{})
	virtSet := make(map[string]struct{})
	pubSet := make(map[string]struct{})

	for _, iff := range ifaces {
		if iff.Flags&net.FlagUp == 0 || iff.Flags&net.FlagLoopback != 0 {
			continue
		}
		if isVirtualInterfaceName(iff.Name) {
			virtSet[iff.Name] = struct{}{}
			continue
		}
		physSet[iff.Name] = struct{}{}
		for _, addr := range iff.Addrs {
			if !addr.IsValid() || !addr.Is6() || addr.Is4In6() {
				continue
			}
			result.HasSystemIPv6 = true
			if isPublicGlobalIPv6(addr) {
				pubSet[addr.WithZone("").String()] = struct{}{}
			}
		}
	}

	for name := range physSet {
		result.PhysicalInterfaces = append(result.PhysicalInterfaces, name)
	}
	for name := range virtSet {
		result.IgnoredVirtualInterfaces = append(result.IgnoredVirtualInterfaces, name)
	}
	for addr := range pubSet {
		result.PublicAddresses = append(result.PublicAddresses, addr)
	}
	sort.Strings(result.PhysicalInterfaces)
	sort.Strings(result.IgnoredVirtualInterfaces)
	sort.Strings(result.PublicAddresses)
	result.HasPublicIPv6 = len(result.PublicAddresses) > 0

	if !result.HasSystemIPv6 {
		result.Status = IPv6EnvDisabled
		result.Detail = "no IPv6 address detected on active physical interfaces"
		return result, nil
	}
	if !result.HasPublicIPv6 {
		result.Status = IPv6EnvNoPublicAddress
		result.Detail = "only link-local or private IPv6 addresses found on physical interfaces"
		return result, nil
	}

	localAddr, routeErr := ipv6CheckRoute(ctx)
	if routeErr != nil {
		if isIPv6UnsupportedError(routeErr) {
			result.Status = IPv6EnvDisabled
		} else if isTimeoutError(routeErr) {
			result.Status = IPv6EnvTimeout
		} else {
			result.Status = IPv6EnvNoDefaultRoute
		}
		result.Detail = routeErr.Error()
		return result, nil
	}
	if !isPublicGlobalIPv6(localAddr) {
		result.Status = IPv6EnvNoDefaultRoute
		result.Detail = "kernel IPv6 route selected non-public source: " + localAddr.String()
		return result, nil
	}
	result.HasDefaultRoute = true

	latencyMs, udpErr := ipv6ProbeUDP(ctx)
	if udpErr != nil {
		if isTimeoutError(udpErr) {
			result.Status = IPv6EnvTimeout
		} else {
			result.Status = IPv6EnvUdpUnreachable
		}
		result.Detail = udpErr.Error()
		return result, nil
	}

	result.UDPReachable = true
	result.LatencyMs = latencyMs
	result.Status = IPv6EnvAvailable
	return result, nil
}
