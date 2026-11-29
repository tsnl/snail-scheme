"""Export the realistic Blender Studio CC0 base bodies at their original base topology.

blender -b --factory-startup --python-exit-code 1 --python src/blender/export_walking_bodies.py -- BUNDLE.zip
Source: https://download.blender.org/demo/asset-bundles/human-base-meshes/human-base-meshes-bundle-v1.4.1.zip
"""
import hashlib
import json
from pathlib import Path
import struct
import sys
import tempfile
import zipfile

import bpy
import numpy as np

ROOT = Path(__file__).resolve().parents[1] / 'apps/iygtw/walking'
SHA = '811f43accbb31a88266d932f8f5563b2d13586fca0ba2693aad1f5fe582b3515'
# Measured rest landmarks in metres (lateral, up, forward), positive-X half.
# Pelvis, neck, crown, hip, knee, ankle, ball, shoulder, elbow, wrist, fingertips.
LANDMARKS = {
    'male': [(0,.86,.005),(0,1.406,.028),(0,1.684,.066),(.096,.86,.005),
             (.137,.466,-.008),(.176,.076,-.052),(.202,.027,.084),
             (.177,1.355,-.005),(.284,1.102,-.014),(.361,.871,.047),(.419,.725,.097)],
    'female': [(0,.846,.007),(0,1.38,.036),(0,1.641,.073),(.093,.846,.007),
               (.108,.441,-.012),(.121,.068,-.04),(.139,.022,.087),
               (.161,1.324,-.003),(.243,1.079,-.018),(.324,.871,.043),(.394,.716,.077)],
}
NAMES = ['Trunk', 'Head'] + [side + part for side in ('PositiveX', 'NegativeX')
                             for part in ('Thigh','Shin','Foot','UpperArm','Forearm','Hand')]


def segments(kind):
    p = np.array(LANDMARKS[kind])
    shoulder_center = np.array([0., p[7,1], p[7,2]])
    crown = np.array([0., p[2,1], p[1,2]])
    bones = [(p[0],shoulder_center), (p[1],crown)]
    for side in (1, -1):
        half = p * [side, 1, 1]
        bones.extend((half[i], half[i+1]) for i in (3,4,5,7,8,9))
    return bones


def frame(a, b):
    y = b-a
    z = np.cross([1.,0.,0.], y)
    z /= np.linalg.norm(z)
    x = np.cross(y/np.linalg.norm(y), z)
    m = np.eye(4)
    m[:3] = np.column_stack([x,y,z,a])
    return m


def weights(vertices, edges, bones):
    # Assign each surface vertex to its closest link interior. Diffuse across
    # mesh edges so weights blend across joints without jumping between limbs.
    distances = []
    for a,b in bones:
        v = b-a
        t = np.clip((vertices-a) @ v / (v @ v), .12, .88)
        distances.append(np.linalg.norm(vertices-(a+t[:,None]*v), axis=1))
    # The rib cage and pelvis occupy a width. Otherwise a nearby upper arm
    # owns chest vertices and pulls an entire fold of the torso along on swing.
    a,b = bones[0]
    trunk = b-a
    lateral = vertices.copy()
    lateral[:,0] = np.sign(vertices[:,0])*np.maximum(np.abs(vertices[:,0])-.096,0)
    at = np.clip((lateral-a) @ trunk / (trunk @ trunk), 0., 1.)
    distances[0] = np.linalg.norm(lateral-(a+at[:,None]*trunk),axis=1)
    w = np.eye(len(bones))[np.argmin(distances,axis=0)]
    i,j = edges.T
    degree = np.bincount(edges.ravel(), minlength=len(w)).clip(min=1)[:,None]
    for _ in range(6):
        neighbors = np.zeros_like(w)
        np.add.at(neighbors, i, w[j])
        np.add.at(neighbors, j, w[i])
        w = .45*w + .55*neighbors/degree
    joints = np.argsort(-w, axis=1, kind='stable')[:,:4]
    selected = np.take_along_axis(w, joints, axis=1)
    return joints, selected/selected.sum(axis=1, keepdims=True)


def export(kind, objects):
    stem = 'GEO-body_' + kind + '_realistic'
    body = objects[stem]
    bones = segments(kind)
    binds = [frame(a,b) for a,b in bones]
    # The head marker supplies direction; the skull keeps its native dimensions
    # and the neck stays attached at the shoulder girdle on either body.
    shoulders = bones[0][1]
    binds[1] = frame(shoulders, shoulders + [0.,1.,0.])
    buf, views, accessors, prims = bytearray(), [], [], []

    def accessor(values, dtype, shape, component, bounds=False):
        a = np.asarray(values, dtype=dtype)
        buf.extend(bytes(-len(buf)%4))
        views.append(dict(buffer=0,byteOffset=len(buf),byteLength=a.nbytes))
        buf.extend(a.tobytes())
        spec = dict(bufferView=len(views)-1,componentType=component,count=len(a),type=shape)
        if bounds:
            spec.update(min=a.min(axis=0).tolist(),max=a.max(axis=0).tolist())
        accessors.append(spec)
        return len(accessors)-1

    axes = np.array([[1,0,0],[0,0,1],[0,-1,0]])
    for obj in (body, objects[stem+'.eye.L'], objects[stem+'.eye.R']):
        matrix = axes @ np.array((body.matrix_world.inverted() @ obj.matrix_world))[:3]
        mesh = obj.data
        pos = np.array([v.co[:] for v in mesh.vertices]) @ matrix[:,:3].T + matrix[:,3]
        normals = np.array([v.normal[:] for v in mesh.vertices]) @ np.linalg.inv(matrix[:,:3])
        normals /= np.linalg.norm(normals,axis=1,keepdims=True).clip(min=1e-10)
        mesh.calc_loop_triangles()
        if obj == body:
            joints, w = weights(pos,np.array([e.vertices[:] for e in mesh.edges]),bones)
        else:
            joints = np.ones((len(pos),4))
            w = np.tile([1.,0.,0.,0.],(len(pos),1))
        attrs = dict(POSITION=accessor(pos,'<f4','VEC3',5126,True),
                     NORMAL=accessor(normals,'<f4','VEC3',5126),
                     JOINTS_0=accessor(joints,'u1','VEC4',5121),
                     WEIGHTS_0=accessor(w,'<f4','VEC4',5126))
        triangles = np.array([t.vertices[:] for t in mesh.loop_triangles])
        prims.append(dict(attributes=attrs,indices=accessor(triangles.ravel(),'<u2','SCALAR',5123),
                          material=3 if obj == body else 4))
    ibm = accessor([np.linalg.inv(m).T.ravel() for m in binds],'<f4','MAT4',5126)
    nodes = [dict(name=name,matrix=m.T.ravel().tolist()) for name,m in zip(NAMES,binds)]
    nodes.append(dict(name=kind,mesh=0,skin=0))
    colors = [('Concrete A',[.32,.35,.36]),('Concrete B',[.39,.415,.42]),
              ('Boundary',[.22,.25,.26]),('Sculpting clay',[.54,.324,.214]),('Eyes',[.38,.32,.27])]
    mats = [dict(name=n,pbrMetallicRoughness=dict(baseColorFactor=c+[1],metallicFactor=0,roughnessFactor=.76))
            for n,c in colors]
    doc = dict(asset=dict(version='2.0',copyright='Blender Studio and community, CC0'),
               scene=0,scenes=[dict(nodes=list(range(len(nodes))))], nodes=nodes,
               skins=[dict(joints=list(range(len(binds))),inverseBindMatrices=ibm)], meshes=[dict(primitives=prims)],
               materials=mats,accessors=accessors,bufferViews=views,buffers=[dict(byteLength=len(buf))])
    desc = json.dumps(doc,separators=(',',':')).encode()
    desc += b' '*(-len(desc)%4)
    buf.extend(bytes(-len(buf)%4))
    out = struct.pack('<4sIIII',b'glTF',2,28+len(desc)+len(buf),len(desc),0x4e4f534a)+desc
    (ROOT / (kind+'.glb')).write_bytes(out+struct.pack('<II',len(buf),0x004e4942)+buf)


archive = Path(sys.argv[sys.argv.index('--')+1])
if hashlib.sha256(archive.read_bytes()).hexdigest() != SHA:
    raise ValueError('expected the Blender Studio v1.4.1 archive')
with tempfile.TemporaryDirectory() as scratch, zipfile.ZipFile(archive) as z:
    member, = [n for n in z.namelist() if n.endswith('human_base_meshes_bundle.blend')]
    blend = Path(scratch) / 'source.blend'
    blend.write_bytes(z.read(member))
    with bpy.data.libraries.load(str(blend)) as (src, dst):
        dst.objects = [n for n in src.objects if any(n.startswith('GEO-body_'+k+'_realistic') for k in LANDMARKS)]
    objects = {o.name:o for o in dst.objects}
    for o in objects.values():
        bpy.context.scene.collection.objects.link(o)
    bpy.context.view_layer.update()
    for kind in LANDMARKS:
        export(kind,objects)
