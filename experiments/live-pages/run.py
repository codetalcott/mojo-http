# usage: run.py OUT ROUNDS WRITES NAME [ARMS]   OUT holds build.sh's binaries; runs and results go there too.
import subprocess as sp, time, json, os, statistics as st, sys
HERE = os.path.dirname(os.path.abspath(__file__))
os.chdir(sys.argv.pop(1))
def tree(pid):
    # The server and its children: `--workers N` forks N workers, whose CPU and memory the parent's own figures leave out.
    rows = [l.split() for l in sp.check_output(['ps','-A','-o','pid=,ppid=,cputime=,rss='],text=True).splitlines()]
    return [r for r in rows if r[0] == str(pid) or r[1] == str(pid)]
def cpu(pid):
    t = 0.0
    for r in tree(pid):
        s = 0.0
        for part in r[2].split(':'): s = s*60 + float(part)
        t += s
    return t
def rss(pid): return sum(int(r[3]) for r in tree(pid))//1024
ARMS = {'m0': (['./server','--port','{port}'], {'M0_DB':'run.db'}),
        'm0w': (['./server','--port','{port}','--workers','4'], {'M0_DB':'run.db'}),
        'go': (['./goapp'], {'MODE':'docs','DB':'run.db','PORT':'{port}'}),
        'go+': (['./goapp'], {'MODE':'hand','DB':'run.db','PORT':'{port}'})}
rounds, writes, name = int(sys.argv[1]), sys.argv[2], sys.argv[3]
arms = sys.argv[4].split(',') if len(sys.argv) > 4 else list(ARMS)
port, out = 18820, []
for rnd in range(rounds):
    k = rnd % len(arms)
    for a in arms[k:]+arms[:k]:
        while os.getloadavg()[0] > 4: print('load',os.getloadavg()[0],flush=True); time.sleep(10)
        port += 1
        sp.run([sys.executable,'-I',os.path.join(HERE,'seed.py'),'run.db'],check=True)
        cmd, env = ARMS[a]
        srv = sp.Popen([c.format(port=port) for c in cmd], env={**os.environ, **{k:v.format(port=port) for k,v in env.items()}},
                       stdout=open(f'logs-{a}.txt','w'), stderr=sp.STDOUT)
        time.sleep(1.5)
        cl = sp.Popen(['./client',f'127.0.0.1:{port}',writes],stdout=sp.PIPE,text=True)
        r = dict(round=rnd, arm=a, load=round(os.getloadavg()[0],2))
        for line in cl.stdout:
            line = line.strip()
            if line == 'open': time.sleep(2); c0, t0 = cpu(srv.pid), time.time()
            elif line == 'write':
                c1, t1 = cpu(srv.pid), time.time(); r['idle'] = round((c1-c0)/(t1-t0),4)
            elif line == 'wrote': r['cores'] = round((cpu(srv.pid)-c1)/(time.time()-t1),4); r['rss'] = rss(srv.pid)
            elif line.startswith('{'): r |= json.loads(line)
            else: r['other'] = line
        srv.terminate(); srv.wait(); out.append(r); print(json.dumps(r),flush=True)
json.dump(out,open(f'results-{name}.json','w'),indent=1)
for a in arms:
    rs=[r for r in out if r['arm']==a]
    print(a,{k:round(st.median(r[k] for r in rs),4) for k in ('cores','idle','p50','p99','max','frames','kb','rss')}, 'missing',sum(r['missing'] for r in rs))
