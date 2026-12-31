// libdistributed_camera_host_config.z.so: HarmonyOS' camera host (HDI ohos.hdi.camera.v1_0..v1_3,
// service "camera_service"). Talks lazily on demand to the macOS host CameraServer over AF_VSOCK
// (VMADDR_CID_HOST = 2, port 5006 / $MACMONY_CAM_VSOCK_PORT, MCAM protocol):
//   - GetCameraIds queries MCAM_LIST_REQ without opening any host capture hardware (LED stays OFF).
//   - CommitStreams opens the session (MCAM_OPEN, LED stays OFF).
//   - Capture sends MCAM_START (LED ON only while actively streaming/capturing).
//   - CancelCapture sends MCAM_STOP as soon as no active captures remain (LED OFF immediately).
//   - Close sends MCAM_STOP + MCAM_CLOSE and closes the socket (LED guaranteed OFF).
// Only the published HarmonyOS camera HDI interface (drivers_interface/camera, Apache 2.0) is used.
#include "link.h"
#include "vsock_cam.h"
struct CamInfo { int id,front,turn,flash,evmin,evmax,w,h; float evstep,zmin,zmax,focal; int nsize,size[24][2],nshot,shot[12][2]; };
#include <linux/vm_sockets.h>
#include <math.h>
#include <pthread.h>
#include <sys/time.h>
#include <sys/syscall.h>
extern "C" int HiLogPrint(int type,int level,unsigned domain,const char*tag,const char*fmt,...);
#define LOG(l,...) HiLogPrint(3,(l)<5?5:(l),0xD001400,"mshcam",__VA_ARGS__)
struct Obj { int id; }; struct Sbuf; struct Remote; struct Calls { int(*sync)(void*,int,Sbuf*,Sbuf*); int(*async)(void*,int,Sbuf*,Sbuf*); }; struct Remote { Obj o; void*target; Calls*calls; u64 index; };
struct Dev { struct Ios*service; const void*property; int cls; void*priv; }; struct Client { Dev*device; void*priv; }; struct Ios { Obj o; int(*open)(Client*); int(*dispatch)(Client*,int,Sbuf*,Sbuf*); void(*release)(Client*); };
struct Entry { int version; const char*name; int(*bind)(Dev*); int(*init)(Dev*); void(*release)(Dev*); };
extern "C" { bool HdfDeviceSetClass(Dev*,int); int HdfDeviceObjectSetInterfaceDesc(Dev*,const char*); bool HdfDeviceObjectCheckInterfaceDesc(Dev*,Sbuf*); Dev*HdfDeviceObjectAlloc(Dev*,const char*); int HdfDeviceObjectRegister(Dev*); int HdfDeviceObjectPublishService(Dev*,const char*,int policy,u32 perm);
Remote*HdfRemoteServiceObtain(void*,Calls*); void HdfRemoteServiceRecycle(Remote*); bool HdfRemoteServiceSetInterfaceDesc(Remote*,const char*); bool HdfRemoteServiceCheckInterfaceToken(Remote*,Sbuf*); bool HdfRemoteServiceWriteInterfaceToken(Remote*,Sbuf*);
Sbuf*HdfSbufTypedObtain(u32); void HdfSbufRecycle(Sbuf*); bool HdfSbufWriteUint64(Sbuf*,u64); bool HdfSbufWriteUint32(Sbuf*,u32); bool HdfSbufWriteInt32(Sbuf*,int); bool HdfSbufWriteUnpadBuffer(Sbuf*,const u8*,u32); bool HdfSbufWriteString(Sbuf*,const char*); int HdfSbufWriteRemoteService(Sbuf*,const Remote*);
Remote*HdfSbufReadRemoteService(Sbuf*); const u8*HdfSbufReadUnpadBuffer(Sbuf*,size_t); bool HdfSbufReadUint64(Sbuf*,u64*); bool HdfSbufReadUint32(Sbuf*,u32*); bool HdfSbufReadInt32(Sbuf*,int*); const char*HdfSbufReadString(Sbuf*); int SbufToParcel(Sbuf*,void**); }
struct Win; struct WBuf; struct Region { void*rects; int n; };
static struct { int(*read)(void**,Win**); int(*opt)(Win*,int,...); int(*request)(Win*,WBuf**,int*); int(*flush)(Win*,WBuf*,int,Region); int(*abort)(Win*,WBuf*); BufferHandle*(*handle)(WBuf*); int(*unref)(void*); int(*ref)(void*); } N;
static bool windows(){ if(N.read&&N.opt&&N.request&&N.flush&&N.abort&&N.handle&&N.unref&&N.ref)return true; void*l=dlopen("libnative_window.so",RTLD_NOW); if(!l)l=dlopen("libsurface.z.so",RTLD_NOW); if(!l){ LOG(6,"no windows: %{public}s",dlerror()); return false; }
#define S(f,n) *(void**)&N.f=dlsym(l,"OH_NativeWindow_" #n);
  S(opt,NativeWindowHandleOpt) S(request,NativeWindowRequestBuffer) S(flush,NativeWindowFlushBuffer) S(abort,NativeWindowAbortBuffer) S(handle,GetBufferHandleFromNative) S(unref,NativeObjectUnreference) S(ref,NativeObjectReference) S(read,ReadFromParcel) return N.read&&N.opt&&N.request&&N.flush&&N.abort&&N.handle&&N.unref&&N.ref; }
enum { W_SIZE=0, W_FORMAT=3, W_USAGE=5, W_TIMEOUT=10, W_TIME=16 }; static i64_ ns(){ timespec t; clock_gettime(CLOCK_MONOTONIC,&t); return t.tv_sec*1000000000ll+t.tv_nsec; }

// ---- AF_VSOCK MCAM host transport (port 5006) ----
static uint32_t cam_vsock_port(){
  const char*e=getenv("MACMONY_CAM_VSOCK_PORT");
  if(e&&e[0]){ unsigned long v=strtoul(e,nullptr,10); if(v>0&&v<=0xFFFFFFFFul)return (uint32_t)v; }
  return kMacmonyCamDefaultPort;
}
static int cam_connect(int timeout_sec){
  int s=socket(AF_VSOCK,SOCK_STREAM|SOCK_CLOEXEC,0);
  if(s<0)return -1;
  if(timeout_sec>0){
    timeval tv={timeout_sec,0};
    setsockopt(s,SOL_SOCKET,SO_RCVTIMEO,&tv,sizeof tv);
    setsockopt(s,SOL_SOCKET,SO_SNDTIMEO,&tv,sizeof tv);
  }
  sockaddr_vm sa; memset(&sa,0,sizeof sa);
  sa.svm_family=AF_VSOCK;
  sa.svm_cid=VMADDR_CID_HOST;
  sa.svm_port=cam_vsock_port();
  if(connect(s,(sockaddr*)&sa,sizeof sa)<0){ close(s); return -1; }
  return s;
}

static CamInfo cams[kMacmonyCamMaxDevices]; static int ncam; static Lock caml;
static float far(const CamInfo&c){ return c.front?c.zmax:c.zmax*4>10?10:c.zmax*4; }

static void populate_cam_info(CamInfo&dst,const MacmonyCamInfo&src){
  memset(&dst,0,sizeof dst);
  dst.id=(int)src.id;
  dst.front=(src.facing==MCAM_FACING_FRONT)?1:0;
  dst.turn=(int)src.rotation_deg;
  dst.flash=0;
  dst.evmin=-6; dst.evmax=6; dst.evstep=0.5f;
  dst.zmin=1.0f; dst.zmax=4.0f; dst.focal=3.5f;
  int mw=(int)(src.max_w?src.max_w:1280u),mh=(int)(src.max_h?src.max_h:720u);
  dst.w=mw; dst.h=mh;
  static const int cand[][2]={{1920,1080},{1440,1080},{1280,960},{1280,720},{960,720},{640,480}};
  dst.size[dst.nsize][0]=mw; dst.size[dst.nsize][1]=mh; dst.nsize++;
  for(auto&c:cand){
    if(dst.nsize>=24)break;
    if(c[0]==mw&&c[1]==mh)continue;
    if(c[0]<=mw&&c[1]<=mh){ dst.size[dst.nsize][0]=c[0]; dst.size[dst.nsize][1]=c[1]; dst.nsize++; }
  }
  dst.shot[0][0]=mw; dst.shot[0][1]=mh; dst.nshot=1;
  if((mw!=1280||mh!=720)&&1280<=mw&&720<=mh){ dst.shot[dst.nshot][0]=1280; dst.shot[dst.nshot][1]=720; dst.nshot++; }
}

static bool cam_is_open();
static void list(bool force=false){
  caml.lock();
  if(force||!ncam){
    int s=cam_connect(3);
    int found=0;
    if(s>=0){
      if(mcam_send_msg(s,MCAM_LIST_REQ,0,1,nullptr,0)){
        MacmonyCamHeader hdr;
        if(mcam_recv_all(s,&hdr,sizeof hdr)&&mcam_validate_header(&hdr)&&hdr.type==MCAM_LIST_RESP){
          uint32_t count=hdr.payload_len/(uint32_t)sizeof(MacmonyCamInfo);
          if(count>kMacmonyCamMaxDevices)count=kMacmonyCamMaxDevices;
          MacmonyCamInfo raw[kMacmonyCamMaxDevices];
          if(count==0||mcam_recv_all(s,raw,count*sizeof(MacmonyCamInfo))){
            for(uint32_t i=0;i<count;i++)populate_cam_info(cams[i],raw[i]);
            found=(int)count;
          }
        }
      }
      close(s);
    }
    if(found>0||!cam_is_open())ncam=found;
    LOG(4,"MACMONY_CAM_LIST count=%{public}d port=%{public}u",ncam,(unsigned)cam_vsock_port());
    for(int i=0;i<ncam;i++)LOG(4,"camera %{public}d: %{public}s, %{public}dx%{public}d, turned %{public}d",cams[i].id,cams[i].front?"front":"back",cams[i].w,cams[i].h,cams[i].turn);
  }
  caml.unlock();
}
static CamInfo*cam_named(const char*n){ if(!n||strncmp(n,"lcam00",6))return nullptr; int i=n[6]-'1'; return i>=0&&i<ncam?&cams[i]:nullptr; }
static void cam_name(int i,char*n){ strcpy(n,"lcam001"); n[6]=(char)('1'+i); }

// ---- what a camera can do (camera_device_ability_items.h) ----
struct Meta { u8 b[24576]; u32 n=12,items=0; void put(const void*p,u32 k){ if(n+k<=sizeof b)memcpy(b+n,p,k),n+=k; }
  void add(u32 tag,u32 type,const void*p,u32 count){ static const u8 z[]={1,4,4,4,8,8,8}; u32 h[4]={items,tag,type,count}; put(h,16); put(p,count*z[type]); items++; } // type: 0 byte, 1 int, 2 unsigned, 3 float, 4 long, 5 double, 6 fraction
  template<class...A> void bytes(u32 tag,A...a){ u8 v[]={(u8)a...}; add(tag,0,v,sizeof v); } template<class...A> void ints(u32 tag,A...a){ int v[]={(int)a...}; add(tag,1,v,sizeof v/4); } template<class...A> void floats(u32 tag,A...a){ float v[]={(float)a...}; add(tag,3,v,sizeof v/4); }
  void end(){ u32 h[3]={items,items+16,n+1024}; memcpy(b,h,12); } };
enum { T_POSITION=0,T_TYPE=1,T_CONNECTION=2,T_FPS=4,T_FLASH=5,T_PRELAUNCH=7,T_MODES=9,T_ORIENTATION=0x20002,T_MUTE=0x20003,T_ACTIVE=0x30000,T_EV_RANGE=0x10000012,T_EV_STEP=0x10000013,T_CTL_EV_RANGE=0x10000014,T_CTL_EV_STEP=0x10000015,T_EXPOSURE=0x10010002,T_METER=0x10010004,T_FOCUS=0x10020002,T_FOCAL=0x10020004,T_FLASHES=0x10040002,T_ZOOM=0x10050000,T_BASIC=0x30000000,T_STAB=0x30030000,T_MIRROR=0x10000018,
  S_EV=0x10000001,S_EXPOSURE=0x10010003,S_FOCUS=0x10020003,S_AF=0x10000008,S_AE=0x10000004,S_FLASH=0x10040003,S_ZOOM=0x10050001,S_FPS=0x10000006,S_TURN=0x30020003,S_QUALITY=0x30020004, R_FOCUS=0x1000001a,R_EXPOSURE=0x1000001d };
enum { MODES=8 }; static const u8 modes[MODES]={0,1,2,3,4,7,11,12};
static void ability(const CamInfo&c,Meta&m){ m.bytes(T_POSITION,c.front?0:1); m.bytes(T_TYPE,5); m.bytes(T_CONNECTION,0); m.ints(T_FPS,15,30,30,30); m.bytes(T_FLASH,c.flash?1:0); m.add(T_MODES,0,modes,MODES); m.ints(T_ORIENTATION,c.turn); m.bytes(T_MUTE,0); m.ints(T_ACTIVE,0,0,c.w,c.h);
  m.ints(T_EV_RANGE,c.evmin,c.evmax); { int r[2]={(int)(c.evstep*60+.5f),60}; m.add(T_EV_STEP,6,r,1); } m.bytes(T_EXPOSURE,1,2,3); m.bytes(T_METER,1,2); m.bytes(T_FOCUS,1,2,3); m.floats(T_FOCAL,c.focal); if(c.flash)m.bytes(T_FLASHES,0,1,2,3); else m.bytes(T_FLASHES,0); m.floats(T_ZOOM,c.zmin,far(c)); m.bytes(T_STAB,0); m.bytes(T_MIRROR,0);
  int v[(24+12)*3],n=0; for(int i=0;i<c.nsize;i++){ v[n++]=3; v[n++]=c.size[i][0]; v[n++]=c.size[i][1]; } for(int i=0;i<c.nshot;i++){ v[n++]=5; v[n++]=c.shot[i][0]; v[n++]=c.shot[i][1]; } m.add(T_BASIC,1,v,(u32)n); m.ints(0x30000001,3,5); m.bytes(0x30000003,1); m.bytes(0x30000006,1,1,3,1); m.floats(S_ZOOM,1);
  m.ints(0xe, 0,0x230201,-1,-1, 1,0x230201,-1,-1, 2,0x410101,0x440504,-1,-1, 3,0x230201,-1,-1, 4,0x230201,-1,-1, 7,0x410101,-1,-1, 11,0x230201,-1,-1, 12,0x410101,0x440504,-1,-1);
  static const int see[][2]={{1440,1080},{1920,1080},{1280,960},{1280,720},{1080,1080},{720,720},{960,720},{640,480}},film[][2]={{1920,1080},{1280,720},{1440,1080},{640,480}},shot[][2]={{1920,1080},{1280,960},{1280,720},{640,480}};
  int*x=(int*)malloc(65536),k=0; auto one=[&](int f,const int*s,int lo){ int q[7]={f,s[0],s[1],30,lo,30,-1}; memcpy(x+k,q,sizeof q); k+=7; };
  int zoom[3*MODES]; for(int i=0;i<MODES;i++){ int mode=modes[i]; zoom[3*i]=mode; zoom[3*i+1]=(int)(c.zmin*100+.5f); zoom[3*i+2]=(int)(far(c)*100+.5f); x[k++]=mode; x[k++]=0; for(auto&s:see)one(3,s,15); x[k++]=-1; x[k++]=1; for(auto&s:film)one(3,s,30); x[k++]=-1; x[k++]=2; for(auto&s:shot)one(5,s,1); for(auto&s:shot)one(3,s,1); x[k++]=-1; x[k++]=-1; } m.add(0x30000002,1,x,(u32)k); m.add(0x10050004,1,zoom,3*MODES); free(x); m.end(); }

// ---- calls back to the camera service ----
static const char*D_HOSTCB="ohos.hdi.camera.v1_0.ICameraHostCallback",*D_HOSTCB2="ohos.hdi.camera.v1_2.ICameraHostCallback",*D_DEVCB="ohos.hdi.camera.v1_0.ICameraDeviceCallback",*D_OPCB="ohos.hdi.camera.v1_0.IStreamOperatorCallback",*D_OPCB3="ohos.hdi.camera.v1_3.IStreamOperatorCallback"; static pthread_mutex_t names=PTHREAD_MUTEX_INITIALIZER;
struct Call { Sbuf*b; Remote*r; Call(Remote*to,const char*as=nullptr,const char*back=nullptr):b(nullptr),r(to){ if(!r||!(b=HdfSbufTypedObtain(1)))return; pthread_mutex_lock(&names); if(as)HdfRemoteServiceSetInterfaceDesc(r,as); HdfRemoteServiceWriteInterfaceToken(r,b); if(as)HdfRemoteServiceSetInterfaceDesc(r,back); pthread_mutex_unlock(&names); } void send(int code){ if(b){ if(int e=r->calls->async(r,code,b,nullptr))LOG(5,"callback %{public}d: %{public}d",code,e); HdfSbufRecycle(b); b=nullptr; } } };
struct Peer { Remote*r=nullptr; void take(Sbuf*d,const char*desc){ if(r)HdfRemoteServiceRecycle(r); r=HdfSbufReadRemoteService(d); if(r)HdfRemoteServiceSetInterfaceDesc(r,desc); } };

// ---- one open camera ----
struct Map { u64 ino; u8*p; size_t n; u32 age; };
struct Stream { bool used; int id,w,h,fmt,intent,enc,cap,frames,space; bool still; Win*win; Map map[8]; };
struct Shot { int cap,stream; u32 id; bool shutter; int turn; };
struct Cam {
  CamInfo*c=nullptr; int s=-1;
  Stream st[6]={},small={},exif={}; Shot shot[4]={};
  int nshot=0,w=0,h=0,req_w=0,req_h=0,sw=0,sh=0;
  u32 shots=0,age=0; uint64_t tx_seq=0;
  bool open=false,started=false,end=false,eof=false;
  Peer dev,op;
  pthread_mutex_t l=PTHREAD_MUTEX_INITIALIZER;
  pthread_mutex_t txl=PTHREAD_MUTEX_INITIALIZER;
  pthread_t pump;
  float zoom=1,z0=1,z1=1; i64_ zt=0,zn=0; bool bars=false;
};
static Cam K; static pthread_mutex_t kl=PTHREAD_MUTEX_INITIALIZER;
static bool cam_is_open(){ return __atomic_load_n(&K.open,__ATOMIC_ACQUIRE); }
struct Hold { pthread_mutex_t*m; Hold(pthread_mutex_t&x):m(&x){ pthread_mutex_lock(m); } ~Hold(){ pthread_mutex_unlock(m); } };

static bool mcam_tx(uint16_t type,uint32_t flags,const void*payload,uint32_t len){
  Hold h(K.txl);
  if(K.s<0)return false;
  return mcam_send_msg(K.s,type,flags,++K.tx_seq,payload,len)!=0;
}

static void sync_fd(int fd,u64 f){ ioctl(fd,0x40086200,&f); } // DMA_BUF_IOCTL_SYNC
static u8*mapped(Stream&t,BufferHandle*h){ struct stat q; if(fstat(h->fd,&q))return nullptr; Map*o=&t.map[0]; for(auto&m:t.map){ if(m.p&&m.ino==q.st_ino&&m.n==(size_t)h->size){ m.age=++K.age; return m.p; } if(m.age<o->age)o=&m; } if(o->p)munmap(o->p,o->n); void*p=mmap(nullptr,(size_t)h->size,PROT_READ|PROT_WRITE,MAP_SHARED,h->fd,0); if(p==MAP_FAILED){ o->p=nullptr; o->age=0; LOG(6,"a buffer cannot be mapped: %{public}d",errno); return nullptr; } *o={q.st_ino,(u8*)p,(size_t)h->size,++K.age}; return o->p; }
static void unmap(Stream&t){ for(auto&m:t.map){ if(m.p)munmap(m.p,m.n); m={}; } }
struct Src { const u8*y,*c; int w,h,stride; bool nv12; };
static u8 clip(int v){ return (u8)(v<0?0:v>255?255:v); }

// Scale/crop source NV12 (nv12=true: U first, V second) or NV21 (nv12=false: V first, U second)
// into HarmonyOS buffer (fmt=24 NV12, fmt=25 NV21, or RGBA).
static void picture(const Src&s,int dst_stride,int dst_rows,u8*o,int fmt,int w,int ht,float more=1,int from=0,int to=1<<30){
  if(to>ht)to=ht;
  int cw=s.w,ch=s.h;
  if((i64_)cw*ht>(i64_)ch*w)cw=(int)((i64_)ch*w/ht)&~1; else ch=(int)((i64_)cw*ht/w)&~1;
  if(more>1.001f){ cw=(int)((float)cw/more)&~1; ch=(int)((float)ch/more)&~1; if(cw<32)cw=32; if(ch<24)ch=24; }
  int x0=(s.w-cw)/2&~1,y0=(s.h-ch)/2&~1;
  int st=dst_stride; bool same=cw==w&&ch==ht; u8*oc=o+(size_t)st*dst_rows;
  if(fmt!=24&&fmt!=25){
    for(int y=from;y<to;y++){
      int sy=y0+(int)((i64_)y*ch/ht);
      const u8*Y=s.y+(size_t)sy*s.stride,*C=s.c+(size_t)(sy/2)*s.stride;
      u8*d=o+(size_t)y*st;
      for(int x=0;x<w;x++){
        int sx=x0+(int)((i64_)x*cw/w);
        int l=(Y[sx]-16)*298;
        int c0=C[sx&~1]-128,c1=C[sx|1]-128;
        int u=s.nv12?c0:c1,v=s.nv12?c1:c0;
        d[4*x]=clip((l+459*v+128)>>8);
        d[4*x+1]=clip((l-55*u-136*v+128)>>8);
        d[4*x+2]=clip((l+541*u+128)>>8);
        d[4*x+3]=255;
      }
    }
    return;
  }
  static __thread int*mx; static __thread int mw;
  if(same)for(int y=from;y<to;y++)memcpy(o+(size_t)y*st,s.y+(size_t)(y0+y)*s.stride+x0,(size_t)w);
  else {
    if(mw<w){ mx=(int*)realloc(mx,(size_t)w*4); mw=w; }
    for(int x=0;x<w;x++)mx[x]=(int)(((i64_)x*cw*256+cw*128)/w)-128;
    for(int y=from;y<to;y++){
      int f=(int)(((i64_)y*ch*256+ch*128)/ht)-128; if(f<0)f=0;
      int a=f>>8,b=a+1<ch?a+1:a,fy=f&255;
      const u8*A=s.y+(size_t)(y0+a)*s.stride+x0,*B=s.y+(size_t)(y0+b)*s.stride+x0;
      u8*d=o+(size_t)y*st;
      for(int x=0;x<w;x++){
        int q=mx[x]<0?0:mx[x],i=q>>8,j=i+1<cw?i+1:i,fx=q&255;
        int t=A[i]*(256-fx)+A[j]*fx,u=B[i]*(256-fx)+B[j]*fx;
        d[x]=(u8)((t*(256-fy)+u*fy+32768)>>16);
      }
    }
  }
  // dst_nv12 = (fmt == 24); swap UV iff dst_nv12 != s.nv12
  int swap_uv=((fmt==24)?1:0)^(s.nv12?1:0);
  for(int y=from/2;y<to/2;y++){
    const u8*C=s.c+(size_t)((y0+(same?y*2:(int)((i64_)y*2*ch/ht)))/2)*s.stride+x0;
    u8*d=oc+(size_t)y*st;
    if(same&&!swap_uv){ memcpy(d,C,(size_t)w); continue; }
    if(same){ for(int x=0;x<w;x+=2){ d[x]=C[x+1]; d[x+1]=C[x]; } continue; }
    int hh=ch/2,hw=cw/2,f=(int)(((i64_)y*hh*256+hh*128)/(ht/2))-128; if(f<0)f=0;
    int a=f>>8,b=a+1<hh?a+1:a,fy=f&255;
    const u8*A=s.c+(size_t)(y0/2+a)*s.stride+x0,*B=s.c+(size_t)(y0/2+b)*s.stride+x0;
    for(int x=0;x<w/2;x++){
      int q=mx[x]<0?0:mx[x],i=q>>8,j=i+1<hw?i+1:i,fx=q&255;
      for(int k=0;k<2;k++){
        int t=A[2*i+k]*(256-fx)+A[2*j+k]*fx,u=B[2*i+k]*(256-fx)+B[2*j+k]*fx;
        d[2*x+(k^swap_uv)]=(u8)((t*(256-fy)+u*fy+32768)>>16);
      }
    }
  }
}

struct Sp { void*p; ~Sp(){} Sp(const Sp&)=delete; }; struct Str { u8 b[24]; };
static void note(WBuf*b,const char*key,i64_ v,bool wide){ static Sp(*get)(const void*); static int(*set)(void*,const Str&,int),(*set8)(void*,const Str&,i64_); static void(*dec)(void*,const void*); if(!get){ void*l=dlopen("libsurface.z.so",RTLD_NOW),*u=dlopen("libutils.z.so",RTLD_NOW); if(!l||!u)return; *(void**)&set=dlsym(l,"_ZN4OHOS19BufferExtraDataImpl8ExtraSetERKNSt3__h12basic_stringIcNS1_11char_traitsIcEENS1_9allocatorIcEEEEi"); *(void**)&set8=dlsym(l,"_ZN4OHOS19BufferExtraDataImpl8ExtraSetERKNSt3__h12basic_stringIcNS1_11char_traitsIcEENS1_9allocatorIcEEEEl"); *(void**)&dec=dlsym(u,"_ZN4OHOS7RefBase12DecStrongRefEPKv"); *(void**)&get=dlsym(l,"_ZNK4OHOS17SurfaceBufferImpl12GetExtraDataEv"); }
  if(!get||!set||!set8){ LOG(6,"no way to tell a photo's length"); return; } void*sb=*(void**)((u8*)b+0x18); if(!sb)return; Str k; memset(&k,0,sizeof k); size_t n=strlen(key); k.b[0]=(u8)(n<<1); memcpy(k.b+1,key,n); alignas(Sp) Sp e=get(sb); if(!e.p){ LOG(6,"a buffer without extra data"); return; } int r=wide?set8(e.p,k,v):set(e.p,k,(int)v); if(r)LOG(5,"%{public}s: %{public}d",key,r); if(dec)dec(e.p,&e); }
static WBuf*ask(Stream&t,int w,int h,int fmt,BufferHandle*&bh,u8*&p,i64_ time){ N.opt(t.win,W_TIME,(u64)time); N.opt(t.win,W_SIZE,w,h); N.opt(t.win,W_FORMAT,fmt); N.opt(t.win,W_USAGE,(u64)(1|2|8|1<<9|1<<16)); N.opt(t.win,W_TIMEOUT,0); WBuf*b=nullptr; int f=-1; if(int e=N.request(t.win,&b,&f)){ static u32 told; if(told++<5)LOG(5,"stream %{public}d has no free buffer: %{public}d",t.id,e); return nullptr; } if(f>=0){ pollfd q={f,POLLIN,0}; poll(&q,1,100); close(f); } bh=N.handle(b); p=bh?mapped(t,bh):nullptr; if(!p){ N.abort(t.win,b); return nullptr; } sync_fd(bh->fd,2); return b; }
static void give(Stream&t,WBuf*b,BufferHandle*bh,i64_ time){ sync_fd(bh->fd,2|4); N.opt(t.win,W_TIME,(u64)time); Region r={nullptr,0}; if(int e=N.flush(t.win,b,-1,r))LOG(5,"stream %{public}d: flush %{public}d",t.id,e); }
static void results(bool focus){ if(!K.dev.r)return; Meta*m=new Meta; m->bytes(R_FOCUS,focus?1:0); m->bytes(R_EXPOSURE,1); m->end(); Call q(K.dev.r); if(q.b){ HdfSbufWriteUint64(q.b,(u64)ns()); HdfSbufWriteUint32(q.b,m->n); HdfSbufWriteUnpadBuffer(q.b,m->b,m->n); q.send(2); } delete m; }
static void started(int cap,const int*ids,u32 n){ Call q(K.op.r); if(q.b){ HdfSbufWriteInt32(q.b,cap); HdfSbufWriteUint32(q.b,n); HdfSbufWriteUnpadBuffer(q.b,(const u8*)ids,4*n); q.send(1); } }
static void ended(int cap,const int*pairs,u32 n){ Call q(K.op.r); if(q.b){ HdfSbufWriteInt32(q.b,cap); HdfSbufWriteUint32(q.b,n); for(u32 i=0;i<n;i++)HdfSbufWriteUnpadBuffer(q.b,(const u8*)(pairs+2*i),8); q.send(2); } }
static void failed(int cap,int stream){ Call q(K.op.r); if(q.b){ int v[2]={stream,1}; HdfSbufWriteInt32(q.b,cap); HdfSbufWriteUint32(q.b,1); HdfSbufWriteUnpadBuffer(q.b,(const u8*)v,8); q.send(3); } }
static void sign(int code,int cap,int stream,i64_ t){ Call q(K.op.r,D_OPCB3,D_OPCB); if(q.b){ HdfSbufWriteInt32(q.b,cap); HdfSbufWriteUint32(q.b,1); HdfSbufWriteUnpadBuffer(q.b,(const u8*)&stream,4); HdfSbufWriteUint64(q.b,(u64)t); q.send(code); } }
static void shutter(int cap,int stream,i64_ t){ Call q(K.op.r); if(q.b){ HdfSbufWriteInt32(q.b,cap); HdfSbufWriteUint32(q.b,1); HdfSbufWriteUnpadBuffer(q.b,(const u8*)&stream,4); HdfSbufWriteUint64(q.b,(u64)t); q.send(4); } }
static Stream*stream(int id){ for(auto&t:K.st)if(t.used&&t.id==id)return &t; return nullptr; }
static void walk();
static float closer(){ return K.zoom>1.001f?K.zoom:1.0f; }
static void whole(u8*o,int st,int rows,int fmt,int w,int h){ u8*oc=o+(size_t)st*rows; int vi=fmt==25?0:1; for(int y=0;y<h;y+=2){ u8*C=oc+(size_t)(y/2)*st,*A=o+(size_t)y*st,*B=A+st; for(int x=0;x<w;x+=2){ int r=C[x+vi]-128,b=C[x+(vi^1)]-128,add=3657*r+1895*b+8192; auto l=[&](u8&p){ p=clip(((p-16)*19077+add)>>14); }; l(A[x]); l(A[x+1]); l(B[x]); l(B[x+1]); C[x+vi]=clip((18342*r-1351*b+(128<<14)+8192)>>14); C[x+(vi^1)]=clip((18462*b-2064*r+(128<<14)+8192)>>14); } } }

typedef unsigned short u16; static u16*table10; static void table_make(){ if(table10)return; auto*t=(u16*)malloc(33*33*256*3*2); if(!t)return; float lin[1025]; for(int i=0;i<=1024;i++)lin[i]=powf((float)i/1024,2.4f)*.203f;
  auto hlg=[](float e){ return e<=1.f/12?sqrtf(3*(e<0?0:e)):.17883277f*logf(12*e-.28466892f)+.55991073f; }; for(int V=0;V<33;V++)for(int U=0;U<33;U++)for(int Y=0;Y<256;Y++){ float y=(float)(Y-16)/219,v=(float)(V*8-128)/224,u=(float)(U*8-128)/224; float c[3]={y+1.5748f*v,y-.1873f*u-.4681f*v,y+1.8556f*u}; for(float&x:c){ int i=(int)(x*1024+.5f); x=lin[i<0?0:i>1024?1024:i]; }
    float R=.6274f*c[0]+.3293f*c[1]+.0433f*c[2],G=.0691f*c[0]+.9195f*c[1]+.0114f*c[2],B=.0164f*c[0]+.0880f*c[1]+.8956f*c[2],l=.2627f*R+.6780f*G+.0593f*B,k=l>1e-6f?powf(l,-1.f/6):0; R=hlg(R*k); G=hlg(G*k); B=hlg(B*k); float n=.2627f*R+.6780f*G+.0593f*B; auto put=[](float x){ int i=(int)(x+.5f); return (u16)(i<4?4:i>1019?1019:i); }; u16*o=t+(((size_t)V*33+(size_t)U)*256+(size_t)Y)*3; o[0]=put(876*n+64); o[1]=put(896*(B-n)/1.8814f+512); o[2]=put(896*(R-n)/1.4746f+512); }
  __atomic_store_n(&table10,t,__ATOMIC_RELEASE); }
static void deep(const u8*s,u8*o,int st,int rows,int fmt,int w,int h,int from=0,int to=1<<30){ if(to>h)to=h; const u16*t=__atomic_load_n(&table10,__ATOMIC_ACQUIRE); if(!t)return; const u8*sc=s+(size_t)w*h; u8*oc=o+(size_t)st*rows; int vi=fmt==36?0:1; for(int y=from;y+1<to;y+=2){ const u8*a=s+(size_t)w*y,*b=a+w,*c=sc+(size_t)w*(y/2); u16*A=(u16*)(o+(size_t)st*y),*B=(u16*)(o+(size_t)st*(y+1)),*C=(u16*)(oc+(size_t)st*(y/2));
    for(int x=0;x+1<w;x+=2){ u32 V=c[x],U=c[x+1],fv=V&7,fu=U&7,w3=fv*fu,w2=fv*8-w3,w1=fu*8-w3,w0=64-w1-w2-w3; const u16*n0=t+((V>>3)*33+(U>>3))*768,*n1=n0+768,*n2=n0+33*768,*n3=n2+768; auto g=[&](u32 i){ return n0[i]*w0+n1[i]*w1+n2[i]*w2+n3[i]*w3; }; A[x]=(u16)(g(a[x]*3u)&0xffc0); A[x+1]=(u16)(g(a[x+1]*3u)&0xffc0); B[x]=(u16)(g(b[x]*3u)&0xffc0); B[x+1]=(u16)(g(b[x+1]*3u)&0xffc0); u32 m=(a[x]+a[x+1]+b[x]+b[x+1]+2u)/4*3; C[x+(vi^1)]=(u16)(g(m+1)&0xffc0); C[x+vi]=(u16)(g(m+2)&0xffc0); } } }

struct Team { pthread_mutex_t l=PTHREAD_MUTEX_INITIALIZER; pthread_cond_t go=PTHREAD_COND_INITIALIZER,done=PTHREAD_COND_INITIALIZER; void(*f)(void*,int,int)=nullptr; void*p=nullptr; int h=0,left=0,n=0; u32 round=0; }; static Team T; enum { HANDS=4 };
static void band(int i,int h,int&a,int&b){ a=(int)((i64_)h*i/T.n)&~1; b=i==T.n-1?h:(int)((i64_)h*(i+1)/T.n)&~1; }
static void*hand(void*n){ u32 seen=0; for(;;){ pthread_mutex_lock(&T.l); while(T.round==seen)pthread_cond_wait(&T.go,&T.l); seen=T.round; auto f=T.f; void*p=T.p; int h=T.h; pthread_mutex_unlock(&T.l); int a,b; band((int)(size_t)n,h,a,b); f(p,a,b); pthread_mutex_lock(&T.l); if(!--T.left)pthread_cond_signal(&T.done); pthread_mutex_unlock(&T.l); } return nullptr; }
static void share(int h,void(*f)(void*,int,int),void*p){ if(!T.n){ int n=1; for(;n<HANDS;n++){ pthread_t t; if(pthread_create(&t,nullptr,hand,(void*)(size_t)n))break; pthread_detach(t); } T.n=n; } pthread_mutex_lock(&T.l); T.f=f; T.p=p; T.h=h; T.left=T.n-1; T.round++; pthread_cond_broadcast(&T.go); pthread_mutex_unlock(&T.l); int a,b; band(0,h,a,b); f(p,a,b); pthread_mutex_lock(&T.l); while(T.left)pthread_cond_wait(&T.done,&T.l); pthread_mutex_unlock(&T.l); }
static void colours(WBuf*b,int space){ static int(*set)(void*const&,const int&); if(!set)if(void*l=dlopen("libsurface.z.so",RTLD_NOW))*(void**)&set=dlsym(l,"_ZN4OHOS14MetadataHelper17SetColorSpaceTypeERNS_4sptrINS_13SurfaceBufferEEERKNS_3HDI7Display7Graphic6Common4V1_017CM_ColorSpaceTypeE"); void*sb=*(void**)((u8*)b+0x18); int e=set&&sb?set(sb,space?space:0x230201):-1; if(e)LOG(5,"colours %{public}x: %{public}d",space,e); }
static void labels(WBuf*b,int cap,int size,int w,int h,int st){ note(b,"dataSize",size,false); note(b,"captureId",cap,false); note(b,"burstSequenceId",-1,false); note(b,"imageCount",K.exif.used?2:1,false); note(b,"imageId",ns()/1000,true); if(w){ note(b,"dataWidth",w,false); note(b,"dataHeight",h,false); if(st)note(b,"dataStride",st,false); } }
static void ahead(const Src&s,int cap,int id,int turn,i64_ time,float zoom){ Stream&t=K.small; if(!t.used||!t.win||t.id!=id)return; BufferHandle*bh; u8*o; if(WBuf*b=ask(t,t.w,t.h,t.fmt,bh,o,time)){ picture(s,bh->stride,bh->height,o,t.fmt,t.w,t.h,zoom); whole(o,bh->stride,bh->height,t.fmt,t.w,t.h); colours(b,0x230201); labels(b,cap,bh->size,t.w,t.h,bh->stride); note(b,"dataRotation",turn,false); give(t,b,bh,time); LOG(4,"photo %{public}d: small picture %{public}dx%{public}d, rows of %{public}d",cap,t.w,t.h,bh->stride); } }
static void facts(int cap,int id,int turn,i64_ time){ Stream&t=K.exif; if(!t.used||!t.win||t.id!=id)return; BufferHandle*bh; u8*o; if(WBuf*b=ask(t,64,64,12,bh,o,time)){ const u8 up=turn==90?6:turn==180?3:turn==270?8:1,x[]={'E','x','i','f',0,0,'M','M',0,42,0,0,0,8,0,1,0x01,0x12,0,3,0,0,0,1,0,up,0,0,0,0,0,0}; memcpy(o,x,sizeof x); labels(b,cap,sizeof x,0,0,0); give(t,b,bh,time); LOG(4,"photo %{public}d: turned %{public}d",cap,turn); } }
static const u8*bars(int w,int h,int st){ static u8*b; static const u8 rgb[12][3]={{255,255,255},{200,200,200},{128,128,128},{64,64,64},{0,0,0},{200,40,40},{40,160,60},{40,70,200},{220,210,40},{40,190,200},{190,50,180},{210,160,135}}; b=(u8*)realloc(b,(size_t)st*h*3/2); for(int y=0;y<h;y++)for(int x=0;x<w;x++){ const u8*c=rgb[x*12/w]; float Y=.2126f*c[0]+.7152f*c[1]+.0722f*c[2]; b[(size_t)y*st+x]=(u8)(16.5f+Y*219/255); if(!((x|y)&1)){ u8*q=b+(size_t)st*h+(size_t)(y/2)*st+x; q[0]=(u8)(128.5f+(c[0]-Y)/1.5748f*224/255); q[1]=(u8)(128.5f+(c[2]-Y)/1.8556f*224/255); } } return b; }

static void deliver_frame(const Src&s,i64_ time){
  i64_ t0=ns();
  static u32 made; static i64_ took;
  for(auto&t:K.st){
    if(!t.used||!t.win||t.cap<0||t.still)continue;
    BufferHandle*bh; u8*o;
    if(WBuf*b=ask(t,t.w,t.h,t.fmt,bh,o,time)){
      const float z=closer();
      if(t.fmt==35||t.fmt==36){
        static u8*mid; static size_t room; size_t need=(size_t)t.w*t.h*3/2;
        if(room<need){ free(mid); mid=(u8*)malloc(need); room=mid?need:0; }
        if(mid){
          struct Job { const Src*s; BufferHandle*bh; u8*mid,*o; Stream*t; float z; } j={&s,bh,mid,o,&t,z};
          share(t.h,[](void*v,int a,int b){
            auto&j=*(Job*)v;
            picture(*j.s,j.t->w,j.t->h,j.mid,25,j.t->w,j.t->h,j.z,a,b);
            deep(j.mid,j.o,j.bh->stride,j.bh->height,j.t->fmt,j.t->w,j.t->h,a,b);
          },&j);
        }
        colours(b,t.space);
      } else {
        struct Job { const Src*s; BufferHandle*bh; u8*o; Stream*t; float z; } j={&s,bh,o,&t,z};
        share(t.h,[](void*v,int a,int b){
          auto&j=*(Job*)v;
          picture(*j.s,j.bh->stride,j.bh->height,j.o,j.t->fmt,j.t->w,j.t->h,j.z,a,b);
        },&j);
      }
      if(t.intent==1)note(b,"timeStamp",time,true);
      give(t,b,bh,time);
      if(!t.frames++){
        LOG(4,"MACMONY_CAM_FIRST_FRAME stream=%{public}d %{public}dx%{public}d src=%{public}dx%{public}d stride=%{public}d nv12=%{public}d",
            t.id,t.w,t.h,s.w,s.h,s.stride,s.nv12?1:0);
      }
    }
  }
  took+=ns()-t0;
  if(++made%300==0){ LOG(4,"300 frames: %{public}d us each",(int)(took/300000)); took=0; }
}

static void deliver_shot(const MacmonyCamShotResp&sr,const u8*data,uint32_t data_len,const Src*last_src){
  i64_ t=ns();
  for(int x=0;x<K.nshot;x++){
    if(K.shot[x].id!=sr.shot_id)continue;
    Shot q=K.shot[x];
    K.shot[x]=K.shot[--K.nshot];
    if(q.shutter){ shutter(q.cap,q.stream,t); sign(7,q.cap,q.stream,t); }
    Stream*st=stream(q.stream);
    bool ok=false;
    if(st&&st->win&&sr.status==0&&data_len>0){
      if(sr.fmt==MCAM_PIXFMT_JPEG&&st->enc==3){
        if(last_src)ahead(*last_src,q.cap,q.stream,q.turn,t,closer());
        BufferHandle*bh; u8*o;
        if(WBuf*b=ask(*st,st->w,st->h,12,bh,o,t)){
          if((int)data_len<=bh->size){
            memcpy(o,data,data_len);
            labels(b,q.cap,(int)data_len,(int)sr.w,(int)sr.h,0);
            note(b,"deferredImageFormat",1,false);
            give(*st,b,bh,t);
            ok=true;
          } else {
            N.abort(st->win,b);
          }
        }
      } else if((sr.fmt==MCAM_PIXFMT_NV12||sr.fmt==MCAM_PIXFMT_NV21)&&st->enc!=3){
        uint32_t stride=sr.stride?sr.stride:sr.w;
        uint64_t need=mcam_frame_pixel_bytes(sr.w,sr.h,stride);
        if(need>0&&data_len>=need){
          Src s={data,data+(size_t)stride*sr.h,(int)sr.w,(int)sr.h,(int)stride,sr.fmt==MCAM_PIXFMT_NV12};
          ahead(s,q.cap,q.stream,q.turn,t,closer());
          facts(q.cap,q.stream,q.turn,t);
          BufferHandle*bh; u8*o;
          if(WBuf*b=ask(*st,st->w,st->h,st->fmt,bh,o,t)){
            picture(s,bh->stride,bh->height,o,st->fmt,st->w,st->h,closer());
            whole(o,bh->stride,bh->height,st->fmt,st->w,st->h);
            colours(b,0x230201);
            labels(b,q.cap,bh->size,st->w,st->h,0);
            give(*st,b,bh,t);
            ok=true;
          }
        }
      }
    }
    LOG(4,"MACMONY_CAM_SHOT cap=%{public}d id=%{public}u bytes=%{public}u fmt=%{public}u ok=%{public}d",
        q.cap,sr.shot_id,data_len,sr.fmt,ok?1:0);
    if(ok){ int v[2]={q.stream,1}; ended(q.cap,v,1); } else failed(q.cap,q.stream);
    sign(6,q.cap,q.stream,t);
    break;
  }
}

static void*pump(void*){
  int fd=K.s;
  u8*buf=nullptr; size_t cap=0;
  u8*shot_buf=nullptr; size_t shot_cap=0;
  Src last_src={}; bool have_last=false;
  uint64_t host_ts_base=0; i64_ guest_ts_base=0; uint64_t host_ts_prev=0;
  for(;;){
    if(__atomic_load_n(&K.end,__ATOMIC_ACQUIRE))break;
    MacmonyCamHeader hdr;
    if(!mcam_recv_all(fd,&hdr,sizeof hdr))break;
    if(!mcam_validate_header(&hdr)){
      LOG(6,"MACMONY_CAM_ERR bad header type=%{public}u len=%{public}u",hdr.type,hdr.payload_len);
      break;
    }
    if(hdr.type==MCAM_FRAME){
      MacmonyCamFrameHeader fh;
      if(!mcam_recv_all(fd,&fh,sizeof fh))break;
      uint32_t pix_len=hdr.payload_len-(uint32_t)sizeof fh;
      if(!mcam_validate_frame(&fh,hdr.payload_len)){
        if(!mcam_drain(fd,pix_len))break;
        continue;
      }
      if(cap<pix_len){
        u8*nb=(u8*)realloc(buf,pix_len);
        if(!nb){ if(!mcam_drain(fd,pix_len))break; continue; }
        buf=nb; cap=pix_len;
      }
      if(!mcam_recv_all(fd,buf,pix_len))break;
      Hold hold(K.l);
      if(K.end)break;
      walk();
      Src s={buf,buf+(size_t)fh.stride*fh.h,(int)fh.w,(int)fh.h,(int)fh.stride,fh.pixfmt==MCAM_PIXFMT_NV12};
      if(K.bars){ const u8*b=bars(s.w,s.h,s.stride); s={b,b+(size_t)s.stride*s.h,s.w,s.h,s.stride,false}; }
      last_src=s; have_last=true;
      i64_ now=ns();
      i64_ ts=now;
      if(fh.timestamp_ns){
        if(!host_ts_base||fh.timestamp_ns<host_ts_prev||(fh.timestamp_ns-host_ts_prev)>2000000000ull){
          host_ts_base=fh.timestamp_ns;
          guest_ts_base=now;
        }
        host_ts_prev=fh.timestamp_ns;
        ts=guest_ts_base+(i64_)(fh.timestamp_ns-host_ts_base);
      }
      deliver_frame(s,ts);
    } else if(hdr.type==MCAM_SHOT_RESP){
      MacmonyCamShotResp sr;
      if(!mcam_recv_all(fd,&sr,sizeof sr))break;
      uint32_t data_len=hdr.payload_len-(uint32_t)sizeof sr;
      if(data_len>0&&shot_cap<data_len){
        u8*nb=(u8*)realloc(shot_buf,data_len);
        if(!nb){ if(!mcam_drain(fd,data_len))break; continue; }
        shot_buf=nb; shot_cap=data_len;
      }
      if(data_len>0&&!mcam_recv_all(fd,shot_buf,data_len))break;
      Hold hold(K.l);
      if(K.end)break;
      deliver_shot(sr,shot_buf,data_len,have_last?&last_src:nullptr);
    } else if(hdr.type==MCAM_ACK){
      if(hdr.flags!=0)LOG(5,"MACMONY_CAM_ACK err=%{public}u seq=%{public}llu",hdr.flags,(unsigned long long)hdr.seq);
    } else {
      if(hdr.payload_len>0&&!mcam_drain(fd,hdr.payload_len))break;
    }
  }
  free(buf);
  free(shot_buf);
  __atomic_store_n(&K.eof,true,__ATOMIC_RELEASE);
  if(!__atomic_load_n(&K.end,__ATOMIC_ACQUIRE)){
    LOG(5,"MACMONY_CAM_EOF host disconnected active stream");
    Hold hold(K.l);
    if(K.dev.r){ Call q(K.dev.r); if(q.b){ HdfSbufWriteUint64(q.b,3); HdfSbufWriteInt32(q.b,0); q.send(1); } }
  }
  return nullptr;
}

static bool run(int w,int h,int sw,int sh);

static bool has_active_captures_locked(){
  if(K.nshot>0)return true;
  for(auto&t:K.st)if(t.used&&!t.still&&t.cap>=0)return true;
  return false;
}

static void ensure_started(){
  if(K.open&&__atomic_load_n(&K.eof,__ATOMIC_ACQUIRE)){
    if(!run(K.req_w?K.req_w:K.w,K.req_h?K.req_h:K.h,K.sw,K.sh))return;
  }
  if(!K.open||K.started)return;
  if(mcam_tx(MCAM_START,0,nullptr,0)){
    K.started=true;
    LOG(4,"MACMONY_CAM_START cam=%{public}d %{public}dx%{public}d",K.c?K.c->id:-1,K.w,K.h);
  }
}

static void maybe_stop(){
  if(!K.open||!K.started)return;
  if(has_active_captures_locked())return;
  if(mcam_tx(MCAM_STOP,0,nullptr,0)){
    K.started=false;
    LOG(4,"MACMONY_CAM_STOP cam=%{public}d",K.c?K.c->id:-1);
  }
}

static void halt(){
  if(!K.open)return;
  __atomic_store_n(&K.end,true,__ATOMIC_RELEASE);
  if(K.s>=0){
    if(K.started){ mcam_tx(MCAM_STOP,0,nullptr,0); K.started=false; }
    mcam_tx(MCAM_CLOSE,0,nullptr,0);
    shutdown(K.s,SHUT_RDWR);
  }
  pthread_join(K.pump,nullptr);
  __atomic_store_n(&K.end,false,__ATOMIC_RELEASE);
  __atomic_store_n(&K.eof,false,__ATOMIC_RELEASE);
  __atomic_store_n(&K.open,false,__ATOMIC_RELEASE);
  if(K.s>=0){ close(K.s); K.s=-1; }
  K.nshot=0;
  LOG(4,"MACMONY_CAM_CLOSED");
}

static bool run(int w,int h,int sw,int sh){
  if(K.open&&!__atomic_load_n(&K.eof,__ATOMIC_ACQUIRE)&&K.req_w==w&&K.req_h==h&&K.sw==sw&&K.sh==sh)return true;
  halt();
  if(!K.c)return false;
  // Allow up to 25 s on MCAM_OPEN so the user can approve a macOS Camera TCC prompt
  // without the guest timing out and presenting a black viewfinder.
  int s=cam_connect(25);
  if(s<0){ LOG(6,"MACMONY_CAM_ERR connect failed port=%{public}u",cam_vsock_port()); return false; }
  MacmonyCamOpenReq req; memset(&req,0,sizeof req);
  req.cam_id=(uint32_t)K.c->id;
  req.w=(uint32_t)(w>0?w:1280);
  req.h=(uint32_t)(h>0?h:720);
  req.fps=30u;
  req.pixfmt=MCAM_PIXFMT_NV12;
  req.flags=0u;
  MacmonyCamHeader rhdr; MacmonyCamOpenResp resp; memset(&resp,0,sizeof resp);
  bool ok=mcam_send_msg(s,MCAM_OPEN,0,++K.tx_seq,&req,sizeof req)&&
          mcam_recv_all(s,&rhdr,sizeof rhdr)&&mcam_validate_header(&rhdr)&&
          rhdr.type==MCAM_OPEN_RESP&&mcam_recv_all(s,&resp,sizeof resp)&&resp.status==0;
  if(!ok){
    LOG(6,"MACMONY_CAM_ERR MCAM_OPEN failed cam=%{public}d status=%{public}u",K.c->id,resp.status);
    close(s);
    return false;
  }
  // Remove read timeout for long-lived streaming socket (unblocked cleanly via shutdown() in halt()).
  timeval no_to={0,0};
  setsockopt(s,SOL_SOCKET,SO_RCVTIMEO,&no_to,sizeof no_to);
  K.s=s; K.w=(int)resp.w; K.h=(int)resp.h; K.req_w=w; K.req_h=h; K.sw=sw; K.sh=sh; K.started=false;
  K.bars=!access("/data/msh_bars",0);
  __atomic_store_n(&K.end,false,__ATOMIC_RELEASE);
  __atomic_store_n(&K.eof,false,__ATOMIC_RELEASE);
  __atomic_store_n(&K.open,true,__ATOMIC_RELEASE);
  pthread_create(&K.pump,nullptr,pump,nullptr);
  LOG(4,"MACMONY_CAM_OPENED cam=%{public}d %{public}ux%{public}u stride=%{public}u fps=%{public}u pixfmt=%{public}u",
      K.c->id,resp.w,resp.h,resp.stride,resp.fps,resp.pixfmt);
  return true;
}

static void drop(Stream&t){ if(&t!=&K.small&&&t!=&K.exif&&t.still)for(Stream*x=&K.small;x;x=x==&K.small?&K.exif:nullptr)if(x->used&&x->id==t.id)drop(*x); unmap(t); if(t.win)N.unref(t.win); t={}; }
static void shut(){ halt(); Hold h(K.l); for(auto&t:K.st)if(t.used)drop(t); K.c=nullptr; }
static void ramp(const u8*d,u32 n){ if(!n)return; u32 a[2]; memcpy(a,d+8*(n-1),8); if(a[0]<10||a[0]>20000)return; Hold h(K.l); K.z0=K.zoom; K.z1=(float)a[0]/100; K.zt=ns(); K.zn=(i64_)(a[1]<50?50:a[1]>1000?1000:a[1])*1000000; }
static void walk(){ if(!K.zn)return; float t=(float)(ns()-K.zt)/(float)K.zn; if(t>=1){ t=1; K.zn=0; } else t=t*t*(3-2*t); K.zoom=K.z0*powf(K.z1/K.z0,t); }
static void settings(const u8*p,u32 n,int*turn,int*quality){ if(!p||n<12)return; u32 c; memcpy(&c,p,4); u32 o=12; static const u8 z[]={1,4,4,4,8,8,8}; bool focus=false; for(u32 i=0;i<c&&o+16<=n;i++){ u32 h[4]; memcpy(h,p+o,16); o+=16; if(h[2]>6||h[3]>(n-o)/z[h[2]])break; const u8*d=p+o; o+=h[3]*z[h[2]]; if(!h[3])continue; float f[2]={0,0}; int v=0; if(h[2]==3)memcpy(f,d,h[3]>1?8:4); else if(h[2]==0)v=d[0]; else memcpy(&v,d,4);
    switch(h[1]){ case S_ZOOM: K.zn=0; K.zoom=f[0]; break; case 0x10050006: ramp(d,h[3]/2); break; case S_FOCUS: case S_AF: focus=true; break; case S_TURN: if(turn)*turn=v; break; case S_QUALITY: if(quality)*quality=v; break; } }
  if(focus){ results(false); results(true); } }

// ---- HDI service calls ----
static const u8*bytes(Sbuf*d,u32&n){ n=0; if(!HdfSbufReadUint32(d,&n)||n>(1u<<20)){ n=0; return nullptr; } return n?HdfSbufReadUnpadBuffer(d,n):nullptr; }
static int numbers(Sbuf*d,int*v,int max){ u32 n=0; if(!HdfSbufReadUint32(d,&n)||n>4096)return 0; const u8*p=n?HdfSbufReadUnpadBuffer(d,4*n):nullptr; if(!p)return 0; int k=(int)n<max?(int)n:max; memcpy(v,p,4*(size_t)k); return k; }
// Every caller that receives a window here releases it once. HarmonyOS can pass the same window twice (when opening video mode and when starting recording) without taking an extra reference; dropping the old handle would otherwise destroy the active window. Called with K.l held.
static bool held(Win*w){ for(auto&t:K.st)if(t.used&&t.win==w)return true; return (K.small.used&&K.small.win==w)||(K.exif.used&&K.exif.win==w); }
static Win*window(Sbuf*d){ int there=0; HdfSbufReadInt32(d,&there); if(!there)return nullptr; void*q[1]={nullptr}; Win*w=nullptr; if(SbufToParcel(d,q)||!q[0]||!windows())return nullptr; if(int e=N.read(q,&w)){ LOG(6,"a stream's window: %{public}d",e); return nullptr; } if(w&&held(w))N.ref(w); return w; }
static bool info(Sbuf*d,Stream&t){ int ds,dur; u64 intent=0,enc=0; u32 tun=0; t={}; t.cap=-1; if(!HdfSbufReadInt32(d,&t.id)||!HdfSbufReadInt32(d,&t.w)||!HdfSbufReadInt32(d,&t.h)||!HdfSbufReadInt32(d,&t.fmt)||!HdfSbufReadInt32(d,&ds)||!HdfSbufReadUint64(d,&intent)||!HdfSbufReadUint32(d,&tun))return false; t.win=window(d); if(!HdfSbufReadInt32(d,&dur)||!HdfSbufReadUint64(d,&enc))return false; t.space=ds; t.intent=(int)intent; t.enc=(int)enc; t.still=t.intent==2||t.enc==3; if(t.still&&t.fmt!=24&&t.fmt!=25)t.enc=3; t.used=true; if(t.fmt==35||t.fmt==36)table_make(); LOG(4,"stream %{public}d: %{public}dx%{public}d format %{public}d intent %{public}d code %{public}d colours %{public}x window %{public}d",t.id,t.w,t.h,t.fmt,t.intent,t.enc,ds,t.win!=nullptr); return true; }
static bool more(Sbuf*d,const Stream&t,Stream&small,Stream&exif){ u32 n=0; if(!HdfSbufReadUint32(d,&n)||n>16)return false; for(u32 i=0;i<n;i++){ u64 kind=0; int v[4]; if(!HdfSbufReadUint64(d,&kind))return false; for(int&x:v)if(!HdfSbufReadInt32(d,&x))return false; Win*w=window(d); LOG(4,"stream %{public}d besides: kind %{public}d, %{public}dx%{public}d format %{public}d window %{public}d",t.id,(int)kind,v[0],v[1],v[2],w!=nullptr); Stream&x=kind==7?exif:small; if((kind&&kind!=7)||!w||x.used){ if(w)N.unref(w); continue; }
    x.used=true; x.id=t.id; x.cap=-1; x.win=w; x.space=v[3]; if(kind)continue; small.fmt=v[2]==25?25:24; small.w=1280; small.h=(int)((i64_)1280*t.h/(t.w?t.w:1))&~1; } return true; }
static int operate(void*,int code,Sbuf*d,Sbuf*r);
static int device(void*,int code,Sbuf*d,Sbuf*r);
struct Svc { Remote*r; Calls c; const char*desc; };
static Svc devsvc={nullptr,{device,nullptr},"ohos.hdi.camera.v1_0.ICameraDevice"},opsvc={nullptr,{operate,nullptr},"ohos.hdi.camera.v1_0.IStreamOperator"};
static bool hand(Svc&s,Sbuf*r){ if(!s.r){ s.r=HdfRemoteServiceObtain(&s,&s.c); if(s.r)HdfRemoteServiceSetInterfaceDesc(s.r,s.desc); } return s.r&&!HdfSbufWriteRemoteService(r,s.r); }
static int version(Sbuf*r){ HdfSbufWriteUint32(r,1); HdfSbufWriteUint32(r,3); return 0; }
static int device(void*,int code,Sbuf*d,Sbuf*r){ if(!HdfRemoteServiceCheckInterfaceToken(devsvc.r,d)&&code<8)return -3; Hold k(kl); if(code&&!K.c)return code==7?0:-5; u32 n; switch(code){ case 0: return version(r);
    case 9: HdfSbufWriteUint32(r,0); return 0;
    case 1: case 8: case 10: case 13: K.op.take(d,D_OPCB); return hand(opsvc,r)?0:-6;
    case 2:{ const u8*p=bytes(d,n); settings(p,n,nullptr,nullptr); return 0; } case 3: case 5: case 6: case 12: return 0; case 4: HdfSbufWriteUint32(r,0); return 0; case 11: case 14: return -4;
    case 7: LOG(4,"camera closed"); shut(); return 0; } LOG(5,"device call %{public}d is not known",code); return -4; }
static int operate(void*,int code,Sbuf*d,Sbuf*r){ if(!HdfRemoteServiceCheckInterfaceToken(opsvc.r,d)&&code<11)return -3; Hold k(kl); if(code&&!K.c)return -5; u32 n; switch(code){ case 0: return version(r);
    case 1: case 11:{ u64 mode; HdfSbufReadUint64(d,&mode); HdfSbufWriteUint64(r,0); return 0; }
    case 15: case 16: case 17: return 0;
    case 2: case 12: case 14:{ if(!HdfSbufReadUint32(d,&n)||n>8)return -3; Hold h(K.l); for(u32 i=0;i<n;i++){ Stream t,small={},exif={}; if(!info(d,t)||(code!=2&&!more(d,t,small,exif)))return -3; Stream*f=stream(t.id); if(f)drop(*f); else for(auto&x:K.st)if(!x.used){ f=&x; break; } if(!f){ drop(t); if(small.used)drop(small); if(exif.used)drop(exif); return -2; } *f=t; if(small.used){ if(K.small.used)drop(K.small); K.small=small; } if(exif.used){ if(K.exif.used)drop(K.exif); K.exif=exif; } } return 0; }
    case 3:{ int v[8],c=numbers(d,v,8); Hold h(K.l); for(int i=0;i<c;i++)if(Stream*t=stream(v[i]))drop(*t); maybe_stop(); return 0; }
    case 4: case 13:{ u64 mode=0; HdfSbufReadUint64(d,&mode); const u8*p=bytes(d,n); int w=0,h=0,sw=0,sh=0; { Hold q(K.l); for(auto&t:K.st)if(t.used){ if(t.still){ if(t.w*t.h>sw*sh)sw=t.w,sh=t.h; } else if((i64_)t.w*t.h>(i64_)w*h)w=t.w,h=t.h; } } if(!w){ w=1280; h=720; } LOG(4,"streams set: mode %{public}d, %{public}dx%{public}d and photos %{public}dx%{public}d",(int)mode,w,h,sw,sh); if(!run(w,h,sw,sh))return -6; settings(p,n,nullptr,nullptr); return 0; }
    case 5:{ u32 cap=0; HdfSbufReadUint32(d,&cap); (void)cap; Hold q(K.l); u32 c=0; for(auto&t:K.st)c+=t.used; HdfSbufWriteUint32(r,c); for(auto&t:K.st)if(t.used){ int v[10]={t.id,t.w,t.h,t.fmt,0,1|2|8|1<<9|1<<16,t.enc==3?3:4,1,1,0}; HdfSbufWriteUnpadBuffer(r,(const u8*)v,36); } return 0; }
    case 6:{ int id=0; HdfSbufReadInt32(d,&id); Hold q(K.l); Win*w=window(d); Stream*t=stream(id); if(!t||!w){ if(w)N.unref(w); return -3; } unmap(*t); if(t->win)N.unref(t->win); t->win=w; return 0; }
    case 7:{ int id=0; HdfSbufReadInt32(d,&id); Hold q(K.l); if(Stream*t=stream(id)){ unmap(*t); if(t->win)N.unref(t->win); t->win=nullptr; } return 0; }
    case 8:{ int cap=0,v[8],turn=K.c->turn,quality=95; HdfSbufReadInt32(d,&cap); int c=numbers(d,v,8); const u8*p=bytes(d,n); u32 sh=0,go=0; HdfSbufReadUint32(d,&sh); HdfSbufReadUint32(d,&go); settings(p,n,&turn,&quality); if(quality<3)quality=quality==0?96:quality==1?90:80; LOG(4,"capture %{public}d: %{public}d streams, %{public}s",cap,c,go?"running":"once"); int still=0; int shot_w=K.sw?K.sw:K.w,shot_h=K.sh?K.sh:K.h; u32 shot_id=0;
      { Hold q(K.l); for(int i=0;i<c;i++){ Stream*t=stream(v[i]); if(!t)return -3; if(t->still){ still=t->id; shot_w=t->w; shot_h=t->h; if(K.nshot<4){ shot_id=++K.shots; K.shot[K.nshot++]={cap,t->id,shot_id,sh!=0,turn}; } else return -1; } else { t->cap=cap; t->frames=0; } } }
      started(cap,v,(u32)c);
      ensure_started();
      if(still){ MacmonyCamShotReq sq={shot_id,(uint32_t)shot_w,(uint32_t)shot_h,(uint32_t)quality}; mcam_tx(MCAM_SHOT,0,&sq,sizeof sq); }
      return 0; }
    case 9:{ int cap=0,v[12],c=0; HdfSbufReadInt32(d,&cap); { Hold q(K.l); for(auto&t:K.st)if(t.used&&t.cap==cap){ v[2*c]=t.id; v[2*c+1]=t.frames; c++; t.cap=-1; } maybe_stop(); } LOG(4,"capture %{public}d ends",cap); if(c)ended(cap,v,(u32)c); return 0; } }
  LOG(5,"stream call %{public}d is not known",code); return -4; }

static Dev*parent; static Peer hostcb; static bool hostcb_v12; static bool hotplug_started;

static void notify_host_camera(int idx,bool added){
  Remote*cb=hostcb.r;
  if(!cb)return;
  char id[16]; cam_name(idx,id);
  const char*desc=hostcb_v12?D_HOSTCB2:D_HOSTCB;
  if(added){
    // ICameraHostCallback::OnCameraEvent (code 3): CAMERA_EVENT_DEVICE_ADD = 1
    Call ev(cb,desc,desc);
    if(ev.b){ HdfSbufWriteString(ev.b,id); HdfSbufWriteUint64(ev.b,1); ev.send(3); }
    // ICameraHostCallback::OnCameraStatus (code 1): AVAILABLE = 1
    Call st(cb,desc,desc);
    if(st.b){ HdfSbufWriteString(st.b,id); HdfSbufWriteUint64(st.b,1); st.send(1); }
  } else {
    // ICameraHostCallback::OnCameraStatus (code 1): UN_AVAILABLE = 0
    Call st(cb,desc,desc);
    if(st.b){ HdfSbufWriteString(st.b,id); HdfSbufWriteUint64(st.b,0); st.send(1); }
    // ICameraHostCallback::OnCameraEvent (code 3): CAMERA_EVENT_DEVICE_RMV = 2
    Call ev(cb,desc,desc);
    if(ev.b){ HdfSbufWriteString(ev.b,id); HdfSbufWriteUint64(ev.b,2); ev.send(3); }
  }
  LOG(4,"MACMONY_CAM_HOTPLUG id=%{public}s added=%{public}d",id,added?1:0);
}

static void*hotplug_watcher(void*){
  for(;;){
    int cur_n;
    caml.lock(); cur_n=ncam; caml.unlock();
    sleep(cur_n==0?4:10);
    if(cam_is_open())continue;
    int s=cam_connect(2);
    if(s<0)continue;
    int found=-1;
    MacmonyCamInfo raw[kMacmonyCamMaxDevices];
    if(mcam_send_msg(s,MCAM_LIST_REQ,0,1,nullptr,0)){
      MacmonyCamHeader hdr;
      if(mcam_recv_all(s,&hdr,sizeof hdr)&&mcam_validate_header(&hdr)&&hdr.type==MCAM_LIST_RESP){
        uint32_t count=hdr.payload_len/(uint32_t)sizeof(MacmonyCamInfo);
        if(count>kMacmonyCamMaxDevices)count=kMacmonyCamMaxDevices;
        if(count==0||mcam_recv_all(s,raw,count*sizeof(MacmonyCamInfo)))found=(int)count;
      }
    }
    close(s);
    if(found<0)continue;
    Hold k(kl);
    if(K.open)continue;
    int prev=0;
    caml.lock();
    prev=ncam;
    if(found!=prev){
      for(int i=0;i<found;i++)populate_cam_info(cams[i],raw[i]);
      ncam=found;
      LOG(4,"MACMONY_CAM_LIST count=%{public}d port=%{public}u (hotplug prev=%{public}d)",ncam,(unsigned)cam_vsock_port(),prev);
      for(int i=0;i<ncam;i++)LOG(4,"camera %{public}d: %{public}s, %{public}dx%{public}d, turned %{public}d",cams[i].id,cams[i].front?"front":"back",cams[i].w,cams[i].h,cams[i].turn);
    }
    caml.unlock();
    if(found>prev){ for(int i=prev;i<found;i++)notify_host_camera(i,true); }
    else if(found<prev){ for(int i=found;i<prev;i++)notify_host_camera(i,false); }
  }
  return nullptr;
}

static int host(Client*c,int code,Sbuf*d,Sbuf*r){ if(!c||(!HdfDeviceObjectCheckInterfaceDesc(c->device,d)&&code<6))return -3; bool ours=c->device!=parent; Hold k(kl); switch(code){ case 0: return version(r);
    case 1: case 10: if(ours){ hostcb_v12=(code==10); hostcb.take(d,hostcb_v12?D_HOSTCB2:D_HOSTCB); if(!hotplug_started){ hotplug_started=true; pthread_t ht; if(!pthread_create(&ht,nullptr,hotplug_watcher,nullptr))pthread_detach(ht); } } return 0;
    case 2:{ if(ours)list(!K.open); int n=ours?ncam:0; HdfSbufWriteUint32(r,(u32)n); for(int i=0;i<n;i++){ char s[16]; cam_name(i,s); HdfSbufWriteString(r,s); } return 0; }
    case 3:{ u32 sized=0; HdfSbufReadUint32(d,&sized); const char*id=HdfSbufReadString(d); if(ours&&!ncam)list(true); CamInfo*i=ours?cam_named(id):nullptr; if(!i){ LOG(5,"no camera %{public}s (%{public}d)",id?id:"?",ours); return -3; } Meta*m=new Meta; ability(*i,*m); HdfSbufWriteUint32(r,m->n); HdfSbufWriteUnpadBuffer(r,m->b,m->n); delete m; return 0; }
    case 7: case 9: case 12: case 13: return 0;
    case 4: case 6: case 8: case 14:{ const char*id=HdfSbufReadString(d); if(ours&&!ncam)list(true); CamInfo*i=ours?cam_named(id):nullptr; if(!i)return -3; LOG(4,"camera %{public}s opened",id); shut(); K.dev.take(d,D_DEVCB); K.zoom=1; K.c=i; return hand(devsvc,r)?0:-6; }
    case 5: case 11: case 15: case 16: return -4; }
  LOG(5,"host call %{public}d is not known",code); return -4; }
static Ios ios[2];
static int bind(Dev*d){ if(!parent)parent=d; Ios&i=ios[d!=parent]; i.dispatch=host; i.open=nullptr; i.release=nullptr; d->service=&i; return HdfDeviceObjectSetInterfaceDesc(d,"ohos.hdi.camera.v1_0.ICameraHost"); }
static void*publish(void*){ Dev*d=nullptr; for(int i=0;i<100&&!d;i++){ usleep(50000); d=HdfDeviceObjectAlloc(parent,"libdistributed_camera_host_config.z.so"); } if(!d){ LOG(6,"no second service"); return nullptr; } HdfDeviceSetClass(d,1<<6); int e=HdfDeviceObjectRegister(d); int f=e?0:HdfDeviceObjectPublishService(d,"camera_service",2,0664); LOG(e||f?6:4,"camera_service: %{public}d %{public}d",e,f); return nullptr; }
static int init(Dev*d){ if(d==parent){ pthread_t t; pthread_create(&t,nullptr,publish,nullptr); pthread_detach(t); } return 0; }
static void release(Dev*){}
static Entry entry={1,"distributed_camera_service",bind,init,release};
EXPORT Entry*driverDesc; Entry*driverDesc=&entry;
