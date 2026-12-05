// usage: burst ADDR PATH N MODE KIND   PATH may hold one %d (i%100+1); MODE seq|par;
// KIND html (read the whole body) or sse (read up to the end of the first event).
// Opens N connections, each sends one GET and holds its socket until all are
// answered. Prints one JSON line.
package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"strconv"
	"strings"
	"sync"
	"time"
)

type result struct {
	Mode       string         `json:"mode"`
	N          int            `json:"n"`
	OK         int            `json:"ok"`
	Refused    int            `json:"refused"`
	Errors     map[string]int `json:"errors"`
	SlowDials  int            `json:"slow_dials"` // over 100 ms: a dropped SYN, retried
	MaxDialMs  float64        `json:"max_dial_ms"`
	TotalMs    float64        `json:"total_ms"`
}

func main() {
	addr, path := os.Args[1], os.Args[2]
	n, _ := strconv.Atoi(os.Args[3])
	mode, kind := os.Args[4], os.Args[5]
	var mu sync.Mutex
	r := result{Mode: mode, N: n, Errors: map[string]int{}}
	fail := func(stage string, err error) {
		mu.Lock()
		defer mu.Unlock()
		r.Refused++
		msg := err.Error()
		if i := strings.LastIndex(msg, ": "); i >= 0 {
			msg = msg[i+2:]
		}
		r.Errors[stage+": "+msg]++
	}
	var conns []net.Conn
	var wg sync.WaitGroup
	start := time.Now()
	one := func(i int, c net.Conn) {
		defer wg.Done()
		p := path
		if strings.Contains(p, "%d") {
			p = fmt.Sprintf(path, i%100+1)
		}
		accept := "Accept: text/html\r\n"
		if kind == "sse" {
			accept = "Accept: text/event-stream\r\nDatastar-Request: true\r\n"
		}
		if _, err := fmt.Fprintf(c, "GET %s HTTP/1.1\r\nHost: x\r\n%s\r\n", p, accept); err != nil {
			fail("write", err)
			return
		}
		c.SetReadDeadline(time.Now().Add(20 * time.Second))
		resp, err := http.ReadResponse(bufio.NewReader(c), nil)
		if err != nil {
			fail("read", err)
			return
		}
		if kind == "sse" {
			br := bufio.NewReader(resp.Body)
			data := false
			for {
				l, e := br.ReadString('\n')
				if e != nil {
					err = e
					break
				}
				if strings.HasPrefix(l, "data:") {
					data = true
				} else if data && strings.TrimSpace(l) == "" {
					break
				}
			}
		} else {
			_, err = io.Copy(io.Discard, resp.Body)
			resp.Body.Close()
		}
		if err != nil || resp.StatusCode != 200 {
			fail("body", fmt.Errorf("status %d %v", resp.StatusCode, err))
			return
		}
		mu.Lock()
		r.OK++
		mu.Unlock()
	}
	dial := func() (net.Conn, error) {
		t := time.Now()
		c, err := net.DialTimeout("tcp", addr, 10*time.Second)
		d := float64(time.Since(t).Microseconds()) / 1000
		mu.Lock()
		if d > r.MaxDialMs {
			r.MaxDialMs = d
		}
		if d > 100 {
			r.SlowDials++
		}
		if c != nil {
			conns = append(conns, c)
		}
		mu.Unlock()
		return c, err
	}
	if mode == "seq" {
		for i := 0; i < n; i++ {
			c, err := dial()
			if err != nil {
				fail("dial", err)
				continue
			}
			wg.Add(1)
			go one(i, c)
		}
	} else {
		var gate sync.WaitGroup
		gate.Add(1)
		for i := 0; i < n; i++ {
			wg.Add(1)
			go func(i int) {
				gate.Wait()
				c, err := dial()
				if err != nil {
					wg.Done()
					fail("dial", err)
					return
				}
				one(i, c)
			}(i)
		}
		gate.Done()
	}
	wg.Wait()
	r.TotalMs = float64(time.Since(start).Microseconds()) / 1000
	for _, c := range conns {
		// Linger 0: a reset, so no TIME_WAIT here. Without it, ~16 bursts
		// within 30 s use up the ephemeral ports (EADDRNOTAVAIL).
		c.(*net.TCPConn).SetLinger(0)
		c.Close()
	}
	json.NewEncoder(os.Stdout).Encode(r)
}
