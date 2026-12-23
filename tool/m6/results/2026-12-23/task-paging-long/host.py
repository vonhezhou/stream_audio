import subprocess, time, json, sys
from pathlib import Path
path=Path(sys.argv[1])
with (path/'tasks.csv').open('w') as out, (path/'host.jsonl').open('w') as log:
    child=subprocess.Popen([str(path/'probe'),*sys.argv[2:]],stdout=out)
    while child.poll() is None:
        start=time.time_ns()//1000
        lines=subprocess.check_output(['vm_stat'],text=True).splitlines()
        end=time.time_ns()//1000
        counters={k:int(v.strip().rstrip('.')) for k,v in (s.split(':') for s in lines[1:]) if k in ('Swapins','Swapouts','Compressions','Decompressions','Pageins','Pageouts')}
        print(json.dumps(dict(startUs=start,endUs=end,header=lines[0],**counters)),file=log,flush=True)
        try: child.wait(timeout=5)
        except subprocess.TimeoutExpired: pass
    sys.exit(child.returncode)
