# Reads old PyTorch files without running anything from them: only tensors and dictionaries are allowed.
import pickle,struct,collections,numpy as np,torch
class Store:
    def __init__(s,key,n): s.key,s.n,s.data=key,n,None
def build(store,off,size,stride,*_): return ('T',store,off,tuple(size),tuple(stride))
class U(pickle.Unpickler):
    def __init__(s,f): super().__init__(f); s.st={}
    def find_class(s,m,n):
        ok={('collections','OrderedDict'):collections.OrderedDict,('torch._utils','_rebuild_tensor_v2'):build,('torch','FloatStorage'):'f4',('torch.cuda','FloatStorage'):'f4',('torch','LongStorage'):'i8',('torch.cuda','LongStorage'):'i8'}
        if (m,n) in ok: return ok[(m,n)]
        raise pickle.UnpicklingError(f'not allowed: {m}.{n}')
    def persistent_load(s,p):
        kind,typ,key,loc,n=p[:5]; s.st.setdefault(key,Store(key,n)); s.st[key].t=typ; return s.st[key]
def load(path):
    f=open(path,'rb')
    for _ in range(3): U(f).load()
    u=U(f); o=u.load(); keys=U(f).load()
    for k in keys:
        n=struct.unpack('<q',f.read(8))[0]; t=np.dtype(u.st[k].t); u.st[k].data=np.frombuffer(f.read(n*t.itemsize),t)
    def fix(v):
        if isinstance(v,tuple) and v and v[0]=='T':
            _,st,off,size,stride=v; a=np.lib.stride_tricks.as_strided(st.data[off:],size,[x*st.data.itemsize for x in stride]); return torch.from_numpy(a.copy())
        if isinstance(v,dict): return collections.OrderedDict((k,fix(x)) for k,x in v.items())
        return v
    return fix(o)
