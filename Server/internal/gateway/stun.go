package gateway

import (
	"fmt"
	"log"
	"net"
	"strconv"
	"strings"
)

// Deployment diagnostics contain counts only, never identities, URLs or credentials.
func logICEDelivery(role, endpoint, phase string, servers []ICEServer) {
	log.Printf("ice_delivered role=%s endpoint=%s phase=%s stun=%d", role, endpoint, phase, len(servers))
}

// ParseSTUNURLs accepts credential-free STUN endpoints.
func ParseSTUNURLs(value string) ([]string, error) {
	if len(value) > 2048 {
		return nil, fmt.Errorf("FC_STUN_URLS exceeds 2048 bytes")
	}
	entries := strings.FieldsFunc(value, func(r rune) bool { return r == ',' || r == ' ' || r == '\n' || r == '\r' || r == '\t' })
	if len(entries) > 8 {
		return nil, fmt.Errorf("FC_STUN_URLS exceeds 8 endpoints")
	}
	var result []string
	seen := map[string]bool{}
	for i, entry := range entries {
		entry = strings.ToLower(entry)
		invalid := func() error { return fmt.Errorf("invalid FC_STUN_URLS endpoint %d: expected stun:host:port", i+1) }
		if !strings.HasPrefix(entry, "stun:") || strings.ContainsAny(entry, "/@?#") {
			return nil, invalid()
		}
		host, port, err := net.SplitHostPort(strings.TrimPrefix(entry, "stun:"))
		if err != nil || host == "" {
			return nil, invalid()
		}
		p, err := strconv.Atoi(port)
		if err != nil || p < 1 || p > 65535 {
			return nil, invalid()
		}
		if net.ParseIP(host) == nil {
			if len(host) > 253 {
				return nil, invalid()
			}
			for _, label := range strings.Split(host, ".") {
				if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
					return nil, invalid()
				}
				for _, c := range label {
					if !(c >= 'a' && c <= 'z' || c >= '0' && c <= '9' || c == '-') {
						return nil, invalid()
					}
				}
			}
		}
		entry = "stun:" + net.JoinHostPort(host, strconv.Itoa(p))
		if !seen[entry] {
			seen[entry] = true
			result = append(result, entry)
		}
	}
	return result, nil
}
