"""Outward interval enclosures of native rational B-splines.

The original OCCT poles, positive weights and expanded knots are the tested
representation. No knot insertion, meshing deflection, or sampled fit is used
as a geometric certificate. Interval de Boor evaluates homogeneous coordinates;
derivative control nets and the rational quotient identities enclose first and
second derivatives. C0 knot lines are explicit chart boundaries. A periodic
spline whose seam is a full knot is the closed spline that repeats its first
pole at the end, which STEP reading turns into the periodic form.
"""
from __future__ import annotations

from bisect import bisect_right
from collections import Counter
import math

import numpy as np

from mesh_bounds import _I, _norm_upper, _Unsupported
from mesh_intervals import Intervals, down, norm_upper, up, upper


_ORDERS=((0,0),(1,0),(0,1),(2,0),(1,1),(0,2))
# How much of the margin beyond a surface's ends rectangles may share.
_MARGINS=(*(16.**-k for k in range(14)),0.)


def _union(values):
    return tuple(_I(min(value[i].lo for value in values), max(value[i].hi for value in values))
                 for i in range(len(values[0])))


def _finite_control(value):
    if not math.isfinite(value.lo) or not math.isfinite(value.hi):
        raise _Unsupported('B-spline homogeneous coefficient exceeds arithmetic range')
    return value


def _clip_hull(value, controls):
    """Intersect with the positive partition-of-unity control hull."""
    bounds=_union(controls)
    return tuple(_I(max(a.lo,b.lo),min(a.hi,b.hi)) for a,b in zip(value,bounds))


def _span(knots, degree, count, parameter):
    return max(degree, min(count - 1, bisect_right(knots, parameter) - 1))


def _deboor(values, knots, degree, parameter, span):
    """The selected polynomial span, including conservative tiny extrapolation."""
    work = [tuple(value) for value in values[span-degree:span+1]]
    for level in range(1, degree+1):
        for j in range(degree, level-1, -1):
            index = span-degree+j
            denominator = _I(knots[index+degree-level+1])-knots[index]
            if denominator.lo <= 0:
                raise _Unsupported('Singular B-spline span denominator')
            alpha = (parameter-knots[index])/denominator
            work[j] = tuple((1-alpha)*a+alpha*b for a,b in zip(work[j-1],work[j]))
    return work[degree]


def _pieces(knots, degree, count, low, high):
    # Include the end knots as well. Trim capsules can extend a few ulps beyond
    # the native parameter interval; isolate that extrapolation from the
    # positive-weight partition-of-unity enclosure in the interior.
    boundaries = sorted({low, high, *(k for k in knots if low < k < high)})
    if low == high:
        return [(low, high, _span(knots, degree, count, low))]
    return [(a,b,_span(knots,degree,count,a)) for a,b in zip(boundaries,boundaries[1:])]


def _knot_width(knots, degree, i):
    width = _I(knots[i+degree+1])-knots[i+1]
    if width.lo <= 0 and knots[i+degree+1] != knots[i+1]:
        raise _Unsupported('B-spline derivative knot spacing is below arithmetic resolution')
    return width


def _differentiate(control, knots, degree):
    """Differentiate a homogeneous curve without changing input."""
    if degree == 0:
        result = np.empty((1,*control.shape[1:]),dtype=object)
        for index in np.ndindex(*result.shape):result[index]=_I(0)
        return result,[knots[0],knots[-1]],0
    result = np.empty((len(control)-1, *control.shape[1:]),dtype=object)
    for i in range(len(control)-1):
        width = _knot_width(knots,degree,i)
        for other in np.ndindex(*control.shape[1:]):
            result[(i,*other)] = (_I(degree)*(control[(i+1,*other)]-control[(i,*other)])/width
                                  if width.lo > 0 else _I(0))
    return result,knots[1:-1],degree-1


def _differentiate_net(net, knots, degree, axis):
    """The same for a surface's net, along one axis."""
    if degree == 0:
        shape=list(net.lo.shape);shape[axis]=1
        return Intervals(np.zeros(shape)),knots[[0,-1]],0
    before,after=[slice(None)]*3,[slice(None)]*3
    before[axis],after[axis]=slice(None,-1),slice(1,None)
    widths=[_knot_width(knots.tolist(),degree,i) for i in range(net.lo.shape[axis]-1)]
    shape=[1]*3;shape[axis]=-1
    width=Intervals(*(np.reshape([getattr(w,bound) for w in widths],shape) for bound in ('lo','hi')))
    result=(net[tuple(after)]-net[tuple(before)])*float(degree)/width
    return result.where(width.lo>0,Intervals(0.)),knots[1:-1],degree-1


def _first_control(knots, degree, count, parameters):
    """The first active control for each parameter, and whether it is on the curve."""
    span=np.clip(np.searchsorted(knots,parameters,side='right')-1,degree,count-1)
    return span-degree,(parameters>=knots[degree])&(parameters<=knots[count])


def _deboor_many(active, knots, degree, parameter, first):
    """Enclose de Boor's algorithm along the first axis after the points'."""
    work=[active[:,j] for j in range(degree+1)]
    shape=(-1,)+(1,)*(active.lo.ndim-2)
    for level in range(1,degree+1):
        for j in range(degree,level-1,-1):
            low,high=knots[first+j],knots[first+j+degree-level+1]
            alpha=(parameter-low)/(Intervals(high)-low)
            alpha=Intervals(alpha.lo.reshape(shape),alpha.hi.reshape(shape))
            work[j]=(1-alpha)*work[j-1]+alpha*work[j]
    return work[degree]


def _within(value, controls, inside):
    """Narrow to the control hull, which holds the curve between its end knots."""
    hull=Intervals(controls.lo.min(axis=1),controls.hi.max(axis=1))
    return value.intersection(hull).where(inside,value)


def _blend(values, knots, degree, parameter, first):
    """de Boor's algorithm without error bounds, along the first axis after the points'."""
    work=[values[:,j] for j in range(degree+1)]
    shape=(-1,)+(1,)*(values.ndim-2)
    for level in range(1,degree+1):
        for j in range(degree,level-1,-1):
            low,high=knots[first+j],knots[first+j+degree-level+1]
            alpha=((parameter-low)/(high-low)).reshape(shape)
            work[j]=(1-alpha)*work[j-1]+alpha*work[j]
    return work[degree]


def _expanded(native):
    return [float(native.Value(i)) for i in range(native.Lower(),native.Upper()+1)]


def _closed(knot, multiplicity, count, degree):
    """The knots of a periodic spline as those of the same closed spline."""
    if multiplicity(1) != degree or multiplicity(count) != degree:
        raise _Unsupported('Periodic B-spline enclosure needs a full knot at its seam')
    knots = [float(knot(i)) for i in range(1,count+1) for _ in range(multiplicity(i))]
    return [knots[0],*knots,knots[-1]]


def _validate_knots(knots, degree, count):
    if not 1 <= degree <= 16 or count < degree+1 or len(knots) != count+degree+1:
        raise _Unsupported('Unsupported B-spline degree/control/expanded-knot dimensions')
    if any(not math.isfinite(k) for k in knots) or any(a>b for a,b in zip(knots,knots[1:])):
        raise _Unsupported('Invalid B-spline knots')
    if knots[degree] >= knots[count]:
        raise _Unsupported('Empty B-spline parameter interval')
    multiplicity=Counter(knots)
    if any(multiplicity[k]>degree for k in set(knots[degree+1:count])):
        raise _Unsupported('Discontinuous B-spline support')


class SplineCurve2D:
    def __init__(self, curve, bezier=False):
        self.periodic = not bezier and curve.IsPeriodic()
        self.degree = curve.Degree()
        poles = [*range(1,curve.NbPoles()+1),*[1]*self.periodic]
        count = len(poles)
        self.knots = ([0.]*(self.degree+1)+[1.]*(self.degree+1) if bezier else
                      _closed(curve.Knot,curve.Multiplicity,curve.NbKnots(),self.degree) if self.periodic else
                      _expanded(curve.KnotSequence()))
        _validate_knots(self.knots,self.degree,count)
        if count>8192:raise _Unsupported('B-spline pcurve pole budget exhausted')
        self.control = np.empty((count,3),dtype=object)
        weights=[]
        for i,pole in enumerate(poles):
            weight = curve.Weight(pole)
            if not math.isfinite(weight) or weight<=0:raise _Unsupported('Pcurve weights must be finite and positive')
            p = curve.Pole(pole)
            for j,value in enumerate(p.Coord()):self.control[i,j]=_finite_control(_I(value)*weight)
            self.control[i,2]=_I(weight)
            weights.append(weight)
        self.uniform_weight=weights[0] if all(w==weights[0] for w in weights) else None
        first,k1,p1 = _differentiate(self.control,self.knots,self.degree)
        second,k2,p2 = _differentiate(first,k1,p1)
        self.derivatives = [(self.control,self.knots,self.degree),(first,k1,p1),(second,k2,p2)]

    def _hull(self, order, low, high):
        values,knots,degree = self.derivatives[order]
        pieces=[]
        for a,b,span in _pieces(knots,degree,len(values),low,high):
            value=_deboor(values,knots,degree,_I(a,b),span)
            if a>=knots[degree] and b<=knots[len(values)]:
                value=_clip_hull(value,values[span-degree:span+1])
            pieces.append(value)
        value=_union(pieces)
        if self.uniform_weight is not None:value=(*value[:-1],_I(self.uniform_weight if order==0 else 0))
        return value

    def evaluate(self, low, high=None):
        high = low if high is None else high
        h = self._hull(0,low,high)
        if h[-1].lo<=0:raise _Unsupported('Pcurve rational denominator enclosure crosses zero')
        return tuple(value/h[-1] for value in h[:-1])

    def second_bound(self, low, high):
        h,d,dd = [self._hull(order,low,high) for order in range(3)]
        w=h[-1]
        if w.lo<=0:raise _Unsupported('Pcurve rational denominator enclosure crosses zero')
        value=tuple(a/w for a in h[:-1])
        first=tuple((a-s*d[-1])/w for a,s in zip(d[:-1],value))
        second=tuple((a-s*dd[-1]-2*t*d[-1])/w for a,s,t in zip(dd[:-1],value,first))
        return _norm_upper(second)

    def segments(self, first, last, target, clock=lambda:None, maximum=8192):
        """Knot-aware intervals with a conservative chord interpolation error."""
        if self.periodic:
            # The enclosure ends at the seam. What rounding puts beyond it is
            # left as a gap in the outline, which the face accounts for.
            low,high=self.knots[self.degree],self.knots[len(self.control)]
            if max(low-first,last-high)>1e-9*(high-low):
                raise _Unsupported('A trim curve crosses the seam of its periodic B-spline')
            first,last=max(first,low),min(last,high)
        roots=_pieces(self.knots,self.degree,len(self.control),first,last)
        todo=[(a,b) for a,b,_ in reversed(roots)];result=[]
        while todo:
            if len(result)+len(todo)>maximum:raise _Unsupported('B-spline trim enclosure budget exhausted')
            clock()
            a,b=todo.pop()
            width=_I(b)-a
            try:error=(_I(self.second_bound(a,b))*width*width/8).hi
            except _Unsupported:error=math.inf
            if error>target:
                mid=a*.5+b*.5
                if mid in (a,b):raise _Unsupported('B-spline trim subdivision reached precision limit')
                todo.extend([(mid,b),(a,mid)])
            else:result.append((a,b,error))
        return result


class SplineSurface:
    def __init__(self, surface, transform, bezier=False):
        self.degree=(surface.UDegree(),surface.VDegree())
        self.periodic=(False,False) if bezier else (surface.IsUPeriodic(),surface.IsVPeriodic())
        poles=tuple([*range(1,n+1),*[1]*periodic] for n,periodic in zip((surface.NbUPoles(),surface.NbVPoles()),self.periodic))
        count=tuple(map(len,poles))
        self.knots=([0.]*(self.degree[0]+1)+[1.]*(self.degree[0]+1),
                    [0.]*(self.degree[1]+1)+[1.]*(self.degree[1]+1)) if bezier else (
                        _closed(surface.UKnot,surface.UMultiplicity,surface.NbUKnots(),self.degree[0]) if self.periodic[0]
                        else _expanded(surface.UKnotSequence()),
                        _closed(surface.VKnot,surface.VMultiplicity,surface.NbVKnots(),self.degree[1]) if self.periodic[1]
                        else _expanded(surface.VKnotSequence()))
        for k,p,n in zip(self.knots,self.degree,count):_validate_knots(k,p,n)
        if count[0]*count[1]>65536:raise _Unsupported('B-spline surface pole budget exhausted')
        control=np.empty((2,*count,4))
        weights=[]
        for i in range(count[0]):
            for j in range(count[1]):
                weight=surface.Weight(poles[0][i],poles[1][j])
                if not math.isfinite(weight) or weight<=0:raise _Unsupported('Surface weights must be finite and positive')
                point=transform(surface.Pole(poles[0][i],poles[1][j]).Coord(),True)
                for k,value in enumerate((*(_finite_control(x*weight) for x in point),_I(weight))):
                    control[:,i,j,k]=value.lo,value.hi
                weights.append(weight)
        self.uniform_weight=weights[0] if all(w==weights[0] for w in weights) else None
        self.bounds=(self.knots[0][self.degree[0]],self.knots[0][count[0]],
                     self.knots[1][self.degree[1]],self.knots[1][count[1]])
        self.count=count
        self.nets={(0,0):(Intervals(*control),tuple(map(np.asarray,self.knots)),self.degree)}
        for orders in _ORDERS[1:]:
            axis=0 if orders[0] else 1
            prior=(orders[0]-1,orders[1]) if axis==0 else (orders[0],orders[1]-1)
            net,knots,degree=self.nets[prior]
            derivative,k,p=_differentiate_net(net,knots[axis],degree[axis],axis)
            new_knots=list(knots);new_knots[axis]=k
            new_degree=list(degree);new_degree[axis]=p
            self.nets[orders]=(derivative,tuple(new_knots),tuple(new_degree))
        self.c0=tuple([k for k,multiplicity in sorted(Counter(values[p+1:n]).items()) if multiplicity>=p]
                      for values,p,n in zip(self.knots,self.degree,count))
        self._low,self._high=np.asarray(self.bounds).reshape(2,2).T
        self._middles={}
        self._margin=self._extended=self._windows=None
        # Projection starts only. Interval checks decide independently of how
        # well a projection converged.
        self._samples=None

    def evaluate_many(self, u, v):
        """Enclose the surface at the exact parameters u, v: three Intervals."""
        net,knots,degree=self.nets[0,0]
        (first_u,inside_u),(first_v,inside_v)=[_first_control(k,p,n,t) for k,p,n,t in
                                               zip(knots,degree,net.lo.shape,(u,v))]
        rows=first_u[:,None]+np.arange(degree[0]+1);columns=first_v[:,None]+np.arange(degree[1]+1)
        active=net[rows[:,:,None],columns[:,None,:]]
        value=_deboor_many(active,knots[0],degree[0],Intervals(u),first_u)
        value=_within(value,active,inside_u[:,None,None])
        across=value
        value=_deboor_many(across,knots[1],degree[1],Intervals(v),first_v)
        value=_within(value,across,inside_v[:,None])
        controls=(len(u),(degree[0]+1)*(degree[1]+1),4)
        value=_within(value,Intervals(active.lo.reshape(controls),active.hi.reshape(controls)),(inside_u&inside_v)[:,None])
        weight=value[:,3] if self.uniform_weight is None else Intervals(self.uniform_weight)
        weight=Intervals(np.where(weight.lo>0,weight.lo,np.nan),weight.hi)
        return [value[:,k]/weight for k in range(3)]

    def derivative_bounds(self, low, high, margin):
        """Bound |Su|, |Sv|, |Suu|, |Suv| and |Svv| over rectangles low-high (n,2).

        Every rectangle within the same knot spans shares the hull of their
        derivative controls. Beyond the surface's own parameters, where trim
        enclosures and chart corners may lie by up to margin, its end
        polynomials continue. Across a C0 line there are no second derivatives.
        """
        margin=tuple(map(float,margin))
        if margin!=self._margin:self._margin,self._windows,self._extended=margin,{},{}
        # A bound over all of a wide margin may be infinite, so rectangles that
        # reach only a little beyond the ends share a narrower one.
        level=np.full(len(low),-1)
        for k,part in enumerate(_MARGINS):
            within=np.ones(len(low),dtype=bool)
            for axis,(knots,p,n) in enumerate(zip(self.nets[0,0][1],self.degree,self.count)):
                within&=(low[:,axis]>=knots[p]-part*margin[axis])&(high[:,axis]<=knots[n]+part*margin[axis])
            level[within]=k
        windows=[level]
        known=np.isfinite(low).all(axis=1)&np.isfinite(high).all(axis=1)&(level>=0)
        smooth=np.ones(len(low),dtype=bool)
        for axis in (0,1):
            knots,p,n=self.nets[0,0][1][axis],self.degree[axis],self.count[axis]
            a,b=low[:,axis],high[:,axis]
            c0=np.asarray(self.c0[axis])
            first=np.clip(np.searchsorted(knots,a,side='right')-1,p,n-1)
            last=np.maximum(first,np.clip(np.searchsorted(knots,b,side='left')-1,p,n-1))
            smooth&=np.searchsorted(c0,a,side='right')>=np.searchsorted(c0,b,side='left')
            windows+=[first,last,a<knots[p],b>knots[n]]
        keys,inverse=np.unique(np.column_stack(windows),axis=0,return_inverse=True)
        keys=[tuple(key) for key in keys.tolist()]
        fresh=[key for key in keys if key not in self._windows]
        self._windows.update(zip(fresh,self._bound_windows(fresh)))
        result=np.reshape([self._windows[key] for key in keys],(-1,5))[inverse.ravel()]
        result[~known]=np.inf
        result[~smooth,2:]=np.inf
        return result.T

    def _extend(self, orders, margin):
        """A control net with one more row and column at each end.

        The added controls enclose the end polynomial over the whole margin,
        so they hold it there as the net's own do between the end knots.
        """
        net,knots,degree=self.nets[orders]
        for axis in (0,1):
            controls=Intervals(np.moveaxis(net.lo,axis,0),np.moveaxis(net.hi,axis,0))
            p,n,k=degree[axis],len(controls.lo),knots[axis]
            ends=np.array((k[p],k[n]))
            first,_=_first_control(k,p,n,ends)
            reach=Intervals(np.array((down(ends[0]-margin[axis]),ends[1])),np.array((ends[0],up(ends[1]+margin[axis]))))
            beyond=_deboor_many(controls[first[:,None]+np.arange(p+1)],k,p,reach,first)
            net=Intervals(*(np.moveaxis(np.concatenate((new[:1],own,new[1:])),0,axis)
                            for new,own in ((beyond.lo,controls.lo),(beyond.hi,controls.hi))))
        return net

    def _bound_windows(self, windows):
        """The derivative bounds for windows: the margin that holds them, and in
        u and v each the first and last knot span, and whether the window
        extends before and after the end knots."""
        hulls=np.empty((len(_ORDERS),2,len(windows),4))
        for row,(level,*window) in enumerate(windows):
            origin=None
            if level not in self._extended:
                margin=[_MARGINS[level]*part for part in self._margin]
                self._extended[level]=[self._extend(orders,margin) for orders in _ORDERS]
            for orders,net,hull in zip(_ORDERS,self._extended[level],hulls):
                block=[]
                for axis,(first,last,before,after) in enumerate((window[:4],window[4:])):
                    # The net's own controls begin at row 1 of the extended net.
                    size=net.lo.shape[axis]-2
                    start=min(first-self.degree[axis],size-1)
                    stop=max(start,min(last-orders[axis],size-1))
                    block.append(slice(0 if before else start+1,stop+(3 if after else 2)))
                controls=net[tuple(block)]
                if self.uniform_weight is None:
                    # Quotients are far tighter around an origin near the controls.
                    middle=controls.mid().reshape(-1,4)
                    if origin is None:origin=(middle[:,:3]/middle[:,3:]).mean(axis=0)
                    moved=controls[...,:3]-controls[...,3:]*origin
                    controls=Intervals(np.concatenate((moved.lo,controls.lo[...,3:]),axis=2),np.concatenate((moved.hi,controls.hi[...,3:]),axis=2))
                hull[0,row],hull[1,row]=controls.lo.min(axis=(0,1)),controls.hi.max(axis=(0,1))
        h,hu,hv,huu,huv,hvv=[[Intervals(low[:,k],high[:,k]) for k in range(4)] for low,high in hulls]
        if self.uniform_weight is not None:
            h[3]=Intervals(self.uniform_weight)
            for net in (hu,hv,huu,huv,hvv):net[3]=Intervals(0.)
        w=Intervals(np.where(h[3].lo>0,h[3].lo,np.nan),h[3].hi)
        s=[a/w for a in h[:3]]
        su=[(a-x*hu[3])/w for a,x in zip(hu,s)]
        sv=[(a-x*hv[3])/w for a,x in zip(hv,s)]
        suu=[(a-x*huu[3]-y*hu[3]*2.)/w for a,x,y in zip(huu,s,su)]
        suv=[(a-x*huv[3]-y*hv[3]-z*hu[3])/w for a,x,y,z in zip(huv,s,su,sv)]
        svv=[(a-x*hvv[3]-y*hv[3]*2.)/w for a,x,y in zip(hvv,s,sv)]
        return np.stack([upper(norm_upper(value)) for value in (su,sv,suu,suv,svv)],axis=1).tolist()

    def _approximate(self, uv, orders):
        net,knots,degree=self.nets[orders]
        parts=[]
        for axis in (0,1):
            parts.append(_first_control(knots[axis],degree[axis],net.lo.shape[axis],uv[:,axis])[0])
        rows=parts[0][:,None]+np.arange(degree[0]+1);columns=parts[1][:,None]+np.arange(degree[1]+1)
        if orders not in self._middles:self._middles[orders]=net.mid()
        value=self._middles[orders][rows[:,:,None],columns[:,None,:]]
        for axis in (0,1):value=_blend(value,knots[axis],degree[axis],uv[:,axis],parts[axis])
        return value

    def _tangents(self, uv):
        """Approximate points and first derivatives."""
        h,hu,hv=[self._approximate(uv,orders) for orders in ((0,0),(1,0),(0,1))]
        point=h[:,:3]/h[:,3:]
        return point,(hu[:,:3]-point*hu[:,3:])/h[:,3:],(hv[:,:3]-point*hv[:,3:])/h[:,3:]

    def past_seam(self, points):
        """How far rounding puts parameters beyond the seam of a periodic
        direction, where the surface repeats but this enclosure runs on."""
        farthest=0.
        for axis,(low,high) in enumerate((self.bounds[:2],self.bounds[2:])):
            if self.periodic[axis]:
                past=max(low-float(points[:,axis].min()),float(points[:,axis].max())-high)
                if past>1e-6*(high-low):
                    raise _Unsupported('A face crosses the seam of its periodic B-spline surface')
                farthest=max(farthest,past)
        return farthest

    def tangents(self, uv):
        return self._tangents(np.clip(uv,self._low,self._high))[1:]

    def normals(self, uv):
        su,sv=self.tangents(uv)
        normal=np.cross(su,sv)
        return normal/np.maximum(np.linalg.norm(normal,axis=1),1e-300)[:,None]

    def locate(self, points, near):
        """Approximate parameters of the nearest surface points; points farther
        than `near` are worth more than one start."""
        if self._samples is None:
            steps=[]
            for axis in (0,1):
                ends=np.unique(self.knots[axis][self.degree[axis]:self.count[axis]+1])
                between=max(2,min(6,120//len(ends)))
                steps.append(np.unique(np.concatenate([np.linspace(a,b,between+1) for a,b in zip(ends,ends[1:])])))
            uv=np.column_stack([value.ravel() for value in np.meshgrid(*steps,indexing='ij')])
            from scipy.spatial import cKDTree
            self._samples=uv,cKDTree(self._tangents(uv)[0])
        uv,tree=self._samples
        _,starts=tree.query(points,k=min(3,len(uv)))
        starts=np.reshape(starts,(len(points),-1))
        result=uv[starts[:,0]].copy();best=np.full(len(points),np.inf)
        for start in starts.T:
            index=np.flatnonzero(best>near)
            guess=uv[start[index]];moving=np.arange(len(index))
            for _ in range(12):
                if not len(moving):break
                point,su,sv=self._tangents(guess[moving])
                offset=points[index[moving]]-point
                a,b,c=(su*su).sum(axis=1),(su*sv).sum(axis=1),(sv*sv).sum(axis=1)
                d,e=(su*offset).sum(axis=1),(sv*offset).sum(axis=1)
                determinant=a*c-b*b
                regular=determinant>1e-14*a*c
                step=np.column_stack((c*d-b*e,a*e-b*d))/np.where(regular,determinant,1)[:,None]
                step=np.where(regular[:,None],step,np.column_stack((d/np.maximum(a,1e-300),e/np.maximum(c,1e-300))))
                following=np.clip(guess[moving]+np.nan_to_num(step),self._low,self._high)
                change=np.abs(following-guess[moving])
                guess[moving]=following
                moving=moving[(change>1e-13*(self._high-self._low)).any(axis=1)]
            distance=np.linalg.norm(points[index]-self._tangents(guess)[0],axis=1)
            better=distance<best[index]
            best[index[better]]=distance[better];result[index[better]]=guess[better]
        return result

    def rectangles(self, rectangle):
        u0,u1,v0,v1=rectangle
        us=sorted({u0,u1,*(k for k in self.knots[0] if u0<k<u1)})
        vs=sorted({v0,v1,*(k for k in self.knots[1] if v0<k<v1)})
        if (len(us)-1)*(len(vs)-1)>4096:raise _Unsupported('B-spline knot-chart budget exhausted')
        return [(a,b,c,d) for a,b in zip(us,us[1:]) for c,d in zip(vs,vs[1:])]
