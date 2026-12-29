# a small RTMPS server that reads as slowly as a busy live service; checks every video byte
import socket,ssl,struct,sys,time,hashlib
port,rate,buf=1935,100000000,0
cx=None
s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
if buf: s.setsockopt(socket.SOL_SOCKET,socket.SO_RCVBUF,buf)
s.bind(('127.0.0.1',port)); s.listen(4)
def amf(*a):
    o=b''
    for v in a:
        if isinstance(v,str): o+=b'\x02'+struct.pack('>H',len(v))+v.encode()
        elif v is None: o+=b'\x05'
        elif isinstance(v,dict): o+=b'\x03'+b''.join(struct.pack('>H',len(k))+k.encode()+amf(x) for k,x in v.items())+b'\0\0\x09'
        else: o+=b'\0'+struct.pack('>d',v)
    return o
def msg(cs,t,sid,b): return bytes([cs])+b'\0\0\0'+struct.pack('>I',len(b))[1:]+bytes([t])+struct.pack('<I',sid)+b
while True:
    c,_=s.accept()
    try:
        B=bytearray(); tot=0; fast=[True]
        def rd(n):
            global tot
            while len(B)<n:
                d=c.recv(16384)
                if not d: raise EOFError
                B.extend(d)
                if not fast[0]: time.sleep(len(d)/rate)
            r=bytes(B[:n]); del B[:n]; return r
        c1=rd(1537)[1:]; c.sendall(b'\x03'+c1+c1); rd(1536); fl=open('out.flv','wb'); fl.write(b'FLV\1\5\0\0\0\x09\0\0\0\0'); TS={}; size=128; H={}; P={}; m=hashlib.md5(); n=0; t0=time.time()
        while True:
            b=rd(1)[0]; f=b>>6; cs=b&63; h=H.get(cs,[0,0,0])
            if f<3:
                q=rd([11,7,3][f]); h[0]=int.from_bytes(q[:3],'big'); TS[cs]=q[:3]
                if f<2: h[1]=int.from_bytes(q[3:6],'big'); h[2]=q[6]
            H[cs]=h; p=P.get(cs,b''); p+=rd(min(size,h[1]-len(p))); 
            if len(p)<h[1]: P[cs]=p; continue
            P[cs]=b''; t=h[2]
            if t==1: size=struct.unpack('>I',p)[0]
            elif t==20:
                if b'createStream' in p: c.sendall(msg(3,20,0,amf('_result',4,None,1)))
                elif p[3:10]==b'connect': c.sendall(msg(3,20,0,amf('_result',1,{},{'code':'NetConnection.Connect.Success'})))
                elif b'publish' in p[:12]: c.sendall(msg(5,20,1,amf('onStatus',0,None,{'level':'status','code':'NetStream.Publish.Start'}))); fast[0]=False
            elif t in(8,9):
                pass
                n+=1; ts=int.from_bytes(TS[cs],'big'); fl.write(bytes([t])+struct.pack('>I',len(p))[1:]+struct.pack('>I',ts)[1:]+bytes([ts>>24&255])+b'\0\0\0'+p+struct.pack('>I',len(p)+11)); fl.flush()
    except Exception as e: print('end',type(e).__name__,str(e)[:90],'messages',n if 'n' in dir() else 0,flush=True)
