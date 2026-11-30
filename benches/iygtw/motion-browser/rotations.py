"""World orientations in scalar-first (w, x, y, z) order."""
import numpy as np


def multiply(a, b):
    aw, av, bw, bv = a[..., :1], a[..., 1:], b[..., :1], b[..., 1:]
    return np.concatenate((aw*bw-(av*bv).sum(axis=-1,keepdims=True),
                           aw*bv+bw*av+np.cross(av,bv)),axis=-1)


def world(local, parents):
    result = np.array(local,dtype='<f4',copy=True)
    for j,parent in enumerate(parents):
        if parent >= 0:
            result[:,j] = multiply(result[:,parent],local[:,j])
    return result


def from_matrix(m):
    # Use the largest quaternion component as divisor, also at a half turn.
    m = np.asarray(m)
    a,b,c = (m[...,i,i] for i in range(3))
    d = np.stack((1+a+b+c,1+a-b-c,1-a+b-c,1-a-b+c),axis=-1)
    out = np.empty(d.shape,dtype='<f4')
    kind = np.argmax(d,axis=-1)
    for i in range(4):
        mask = kind==i
        x = m[mask]
        if not len(x):
            continue
        diagonal = np.sqrt(np.maximum(d[...,i][mask],0))
        terms = np.stack((x[:,2,1]-x[:,1,2],x[:,0,2]-x[:,2,0],x[:,1,0]-x[:,0,1]),axis=-1)
        q = np.empty((len(x),4))
        if i==0:
            q[:,1:] = terms
        else:
            j = i-1
            q[:,0] = terms[:,j]
            for k in range(3):
                if j!=k:
                    q[:,k+1] = x[:,j,k]+x[:,k,j]
        q[:,i] = d[...,i][mask]
        out[mask] = q / (2*diagonal[:,None])
    return out
