import coremltools as ct, numpy as np, torch, shutil, os
from nets import *
D='../../App/Models/'; os.makedirs(D,exist_ok=True)
class Detail(nn.Module):
    def __init__(s,m): super().__init__(); s.m=m
    def forward(s,x):
        o=F.avg_pool2d(s.m(x),2); b=F.interpolate(x,scale_factor=2.0,mode='bilinear',align_corners=False)
        low=F.interpolate(F.avg_pool2d(o-b,16),scale_factor=16.0,mode='bilinear',align_corners=False)
        return torch.clamp(o-low,0,1)*255
def save(m,x,name,inp,out,desc,lic,prec=ct.precision.FLOAT16):
    t=torch.jit.trace(m.eval(),x); c=ct.convert(t,inputs=inp,outputs=out,minimum_deployment_target=ct.target.iOS17,compute_precision=prec,convert_to='mlprogram')
    c.short_description=desc; c.license=lic; p=D+name+'.mlpackage'; shutil.rmtree(p,ignore_errors=True); c.save(p); print(name,sum(os.path.getsize(os.path.join(a,f)) for a,_,q in os.walk(p) for f in q))
for name,mix in (('DetailSoft',0.0),('DetailClean',0.6)):
    save(Detail(sr(mix)),torch.rand(1,3,512,512),name,[ct.ImageType(name='photo',shape=(1,3,512,512),scale=1/255.,color_layout=ct.colorlayout.RGB)],[ct.ImageType(name='detail',color_layout=ct.colorlayout.RGB)],'Real-ESRGAN general x4v3, reduced to 2x, without colour changes','BSD-3-Clause, Copyright (c) 2021, Xintao Wang')
class T2(nn.Module):
    def __init__(s): super().__init__(); s.m=nn.Sequential(*list(tone().model)[1:])
    def forward(s,x): return s.m(x).flatten(1)
save(T2(),torch.rand(1,3,256,256),'ToneBrain',[ct.ImageType(name='photo',shape=(1,3,256,256),scale=1/255.,color_layout=ct.colorlayout.RGB)],[ct.TensorType(name='weights')],'Image-Adaptive 3D LUT: looks at a photo and mixes three colour tables','Apache-2.0, Hui Zeng et al.',ct.precision.FLOAT32)
b=np.stack([l.numpy() for l in luts()]).transpose(0,2,3,4,1).astype('<f2'); b.tofile('../../App/Resources/tone.bin'); print(b.shape,b.nbytes)
# reference for the test: the same picture through torch
g=np.zeros((256,256,3),np.uint8); yy,xx=np.mgrid[0:256,0:256]; g[...,0]=xx; g[...,1]=yy; g[...,2]=(xx+yy)//2
with torch.no_grad(): print('tone reference',T2().eval()(torch.from_numpy(g.astype(np.float32)/255).permute(2,0,1)[None]).numpy().round(4))
