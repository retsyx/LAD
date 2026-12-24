"""Independent native-value and geometric checks for rational spline bounds."""
from pathlib import Path
import sys
import unittest
import numpy as np
import cadquery as cq
sys.path.insert(0,str(Path(__file__).resolve().parents[1]))
from mesh_bounds import _Face, _Unsupported, verify
from mesh_splines import SplineCurve2D
from OCP.BRepAdaptor import BRepAdaptor_Surface
from OCP.BRep import BRep_Tool
from OCP.BRepBuilderAPI import BRepBuilderAPI_MakeFace
from OCP.Geom import Geom_BezierSurface, Geom_SurfaceOfLinearExtrusion
from OCP.Geom2d import Geom2d_BezierCurve, Geom2d_BSplineCurve
from OCP.gp import gp_Pnt, gp_Pnt2d, gp_Dir, gp_Vec, gp_Vec2d
from OCP.TColgp import TColgp_Array2OfPnt, TColgp_Array1OfPnt2d
from OCP.TColStd import TColStd_Array2OfReal, TColStd_Array1OfReal, TColStd_Array1OfInteger


def rational_face():
    poles=TColgp_Array2OfPnt(1,3,1,3);weights=TColStd_Array2OfReal(1,3,1,3)
    for i in range(1,4):
        for j in range(1,4):
            poles.SetValue(i,j,gp_Pnt(i-1,j-1,.5 if i==j==2 else 0))
            weights.SetValue(i,j,.8 if i==j==2 else 1)
    surface=Geom_BezierSurface(poles,weights)
    return cq.Face(BRepBuilderAPI_MakeFace(surface,1e-9).Face())


def triangles(shape):
    points,indices=shape.tessellate(.02,.25)
    return np.asarray([[points[i].toTuple() for i in t] for t in indices])


def unsupported_extrusion():
    edge=cq.Edge.makeSpline([cq.Vector(0,0,0),cq.Vector(1,0,.5),cq.Vector(2,0,0)])
    from OCP.BRepAdaptor import BRepAdaptor_Curve
    curve=BRepAdaptor_Curve(edge.wrapped).BSpline()
    surface=Geom_SurfaceOfLinearExtrusion(curve,gp_Dir(0,1,0))
    return cq.Face(BRepBuilderAPI_MakeFace(surface,curve.FirstParameter(),curve.LastParameter(),0,2,1e-9).Face())


def helical_sweep():
    """Direct native swept/trimmed fixture, independent of reconstruction tools."""
    import math
    from OCP.BRepLib import BRepLib

    profile = [[r / 10, z / 2] for r, z in [
        [28.98494914, .5411508531], [31.22310103, 1.8333473969],
        [31.22310103, 2.1666525946], [28.98494914, 3.4588491383]]]
    pitch = height = 2
    start = math.floor((-max(p[1] for p in profile) - pitch) / pitch) * pitch
    stop = math.ceil((height - min(p[1] for p in profile) + pitch) / pitch) * pitch
    radius = (min(p[0] for p in profile) + max(p[0] for p in profile)) / 2
    path = cq.Wire.makeHelix(pitch, stop - start, radius, center=(0, 0, start))
    plane = cq.Plane(origin=(0, 0, start), xDir=(1, 0, 0), normal=(0, -1, 0))
    wire = cq.Wire.makePolygon([plane.toWorldCoords(tuple(p)) for p in profile], close=True)
    swept = cq.Solid.sweep(wire, [], path, makeSolid=True, isFrenet=True)
    bound = max(p[0] for p in profile) + pitch + height
    slab = cq.Solid.makeBox(2 * bound, 2 * bound, height, (-bound, -bound, 0))
    shape = swept.intersect(slab).located(cq.Location(cq.Vector(0, 0, -40)))
    BRepLib.SameParameter_s(shape.wrapped, 1e-7, True)
    return shape


class SplineVerificationTests(unittest.TestCase):
    def test_polynomial_surface_point_enclosures_include_native_values(self):
        shape=cq.Face.makeSplineApprox([[cq.Vector(x,y,.2*x*y) for y in (0,1,2)] for x in (0,1,2)])
        prepared=_Face(shape,.1);native=BRep_Tool.Surface_s(shape.wrapped)
        uv=np.random.default_rng(904).uniform(.01,.99,(30,2))
        values=np.array([native.Value(u,v).Coord() for u,v in uv])
        for item,coordinates in zip(prepared.spline.evaluate_many(*uv.T),values.T):
            self.assertTrue(((item.lo<=coordinates)&(coordinates<=item.hi)).all())
        result=verify(triangles(shape),shape,.15,max_cells=5000)
        self.assertTrue(result['accepted'],result)

    def test_positive_rational_surface_has_bounded_success_and_native_point_enclosures(self):
        shape=rational_face();prepared=_Face(shape,.2);native=BRep_Tool.Surface_s(shape.wrapped)
        uv=np.random.default_rng(411).uniform(.05,.95,(12,2))
        values=np.array([native.Value(u,v).Coord() for u,v in uv])
        for item,coordinates in zip(prepared.spline.evaluate_many(*uv.T),values.T):
            self.assertTrue(((item.lo<=coordinates)&(coordinates<=item.hi)).all())
        result=verify(triangles(shape),shape,.3,max_cells=10000)
        self.assertTrue(result['accepted'],result)
        self.assertLessEqual(result['report']['result_to_source_deviation']['upper_bound'],.3)

    def test_interior_spline_bulge_cannot_pass_using_corner_witnesses(self):
        shape=rational_face()
        mesh=np.asarray([[[0,0,0],[2,0,0],[2,2,0]],[[0,0,0],[2,2,0],[0,2,0]]],dtype=float)
        result=verify(mesh,shape,.015,max_cells=300)
        self.assertFalse(result['accepted'])

    def test_spline_pcurve_capsules_enclose_the_native_curve(self):
        poles=TColgp_Array1OfPnt2d(1,4)
        for i,p in enumerate([(0,0),(.2,1),(.8,-.5),(1,0)],1):poles.SetValue(i,gp_Pnt2d(*p))
        native=Geom2d_BezierCurve(poles);curve=SplineCurve2D(native,True)
        pieces=curve.segments(0,1,.001)
        self.assertGreater(len(pieces),1)
        for a,b,remainder in pieces:
            p,q=np.asarray(native.Value(a).Coord()),np.asarray(native.Value(b).Coord())
            for t in np.linspace(a,b,7):
                fraction=(t-a)/(b-a)
                actual=np.asarray(native.Value(float(t)).Coord())
                self.assertLessEqual(np.linalg.norm(actual-((1-fraction)*p+fraction*q)),remainder+1e-13)

    def test_rational_c0_pcurve_splits_knots_and_bounds_one_sided_derivatives(self):
        poles=TColgp_Array1OfPnt2d(1,5);weights=TColStd_Array1OfReal(1,5)
        knots=TColStd_Array1OfReal(1,3);multiplicities=TColStd_Array1OfInteger(1,3)
        for i,point in enumerate([(0,0),(.2,1),(.5,.2),(.7,-.5),(1,0)],1):
            poles.SetValue(i,gp_Pnt2d(*point));weights.SetValue(i,[1,.7,1.2,.8,1][i-1])
        for i,(value,multiplicity) in enumerate([(0,3),(.5,2),(1,3)],1):
            knots.SetValue(i,value);multiplicities.SetValue(i,multiplicity)
        native=Geom2d_BSplineCurve(poles,weights,knots,multiplicities,2,False)
        curve=SplineCurve2D(native);pieces=curve.segments(0,1,.001)
        self.assertTrue(any(b==.5 for a,b,error in pieces))
        self.assertTrue(any(a==.5 for a,b,error in pieces))
        for a,b,remainder in pieces:
            self.assertFalse(a<.5<b)
            bound=curve.second_bound(a,b)
            p,q=np.asarray(native.Value(a).Coord()),np.asarray(native.Value(b).Coord())
            for fraction in [.01,.2,.5,.8,.99]:
                t=a+(b-a)*fraction
                position=gp_Pnt2d();first=gp_Vec2d();second=gp_Vec2d()
                native.D2(t,position,first,second)
                self.assertLessEqual(second.Magnitude(),bound)
                chord=(1-fraction)*p+fraction*q
                self.assertLessEqual(np.linalg.norm(np.asarray(position.Coord())-chord),remainder+1e-13)

    def test_transformed_rational_surface_encloses_world_values_and_derivatives(self):
        shape=rational_face().located(cq.Location(cq.Vector(8,-4,3),cq.Vector(1,2,3),37))
        self.assertFalse(shape.wrapped.Location().IsIdentity())
        prepared=_Face(shape,.2);native=BRepAdaptor_Surface(shape.wrapped)
        bounds=prepared.spline.derivative_bounds(np.array([[.15,.2]]),np.array([[.35,.45]]),(0,0))[:,0]
        self.assertTrue(np.isfinite(bounds).all())
        for u in [.17,.25,.33]:
            for v in [.23,.32,.42]:
                point=gp_Pnt();du=gp_Vec();dv=gp_Vec();duu=gp_Vec();dvv=gp_Vec();duv=gp_Vec()
                native.D2(u,v,point,du,dv,duu,dvv,duv)
                for interval,coordinate in zip(prepared.spline.evaluate_many(np.array([u]),np.array([v])),point.Coord()):
                    self.assertLessEqual(interval.lo[0],coordinate);self.assertGreaterEqual(interval.hi[0],coordinate)
                for derivative,bound in zip([du,dv,duu,duv,dvv],bounds):
                    self.assertLessEqual(derivative.Magnitude(),bound)

    def test_helical_sweep_spline_faces_and_trims_have_bounded_success(self):
        shape=helical_sweep()
        points,indices=shape.tessellate(.04,.5)
        reference=np.asarray([[points[i].toTuple() for i in triangle] for triangle in indices])
        result=verify(reference,shape,.3,max_cells=5000)
        self.assertTrue(result["accepted"],result)
        for key in ["source_to_result_deviation","result_to_source_deviation"]:
            self.assertEqual(result["report"][key]["verification"],"bounded")
            self.assertLessEqual(result["report"][key]["upper_bound"],.3)

    def test_a_periodic_curve_is_enclosed_as_the_closed_curve_it_repeats(self):
        places=[(0,0),(2,-1),(3,2),(1,4),(-2,3),(-1,1),(0,0)]
        poles=TColgp_Array1OfPnt2d(1,7);weights=TColStd_Array1OfReal(1,7)
        knots=TColStd_Array1OfReal(1,5);multiplicities=TColStd_Array1OfInteger(1,5)
        for i,place in enumerate(places,1):
            poles.SetValue(i,gp_Pnt2d(*place));weights.SetValue(i,[1,.7,1.2,.8,1.1,.9,1][i-1])
        for i,(value,multiplicity) in enumerate([(0,4),(.2,1),(.55,1),(.7,1),(1,4)],1):
            knots.SetValue(i,value);multiplicities.SetValue(i,multiplicity)
        native=Geom2d_BSplineCurve(poles,weights,knots,multiplicities,3,False)
        native.SetPeriodic()
        self.assertTrue(native.IsPeriodic());self.assertEqual(native.NbPoles(),6)
        curve=SplineCurve2D(native)
        for t in [0,1e-9,*np.random.default_rng(12).uniform(0,1,40),1-1e-9,1]:
            for interval,coordinate in zip(curve.evaluate(float(t)),native.Value(float(t)).Coord()):
                self.assertLessEqual(interval.lo,coordinate+1e-15);self.assertGreaterEqual(interval.hi,coordinate-1e-15)
        pieces=curve.segments(0,1,.001)
        self.assertEqual((pieces[0][0],pieces[-1][1]),(0,1))
        for a,b,remainder in pieces:
            p,q=np.asarray(native.Value(a).Coord()),np.asarray(native.Value(b).Coord())
            for fraction in (.1,.5,.8):
                actual=np.asarray(native.Value(a+(b-a)*fraction).Coord())
                self.assertLessEqual(np.linalg.norm(actual-((1-fraction)*p+fraction*q)),remainder+1e-13)
        # Rounding beyond the seam is left out. A curve that goes on past it is refused.
        pieces=curve.segments(-1e-13,1+1e-13,.001)
        self.assertEqual((pieces[0][0],pieces[-1][1]),(0,1))
        with self.assertRaisesRegex(_Unsupported,'crosses the seam'):curve.segments(.5,1.5,.001)

    def test_a_periodic_surface_is_enclosed_across_its_seams(self):
        from OCP.Geom import Geom_ToroidalSurface
        from OCP.GeomConvert import GeomConvert
        from OCP.gp import gp_Ax3
        surface=GeomConvert.SurfaceToBSplineSurface_s(Geom_ToroidalSurface(gp_Ax3(),2,.5))
        self.assertTrue(surface.IsUPeriodic() and surface.IsVPeriodic())
        prepared=_Face(cq.Face(BRepBuilderAPI_MakeFace(surface,1e-9).Face()),.2)
        u0,u1,v0,v1=prepared.spline.bounds
        for u,v in [(0,0),(1,1),(0,.3),(.6,1),*np.random.default_rng(7).uniform(0,1,(20,2))]:
            uv=u0+(u1-u0)*u,v0+(v1-v0)*v
            point=prepared.surface.evaluate(np.array([uv]));x,y,z=(float(c.mid()[0]) for c in point)
            # Every point is .5 from the circle of radius 2 along the ring.
            self.assertAlmostEqual(np.hypot(np.hypot(x,y)-2,z),.5,places=12)
            for interval,coordinate in zip(point,surface.Value(*uv).Coord()):
                self.assertLess(interval.hi[0]-interval.lo[0],1e-10);self.assertAlmostEqual(interval.mid()[0],coordinate,places=12)

    def spline_tube(self,radius=5,past=0):
        """A closed tube of height 4, one side of its seam moved by `past`."""
        from OCP.BRep import BRep_Builder
        from OCP.Geom import Geom_CylindricalSurface,Geom_RectangularTrimmedSurface
        from OCP.GeomConvert import GeomConvert
        from OCP.TopAbs import TopAbs_FORWARD
        from OCP.TopoDS import TopoDS
        from OCP.gp import gp_Ax3
        surface=GeomConvert.SurfaceToBSplineSurface_s(Geom_RectangularTrimmedSurface(Geom_CylindricalSurface(gp_Ax3(),radius),0,4,False))
        self.assertTrue(surface.IsUPeriodic())
        face=cq.Face(BRepBuilderAPI_MakeFace(surface,1e-9).Face())
        if past:
            seam=next(edge for edge in face.Edges() if BRep_Tool.IsClosed_s(edge.wrapped,face.wrapped)).wrapped.Oriented(TopAbs_FORWARD)
            sides=[BRep_Tool.CurveOnSurface_s(TopoDS.Edge_s(edge),face.wrapped,0.,0.) for edge in (seam,seam.Reversed())]
            sides=[side.Translated(gp_Vec2d(past,0)) if side.Value(0.).X()>1 else side for side in sides]
            BRep_Builder().UpdateEdge(TopoDS.Edge_s(seam),*sides,face.wrapped,2*radius*past)
            for vertex in face.Vertices():BRep_Builder().UpdateVertex(vertex.wrapped,2*radius*past)
        return face

    def test_a_periodic_surface_passes_only_against_its_own_mesh(self):
        corners=[(5*np.cos(a),5*np.sin(a)) for a in 2*np.pi*np.arange(24)/24]
        reference=np.asarray([triangle for (a,b),(c,d) in zip(corners,corners[1:]+corners[:1])
                              for triangle in (((a,b,0),(c,d,0),(c,d,4)),((a,b,0),(c,d,4),(a,b,4)))])
        self.assertTrue(verify(reference,self.spline_tube(),.4)['accepted'])
        self.assertFalse(verify(reference,self.spline_tube(5.45),.4,max_cells=1000)['accepted'])

    def test_a_trim_past_the_seam_of_a_periodic_surface_comes_off_the_allowance(self):
        # Beyond the seam the surface repeats while its enclosure runs on, each
        # by at most the derivative. The seam's corners also open by as much.
        past=1e-6;prepared=_Face(self.spline_tube(past=past),.1)
        self.assertGreaterEqual(prepared.lu,5)
        self.assertGreaterEqual(prepared.trim_padding,3*past*prepared.lu)
        with self.assertRaisesRegex(_Unsupported,'crosses the seam'):_Face(self.spline_tube(past=1e-3),.1)

    def test_unknown_parametric_representation_still_fails_closed(self):
        shape=unsupported_extrusion()
        result=verify(triangles(shape),shape,.1)
        self.assertFalse(result['accepted'])
        self.assertIn('Surface',result['issues'][0]['explanation'])


if __name__=='__main__':unittest.main()
