#!/usr/bin/env python3
"""Print chosen signals of a riscv-formal counterexample VCD as a table, one row per solver step
(rv_debug/docs/findings.md D11, D14). A name matches the shortest full path ending in it.

    python3 vcd_table.py trace.vcd sig1,sig2,... [time units per step, default 10]
"""
import sys
lines=open(sys.argv[1]).read().split('\n')
want=sys.argv[2].split(',')
scope=[];paths={}
for l in lines:
    if l.startswith('$scope'): scope.append(l.split()[2])
    elif l.startswith('$upscope'): scope.pop()
    elif l.startswith('$var'):
        p=l.split(); paths.setdefault(p[3],[]).append('.'.join(scope+[p[4]]))
sel={}
for w in want:
    c=[(i,pp) for i,ps in paths.items() for pp in ps if pp==w or pp.endswith('.'+w)]
    c.sort(key=lambda x:len(x[1]))
    if not c: print('NOTFOUND',w); continue
    sel[w]=c[0][0]; print('#',w,'->',c[0][1], '(+%d)'%(len(c)-1))
val={w:'x' for w in want};t=None;rows=[]
for l in lines:
    if l.startswith('#'):
        if t is not None: rows.append((t,dict(val)))
        t=int(l[1:])
    elif l[:1] in ('0','1','x','z'):
        for w,i in sel.items():
            if l[1:]==i: val[w]=l[0]
    elif l.startswith('b'):
        v,i=l[1:].split()
        for w,ii in sel.items():
            if i==ii: val[w]=hex(int(v,2)) if set(v)<=set('01') else v
rows.append((t,dict(val)))
step=int(sys.argv[3]) if len(sys.argv)>3 else 10
print('cyc',*want)
for t,v in rows:
    if t%step==0: print(t//step,*[v[w] for w in want])
