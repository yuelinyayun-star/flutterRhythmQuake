"""Generate Taiwan Wu et al. 2007 Table 1 flat-layer P/S first arrivals.
Reproduce published velocity parameters, no fitting to the replay.
Output little-endian f32 [phase][depth][distance], with uniform grid.
DOI 10.1029/2007JB004983. Requires numpy only.
"""
from pathlib import Path
import numpy as np
import hashlib
ROOT=Path(__file__).resolve().parents[1]
Z=np.array([0,2,4,6,9,13,17,21,25,30,35,50,70,90,110,140,200,700],float)
VP=np.array([3.9,4.64,5.17,5.22,5.64,6.02,6.30,6.58,6.74,7.11,7.52,7.98,8.25,8.28,8.38,8.40,8.70,9.00])
R=np.array([1.87,1.76,1.72,1.71,1.71,1.73,1.74,1.74,1.74,1.74,1.74,1.73,1.75,1.72,1.73,1.74,1.74,1.73])
def ray(z,v,depth,x):
    bot=np.r_[z[1:],1e6]
    thick=np.maximum(0,np.minimum(bot,depth)-z)
    mask=thick>0
    if not mask.any():
        best=x/v[0]
    else:
        h=thick[mask]; vel=v[mask]
        lo=np.zeros_like(x); hi=np.full_like(x,(1-1e-13)/max(vel))
        for _ in range(54):
            p=(lo+hi)/2; s=p[...,None]*vel
            c=np.sqrt(np.maximum(1-s*s,1e-30))
            xx=np.sum(h*s/c,axis=-1)
            lo=np.where(xx<x,p,lo); hi=np.where(xx>=x,p,hi)
        p=(lo+hi)/2
        best=np.sum(h/(vel*np.sqrt(np.maximum(1-(p[...,None]*vel)**2,1e-30))),axis=-1)
    for j in range(1,len(z)):
        if z[j]<depth or v[j]<=max(v[:j]):continue
        h=(z[1:j+1]-z[:j])+np.maximum(0,z[1:j+1]-np.maximum(depth,z[:j]))
        s=v[:j]/v[j];c=np.sqrt(1-s*s)
        critical=np.sum(h*s/c)
        best=np.minimum(best,np.where(x>=critical,x/v[j]+np.sum(h*c/v[:j]),np.inf))
    return best
def main():
    assert np.max(abs(ray(np.array([0.]),np.array([6.]),20,np.array([0.,10.,100.,500.]))-np.hypot(20,[0,10,100,500])/6))<1e-7
    assert abs(ray(np.array([0.,10.]),np.array([5.,8.]),20,np.array([0.]))[0]-3.25)<1e-8
    x=np.arange(0.,3001.,2.);depths=np.arange(0.,701.,5.)
    table=np.array([[ray(Z,v,h,x) for h in depths] for v in [VP,VP/R]],dtype='<f4')
    assert table.shape==(2,141,1501)
    assert np.isfinite(table).all() and np.all(table>=0)
    assert np.all(np.diff(table,axis=2)>0)
    assert np.all(table[1]>=table[0])
    # Continue beyond 3000 km along the last tabulated segment; no model mixing.
    # This is a numerical continuation of the flat layer model, not validated far-field physics.
    out=ROOT/'native/station_core/vendor/srev-detector/src/taiwan_wu2007.bin'
    out.write_bytes(table.tobytes())
    print('generated',table.shape,out.stat().st_size,hashlib.sha256(out.read_bytes()).hexdigest(),flush=True)
    for h in [0,10,40,100,120,300,700]:
        print(h,[(float(table[0,h//5,d//2]),float(table[1,h//5,d//2])) for d in [0,50,100,300]],flush=True)
if __name__=='__main__':main()
