package core

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"syscall"
	"testing"
)

func TestHandleNetworkIPv6CheckClassifiesStates(t *testing.T) {
	origList := ipv6ListInterfaces
	origRoute := ipv6CheckRoute
	origProbe := ipv6ProbeUDP
	t.Cleanup(func() {
		ipv6ListInterfaces = origList
		ipv6CheckRoute = origRoute
		ipv6ProbeUDP = origProbe
	})

	t.Run("ipv6 disabled when physical interfaces have only ipv4", func(t *testing.T) {
		ipv6ListInterfaces = func() ([]interfaceSnapshot, error) {
			return []interfaceSnapshot{
				{
					Name:  "wlan0",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("192.168.0.10")},
				},
			}, nil
		}
		res, err := handleNetworkIPv6Check(IPv6CheckParams{})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if res.Status != IPv6EnvDisabled || res.HasSystemIPv6 || res.HasPublicIPv6 {
			t.Fatalf("got %+v, want ipv6Disabled", res)
		}
	})

	t.Run("link-local only maps to noPublicAddress", func(t *testing.T) {
		ipv6ListInterfaces = func() ([]interfaceSnapshot, error) {
			return []interfaceSnapshot{
				{
					Name:  "wlan0",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("fe80::1")},
				},
			}, nil
		}
		res, err := handleNetworkIPv6Check(IPv6CheckParams{})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if res.Status != IPv6EnvNoPublicAddress || !res.HasSystemIPv6 || res.HasPublicIPv6 {
			t.Fatalf("got %+v, want noPublicAddress", res)
		}
	})

	t.Run("ignores TUN, Wintun, and Tailnet IPv6 virtual interfaces", func(t *testing.T) {
		ipv6ListInterfaces = func() ([]interfaceSnapshot, error) {
			return []interfaceSnapshot{
				{
					Name:  "FlClash",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{
						netip.MustParseAddr("fdfe:dcba:9876::1"),
						netip.MustParseAddr("2408:8453::1"),
					},
				},
				{
					Name:  "tailscale0",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("fd7a:115c:a1e0::1")},
				},
				{
					Name:  "Ethernet",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{
						netip.MustParseAddr("fe80::2"),
						netip.MustParseAddr("fd7a:115c:a1e0::2"),
					},
				},
			}, nil
		}
		res, err := handleNetworkIPv6Check(IPv6CheckParams{})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if res.Status != IPv6EnvNoPublicAddress || res.HasPublicIPv6 {
			t.Fatalf("virtual/ULA IPv6 must not be classified as public: %+v", res)
		}
		if len(res.IgnoredVirtualInterfaces) != 2 {
			t.Fatalf("expected 2 ignored virtual interfaces, got %+v", res.IgnoredVirtualInterfaces)
		}
	})

	t.Run("no default route when kernel route fails", func(t *testing.T) {
		ipv6ListInterfaces = func() ([]interfaceSnapshot, error) {
			return []interfaceSnapshot{
				{
					Name:  "Wi-Fi",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("2408:8453:3468:fa29::10")},
				},
			}, nil
		}
		ipv6CheckRoute = func(context.Context) (netip.Addr, error) {
			return netip.Addr{}, syscall.ENETUNREACH
		}
		res, err := handleNetworkIPv6Check(IPv6CheckParams{})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if res.Status != IPv6EnvNoDefaultRoute || !res.HasPublicIPv6 || res.HasDefaultRoute {
			t.Fatalf("got %+v, want noDefaultRoute", res)
		}
	})

	t.Run("timeout is not misclassified as ipv6Disabled", func(t *testing.T) {
		ipv6ListInterfaces = func() ([]interfaceSnapshot, error) {
			return []interfaceSnapshot{
				{
					Name:  "Wi-Fi",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("2408:8453:3468:fa29::10")},
				},
			}, nil
		}
		ipv6CheckRoute = func(context.Context) (netip.Addr, error) {
			return netip.MustParseAddr("2408:8453:3468:fa29::10"), nil
		}
		ipv6ProbeUDP = func(context.Context) (float64, error) {
			return 0, context.DeadlineExceeded
		}
		res, err := handleNetworkIPv6Check(IPv6CheckParams{})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if res.Status != IPv6EnvTimeout || !res.HasDefaultRoute || res.UDPReachable {
			t.Fatalf("got %+v, want timeout", res)
		}
	})

	t.Run("udp unreachable when probe returns error", func(t *testing.T) {
		ipv6ListInterfaces = func() ([]interfaceSnapshot, error) {
			return []interfaceSnapshot{
				{
					Name:  "wlan0",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("2408:8453:3468:fa29::10")},
				},
			}, nil
		}
		ipv6CheckRoute = func(context.Context) (netip.Addr, error) {
			return netip.MustParseAddr("2408:8453:3468:fa29::10"), nil
		}
		ipv6ProbeUDP = func(context.Context) (float64, error) {
			return 0, errors.New("network is unreachable")
		}
		res, err := handleNetworkIPv6Check(IPv6CheckParams{})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if res.Status != IPv6EnvUdpUnreachable {
			t.Fatalf("got %+v, want udpUnreachable", res)
		}
	})

	t.Run("available when public ipv6, default route, and udp succeed", func(t *testing.T) {
		ipv6ListInterfaces = func() ([]interfaceSnapshot, error) {
			return []interfaceSnapshot{
				{
					Name:  "wlan0",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("2408:8453:3468:fa29::10")},
				},
			}, nil
		}
		ipv6CheckRoute = func(context.Context) (netip.Addr, error) {
			return netip.MustParseAddr("2408:8453:3468:fa29::10"), nil
		}
		ipv6ProbeUDP = func(context.Context) (float64, error) {
			return 18.4, nil
		}
		res, err := handleNetworkIPv6Check(IPv6CheckParams{})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if res.Status != IPv6EnvAvailable || !res.UDPReachable || res.LatencyMs <= 0 {
			t.Fatalf("got %+v, want available", res)
		}
	})

	t.Run("ignores macOS and Linux virtual interfaces while keeping physical NICs", func(t *testing.T) {
		ipv6ListInterfaces = func() ([]interfaceSnapshot, error) {
			return []interfaceSnapshot{
				{
					Name:  "awdl0",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("2408:8453::1")},
				},
				{
					Name:  "llw0",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("2408:8453::2")},
				},
				{
					Name:  "utun4",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("2408:8453::3")},
				},
				{
					Name:  "docker0",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("2408:8453::4")},
				},
				{
					Name:  "en0",
					Flags: net.FlagUp,
					Addrs: []netip.Addr{netip.MustParseAddr("fe80::1")},
				},
			}, nil
		}
		res, err := handleNetworkIPv6Check(IPv6CheckParams{})
		if err != nil {
			t.Fatalf("unexpected error: %v", err)
		}
		if res.Status != IPv6EnvNoPublicAddress || res.HasPublicIPv6 {
			t.Fatalf("got %+v, want noPublicAddress", res)
		}
		if len(res.PhysicalInterfaces) != 1 || res.PhysicalInterfaces[0] != "en0" {
			t.Fatalf("expected physical=[en0], got %+v", res.PhysicalInterfaces)
		}
		if len(res.IgnoredVirtualInterfaces) != 4 {
			t.Fatalf("expected 4 ignored virtual interfaces, got %+v", res.IgnoredVirtualInterfaces)
		}
	})
}
