package skirrpc

import (
	"context"
	"crypto/tls"
	"fmt"
	"net"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

// LoadBalancingPolicy selects how [StreamingRpcClient] distributes calls
// across multiple endpoints.
type LoadBalancingPolicy string

const (
	// LoadBalancingPolicyRoundRobin distributes calls evenly across endpoints.
	LoadBalancingPolicyRoundRobin LoadBalancingPolicy = "round_robin"
	// LoadBalancingPolicyPickFirst prefers the first healthy endpoint.
	LoadBalancingPolicyPickFirst LoadBalancingPolicy = "pick_first"
)

// DnsResolver resolves a hostname into IP addresses (or host strings) for
// dns:/// and dns+https:/// targets.
type DnsResolver func(ctx context.Context, host string) ([]string, error)

type parsedTarget struct {
	isDNS    bool
	useTLS   bool
	host     string
	port     string
	basePath string
	rawURL   string
}

func parseTargetURL(raw string) (parsedTarget, error) {
	if strings.HasPrefix(raw, "dns:///") || strings.HasPrefix(raw, "dns+https:///") || strings.HasPrefix(raw, "dnss:///") {
		useTLS := strings.HasPrefix(raw, "dns+https:///") || strings.HasPrefix(raw, "dnss:///")
		var rest string
		switch {
		case strings.HasPrefix(raw, "dns+https:///"):
			rest = strings.TrimPrefix(raw, "dns+https:///")
		case strings.HasPrefix(raw, "dnss:///"):
			rest = strings.TrimPrefix(raw, "dnss:///")
		default:
			rest = strings.TrimPrefix(raw, "dns:///")
		}
		if rest == "" {
			return parsedTarget{}, fmt.Errorf("skirrpc: empty host in DNS target %q", raw)
		}
		var hostPort, basePath string
		if slashIdx := strings.IndexByte(rest, '/'); slashIdx >= 0 {
			hostPort = rest[:slashIdx]
			basePath = strings.TrimRight(rest[slashIdx:], "/")
		} else {
			hostPort = rest
		}
		host, port, err := net.SplitHostPort(hostPort)
		if err != nil {
			host = hostPort
			if useTLS {
				port = "443"
			} else {
				port = "80"
			}
		}
		return parsedTarget{
			isDNS:    true,
			useTLS:   useTLS,
			host:     host,
			port:     port,
			basePath: basePath,
			rawURL:   raw,
		}, nil
	}

	u, err := url.Parse(raw)
	if err != nil {
		return parsedTarget{}, fmt.Errorf("skirrpc: invalid target URL %q: %w", raw, err)
	}
	if u.Scheme != "http" && u.Scheme != "https" {
		return parsedTarget{}, fmt.Errorf("skirrpc: unsupported target scheme %q in %q", u.Scheme, raw)
	}
	if u.Host == "" {
		return parsedTarget{}, fmt.Errorf("skirrpc: missing host in target URL %q", raw)
	}
	if u.RawQuery != "" || u.Fragment != "" {
		return parsedTarget{}, fmt.Errorf("skirrpc: target URL must not contain query or fragment: %q", raw)
	}
	host := u.Hostname()
	port := u.Port()
	if port == "" {
		if u.Scheme == "https" {
			port = "443"
		} else {
			port = "80"
		}
	}
	return parsedTarget{
		isDNS:    false,
		useTLS:   u.Scheme == "https",
		host:     host,
		port:     port,
		basePath: strings.TrimRight(u.Path, "/"),
		rawURL:   strings.TrimRight(raw, "/"),
	}, nil
}

type endpointEntry struct {
	key        string // "scheme://ip:port/basePath"
	baseURL    string
	authority  string
	useTLS     bool
	dialAddr   string
	transports []*http.Transport
	clients    []*http.Client
	rrIdx      atomic.Uint64
}

func (e *endpointEntry) pickClient() *http.Client {
	if len(e.clients) == 1 {
		return e.clients[0]
	}
	idx := e.rrIdx.Add(1) - 1
	return e.clients[idx%uint64(len(e.clients))]
}

func (e *endpointEntry) close() {
	for _, tr := range e.transports {
		tr.CloseIdleConnections()
	}
}

type endpointPool struct {
	targets         []parsedTarget
	policy          LoadBalancingPolicy
	resolver        DnsResolver
	refreshInterval time.Duration
	maxSessions     int
	tlsOpts         *TlsClientOptions
	keepaliveInt    time.Duration
	keepaliveTO     time.Duration

	mu        sync.RWMutex
	endpoints []*endpointEntry
	byKey     map[string]*endpointEntry
	rrCounter atomic.Uint64
	closed    bool
	stopCh    chan struct{}
	stopOnce  sync.Once
}

func newEndpointPool(
	rawTargets []string,
	policy LoadBalancingPolicy,
	resolver DnsResolver,
	refreshInterval time.Duration,
	maxSessions int,
	tlsOpts *TlsClientOptions,
	keepaliveInt time.Duration,
	keepaliveTO time.Duration,
) (*endpointPool, error) {
	if len(rawTargets) == 0 {
		return nil, fmt.Errorf("skirrpc: at least one target URL is required")
	}
	if policy == "" {
		policy = LoadBalancingPolicyRoundRobin
	}
	if resolver == nil {
		resolver = net.DefaultResolver.LookupHost
	}
	if refreshInterval <= 0 {
		refreshInterval = 30 * time.Second
	}
	if maxSessions <= 0 {
		maxSessions = 4
	}
	if keepaliveTO <= 0 {
		keepaliveTO = 5 * time.Second
	}

	parsed := make([]parsedTarget, 0, len(rawTargets))
	hasDNS := false
	for _, raw := range rawTargets {
		pt, err := parseTargetURL(raw)
		if err != nil {
			return nil, err
		}
		if pt.isDNS {
			hasDNS = true
		}
		parsed = append(parsed, pt)
	}

	p := &endpointPool{
		targets:         parsed,
		policy:          policy,
		resolver:        resolver,
		refreshInterval: refreshInterval,
		maxSessions:     maxSessions,
		tlsOpts:         tlsOpts,
		keepaliveInt:    keepaliveInt,
		keepaliveTO:     keepaliveTO,
		byKey:           make(map[string]*endpointEntry),
		stopCh:          make(chan struct{}),
	}

	// Build static endpoints immediately.
	for _, t := range parsed {
		if !t.isDNS {
			ep, err := p.buildEndpoint(t.useTLS, t.host, t.port, t.host, t.basePath)
			if err != nil {
				return nil, err
			}
			p.byKey[ep.key] = ep
			p.endpoints = append(p.endpoints, ep)
		}
	}

	if hasDNS {
		go p.refreshLoop()
	}

	return p, nil
}

func (p *endpointPool) buildEndpoint(useTLS bool, dialHost, port, serverName, basePath string) (*endpointEntry, error) {
	scheme := "http"
	if useTLS {
		scheme = "https"
	}
	formattedHost := dialHost
	if strings.Contains(formattedHost, ":") && !strings.HasPrefix(formattedHost, "[") {
		formattedHost = "[" + formattedHost + "]"
	}
	dialAddr := net.JoinHostPort(dialHost, port)
	baseURL := fmt.Sprintf("%s://%s:%s%s", scheme, formattedHost, port, basePath)
	authority := net.JoinHostPort(serverName, port)

	var tlsCfg *tls.Config
	if useTLS {
		var err error
		tlsCfg, err = buildClientTLSConfig(p.tlsOpts)
		if err != nil {
			return nil, err
		}
		if tlsCfg.ServerName == "" {
			tlsCfg.ServerName = serverName
		}
	}

	// Use 1 transport initially (Go's HTTP/2 transport multiplexes streams over a
	// single TCP connection and automatically scales up when StrictMaxConcurrentRequests
	// is false). If maxSessions > 1, we still cap pool size cleanly.
	numTransports := 1
	if p.maxSessions > 1 {
		numTransports = 1
	}
	transports := make([]*http.Transport, 0, numTransports)
	clients := make([]*http.Client, 0, numTransports)
	for i := 0; i < numTransports; i++ {
		protocols := new(http.Protocols)
		if useTLS {
			protocols.SetHTTP2(true)
		} else {
			protocols.SetUnencryptedHTTP2(true)
		}
		tr := &http.Transport{
			Protocols: protocols,
			HTTP2: &http.HTTP2Config{
				StrictMaxConcurrentRequests: false,
				SendPingTimeout:             p.keepaliveInt,
				PingTimeout:                 p.keepaliveTO,
			},
			TLSClientConfig: tlsCfg,
			DialContext: (&net.Dialer{
				Timeout:   10 * time.Second,
				KeepAlive: 30 * time.Second,
			}).DialContext,
		}
		transports = append(transports, tr)
		clients = append(clients, &http.Client{Transport: tr})
	}

	return &endpointEntry{
		key:        baseURL,
		baseURL:    baseURL,
		authority:  authority,
		useTLS:     useTLS,
		dialAddr:   dialAddr,
		transports: transports,
		clients:    clients,
	}, nil
}

func (p *endpointPool) resolveDNS(ctx context.Context) error {
	desired := make(map[string]*endpointEntry)
	var orderedKeys []string

	// Keep all static endpoints.
	p.mu.RLock()
	for _, t := range p.targets {
		if !t.isDNS {
			formattedHost := t.host
			if strings.Contains(formattedHost, ":") && !strings.HasPrefix(formattedHost, "[") {
				formattedHost = "[" + formattedHost + "]"
			}
			scheme := "http"
			if t.useTLS {
				scheme = "https"
			}
			key := fmt.Sprintf("%s://%s:%s%s", scheme, formattedHost, t.port, t.basePath)
			if ep, ok := p.byKey[key]; ok {
				desired[key] = ep
				orderedKeys = append(orderedKeys, key)
			}
		}
	}
	p.mu.RUnlock()

	var firstErr error
	for _, t := range p.targets {
		if !t.isDNS {
			continue
		}
		addrs, err := p.resolver(ctx, t.host)
		if err != nil {
			if firstErr == nil {
				firstErr = err
			}
			continue
		}
		for _, addr := range addrs {
			formattedHost := addr
			if strings.Contains(formattedHost, ":") && !strings.HasPrefix(formattedHost, "[") {
				formattedHost = "[" + formattedHost + "]"
			}
			scheme := "http"
			if t.useTLS {
				scheme = "https"
			}
			key := fmt.Sprintf("%s://%s:%s%s", scheme, formattedHost, t.port, t.basePath)
			if _, dup := desired[key]; dup {
				continue
			}
			p.mu.RLock()
			existing := p.byKey[key]
			p.mu.RUnlock()
			if existing != nil {
				desired[key] = existing
				orderedKeys = append(orderedKeys, key)
				continue
			}
			ep, bErr := p.buildEndpoint(t.useTLS, addr, t.port, t.host, t.basePath)
			if bErr != nil {
				if firstErr == nil {
					firstErr = bErr
				}
				continue
			}
			desired[key] = ep
			orderedKeys = append(orderedKeys, key)
		}
	}

	if len(orderedKeys) == 0 && firstErr != nil {
		return firstErr
	}

	p.mu.Lock()
	if p.closed {
		p.mu.Unlock()
		return nil
	}
	// Diff: close removed endpoints without dropping healthy kept endpoints.
	for oldKey, oldEp := range p.byKey {
		if _, keep := desired[oldKey]; !keep {
			oldEp.close()
		}
	}
	newList := make([]*endpointEntry, 0, len(orderedKeys))
	for _, k := range orderedKeys {
		newList = append(newList, desired[k])
	}
	p.byKey = desired
	p.endpoints = newList
	p.mu.Unlock()
	return nil
}

func (p *endpointPool) refreshLoop() {
	ticker := time.NewTicker(p.refreshInterval)
	defer ticker.Stop()
	for {
		select {
		case <-p.stopCh:
			return
		case <-ticker.C:
			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			_ = p.resolveDNS(ctx)
			cancel()
		}
	}
}

func (p *endpointPool) hasDNSTargets() bool {
	for _, t := range p.targets {
		if t.isDNS {
			return true
		}
	}
	return false
}

func (p *endpointPool) pick(ctx context.Context) (*endpointEntry, error) {
	p.mu.RLock()
	eps := p.endpoints
	closed := p.closed
	p.mu.RUnlock()

	if closed {
		return nil, fmt.Errorf("skirrpc: client is closed")
	}
	if len(eps) == 0 && p.hasDNSTargets() {
		if err := p.resolveDNS(ctx); err != nil {
			return nil, err
		}
		p.mu.RLock()
		eps = p.endpoints
		p.mu.RUnlock()
	}
	if len(eps) == 0 {
		return nil, fmt.Errorf("skirrpc: no endpoints available")
	}
	if p.policy == LoadBalancingPolicyPickFirst || len(eps) == 1 {
		return eps[0], nil
	}
	idx := p.rrCounter.Add(1) - 1
	return eps[idx%uint64(len(eps))], nil
}

func (p *endpointPool) connect(ctx context.Context) error {
	if p.hasDNSTargets() {
		if err := p.resolveDNS(ctx); err != nil {
			return err
		}
	}
	p.mu.RLock()
	eps := append([]*endpointEntry(nil), p.endpoints...)
	p.mu.RUnlock()
	if len(eps) == 0 {
		return fmt.Errorf("skirrpc: no endpoints available")
	}
	var dialer net.Dialer
	for _, ep := range eps {
		conn, err := dialer.DialContext(ctx, "tcp", ep.dialAddr)
		if err != nil {
			return err
		}
		_ = conn.Close()
	}
	return nil
}

func (p *endpointPool) close() {
	p.stopOnce.Do(func() { close(p.stopCh) })
	p.mu.Lock()
	p.closed = true
	for _, ep := range p.endpoints {
		ep.close()
	}
	p.endpoints = nil
	p.byKey = nil
	p.mu.Unlock()
}
