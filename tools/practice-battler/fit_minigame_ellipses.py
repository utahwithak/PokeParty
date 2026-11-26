#!/usr/bin/env python3
"""Fits each move type's charge-up stroke ellipse to where the bubbles are (Resources/minigame_strokes.json).

    for d in recordings/*/; do tools/practice-battler/bin/bubbles $d 0 0 --export /tmp/bubbles_all.jsonl; done
    rl/venv/bin/python tools/practice-battler/fit_minigame_ellipses.py /tmp/bubbles_all.jsonl [--write]

Detections away from the finger (> 0.12 width; the trail and touch ring), 0.4–7 s after "Get Ready!". A detection
counts as passed if the stroke comes within 0.10 screen width of it within ±0.15 s (distances in width units: y ×
the screen's aspect). The stroke starts 0.4 s after "Get Ready!" and laps at ~4 widths/s. Each type is fitted on half
its minigames and scored on the other half (both ways) against its current ellipse; `--write` keeps the fit for types
with ≥ 3 minigames where the held-out score improves. Found 2026-11-23: bubbles don't repeat in time (a time-indexed
path scored worse than any ellipse), only in place — per type, e.g. electric in columns x 0.2/0.4/0.6/0.8, water
streaming in on the right, bug on the left.
"""
import sys
import json, math, itertools, numpy as np
from collections import defaultdict
A=2.17; R=0.10; STEP=0.016; START=0.4; W=9   # ±0.15 s
cur=json.load(open('PokeParty/Resources/minigame_strokes.json'))
rows=[json.loads(l) for l in open(sys.argv[1])]
by=defaultdict(lambda: defaultdict(list))
for r in rows:
    if r['finger']<=0.12 or not (0.4<=r['dt']<=7) or not (0.2<=r['y']<=0.9): continue
    by[r['type']][(r['session'],r['game'])].append((r['dt'],r['x'],r['y']))
def path(cx,cy,rx,ry,lp):
    T=int(7.5/STEP); i=np.arange(T)
    ang=2*np.pi*(i%lp)/lp
    return np.stack([cx+rx*np.cos(ang), cy+ry*np.sin(ang)],1)
def score(P, D):
    if len(D)==0: return 0
    ti=np.clip(((D[:,0]-START)/STEP).astype(int),W,len(P)-W-1)
    idx=ti[:,None]+np.arange(-W,W+1)[None,:]
    seg=P[idx]                          # n,19,2
    d=np.hypot(seg[...,0]-D[:,None,1], (seg[...,1]-D[:,None,2])*A).min(1)
    ok=(d<R)&(D[:,0]>START)
    return ok.mean()
def lap_points(rx,ry,speed=4.0):
    L=2*math.pi*math.sqrt((rx**2+(ry*A)**2)/2)
    return max(12,round(L/(speed*STEP)))
grid=[(cx,cy,rx,ry) for cx in np.arange(0.15,0.86,0.05) for cy in np.arange(0.35,0.86,0.05) for rx in (0.08,0.12,0.16,0.2,0.25,0.3,0.35) for ry in (0.04,0.07,0.1,0.13,0.16,0.2)]
grid=[g for g in grid if g[0]-g[2]>=0.03 and g[0]+g[2]<=0.97 and g[1]-g[3]>=0.3 and g[1]+g[3]<=0.88]
paths={g:path(*g,lap_points(g[2],g[3])) for g in grid}
result={}
for typ,games in sorted(by.items(), key=lambda kv:-len(kv[1])):
    keys=sorted(games)
    D={k:np.array(games[k]) for k in keys}
    if typ in cur and 'ellipse' in cur[typ]:
        e=cur[typ]['ellipse']; ce=(e[0],e[1],e[2],e[3]); clp=int(e[4]) if len(e)>4 else 24
    else: ce=(0.48,0.62,0.15,0.12); clp=24
    Pc=path(*ce,clp)
    allD=np.concatenate([D[k] for k in keys])
    best=max(grid,key=lambda g:score(paths[g],allD))
    if len(keys)>=3:
        folds=[keys[0::2],keys[1::2]]; he=[];hc=[]
        for f in (0,1):
            train=np.concatenate([D[k] for k in folds[f]]); test=np.concatenate([D[k] for k in folds[1-f]])
            b=max(grid,key=lambda g:score(paths[g],train)); he.append(score(paths[b],test)); hc.append(score(Pc,test))
        held=f"held-out current {np.mean(hc):.0%} → fitted {np.mean(he):.0%}"
    else: held='(too few to hold out)'; he=hc=[0]
    moves=sorted({r['move'] for r in rows if r['type']==typ})
    result[typ]=dict(games=len(keys),ellipse=[round(float(v),2) for v in best]+[lap_points(best[2],best[3])],held_new=float(np.mean(he)),held_cur=float(np.mean(hc)),moves=moves)
    print(f"{typ:9s} {len(keys):3d} games  {held}  ellipse {result[typ]['ellipse']}  {', '.join(moves)[:60]}")

if '--write' in sys.argv:
    p='PokeParty/Resources/minigame_strokes.json'
    d=json.load(open(p))
    for typ,f in result.items():
        if f['games']<3 or f['held_new']<=f['held_cur']: continue
        if d.get(typ,{}).get('chase') is False or d.get(typ,{}).get('hand'): continue   # set by hand (fire: hold still, fairy: ccw ring, grass)
        entry=d.get(typ,{}); entry['ellipse']=f['ellipse']; entry.pop('note',None)
        entry['fit']=(f"fitted to BubbleReader detections away from the finger in {f['games']} minigames ({', '.join(f['moves'])}); "
                      f"held-out share of bubbles passed {f['held_cur']:.0%} → {f['held_new']:.0%}")
        d[typ]=entry
    json.dump(d,open(p,'w'),separators=(',',':'))
    print('wrote', p)
