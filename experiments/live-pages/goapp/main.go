// The Go arms: a project's tasks, live, through Datastar's SDK.
// MODE=docs: each tab renders its page again on any change, as the SDK's examples do.
// MODE=hand: one rendering for a project's tabs, and only when that project was written.
package main

import (
	"bytes"
	"context"
	"database/sql"
	"net/http"
	"os"
	"strconv"
	"sync"

	_ "github.com/mattn/go-sqlite3"
	"github.com/starfederation/datastar-go/datastar"
)

type hub struct {
	mu   sync.Mutex
	subs map[int]map[chan string]struct{}
}

func (h *hub) join(key int) chan string {
	c := make(chan string, 1)
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.subs[key] == nil {
		h.subs[key] = map[chan string]struct{}{}
	}
	h.subs[key][c] = struct{}{}
	return c
}

func (h *hub) leave(key int, c chan string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	delete(h.subs[key], c)
}

// send gives each tab the newest page, replacing one it hasn't taken.
func (h *hub) send(key int, html string) {
	h.mu.Lock()
	defer h.mu.Unlock()
	for c := range h.subs[key] {
		select {
		case <-c:
		default:
		}
		c <- html
	}
}

func main() {
	byHand := os.Getenv("MODE") == "hand"
	path := "file:" + os.Getenv("DB") + "?_journal_mode=WAL&_synchronous=NORMAL&_busy_timeout=5000"
	read, err := sql.Open("sqlite3", path)
	if err != nil {
		panic(err)
	}
	read.SetMaxOpenConns(4)
	read.SetMaxIdleConns(4)
	write, _ := sql.Open("sqlite3", path)
	write.SetMaxOpenConns(1)
	list, err := read.Prepare("SELECT id, title FROM tasks WHERE project = ? ORDER BY id")
	if err != nil {
		panic(err)
	}
	rename, err := write.Prepare("UPDATE tasks SET title = ? WHERE id = ? RETURNING project")
	if err != nil {
		panic(err)
	}
	tasks := func(project int) []Task {
		rows, err := list.Query(project)
		if err != nil {
			panic(err)
		}
		defer rows.Close()
		out := make([]Task, 0, 50)
		for rows.Next() {
			var t Task
			rows.Scan(&t.ID, &t.Title)
			out = append(out, t)
		}
		return out
	}
	h := &hub{subs: map[int]map[chan string]struct{}{}}

	http.HandleFunc("GET /tasks", func(w http.ResponseWriter, r *http.Request) {
		project, _ := strconv.Atoi(r.URL.Query().Get("project"))
		key := 0
		if byHand {
			key = project
		}
		c := h.join(key)
		defer h.leave(key, c)
		sse := datastar.NewSSE(w, r)
		sse.PatchElementTempl(Tasks(tasks(project)))
		for {
			select {
			case html := <-c:
				if byHand {
					sse.PatchElements(html)
				} else {
					sse.PatchElementTempl(Tasks(tasks(project)))
				}
			case <-r.Context().Done():
				return
			}
		}
	})
	http.HandleFunc("POST /rename", func(w http.ResponseWriter, r *http.Request) {
		var project int
		if err := rename.QueryRow(r.FormValue("title"), r.FormValue("id")).Scan(&project); err != nil {
			http.Error(w, err.Error(), 500)
			return
		}
		w.WriteHeader(204)
		if byHand {
			var b bytes.Buffer
			Tasks(tasks(project)).Render(context.Background(), &b)
			h.send(project, b.String())
		} else {
			h.send(0, "")
		}
	})
	panic(http.ListenAndServe("127.0.0.1:"+os.Getenv("PORT"), nil))
}
