# Congestion analysis: python3 tools/congestion.py <congestion.rpt> <placed .def> <out.csv>
# congestion.rpt comes from Project.GlobalRoutingReport (GDS_logs artifact, *-project-globalroutingreport/);
# the placed DEF from the *-openroad-resizertimingpostcts step. Macro boxes below are the v3 1 KB floorplan.
import re,sys,collections
r=open(sys.argv[1]).read()
E=[]
for m in re.finditer(r'violation type: (\w+) congestion\s+srcs:([^\n]*)\s+comment: capacity:(\d+) usage:(\d+) overflow:(\d+)\s+bbox = \(([\d.]+), ([\d.]+)\) - \(([\d.]+), ([\d.]+)\)',r):
    d,src,cap,use,ov,x0,y0,x1,y1=m.groups()
    E.append(dict(dir=d,nets=re.findall(r'net:(\S+)',src),cap=int(cap),use=int(use),ov=int(ov),x=(float(x0)+float(x1))/2,y=(float(y0)+float(y1))/2))
M=[('dmem',653.28,483.84,402.61,219.77),('imem0',16.8,3.78,685.49,219.77),('imem1',1024.56,3.78,685.49,219.77)]
def where(e):
    for n,x,y,w,h in M:
        if x<=e['x']<x+w and y<=e['y']<y+h:
            edge = 'pin edge' if (n=='dmem' and e['y']<y+15) or (n!='dmem' and e['y']>y+h-15) else 'interior'
            return n+' '+edge
    return 'logic area'
print('entries',len(E),'total overflow',sum(e['ov'] for e in E))
t=collections.Counter(); 
for e in E: t[(e['dir'],where(e),'cap0' if e['cap']==0 else 'cap>0')]+=e['ov']
for k,v in sorted(t.items(),key=lambda kv:-kv[1]): print(v,k)
# --- nets through macros
d=open(sys.argv[2]).read(); u=1000.
cs=d[d.index('\nCOMPONENTS'):d.index('END COMPONENTS')]
comp={}; ctype={}
for m in re.finditer(r'- (\S+) (\S+) .*?\+ (?:PLACED|FIXED) \( (-?\d+) (-?\d+) \)',cs):
    comp[m.group(1)]=(int(m.group(3))/u,int(m.group(4))/u); ctype[m.group(1)]=m.group(2)
ps=d[d.index('\nPINS'):d.index('END PINS')]
pins={m.group(1):(int(m.group(2))/u,int(m.group(3))/u) for m in re.finditer(r'- (\S+) \+ NET \S+.*?PLACED \( (-?\d+) (-?\d+) \)',ps,re.S)}
ns=d[d.index('\nNETS'):d.index('END NETS')]
nets={}
for blk in ns.split(';')[:-1]:
    w=blk.split()
    if len(w)<2: continue
    nets[w[1]]=re.findall(r'\( (\S+) (\S+) \)',blk)
mac=collections.Counter(); tot=collections.Counter()
for e in E:
    if e['cap']==0 and where(e).split()[0] in('dmem','imem0'):
        for n in e['nets']: mac[n]+=1
print('nets crossing dmem/imem0 cap0 cells:',len(mac))
def desc(n):
    out=[]
    for a,p in nets.get(n,[]):
        if a=='PIN': xy=pins.get(p,(0,0)); out.append(f'PIN {p}@({xy[0]:.0f},{xy[1]:.0f})')
        else:
            xy=comp.get(a,(0,0)); out.append(f'{ctype.get(a,"?").replace("sg13cmos5l_","")}:{a[-30:]}.{p}@({xy[0]:.0f},{xy[1]:.0f})')
    return out
for n,c in mac.most_common(25):
    dd=desc(n); print(f'{c:3d} {n} [{len(dd)} ends]', '; '.join(dd[:5]))
# --- label cells by RTL block via nearest named net (multi-source BFS over cells)
def blk(n):
    n=n.replace('\\','')
    if re.match(r'^(_\d+_|net\d+|clknet.*|ANTENNA.*)$',n): return None
    m=re.match(r'(g_core\[\d\]\.u_core\.u_\w+|g_core\[\d\]\.u_core|u_\w+|[a-z_]+)',n)
    return m.group(1) if m else None
cellnets=collections.defaultdict(list)
for n,ends in nets.items():
    for a,p in ends:
        if a!='PIN': cellnets[a].append(n)
label={}; frontier=[]
for n,ends in nets.items():
    b=blk(n)
    if b:
        for a,p in ends:
            if a!='PIN' and a not in label: label[a]=b; frontier.append(a)
while frontier:
    nxt=[]
    for c in frontier:
        for n in cellnets[c]:
            if len(nets[n])>40: continue   # skip clock/reset-like big nets
            for a,p in nets[n]:
                if a!='PIN' and a not in label: label[a]=label[c]; nxt.append(a)
    frontier=nxt
print('labelled',len(label),'of',len(comp))
# block share of overflow: each overflowing gcell's overflow split over its nets, each net over its cells' blocks
share=collections.Counter(); cellsall=collections.Counter(label.values())
for e in E:
    for n in e['nets']:
        cs_=[label.get(a,'?') for a,p in nets.get(n,[]) if a!='PIN']
        for b in cs_: share[b]+=e['ov']/len(e['nets'])/max(1,len(cs_))
print('overflow share by block (cells in block):')
for b,v in share.most_common(25): print(f'{v:7.0f}  {b}  ({cellsall[b]} cells)')
print('block placement: x quartiles / y quartiles')
byb=collections.defaultdict(list)
for c,b in label.items(): byb[b].append(comp[c])
for b in ['g_core[0].u_core','g_core[0].u_core.u_rf','g_core[0].u_core.u_serial','g_core[0].u_core.u_stall','g_core[1].u_core','g_core[1].u_core.u_serial','u_mbox','cs_core','u_imem0','u_imem1','u_dmem','u_host','dbg_data','fetch_addr','u_pins']:
    v=byb.get(b)
    if not v: continue
    xs=sorted(p[0] for p in v); ys=sorted(p[1] for p in v); q=lambda a:[int(a[int(len(a)*f)]) for f in (0.1,0.5,0.9)]
    print(f'{b:28s} n={len(v):5d} x10/50/90={q(xs)} y={q(ys)}')
# per-net csv
import csv
w=csv.writer(open(sys.argv[3],'w')); w.writerow(['net','overflow','overflow_cells','x_span_um','blocks','ends'])
pn=collections.Counter(); pc=collections.Counter()
for e in E:
    for n in e['nets']: pn[n]+=e['ov']/len(e['nets']); pc[n]+=1
for n,v in pn.most_common():
    ends=nets.get(n,[]); xs=[(pins.get(p) if a=='PIN' else comp.get(a,(0,0)))[0] for a,p in ends if (a!='PIN' or p in pins)]
    w.writerow([n.replace('\\',''),round(v,1),pc[n],int(max(xs)-min(xs)) if xs else 0,'|'.join(sorted(set(label.get(a,'PIN') for a,p in ends))),'; '.join(desc(n))])
print('nets with overflow:',len(pn))
