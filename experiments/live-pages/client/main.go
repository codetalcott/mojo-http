// 1,000 tabs, ten on each project, and ten renames a second.
// usage: client ADDR WRITES    prints "open", "write", then one line of results.
package main

import (
	"bufio"
	"fmt"
	"io"
	"math/rand"
	"net"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

var token = regexp.MustCompile(`w(\d+)-(\d+)w`)

func main() {
	addr := os.Args[1]
	writes, _ := strconv.Atoi(os.Args[2])
	var mu sync.Mutex
	seen := map[[2]int]int64{} // tab, write -> latency in ns
	var open, frames, in atomic.Int64
	for i := 0; i < 1000; i++ {
		project := i%100 + 1
		c, err := net.Dial("tcp", addr)
		if err != nil {
			panic(err)
		}
		fmt.Fprintf(c, "GET /tasks?project=%d HTTP/1.1\r\nHost: x\r\nAccept: text/event-stream\r\nDatastar-Request: true\r\n\r\n", project)
		time.Sleep(200 * time.Microsecond) // m0 refuses some of a burst on macOS
		go func() {
			r := bufio.NewReaderSize(c, 16384)
			first := true
			for {
				l, err := r.ReadString('\n')
				if err != nil {
					fmt.Println("tab", i, "lost:", err)
					return
				}
				now := time.Now().UnixNano()
				in.Add(int64(len(l)))
				if strings.HasPrefix(l, "event:") {
					frames.Add(1)
				}
				if first && strings.Contains(l, "<li") {
					first = false
					open.Add(1)
				}
				for _, m := range token.FindAllStringSubmatch(l, -1) {
					n, _ := strconv.Atoi(m[1])
					t, _ := strconv.ParseInt(m[2], 10, 64)
					mu.Lock()
					if _, ok := seen[[2]int{i, n}]; !ok {
						seen[[2]int{i, n}] = now - t
					}
					mu.Unlock()
				}
			}
		}()
	}
	for open.Load() < 1000 {
		time.Sleep(10 * time.Millisecond)
	}
	fmt.Println("open")
	time.Sleep(9 * time.Second) // two to settle, seven for the idle reading
	f0, b0 := frames.Load(), in.Load()
	fmt.Println("write")
	tasks := rand.New(rand.NewSource(7)).Perm(5000)[:writes]
	next := time.Now()
	for n, task := range tasks {
		next = next.Add(100 * time.Millisecond)
		time.Sleep(time.Until(next))
		t := time.Now().UnixNano()
		resp, err := http.PostForm("http://"+addr+"/rename", url.Values{
			"id": {strconv.Itoa(task + 1)}, "title": {fmt.Sprintf("w%d-%dw & more", n, t)}})
		if err != nil || resp.StatusCode != 204 {
			panic(fmt.Sprint("write failed: ", err, resp))
		}
		io.Copy(io.Discard, resp.Body)
		resp.Body.Close()
	}
	fmt.Println("wrote")
	time.Sleep(time.Second)
	mu.Lock()
	missing := 0
	var all []int64
	for n, task := range tasks {
		for tab := task / 50; tab < 1000; tab += 100 {
			if d, ok := seen[[2]int{tab, n}]; ok {
				all = append(all, d)
			} else {
				missing++
			}
		}
	}
	sort.Slice(all, func(i, j int) bool { return all[i] < all[j] })
	q := func(p float64) float64 { return float64(all[int(float64(len(all)-1)*p)]) / 1e6 }
	fmt.Printf(`{"seen":%d,"missing":%d,"p50":%.2f,"p99":%.2f,"max":%.2f,"frames":%d,"kb":%d}`+"\n",
		len(all), missing, q(.5), q(.99), q(1), frames.Load()-f0, (in.Load()-b0)/1024)
}
