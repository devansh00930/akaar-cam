import oldload,torch,torch.nn as nn,torch.nn.functional as F,numpy as np
class SR(nn.Module):
    def __init__(s,n=64,c=32):
        super().__init__(); s.body=nn.ModuleList([nn.Conv2d(3,n,3,1,1),nn.PReLU(n)])
        for _ in range(c): s.body+= [nn.Conv2d(n,n,3,1,1),nn.PReLU(n)]
        s.body.append(nn.Conv2d(n,48,3,1,1)); s.up=nn.PixelShuffle(4)
    def forward(s,x):
        o=x
        for l in s.body: o=l(o)
        return s.up(o)+F.interpolate(x,scale_factor=4,mode='nearest')
def sr(mix):   # mix 1 = strong denoise, 0 = weak
    a=torch.load('w/v0.2.5.0_realesr-general-x4v3.pth',weights_only=True,map_location='cpu')['params']; b=torch.load('w/v0.2.5.0_realesr-general-wdn-x4v3.pth',weights_only=True,map_location='cpu')['params']
    m=SR(); m.load_state_dict({k:a[k]*mix+b[k]*(1-mix) for k in a}); return m.eval()
def blk(i,o,n=False):
    l=[nn.Conv2d(i,o,3,2,1),nn.LeakyReLU(.2)]
    if n: l.append(nn.InstanceNorm2d(o,affine=True))
    return l
class Tone(nn.Module):
    def __init__(s):
        super().__init__(); s.model=nn.Sequential(nn.Upsample(size=(256,256),mode='bilinear'),nn.Conv2d(3,16,3,2,1),nn.LeakyReLU(.2),nn.InstanceNorm2d(16,affine=True),*blk(16,32,True),*blk(32,64,True),*blk(64,128,True),*blk(128,128),nn.Dropout(.5),nn.Conv2d(128,3,8))
    def forward(s,x): return s.model(x)
def tone():
    m=Tone(); m.load_state_dict(oldload.load('w/sRGB_classifier.pth')); return m.eval()
def luts():
    d=oldload.load('w/sRGB_LUTs.pth'); return [d[k]['LUT'].float() for k in sorted(d)]
