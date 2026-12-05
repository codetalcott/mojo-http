# usage: burst.py OUT ROUNDS NAME [ARMS]   OUT holds build.sh's binaries; writes results-burst-NAME.json there.
# 1,000 tabs connect at once to a fresh server, each sending one request, and the ones the server never
# answers are counted with their errors. Two ways to connect: back to back from one thread ("seq", as
# the live-pages client opens its tabs), and all started together ("par").
import subprocess as sp, time, json, os, sys, socket, struct, statistics as st
os.chdir(sys.argv.pop(1))
PAGE = '/tasks?project=%d'
ARMS = {  # name: (command, environment, how the burst asks: a stream's first event, or a whole page)
    'm0':        (['./server', '--port', '{port}'], {'M0_DB': 'run.db'}, 'sse'),
    'm0-batch0': (['./server', '--port', '{port}'], {'M0_DB': 'run.db', 'M0_ACCEPT_BATCH': '0'}, 'sse'),
    'm0-html':   (['./server', '--port', '{port}'], {'M0_DB': 'run.db'}, 'html'),
    'm0w':       (['./server', '--port', '{port}', '--workers', '4'], {'M0_DB': 'run.db'}, 'sse'),
    'm0w-html':  (['./server', '--port', '{port}', '--workers', '4'], {'M0_DB': 'run.db'}, 'html'),
    'go':        (['./goapp'], {'MODE': 'docs', 'DB': 'run.db', 'PORT': '{port}'}, 'sse'),
    'go1':       (['./goapp'], {'MODE': 'docs', 'DB': 'run.db', 'PORT': '{port}', 'GOMAXPROCS': '1'}, 'sse'),
}
def up(port):
    for _ in range(200):
        try:
            c = socket.create_connection(('127.0.0.1', port), 0.2)
            c.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack('ii', 1, 0))  # no TIME_WAIT
            c.close(); return True
        except OSError: time.sleep(0.05)
    return False
def queue(port):  # macOS: the listener's qlen/incqlen/maxqlen
    for l in sp.check_output(['netstat', '-Lan', '-p', 'tcp'], text=True).splitlines():
        if l.split()[-1].endswith(f'.{port}'): return l.split()[0]
def time_wait():  # the bursts' own: each burst's sockets close with a reset, which leaves none
    return sum('TIME_WAIT' in l and '127.0.0.1.188' in l for l in sp.check_output(['netstat', '-an', '-p', 'tcp'], text=True).splitlines())
rounds, name = int(sys.argv[1]), sys.argv[2]
arms = sys.argv[3].split(',') if len(sys.argv) > 3 else list(ARMS)
port, out = 18800, []
for rnd in range(rounds):
    k = rnd % len(arms)
    for a in arms[k:] + arms[:k]:
        for mode in ('seq', 'par'):
            while os.getloadavg()[0] > 4 or time_wait(): time.sleep(2)
            port += 1
            cmd, env, kind = ARMS[a]
            srv = sp.Popen([c.format(port=port) for c in cmd], env={**os.environ, **{x: v.format(port=port) for x, v in env.items()}},
                           stdout=open(f'logs-burst-{a}.txt', 'a'), stderr=sp.STDOUT)
            r = dict(round=rnd, arm=a, load=round(os.getloadavg()[0], 2))
            if not up(port): r['error'] = 'no listener'
            else:
                time.sleep(0.3)
                r['queue'] = queue(port)
                cl = sp.run(['./burst', f'127.0.0.1:{port}', PAGE, '1000', mode, kind], capture_output=True, text=True, timeout=120)
                r |= json.loads(cl.stdout) if cl.stdout.strip() else {'error': cl.stderr[-300:]}
            # A burst that ran out of the client's own ports measured the client, not the server.
            r['void'] = 'error' in r or any('assign requested address' in e for e in r.get('errors', {}))
            r['server_alive'] = srv.poll() is None
            srv.terminate()
            try: srv.wait(10)
            except sp.TimeoutExpired: srv.kill(); srv.wait()
            out.append(r); print(json.dumps(r), flush=True)
json.dump(out, open(f'results-burst-{name}.json', 'w'), indent=1)
for a in arms:
    for mode in ('seq', 'par'):
        rs = [r for r in out if r['arm'] == a and r.get('mode') == mode and not r['void']]
        print(f"{a:10} {mode}  refused per burst {[r['refused'] for r in rs]}  median {st.median(r['refused'] for r in rs)}")
print('void', sum(r['void'] for r in out))
