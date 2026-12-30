// The display: replaces the vendor's libdisplay_composer_vdi_impl. One screen, whose frames go to Android as shared buffers, without a copy (native/screen.cc, protocol/disp.h).
// A single full-screen layer is shown directly. Several (the user interface and videos below it) are put together by Android. What it cannot do
// (rotated layers) goes back to render_service for GPU composition.
#include "link.h"
#include "ohos.h"
#include "vsock_disp.h"
#include "vsock_input.h"
#include <linux/vm_sockets.h>
enum { OK=0, FAIL=-1, BAD=-3, UNSUPPORTED=-5 }; enum { CLIENT=0, DEVICE=1, CURSOR=2 };
#define LOG(l,...) HiLogPrint(3,l,0xD001400,"mshdisp",__VA_ARGS__)
struct Rect { int x,y,w,h; };
struct Mode { int w,h; u32 rate; int id; }; struct ModeExt { int w,h; u32 rate; int id; u64 group; };
struct Cap { u64 name[3]; int type; u32 phyw,phyh,layers,virt; bool wb; u32 nprop; Vec<u64> props; };
struct Layer { bool used,wanted_client,told,premul; int type,info_type; Rect dst,crop; u32 z; int fence; int buf_fd; u64 buf_dev,buf_ino; NB nb; bool has; int last; u32 alpha,blend,color; int tr; float over; };
enum { MAXL=12 }; struct Frame { NB nb; int fb_fd; int fence; u64 seq; u32 n; PL l[MAXL]; int fences[MAXL]; float over[MAXL]; int gamut; bool use_mhdr_gain; u32 log_w; u32 log_h; }; // over: disp.h
typedef void(*vblank_t)(u32,u64,void*); typedef void(*hot_t)(u32,bool,void*); typedef void(*mode_t_)(u32,u64,void*);
static int SW=3120,SH=2080,HZ=60,DPI=264; static int BOOT_SW=0,BOOT_SH=0,BOOT_DPI=220,PHY_W=0,PHY_H=0; static u32 active_mode=0; static pthread_mutex_t M=PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t CV=PTHREAD_COND_INITIALIZER; static bool started;
static hot_t hot_cb; static void*hot_ud; static u32 resize_gen; static u32 resize_applied_gen;
static bool use_vsock; static int vsock_fd=-1; static pthread_mutex_t vsock_tx_lock=PTHREAD_MUTEX_INITIALIZER; static u64 vsock_done_seq;
static pthread_mutex_t vsync_mu=PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t vsync_cv=PTHREAD_COND_INITIALIZER; static u64 vsync_pending_ts; static bool vsync_pending;
static pthread_mutex_t cursor_mu=PTHREAD_MUTEX_INITIALIZER;
static int cursor_map_fd=-1; static void*cursor_map_ptr=nullptr; static size_t cursor_map_size=0;
static u64 cursor_map_dev=0, cursor_map_ino=0;
static bool hwc_cursor_direct_active=false;
static bool hwc_cursor_stats_enabled=false;
static u32 hwc_cursor_frame_count=0;
static u32 hwc_cursor_vsync_count=0;
static MacmonyCursorPosShm* cursor_pos_shm=nullptr;
static u32 active_disp_gen=0;
static int active_disp_w=0;
static int active_disp_h=0;
// Opt-in per-frame display profiler (MACMONY_FRAME_PROFILE=1). Zero overhead when unset.
struct DispProfBucket {
  u32 vals[256]; u32 count; u32 head;
  void push(u64 ns){
    u32 us=(u32)(ns/1000ull);
    vals[head&255u]=us; head++; if(count<256u)count++;
  }
  void percentiles(u32&p50,u32&p95,u32&p99,u32&mx)const{
    p50=p95=p99=mx=0;
    if(!count)return;
    u32 tmp[256];
    for(u32 i=0;i<count;i++)tmp[i]=vals[i];
    for(u32 i=1;i<count;i++){ u32 v=tmp[i]; u32 j=i; while(j>0&&tmp[j-1]>v){ tmp[j]=tmp[j-1]; j--; } tmp[j]=v; }
    p50=tmp[(count-1)*50/100];
    p95=tmp[(count-1)*95/100];
    p99=tmp[(count-1)*99/100];
    mx=tmp[count-1];
  }
  void reset(){ count=0; head=0; }
};
static bool disp_profile_on(){
  static int en=-1;
  int v=__atomic_load_n(&en,__ATOMIC_ACQUIRE);
  if(v<0){
    const char*e=getenv("MACMONY_FRAME_PROFILE");
    v=(e&&e[0]&&strcmp(e,"0")!=0)?1:0;
    __atomic_store_n(&en,v,__ATOMIC_RELEASE);
  }
  return v!=0;
}
static pthread_mutex_t disp_prof_lock=PTHREAD_MUTEX_INITIALIZER;
static u64 disp_seq_send_ns[64];
static DispProfBucket disp_prof_rtt, disp_prof_send, disp_prof_fence;
static u64 disp_prof_win_ns;
static u32 disp_prof_frames;
static u32 disp_prof_fence_fds;
static void disp_prof_maybe_log(u64 t_now){
  if(!disp_prof_win_ns)disp_prof_win_ns=t_now;
  if(t_now-disp_prof_win_ns<2000000000ull||disp_prof_rtt.count==0)return;
  u32 rp50,rp95,rp99,rmx, sp50,sp95,sp99,smx, fp50,fp95,fp99,fmx;
  disp_prof_rtt.percentiles(rp50,rp95,rp99,rmx);
  disp_prof_send.percentiles(sp50,sp95,sp99,smx);
  disp_prof_fence.percentiles(fp50,fp95,fp99,fmx);
  u32 fps100=(u32)((u64)disp_prof_frames*100000000000ull/(t_now-disp_prof_win_ns));
  LOG(5,"MACMONY_DISP_PROFILE n=%{public}u fps=%{public}u.%{public}02u rtt_p50=%{public}u.%{public}02ums rtt_p95=%{public}u.%{public}02ums rtt_p99=%{public}u.%{public}02ums rtt_max=%{public}u.%{public}02ums send_p50=%{public}u.%{public}02ums fence(fds=%{public}u p50=%{public}u.%{public}02u p95=%{public}u.%{public}02u max=%{public}u.%{public}02ums)",
      disp_prof_rtt.count,fps100/100,fps100%100,
      rp50/1000,(rp50%1000)/10,rp95/1000,(rp95%1000)/10,rp99/1000,(rp99%1000)/10,rmx/1000,(rmx%1000)/10,
      sp50/1000,(sp50%1000)/10,disp_prof_fence_fds,
      fp50/1000,(fp50%1000)/10,fp95/1000,(fp95%1000)/10,fmx/1000,(fmx%1000)/10);
  disp_prof_rtt.reset(); disp_prof_send.reset(); disp_prof_fence.reset();
  disp_prof_frames=0; disp_prof_fence_fds=0; disp_prof_win_ns=t_now;
}
static Layer L[65]; static NB fb; static int fbfd=-1,fbfence=-1; static bool hasfb,fb_fresh,use_layer; static u32 shown,active_cursor,nstack,stack[MAXL]; static u32 power=0,light=255; static int active_gamut=4; static float display_over=0.0f; static float backlight_over=0.0f; static Frame Qf[16]; static u32 qh,qt; static vblank_t vb; static void*vbd; static bool vson; static u32 vseq; static u64 frames;
static bool cursor_sent_visible=false; static int cursor_sent_x=0, cursor_sent_y=0;
static u32 cursor_sent_w=0, cursor_sent_h=0, cursor_sent_stride=0, cursor_sent_fmt=0; static u64 cursor_sent_hash=0;
static u32 last_zc_res_id=0, last_zc_w=0, last_zc_h=0, last_zc_fmt=0, last_zc_cs=0, last_zc_edr=0, last_zc_log_w=0, last_zc_log_h=0;
static u64 last_zc_gen=0;
static MacmonyDispCapabilities host_caps = {
  MDISP_CAPS_EDR_ENABLED | MDISP_CAPS_SUPPORTS_P3 | MDISP_CAPS_SUPPORTS_HDR_EDR | MDISP_CAPS_BUILTIN,
  60u, 0u, 0u, 4.0f, 4.0f, 0.0f, 250.0f, 1000.0f, 600.0f, 0.0f, 2.0f
};
static bool has_host_caps = false;
static MacmonyDispCapsShm* host_caps_shm = nullptr;

static void publish_host_caps_locked() {
  if (!host_caps_shm) {
    int fd = open(kMacmonyDispCapsShmPath, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (fd >= 0) {
      if (ftruncate(fd, (off_t)sizeof(MacmonyDispCapsShm)) == 0) {
        fchmod(fd, 0644);
        void* mm = mmap(nullptr, sizeof(MacmonyDispCapsShm), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
        if (mm != MAP_FAILED) {
          host_caps_shm = (MacmonyDispCapsShm*)mm;
        }
      }
      close(fd);
    }
  }
  if (!host_caps_shm) return;
  u32 seq = __atomic_load_n(&host_caps_shm->seq, __ATOMIC_RELAXED);
  if (seq & 1u) seq++;
  __atomic_store_n(&host_caps_shm->seq, seq + 1u, __ATOMIC_RELEASE);
  host_caps_shm->magic = kMacmonyDispCapsShmMagic;
  host_caps_shm->version = kMacmonyDispCapsShmVersion;
  host_caps_shm->caps = host_caps;
  host_caps_shm->generation++;
  __atomic_store_n(&host_caps_shm->seq, seq + 2u, __ATOMIC_RELEASE);
}

static bool host_edr_active_locked() {
  return (host_caps.flags & MDISP_CAPS_EDR_ENABLED) != 0u &&
         host_caps.current_edr_headroom > 1.01f;
}

static void apply_host_caps_locked(const MacmonyDispCapabilities& caps) {
  bool first = !has_host_caps;
  bool changed = first ||
      caps.flags != host_caps.flags ||
      caps.max_refresh_hz != host_caps.max_refresh_hz ||
      caps.physical_width_mm != host_caps.physical_width_mm ||
      caps.physical_height_mm != host_caps.physical_height_mm ||
      fabsf(caps.current_edr_headroom - host_caps.current_edr_headroom) > 0.02f ||
      fabsf(caps.sdr_white_nits - host_caps.sdr_white_nits) > 2.0f ||
      fabsf(caps.peak_luminance_nits - host_caps.peak_luminance_nits) > 5.0f;
  host_caps = caps;
  has_host_caps = true;
  if (!host_edr_active_locked()) {
    display_over = 0.0f;
    backlight_over = 0.0f;
  } else {
    if (display_over > host_caps.current_edr_headroom) display_over = host_caps.current_edr_headroom;
    if (backlight_over > host_caps.current_edr_headroom) backlight_over = host_caps.current_edr_headroom;
  }
  publish_host_caps_locked();
  if (changed) {
    static u32 caps_logs;
    if (caps_logs++ < 48) {
      LOG(5, "DISPLAY_CAPS flags=0x%{public}x hz=%{public}u phy=%{public}ux%{public}umm edr=%{public}.2f/%{public}.2f sdr=%{public}.0fnits peak=%{public}.0fnits avg=%{public}.0fnits",
          caps.flags, caps.max_refresh_hz, caps.physical_width_mm, caps.physical_height_mm,
          (double)caps.current_edr_headroom, (double)caps.potential_edr_headroom,
          (double)caps.sdr_white_nits, (double)caps.peak_luminance_nits, (double)caps.max_average_nits);
    }
  }
}
// The service copies every fence it gets from here into its answer and leaves the original open: two a frame, so after 16384 frames the process had no
// file numbers left, no frame could be committed and the screen flickered between old buffers. So the fences are closed here, 16 frames after they were
// handed out, and only if the number still is that very fence (the kernel names it "...-SEQ").
struct SyncInfo { char name[32]; int status; u32 flags,n,pad; u64 p; }; static struct Given { int fd; u64 seq,at; } given[256]; static u32 gh,gt;
// This kernel's name is longer than the field, so the number is cut off, and a finished fence has another name altogether: by the name nothing was ever closed, and after
// some minutes of use the file numbers ran out.
// So every fence gets a mark of its own when it is handed out: the signal number of its open file (F_SETSIG), which nothing uses.
static int mark(u64 seq){ return 33+(int)(seq%30); }
static bool is_fence(int fd,u64 seq,int*status){ SyncInfo i; memset(&i,0,sizeof i); if(ioctl(fd,_IOWR('>',4,SyncInfo),&i)||fcntl(fd,11)!=mark(seq))return false; *status=i.status; return true; }
static void reap(){ while(gt!=gh){ Given&g=given[gt&255]; int st=0; if(gh-gt<250&&g.at+16>frames)return; if(is_fence(g.fd,g.seq,&st)){ if(!st&&gh-gt<250)return; close(g.fd); } gt++; } }
static int hand(u64 seq){ reap();
  int fd=seq_fd(seq); if(fd<0)return fd;
  fcntl(fd,10,mark(seq));
  given[gh++&255]={fd,seq,frames}; return fd; } // M is held
// The Android app shows the buffers themselves; the fences of the drawings go with them, nobody waits here. Its answers: a beat for every refresh and the number of the latest frame on the screen.
static u64 vsync_last;
static void put(DMsg&m,const PL&p,int fence,int*fds,int&nf){ DLayer&d=m.l[m.n++]; memset(&d,0,sizeof d); d.ino=p.nb.off; memcpy(d.dst,p.dst,16); memcpy(d.crop,p.crop,16); d.alpha=(float)p.alpha/255; d.fmt=p.nb.fmt; d.flags=p.flags|(p.blend==0||p.nb.fmt==11||p.nb.fmt==3?2:0); d.color=p.color; d.fence=-1; if(fence>=0){ d.fence=nf; fds[nf++]=fence; } }
static int vsock_connect_host(){
  int s=socket(AF_VSOCK,SOCK_STREAM|SOCK_CLOEXEC,0);
  if(s<0)return -1;
  // Raise AF_VSOCK credit window from Linux default 256 KiB to 2 MiB for burst frames.
  u64 vbuf=2ull*1024ull*1024ull;
  setsockopt(s,AF_VSOCK,SO_VM_SOCKETS_BUFFER_MAX_SIZE,&vbuf,sizeof(vbuf));
  setsockopt(s,AF_VSOCK,SO_VM_SOCKETS_BUFFER_SIZE,&vbuf,sizeof(vbuf));
  u32 port=kMacmonyDispDefaultPort;
  if(const char*ep=getenv("MACMONY_DISP_VSOCK_PORT"); ep&&ep[0]){
    unsigned long parsed=strtoul(ep,nullptr,10);
    if(parsed>0&&parsed<=0xFFFFFFFFul)port=(u32)parsed;
  }
  sockaddr_vm sa; memset(&sa,0,sizeof sa);
  sa.svm_family=AF_VSOCK;
  sa.svm_cid=VMADDR_CID_HOST;
  sa.svm_port=port;
  if(connect(s,(sockaddr*)&sa,sizeof sa)<0){ close(s); return -1; }
  return s;
}
static bool vsock_send_packet(const MacmonyDispHeader&h,const void*p1,size_t n1,const void*p2=nullptr,size_t n2=0){
  pthread_mutex_lock(&vsock_tx_lock);
  bool ok=vsock_fd>=0&&mdisp_send_all(vsock_fd,&h,sizeof h)&&(!n1||mdisp_send_all(vsock_fd,p1,n1))&&(!n2||mdisp_send_all(vsock_fd,p2,n2));
  pthread_mutex_unlock(&vsock_tx_lock);
  return ok;
}
  static u32 mdisp_cs_for_frame(int gamut, u32 ohos_fmt) {
    (void)ohos_fmt;
    switch (gamut) {
    case 9:  return MDISP_CS_BT2020_HLG;    // COLOR_GAMUT_BT2100_HLG
    case 8:  return MDISP_CS_BT2020_PQ;     // COLOR_GAMUT_BT2100_PQ
    case 7:
    case 10: return MDISP_CS_BT2020_LINEAR; // COLOR_GAMUT_BT2020 / DISPLAY_BT2020
    case 3:
    case 6:  return MDISP_CS_DISPLAY_P3;    // COLOR_GAMUT_DCI_P3 / DISPLAY_P3
    default: return MDISP_CS_SRGB;
    }
  }
  static u32 mdisp_cs_from_meta(const u8* meta_page, u32 ohos_fmt, int fallback_gamut) {
    // gralloc.cc Meta layout at offset 0 of the 8 KiB metadata page:
    //   struct Meta { u32 lock; struct { u32 key, len; u8 data[504]; } e[15]; };
    // e[i].key stores (ATTRKEY + 1): ATTRKEY_COLORSPACE_INFO (1) -> key == 2,
    // holding CM_ColorSpaceInfo { u32 primaries, transfunc, matrix, range } (16 bytes).
    // Verified from MateBook Pro firmware (librender_service_base.z.so):
    //   primaries: 4=BT2020, 5=P3_DCI, 6=P3_D65, 23=P3_D65_ALT
    //   transfunc: 2=SRGB, 3=LINEAR, 4=PQ, 5=HLG
    if (meta_page) {
      for (u32 i = 0; i < 15u; i++) {
        const u8* ent = meta_page + 4u + i * 512u;
        u32 key = 0, len = 0;
        memcpy(&key, ent, 4);
        memcpy(&len, ent + 4, 4);
        if (key == 2u && len >= 16u) {
          u32 prim = 0, tf = 0;
          memcpy(&prim, ent + 8, 4);
          memcpy(&tf, ent + 12, 4);
          if (tf == 5u) return MDISP_CS_BT2020_HLG;
          if (tf == 4u) return MDISP_CS_BT2020_PQ;
          if (prim == 4u) return MDISP_CS_BT2020_LINEAR;
          if (prim == 5u || prim == 6u || prim == 23u) return MDISP_CS_DISPLAY_P3;
          if (prim != 0u || tf != 0u) return MDISP_CS_SRGB;
          break;
        }
      }
    }
    return mdisp_cs_for_frame(fallback_gamut, ohos_fmt);
  }
  static void vsock_show_frame(const Frame&f){
  const bool prof=disp_profile_on();
  const bool had_fence=(f.fence>=0);
  u64 t_fence0=prof?now():0;
  if(f.fence>=0){ pollfd p={f.fence,POLLIN,0}; poll(&p,1,3000); close(f.fence); }
  u64 fence_ns=prof?(now()-t_fence0):0;
  if(f.fb_fd<0){
    pthread_mutex_lock(&M);
    while(f.seq>1&&vsock_done_seq<f.seq-1)pthread_cond_wait(&CV,&M);
    if(f.seq>vsock_done_seq)vsock_done_seq=f.seq;
    pthread_cond_broadcast(&CV);
    pthread_mutex_unlock(&M);
    return;
  }
  bool sent=false;
  // Fast zero-copy path: check whether vulkan.msh.so published a virtio-gpu
  // resource ID and per-buffer HDR metadata in the shared BufferHandle metadata
  // page tail (via mmap, since dma-buf FDs do not support pread/pwrite).
  MacmonyResourceTag tag={};
  MacmonyHdrMetaTag mhdr={};
  u32 cs = mdisp_cs_for_frame(f.gamut, f.nb.fmt);
  const off_t meta_off=(off_t)((f.nb.size+4095ull)&~4095ull);
  void*meta_map=mmap(nullptr,8192,PROT_READ,MAP_SHARED,f.fb_fd,meta_off);
  if(meta_map!=MAP_FAILED){
    __sync_synchronize();
    memcpy(&tag,(const u8*)meta_map+kMacmonyResourceTagOffset,sizeof(tag));
    memcpy(&mhdr,(const u8*)meta_map+kMacmonyHdrMetaOffset,sizeof(mhdr));
    cs = mdisp_cs_from_meta((const u8*)meta_map, f.nb.fmt, f.gamut);
    munmap(meta_map,8192);
  }
  pthread_mutex_lock(&M);
  const bool edr_active = host_edr_active_locked();
  const float max_headroom = host_caps.current_edr_headroom;
  pthread_mutex_unlock(&M);
  float eff_over = f.over[0];
  if (f.use_mhdr_gain) {
    if (mhdr.magic == kMacmonyHdrMetaMagic && mdisp_is_finite_f32(mhdr.edr_gain) &&
        mhdr.edr_gain >= 0.99f && mhdr.edr_gain <= 16.0f) {
      eff_over = (mhdr.edr_gain > 1.001f && edr_active) ? mhdr.edr_gain : 0.0f;
    } else if (f.nb.fmt != 34u && f.nb.fmt != 39u) {
      eff_over = 0.0f;
    }
  }
  if (!edr_active) {
    eff_over = 0.0f;
  } else if (eff_over > max_headroom) {
    eff_over = max_headroom;
  }
  const u32 log_w = (f.log_w > 0u && f.log_w <= 0xFFFFu) ? f.log_w : f.nb.w;
  const u32 log_h = (f.log_h > 0u && f.log_h <= 0xFFFFu) ? f.log_h : f.nb.h;
  const u32 packed_logical = mdisp_pack_logical_size(log_w, log_h);
  const bool has_edr = (eff_over > 1.001f);
  const u32 frame_flags = MDISP_FRAME_OPAQUE |
                          (has_edr ? MDISP_FRAME_HAS_EDR_GAIN : 0u) |
                          (packed_logical ? MDISP_FRAME_HAS_LOGICAL_SIZE : 0u) |
                          mdisp_encode_colorspace(cs);
  const u32 edr_bits = has_edr ? mdisp_encode_edr_gain(eff_over) : 0u;
  static u32 last_logged_cs = 0xFFFFFFFFu, last_logged_fmt = 0xFFFFFFFFu;
  static int last_logged_over_pct = -1;
  int over_pct = has_edr ? (int)((eff_over - 1.0f) * 100.0f) : 0;
  if (cs != last_logged_cs || f.nb.fmt != last_logged_fmt || over_pct != last_logged_over_pct) {
    last_logged_cs = cs; last_logged_fmt = f.nb.fmt; last_logged_over_pct = over_pct;
    static u32 hdr_logs;
    if (hdr_logs++ < 32) {
      LOG(5, "frame_color cs=%{public}u gamut=%{public}d fmt=%{public}u edr_above=%{public}d%% mhdr=%{public}.3f",
          cs, f.gamut, f.nb.fmt, over_pct,
          (double)(mhdr.magic == kMacmonyHdrMetaMagic ? mhdr.edr_gain : 0.0f));
    }
  }
  u64 t_send0=prof?now():0;
  if(tag.magic==kMacmonyResourceTagMagic&&tag.res_id!=0u&&
     tag.width==f.nb.w&&tag.height==f.nb.h&&tag.stride==f.nb.stride){
    // Skip redundant full-screen host blit when only the hardware cursor moved
    // and the underlying direct-scanout framebuffer generation is identical.
    if (__atomic_load_n(&cursor_sent_visible, __ATOMIC_ACQUIRE) &&
        tag.res_id == last_zc_res_id && tag.generation == last_zc_gen &&
        f.nb.w == last_zc_w && f.nb.h == last_zc_h && f.nb.fmt == last_zc_fmt &&
        log_w == last_zc_log_w && log_h == last_zc_log_h &&
        cs == last_zc_cs && edr_bits == last_zc_edr) {
      close(f.fb_fd);
      pthread_mutex_lock(&M);
      while (f.seq > 1 && vsock_done_seq < f.seq - 1) pthread_cond_wait(&CV, &M);
      if (f.seq > vsock_done_seq) vsock_done_seq = f.seq;
      pthread_cond_broadcast(&CV);
      pthread_mutex_unlock(&M);
      return;
    }
    MacmonyDispResourceHeader rh={tag.res_id,f.nb.w,f.nb.h,f.nb.stride,f.nb.fmt,0u,frame_flags,edr_bits};
    MacmonyDispHeader hdr={kMacmonyDispMagic,kMacmonyDispVersion,MDISP_SHOW_RESOURCE,(u32)sizeof(rh),packed_logical,f.seq};
    if(mdisp_validate_resource(hdr,rh)){
      if(prof){ pthread_mutex_lock(&disp_prof_lock); disp_seq_send_ns[f.seq&63u]=t_send0; pthread_mutex_unlock(&disp_prof_lock); }
      sent=vsock_send_packet(hdr,&rh,sizeof rh);
      if(sent){
        last_zc_res_id = tag.res_id; last_zc_gen = tag.generation;
        last_zc_w = f.nb.w; last_zc_h = f.nb.h; last_zc_fmt = f.nb.fmt;
        last_zc_log_w = log_w; last_zc_log_h = log_h;
        last_zc_cs = cs; last_zc_edr = edr_bits;
        if(prof){
          u64 send_ns=now()-t_send0;
          pthread_mutex_lock(&disp_prof_lock);
          if(had_fence)disp_prof_fence_fds++;
          disp_prof_fence.push(fence_ns);
          disp_prof_send.push(send_ns);
          pthread_mutex_unlock(&disp_prof_lock);
        }
        static bool logged_zc;
        if(!logged_zc){ logged_zc=true; LOG(5,"vsock zero-copy frame active: res_id=%{public}u %{public}ux%{public}u stride=%{public}u fmt=%{public}u",rh.res_id,rh.width,rh.height,rh.stride,rh.ohos_format); }
        static u64 win_start=0; static u32 win_frames=0;
        u64 t=now();
        if(!win_start)win_start=t;
        win_frames++;
        if(t-win_start>=2000000000ull){
          u32 fps100=(u32)((u64)win_frames*100000000000ull/(t-win_start));
          LOG(5,"steady_zc_fps=%{public}u.%{public}02u (%{public}u frames)",fps100/100,fps100%100,win_frames);
          win_start=t; win_frames=0;
        }
      }
    }
  }
  if(!sent){
    u64 pixel_bytes=(u64)f.nb.stride*(u64)f.nb.h;
    MacmonyDispFrameHeader fh={f.nb.w,f.nb.h,f.nb.stride,f.nb.fmt,frame_flags,(u32)pixel_bytes,{edr_bits,0u}};
    MacmonyDispHeader hdr={kMacmonyDispMagic,kMacmonyDispVersion,MDISP_SHOW,(u32)(sizeof(fh)+pixel_bytes),packed_logical,f.seq};
    if(mdisp_validate_frame(hdr,fh)&&f.nb.size>=pixel_bytes){
      cpu_sync(f.fb_fd,false);
      void*pixels=mmap(nullptr,pixel_bytes,PROT_READ,MAP_SHARED,f.fb_fd,0);
      if(pixels!=MAP_FAILED){
        if(prof){ pthread_mutex_lock(&disp_prof_lock); disp_seq_send_ns[f.seq&63u]=t_send0; pthread_mutex_unlock(&disp_prof_lock); }
        sent=vsock_send_packet(hdr,&fh,sizeof fh,pixels,pixel_bytes);
        if(sent)last_zc_res_id=0;
        munmap(pixels,pixel_bytes);
        if(sent&&prof){
          u64 send_ns=now()-t_send0;
          pthread_mutex_lock(&disp_prof_lock);
          disp_prof_fence.push(fence_ns);
          disp_prof_send.push(send_ns);
          pthread_mutex_unlock(&disp_prof_lock);
        }
      }
      cpu_sync(f.fb_fd,true);
    } else {
      LOG(6,"vsock frame invalid: %{public}ux%{public}u stride %{public}u fmt %{public}u",f.nb.w,f.nb.h,f.nb.stride,f.nb.fmt);
    }
  }
  close(f.fb_fd);
  if(!sent){
    pthread_mutex_lock(&M);
    while(f.seq>1&&vsock_done_seq<f.seq-1)pthread_cond_wait(&CV,&M);
    if(f.seq>vsock_done_seq)vsock_done_seq=f.seq;
    pthread_cond_broadcast(&CV);
    pthread_mutex_unlock(&M);
  }
}
static void*show(void*){ pthread_mutex_lock(&M); for(;;){ while(qh==qt)pthread_cond_wait(&CV,&M); Frame f=Qf[qt&15]; pthread_mutex_unlock(&M);
  if(use_vsock){ vsock_show_frame(f); pthread_mutex_lock(&M); qt++; pthread_cond_broadcast(&CV); continue; }
  DMsg m; memset(&m,0,D_HEAD); m.type=D_SHOW; m.seq=f.seq; int fds[D_MAXL+1],nf=0;
  if(f.n)for(u32 i=0;i<f.n;i++){ put(m,f.l[i],f.fences[i],fds,nf); m.l[m.n-1].over=f.over[i]; } else { PL p; memset(&p,0,sizeof p); p.nb=f.nb; p.dst[2]=SW; p.dst[3]=SH; p.crop[2]=(int)f.nb.w; p.crop[3]=(int)f.nb.h; p.alpha=255; p.flags=2; put(m,p,f.fence,fds,nf); m.l[0].over=f.over[0]; }
  if(!d_send(X.s,m,D_HEAD+m.n*sizeof(DLayer),fds,nf))seq_done(f.seq); for(int i=0;i<nf;i++)close(fds[i]); if(f.fb_fd>=0)close(f.fb_fd); pthread_mutex_lock(&M); qt++; pthread_cond_broadcast(&CV); } return nullptr; }
static void told(u64 t){
  pthread_mutex_lock(&M); vsync_last=now(); auto f=vson?vb:nullptr; auto d=vbd; u32 s=++vseq; pthread_mutex_unlock(&M); if(f)f(s,t,d);
}
// On Android displays, HarmonyOS switches between full rate and 60 Hz and rejects beats that do not match.
static u32 android_mode; static int rates(){ return HZ>60&&HZ%60==0?2:1; } static int hz(u32 m){ return m?60:HZ; }
static u32 want; // a second; 0: as they come
static pthread_mutex_t BM=PTHREAD_MUTEX_INITIALIZER; static pthread_cond_t BV=PTHREAD_COND_INITIALIZER; static u64 real_at,real_len,sent,fill_from; static u32 fill_n,fill_len;
static void tick(u64 t){
  if(__atomic_load_n(&hwc_cursor_stats_enabled,__ATOMIC_RELAXED)){
    __atomic_fetch_add(&hwc_cursor_vsync_count,1u,__ATOMIC_RELAXED);
  }
  if(use_vsock){ told(t); return; }
  vsync_last=now(); pthread_mutex_lock(&BM); const u64 d=t-real_at; real_at=t; if(d>4000000&&d<45000000)real_len=real_len?(real_len*3+d)/4:d; const u64 len=want?1000000000ull/want:0; bool go=true;
  if(len&&real_len){ if(t-sent<len*3/4)go=false; const u32 n=(u32)((real_len+len/2)/len); if(n>1&&n<5&&real_len<18000000){ fill_from=t; fill_len=(u32)len; fill_n=n-1; pthread_cond_signal(&BV); } }
  if(go)sent=t; pthread_mutex_unlock(&BM); if(go)told(t);
}
static void*between(void*){ pthread_mutex_lock(&BM); for(;;){ while(!fill_n)pthread_cond_wait(&BV,&BM); const u64 from=fill_from,len=fill_len; const u32 n=fill_n; fill_n=0; for(u32 i=1;i<=n;i++){ const u64 at=from+len*i; pthread_mutex_unlock(&BM); const u64 x=now(); if(at>x)usleep((unsigned)((at-x)/1000)); pthread_mutex_lock(&BM); if(fill_n||real_at!=from||!want||1000000000ull/want!=len)break; sent=at; pthread_mutex_unlock(&BM); told(at); pthread_mutex_lock(&BM); } } return nullptr; }
static int choose(u32 m){ if((int)m>=rates())return BAD; android_mode=m; pthread_mutex_lock(&BM); const u32 w=(u32)hz(m); if(w!=want)LOG(4,"HarmonyOS chooses %{public}u pictures a second",w); want=w; pthread_mutex_unlock(&BM); return OK; }
static void update_touch_size(int w,int h){
  int fd=open("/sys/devices/virtual/input/input0/size",O_WRONLY|O_TRUNC|O_CLOEXEC);
  if(fd<0)return;
  char buf[32]; int len=snprintf(buf,sizeof buf,"%d %d",w,h);
  if(len>0)(void)write(fd,buf,(size_t)len);
  close(fd);
}
static u32 physical_mm(int px, int dpi){
  u32 d=(dpi>=72&&dpi<=640)?(u32)dpi:160u;
  u32 mm=(u32)(((u64)(px>0?px:1)*254ull+(u64)d*5ull)/((u64)d*10ull));
  return mm?mm:1u;
}
struct DisplayModeSpec { int w; int h; };
static const DisplayModeSpec kPresetModes[] = {
  {3840, 2400}, {3840, 2160}, {3456, 2160}, {3024, 1964},
  {2880, 1864}, {2880, 1800}, {2560, 1664}, {2560, 1600},
  {2560, 1440}, {1920, 1200}, {1920, 1080}, {1728, 1080},
  {1512, 982},  {1440, 900},  {1280, 800},
};
static u32 build_mode_list_locked(DisplayModeSpec* out, u32 cap) {
  if (!out || cap == 0u) return 0u;
  int bw = BOOT_SW ? BOOT_SW : SW;
  int bh = BOOT_SH ? BOOT_SH : SH;
  u32 n = 0u;
  out[n++] = {bw, bh};
  if (!use_vsock) return n;
  for (size_t i = 0; i < sizeof(kPresetModes) / sizeof(kPresetModes[0]) && n < cap; ++i) {
    int pw = kPresetModes[i].w, ph = kPresetModes[i].h;
    bool dup = false;
    for (u32 j = 0; j < n; ++j) {
      if (out[j].w == pw && out[j].h == ph) { dup = true; break; }
    }
    if (!dup) out[n++] = {pw, ph};
  }
  return n;
}
static u32 select_mode_for_size_locked(int w, int h, int& out_mw, int& out_mh) {
  DisplayModeSpec modes[32];
  u32 n = build_mode_list_locked(modes, 32u);
  if (n == 0u) { out_mw = w; out_mh = h; return 0u; }
  // 1. Exact preset match -> native 1:1 physical mode (zero ROG scaling).
  for (u32 i = 0; i < n; ++i) {
    if (modes[i].w == w && modes[i].h == h) {
      out_mw = modes[i].w; out_mh = modes[i].h;
      return i;
    }
  }
  // 2. Smallest-area preset mode that fully contains (w, h) so MMI never clamps
  //    cursor coordinates before the logical screen edge.
  u32 best = 0u;
  u64 best_area = ~0ull;
  bool found_fit = false;
  for (u32 i = 0; i < n; ++i) {
    if (modes[i].w >= w && modes[i].h >= h) {
      u64 area = (u64)modes[i].w * (u64)modes[i].h;
      if (!found_fit || area < best_area) {
        found_fit = true;
        best_area = area;
        best = i;
      }
    }
  }
  if (!found_fit) {
    u64 max_area = 0ull;
    for (u32 i = 0; i < n; ++i) {
      u64 area = (u64)modes[i].w * (u64)modes[i].h;
      if (area > max_area) { max_area = area; best = i; }
    }
  }
  out_mw = modes[best].w;
  out_mh = modes[best].h;
  return best;
}
static void publish_display_info(u32 gen, int w, int h, int dpi,
                                 int boot_w, int boot_h, int boot_dpi,
                                 int mode_w, int mode_h, u32 mode_id){
  if(w<=0||h<=0)return;
  __atomic_store_n(&active_disp_w,w,__ATOMIC_RELEASE);
  __atomic_store_n(&active_disp_h,h,__ATOMIC_RELEASE);
  __atomic_store_n(&active_disp_gen,gen,__ATOMIC_RELEASE);
  char buf[160];
  int bw = boot_w > 0 ? boot_w : w;
  int bh = boot_h > 0 ? boot_h : h;
  int bd = boot_dpi > 0 ? boot_dpi : dpi;
  int mw = mode_w > 0 ? mode_w : w;
  int mh = mode_h > 0 ? mode_h : h;
  u32 pw=physical_mm(bw,bd);
  u32 ph=physical_mm(bh,bd);
  int n=snprintf(buf,sizeof(buf),"%u %d %d %d %u %u %d %d %u\n",
                 gen,w,h,dpi,pw,ph,mw,mh,mode_id);
  if(n<=0)return;
  const char*tmp="/dev/msh/display_info.tmp";
  int fd=open(tmp,O_WRONLY|O_CREAT|O_TRUNC|O_CLOEXEC,0644);
  if(fd>=0){
    (void)write(fd,buf,(size_t)n);
    fchmod(fd,0644);
    close(fd);
    (void)rename(tmp,"/dev/msh/display_info");
  }
}
static void publish_cursor_pos_locked(bool visible, int32_t cx, int32_t cy){
  if(!cursor_pos_shm){
    int fd=open(MACMONY_CURSOR_POS_SHM_PATH,O_RDWR|O_CREAT|O_CLOEXEC,0644);
    if(fd>=0){
      if(ftruncate(fd,(off_t)sizeof(MacmonyCursorPosShm))==0){
        fchmod(fd,0644);
        void*mm=mmap(nullptr,sizeof(MacmonyCursorPosShm),PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
        if(mm!=MAP_FAILED){
          cursor_pos_shm=(MacmonyCursorPosShm*)mm;
        }
      }
      close(fd);
    }
  }
  if(!cursor_pos_shm)return;
  u32 seq=__atomic_load_n(&cursor_pos_shm->seq,__ATOMIC_RELAXED);
  if(seq&1u)seq++;
  __atomic_store_n(&cursor_pos_shm->seq,seq+1u,__ATOMIC_RELEASE);
  cursor_pos_shm->magic=MACMONY_CURSOR_POS_SHM_MAGIC;
  cursor_pos_shm->version=MACMONY_CURSOR_POS_SHM_VERSION;
  if(visible){
    cursor_pos_shm->x=cx;
    cursor_pos_shm->y=cy;
    cursor_pos_shm->mono_ns=now();
    cursor_pos_shm->disp_w=__atomic_load_n(&active_disp_w,__ATOMIC_ACQUIRE);
    cursor_pos_shm->disp_h=__atomic_load_n(&active_disp_h,__ATOMIC_ACQUIRE);
    cursor_pos_shm->disp_gen=__atomic_load_n(&active_disp_gen,__ATOMIC_ACQUIRE);
    cursor_pos_shm->update_gen++;
    cursor_pos_shm->flags=MACMONY_CURSOR_POS_FLAG_VISIBLE;
  } else {
    cursor_pos_shm->flags=0u;
  }
  __atomic_store_n(&cursor_pos_shm->seq,seq+2u,__ATOMIC_RELEASE);
}
static void*resize_worker(void*){
  u64 last_hotplug_ns=0;
  for(;;){
    pthread_mutex_lock(&M);
    while(resize_gen==resize_applied_gen)pthread_cond_wait(&CV,&M);
    u32 target=resize_gen;
    pthread_mutex_unlock(&M);
    // Debounce rapid interactive window resize drags before applying SetResolution.
    usleep(100000);
    pthread_mutex_lock(&M);
    while(resize_gen!=target){
      target=resize_gen;
      pthread_mutex_unlock(&M);
      usleep(100000);
      pthread_mutex_lock(&M);
    }
    int w=SW,h=SH,hz=HZ,dpi=DPI;
    int bw=BOOT_SW?BOOT_SW:w, bh=BOOT_SH?BOOT_SH:h, bd=BOOT_DPI?BOOT_DPI:dpi;
    int mw=w, mh=h;
    u32 mid=select_mode_for_size_locked(w,h,mw,mh);
    hot_t cb=hot_cb; void*ud=hot_ud;
    resize_applied_gen=target;
    if(use_vsock&&vsock_done_seq<X.submits){
      timespec ts={};
      clock_gettime(CLOCK_REALTIME,&ts);
      ts.tv_sec+=1;
      while(vsock_done_seq<X.submits){
        if(pthread_cond_timedwait(&CV,&M,&ts)==ETIMEDOUT)break;
      }
    }
    pthread_mutex_unlock(&M);
    // Do NOT overwrite /sys/devices/virtual/input/input0/size here: HarmonyOS
    // mmi_service caches EVIOCGABS once at boot and linearly maps it to the active
    // display resolution across resizes.
    LOG(5,"DISPLAY_RESIZED=%{public}dx%{public}d@%{public}dHz dpi=%{public}d mode=%{public}u(%{public}dx%{public}d) phy=%{public}ux%{public}umm",w,h,hz,dpi,mid,mw,mh,physical_mm(bw,bd),physical_mm(bh,bd));
    // Publish the updated geometry + selected physical mode to /dev/msh/display_info
    // so macmony_pointerd applies SetScreenActiveMode + SetResolution in-place
    // without disconnecting primary screen 0 (OnHotPlug(0, false) crashes sceneboard).
    publish_display_info((u32)target+1u,w,h,dpi,bw,bh,bd,mw,mh,mid);
    (void)cb; (void)ud;
    last_hotplug_ns=now();
  }
  return nullptr;
}
static void*vsync_worker(void*){
  for(;;){
    pthread_mutex_lock(&vsync_mu);
    while(!vsync_pending)pthread_cond_wait(&vsync_cv,&vsync_mu);
    u64 ts=vsync_pending_ts;
    vsync_pending=false;
    pthread_mutex_unlock(&vsync_mu);
    tick(ts);
  }
  return nullptr;
}
static void*answers_vsock(void*){
  for(;;){
    MacmonyDispHeader hdr;
    if(!mdisp_recv_all(vsock_fd,&hdr,sizeof hdr))break;
    if(!mdisp_validate_header(hdr)){ LOG(6,"vsock bad header magic=0x%{public}x ver=%{public}u len=%{public}u",hdr.magic,hdr.version,hdr.payload_len); break; }
    if(hdr.type==MDISP_VSYNC&&hdr.payload_len==sizeof(MacmonyDispVsync)){
      MacmonyDispVsync vs;
      if(!mdisp_recv_all(vsock_fd,&vs,sizeof vs))break;
      // Dispatch VSYNC on a dedicated thread (latest-wins) so synchronous Binder
      // callbacks into render_service can never block MDISP_DONE reception.
      pthread_mutex_lock(&vsync_mu);
      vsync_pending_ts=vs.timestamp_ns;
      vsync_pending=true;
      pthread_cond_signal(&vsync_cv);
      pthread_mutex_unlock(&vsync_mu);
    } else if(hdr.type==MDISP_DONE&&hdr.payload_len==0){
      if(disp_profile_on()){
        u64 t_done=now();
        pthread_mutex_lock(&disp_prof_lock);
        u64 t0=disp_seq_send_ns[hdr.seq&63u];
        if(t0&&t_done>=t0){
          disp_prof_rtt.push(t_done-t0);
          disp_seq_send_ns[hdr.seq&63u]=0;
          disp_prof_frames++;
          disp_prof_maybe_log(t_done);
        }
        pthread_mutex_unlock(&disp_prof_lock);
      }
      pthread_mutex_lock(&M);
      if(hdr.seq>vsock_done_seq)vsock_done_seq=hdr.seq;
      pthread_cond_broadcast(&CV);
      pthread_mutex_unlock(&M);
    } else if(hdr.type==MDISP_RESIZE&&hdr.payload_len==sizeof(MacmonyDispResize)){
      MacmonyDispResize rz;
      if(!mdisp_recv_all(vsock_fd,&rz,sizeof rz))break;
      if(!mdisp_validate_resize(hdr,rz)){
        LOG(6,"vsock invalid resize %{public}ux%{public}u@%{public}u dpi=%{public}u",rz.width,rz.height,rz.hz,rz.dpi);
        continue;
      }
      pthread_mutex_lock(&M);
      int new_w=(int)(rz.width&~1u);
      int new_h=(int)(rz.height&~1u);
      int new_dpi=rz.dpi?(int)rz.dpi:DPI;
      if(new_w!=SW||new_h!=SH||(int)rz.hz!=HZ||new_dpi!=DPI){
        SW=new_w; SH=new_h; HZ=(int)rz.hz; DPI=new_dpi;
        last_zc_res_id=0;
        resize_gen++;
        pthread_cond_broadcast(&CV);
      }
      pthread_mutex_unlock(&M);
    } else if(hdr.type==MDISP_DISPLAY_CAPS&&hdr.payload_len==sizeof(MacmonyDispCapabilities)){
      MacmonyDispCapabilities caps;
      if(!mdisp_recv_all(vsock_fd,&caps,sizeof caps))break;
      if(!mdisp_validate_capabilities(hdr,caps)){
        LOG(6,"vsock invalid display_caps flags=0x%{public}x edr=%{public}.2f sdr=%{public}.1f peak=%{public}.1f",
            caps.flags,(double)caps.current_edr_headroom,(double)caps.sdr_white_nits,(double)caps.peak_luminance_nits);
        continue;
      }
      pthread_mutex_lock(&M);
      apply_host_caps_locked(caps);
      pthread_mutex_unlock(&M);
    } else if(hdr.payload_len>0){
      if(!mdisp_drain(vsock_fd,hdr.payload_len))break;
    }
  }
  LOG(6,"vsock display host disconnected");
  for(;;){
    pthread_mutex_lock(&M);
    vsock_done_seq=X.submits;
    pthread_cond_broadcast(&CV);
    pthread_mutex_unlock(&M);
    usleep(100000);
  }
  return nullptr;
}
static void*answers(void*){ DMsg m; while(d_recv(X.s,m,nullptr)){ if(m.type==D_VSYNC)tick(m.seq); else if(m.type==D_DONE)seq_done(m.seq); } LOG(6,"the app is gone"); for(;;){ seq_done(X.submits); usleep(100000); } return nullptr; }
static void*beat(void*){ for(;;){ usleep(50000); if(now()-vsync_last>200000000ull)tick(now()); } return nullptr; } // nothing on the screen: slowly on
static bool start_vsock(){
  int s=vsock_connect_host();
  if(s<0)return false;
  MacmonyDispHeader req={kMacmonyDispMagic,kMacmonyDispVersion,MDISP_DISPLAY,0u,0u,0u};
  MacmonyDispHeader rsp; MacmonyDispHello hello;
  if(!mdisp_send_all(s,&req,sizeof req)||!mdisp_recv_all(s,&rsp,sizeof rsp)||!mdisp_validate_header(rsp)||rsp.type!=MDISP_HELLO||rsp.payload_len!=sizeof(hello)||!mdisp_recv_all(s,&hello,sizeof hello)||!hello.width||!hello.height||!hello.hz){
    close(s); return false;
  }
  vsock_fd=s; use_vsock=true;
  SW=(int)hello.width; SH=(int)hello.height; HZ=(int)hello.hz; DPI=hello.dpi?(int)hello.dpi:220;
  BOOT_SW=SW; BOOT_SH=SH; BOOT_DPI=DPI; PHY_W=SW; PHY_H=SH; active_mode=0;
  // Consume an immediate post-HELLO MDISP_DISPLAY_CAPS packet if already sent
  // by the host, so RegHotPlugCallback / GetHDRCapabilityInfos / luminance_ext
  // see exact host display parameters on the very first frame.
  pollfd pfd = {s, POLLIN, 0};
  if (poll(&pfd, 1, 50) > 0 && (pfd.revents & POLLIN)) {
    MacmonyDispHeader chdr = {};
    if (mdisp_recv_all(s, &chdr, sizeof chdr) && mdisp_validate_header(chdr)) {
      if (chdr.type == MDISP_DISPLAY_CAPS && chdr.payload_len == sizeof(MacmonyDispCapabilities)) {
        MacmonyDispCapabilities caps = {};
        if (mdisp_recv_all(s, &caps, sizeof caps) && mdisp_validate_capabilities(chdr, caps)) {
          apply_host_caps_locked(caps);
        }
      } else if (chdr.type == MDISP_VSYNC && chdr.payload_len == sizeof(MacmonyDispVsync)) {
        MacmonyDispVsync vs = {};
        (void)mdisp_recv_all(s, &vs, sizeof vs);
      } else if (chdr.payload_len > 0) {
        (void)mdisp_drain(s, chdr.payload_len);
      }
    }
  }
  if (!has_host_caps) {
    host_caps.max_refresh_hz = (u32)HZ;
    publish_host_caps_locked();
  }
  update_touch_size(SW,SH);
  publish_display_info(1u,SW,SH,DPI,BOOT_SW,BOOT_SH,BOOT_DPI,SW,SH,0u);
  started=true;
  pthread_t t; pthread_create(&t,0,show,0); pthread_create(&t,0,vsync_worker,0); pthread_create(&t,0,answers_vsock,0); pthread_create(&t,0,beat,0); pthread_create(&t,0,resize_worker,0);
  LOG(4,"vsock display %{public}dx%{public}d at %{public}d Hz (%{public}d dpi, %{public}ux%{public}umm)",SW,SH,HZ,DPI,physical_mm(SW,DPI),physical_mm(SH,DPI));
  return true;
}
static int start(){ pthread_mutex_lock(&M);
  const char*tr=getenv("MACMONY_DISP_TRANSPORT");
  bool force_unix=tr&&!strcmp(tr,"unix");
  bool force_vsock=(tr&&!strcmp(tr,"vsock"))||(getenv("MACMONY_DISP_VSOCK_PORT")!=nullptr);
  for(int i=0;!started&&i<50;i++){
    if(!force_unix&&(force_vsock||access(MSHDISP,F_OK)!=0)){
      if(start_vsock())break;
      if(force_vsock){ usleep(100000); continue; }
    }
    if(!up()||!fences()){ usleep(100000); continue; }
    DMsg m; memset(&m,0,D_HEAD); m.type=D_DISPLAY; if(!d_send(X.s,m,D_HEAD,nullptr,0)||!d_recv(X.s,m,nullptr)||m.type!=D_HELLO)break; SW=m.w; SH=m.h; HZ=m.hz; DPI=m.dpi; BOOT_SW=SW; BOOT_SH=SH; BOOT_DPI=DPI; PHY_W=SW; PHY_H=SH; publish_display_info(1u,SW,SH,DPI,SW,SH,DPI,SW,SH,0u); started=true; pthread_t t; pthread_create(&t,0,show,0); pthread_create(&t,0,answers,0); pthread_create(&t,0,beat,0); pthread_create(&t,0,between,0); LOG(4,"display %{public}dx%{public}d at %{public}d Hz",SW,SH,HZ);
  } bool r=started; pthread_mutex_unlock(&M); if(!r)LOG(6,"no display: socket %{public}d, vsock %{public}d, fences %{public}u",X.s,vsock_fd,X.tl); return r?OK:FAIL; }
#define DEV if(dev)return BAD
#define LAY(i) if(dev||!(i)||(i)>64||!L[i].used)return BAD; Layer&l=L[i]
struct Guard { Guard(){ pthread_mutex_lock(&M); } ~Guard(){ pthread_mutex_unlock(&M); } };
EXPORT int RegHotPlugCallback(hot_t cb,void*d){ if(start())return FAIL; { Guard g; hot_cb=cb; hot_ud=d; } if(cb)cb(0,true,d); return OK; }
EXPORT int RegRefreshCallback(void*,void*){ return OK; } EXPORT int RegHwcEventCallback(void*,void*){ return OK; } EXPORT int RegSeamlessChangeCallback(void*,void*){ return OK; } EXPORT int RegDisplayVBlankIdleCallback(void*,void*){ return OK; }
EXPORT int RegDisplayVBlankCallback(u32 dev,vblank_t cb,void*d){ DEV; Guard g; vb=cb; vbd=d; pthread_cond_broadcast(&CV); return OK; }
EXPORT int SetDisplayVsyncEnabled(u32 dev,bool on){ DEV; Guard g; vson=on; pthread_cond_broadcast(&CV); return OK; }
EXPORT int WaitForVBlank(u32 dev,u64*ns){ DEV; if(ns)*ns=now(); return OK; }
EXPORT int InitDisplay(u32 dev){ DEV; return start(); } EXPORT int DeinitDisplay(u32 dev){ DEV; return OK; }
EXPORT int GetDisplayCapability(u32 dev,Cap&c){ DEV; Guard g; c.type=1; c.phyw=physical_mm(SW,DPI); c.phyh=physical_mm(SH,DPI); c.layers=12; c.virt=0; c.wb=false; c.nprop=0; return OK; }
EXPORT int GetDisplaySupportedModes(u32 dev,Vec<Mode>&v){ DEV; Guard g; if(!use_vsock){ const int n=rates(); v.resize(n); for(int i=0;i<n;i++)v.b[i]={SW,SH,(u32)hz(i),i}; return OK; } DisplayModeSpec modes[32]; u32 n=build_mode_list_locked(modes,32u); v.resize(n); for(u32 i=0;i<n;++i)v.b[i]={modes[i].w,modes[i].h,(u32)HZ,(int)i}; return OK; }
EXPORT int GetDisplaySupportedModesExt(u32 dev,Vec<ModeExt>&v){ DEV; Guard g; if(!use_vsock){ const int n=rates(); v.resize(n); for(int i=0;i<n;i++)v.b[i]={SW,SH,(u32)hz(i),i,0}; return OK; } DisplayModeSpec modes[32]; u32 n=build_mode_list_locked(modes,32u); v.resize(n); for(u32 i=0;i<n;++i)v.b[i]={modes[i].w,modes[i].h,(u32)HZ,(int)i,0}; return OK; }
EXPORT int GetDisplayMode(u32 dev,u32&m){ DEV; Guard g; m=use_vsock?active_mode:android_mode; return OK; }
EXPORT int SetDisplayMode(u32 dev,u32 m){ DEV; Guard g; if(!use_vsock)return choose(m); DisplayModeSpec modes[32]; u32 n=build_mode_list_locked(modes,32u); if(m>=n)return BAD; active_mode=m; PHY_W=modes[m].w; PHY_H=modes[m].h; LOG(5,"DISPLAY_MODE=%{public}u phy=%{public}dx%{public}d",m,PHY_W,PHY_H); return OK; }
EXPORT int SetDisplayModeAsync(u32 dev,u32 m,mode_t_ cb,void*d){ DEV; { Guard g; if(!use_vsock){ if(choose(m))return BAD; } else { DisplayModeSpec modes[32]; u32 n=build_mode_list_locked(modes,32u); if(m>=n)return BAD; active_mode=m; PHY_W=modes[m].w; PHY_H=modes[m].h; LOG(5,"DISPLAY_MODE_ASYNC=%{public}u phy=%{public}dx%{public}d",m,PHY_W,PHY_H); } } if(cb)cb(0,now(),d); return OK; }
EXPORT int GetDisplayVBlankPeriod(u32 dev,u64&p){ DEV; Guard g; p=1000000000ull/(use_vsock?(u32)HZ:(u32)hz(android_mode)); return OK; }
EXPORT int GetDisplayPowerStatus(u32 dev,u32&s){ DEV; s=power; return OK; } EXPORT int SetDisplayPowerStatus(u32 dev,u32 s){ DEV; power=s;
 if(use_vsock){
  MacmonyDispPower pw={s};
  MacmonyDispHeader hdr={kMacmonyDispMagic,kMacmonyDispVersion,MDISP_POWER,sizeof(pw),0u,0u};
  vsock_send_packet(hdr,&pw,sizeof pw);
 } else {
  DMsg m; memset(&m,0,D_HEAD); m.type=D_POWER; m.n=s; d_send(X.s,m,D_HEAD,nullptr,0); // the app then offers to wake it
 }
 return OK; }
 EXPORT int GetPanelPowerStatus(u32 dev,u32&s){ DEV; s=0; return OK; }
EXPORT int GetDisplayBacklight(u32 dev,u32&v){ DEV; Guard g; v=light; return OK; }
EXPORT int SetDisplayBacklight(u32 dev,u32 v){
  DEV; Guard g;
  u32 prev_light=light;
  light=v;
  if(!use_vsock){
    if(v!=prev_light&&started){ DMsg m; memset(&m,0,D_HEAD); m.type=D_LIGHT; m.n=v; d_send(X.s,m,D_HEAD,nullptr,0); }
    return OK;
  }
  float h=mdisp_backlight_level_to_headroom(v);
  if(h>=1.0f){
    float o=(h>1.005f&&host_edr_active_locked())?h:0.0f;
    if(o>host_caps.current_edr_headroom)o=host_caps.current_edr_headroom;
    if(fabsf(o-backlight_over)>0.005f){
      static u32 bl_logs;
      if(bl_logs++<64)LOG(5,"backlight: edr_gain=%{public}.3fx (level=%{public}u)",(double)(o>1.0f?o:1.0f),v);
      backlight_over=o;
    }
  }
  return OK;
}
EXPORT int GetDisplayProperty(u32 dev,u32 prop,u64&v){
  DEV; Guard g;
  // Property ID 2 = DISPLAY_PROPERTY_ID_HARD_CURSOR (verified in libcomposer.z.so
  // HdiScreen::GetDisplayPropertyForHardCursor): advertise hardware cursor support
  // over AF_VSOCK so render_service delivers the pointer as a separate HWC layer
  // routed via MDISP_CURSOR without full-screen 2880x1800 GPU recomposites.
  if(prop==2u&&use_vsock){
    v=1ull;
    return OK;
  }
  v=0;
  return UNSUPPORTED;
}
EXPORT int SetDisplayProperty(u32 dev,u32,u64){ DEV; return OK; } EXPORT int GetDisplayConnectionType(u32 dev,u32&t){ DEV; t=0; return OK; } // 0: built-in
EXPORT int GetDisplaySupportedColorGamuts(u32 dev,Vec<int>&v){
  DEV; Guard g;
  int gamuts[5];
  int n = 0;
  gamuts[n++] = 4; // COLOR_GAMUT_SRGB
  if ((host_caps.flags & MDISP_CAPS_SUPPORTS_P3) != 0u) {
    gamuts[n++] = 6; // COLOR_GAMUT_DISPLAY_P3
  }
  if (host_edr_active_locked()) {
    gamuts[n++] = 7; // COLOR_GAMUT_BT2020
    gamuts[n++] = 8; // COLOR_GAMUT_BT2100_PQ
    gamuts[n++] = 9; // COLOR_GAMUT_BT2100_HLG
  }
  v.resize((size_t)n);
  for (int i = 0; i < n; i++) v.b[i] = gamuts[i];
  return OK;
}
EXPORT int SetDisplayColorGamut(u32 dev,int gamut){
  DEV; Guard g;
  if(gamut!=active_gamut){
    active_gamut=gamut;
    static u32 glog;
    if(glog++<32)LOG(5,"display color gamut -> %{public}d",gamut);
  }
  return OK;
}
// HDR: HarmonyOS dims SDR layers in gamma-2.2 space by ratio = (sdrNits / displayNits)^(1/2.2)
// and publishes SDRBrightnessRatio per frame. We recover true linear EDR gain = pow(1/ratio, 2.2)
// so the host Metal pipeline restores SDR white to 1.0 and extends HDR highlights up to current_edr_headroom.
struct HdrCap { u32 n; Vec<int> f; float most,average,least; }; struct Str { u8 b[24]; const char*c()const{ return b[0]&1?*(const char*const*)(b+16):(const char*)b+1; } }; // Str: libc++'s std::string, short ones inside
EXPORT int GetHDRCapabilityInfos(u32 dev,HdrCap&c){
  DEV; Guard g;
  if (host_edr_active_locked()) {
    static const int k[] = {2, 3, 5}; // HDR10, HLG, HDR_VIVID
    c.f.resize(3);
    for (int i = 0; i < 3; i++) c.f.b[i] = k[i];
    c.n = 3;
    c.most = host_caps.peak_luminance_nits;
    c.average = host_caps.max_average_nits > 0.0f ? host_caps.max_average_nits : host_caps.sdr_white_nits;
    c.least = host_caps.min_luminance_nits;
  } else {
    c.f.resize(0);
    c.n = 0;
    c.most = host_caps.sdr_white_nits;
    c.average = host_caps.sdr_white_nits;
    c.least = host_caps.min_luminance_nits;
  }
  return OK;
}
EXPORT int GetSupportedLayerPerFrameParameterKey(Vec<Str>&v){ static const char k[]="SDRBrightnessRatio"; v.resize(1); memset(&v.b[0],0,24); v.b[0].b[0]=(u8)((sizeof k-1)*2); memcpy(v.b[0].b+1,k,sizeof k); return OK; }

EXPORT int GetDisplayClientTargetProperty(u32 dev,int&fmt,int&space){
  DEV; Guard g;
  // Choose 10-bit RGBA_1010102 when any active layer carries 10-bit/FP16/HDR
  // pixels or when HDR EDR dimming is active, and 8-bit RGBA_8888 for pure SDR.
  bool want_10bit = (active_gamut == 7 || active_gamut == 8 || active_gamut == 9 || active_gamut == 10) ||
                    (display_over > 1.001f) || (backlight_over > 1.001f);
  for (u32 i = 1; i <= 64 && !want_10bit; i++) {
    if (L[i].used && L[i].has) {
      u32 lf = L[i].nb.fmt;
      if (lf == 34u || lf == 35u || lf == 36u || lf == 39u || L[i].over > 1.001f) want_10bit = true;
    }
  }
  fmt = want_10bit ? 34 : 12;
  space = 0;
  return OK;
}
EXPORT int SetDisplayClientCrop(u32 dev,const Rect&){ DEV; return OK; } EXPORT int SetDisplayClientDamage(u32 dev,const void*){ DEV; return OK; }
EXPORT int SetDisplayPerFrameParameter(u32 dev,const Str&key,const Vec<u8>&v){
  DEV; Guard g;
  float r=0.0f;
  if(strcmp(key.c(),"SDRBrightnessRatio")!=0||v.size()<4)return OK;
  memcpy(&r,v.b,4);
  float o=mdisp_sdr_ratio_to_linear_edr_gain(r);
  if(o>1.001f&&host_edr_active_locked()&&o>host_caps.current_edr_headroom){
    o=host_caps.current_edr_headroom;
  } else if(!host_edr_active_locked()){
    o=0.0f;
  }
  if(fabsf(o-display_over)>0.005f){
    static u32 dsaid;
    if(dsaid++<64)LOG(5,"display: edr_gain=%{public}.3fx (ratio=%{public}.4f)",(double)(o>1.0f?o:1.0f),(double)r);
    display_over=o;
  }
  return OK;
}
EXPORT int SetDisplayConstraint(u32,...){ return OK; } EXPORT int SetDisplayActiveRegion(u32,...){ return OK; }
static void mark_client_target(int fd,u64 size){
  if(fd<0||!size)return;
  const off_t meta_off=(off_t)((size+4095ull)&~4095ull);
  struct stat st={};
  if(fstat(fd,&st)!=0||st.st_size<meta_off+8192)return;
  void*mm=mmap(nullptr,8192,PROT_READ|PROT_WRITE,MAP_SHARED,fd,meta_off);
  if(mm!=MAP_FAILED){
    u32 m=kMacmonyClientTargetMagic;
    memcpy((u8*)mm+kMacmonyClientTargetOffset,&m,sizeof(m));
    __sync_synchronize();
    munmap(mm,8192);
  }
}
EXPORT int CreateLayer(u32 dev,const int*info,u32&id){
  DEV; Guard g;
  for(u32 i=1;i<=64;i++)if(!L[i].used){
    memset(&L[i],0,sizeof L[i]);
    L[i].used=true; L[i].premul=true; L[i].fence=-1; L[i].buf_fd=-1;
    L[i].type=DEVICE; L[i].info_type=info?info[2]:0;
    L[i].alpha=255; L[i].blend=3; id=i;
    static u32 cl_logs;
    if(info&&cl_logs++<16){
      LOG(5,"CreateLayer id=%{public}u info=(%{public}dx%{public}d type=%{public}d bpp=%{public}d fmt=%{public}d)",
          i,info[0],info[1],info[2],info[3],info[4]);
    }
    return OK;
  }
  return FAIL;
}
EXPORT int DestroyLayer(u32 dev,u32 i){ Guard g; LAY(i); if(l.fence>=0)close(l.fence); if(l.buf_fd>=0)close(l.buf_fd); l.used=false; l.fence=-1; l.buf_fd=-1; return OK; }
EXPORT int SetLayerBuffer(u32 dev,u32 i,const BufferHandle&h,int fence){
  Guard g; LAY(i);
  if(l.fence>=0)close(l.fence); l.fence=fence;
  if(l.buf_fd>=0){ close(l.buf_fd); l.buf_fd=-1; }
  l.buf_dev=0; l.buf_ino=0;
  l.has=nb_from(&h,&l.nb);
  if(l.has&&use_vsock&&h.fd>=0){
    l.buf_fd=fcntl(h.fd,F_DUPFD_CLOEXEC,0);
    struct stat st={};
    if(l.buf_fd>=0&&fstat(l.buf_fd,&st)==0){ l.buf_dev=(u64)st.st_dev; l.buf_ino=(u64)st.st_ino; }
  }
  return OK;
}
EXPORT int SetLayerCompositionType(u32 dev,u32 i,int t){ Guard g; LAY(i); l.type=t; return OK; }
EXPORT int SetLayerRegion(u32 dev,u32 i,const Rect&r){ Guard g; LAY(i); l.dst=r; return OK; } EXPORT int SetLayerCrop(u32 dev,u32 i,const Rect&r){ Guard g; LAY(i); l.crop=r; return OK; } EXPORT int SetLayerZorder(u32 dev,u32 i,u32 z){ Guard g; LAY(i); l.z=z; return OK; }
struct Alpha{ bool global,pixel; u8 a0,a1,g; }; EXPORT int SetLayerAlpha(u32 dev,u32 i,const Alpha&a){ Guard g; LAY(i); l.alpha=a.global?a.g:255; return OK; } EXPORT int SetLayerBlendType(u32 dev,u32 i,int b){ Guard g; LAY(i); l.blend=(u32)b; return OK; } EXPORT int SetLayerColor(u32 dev,u32 i,const u32&c){ Guard g; LAY(i); memcpy(&l.color,&c,4); return OK; } EXPORT int SetLayerTransformMode(u32 dev,u32 i,int t){ Guard g; LAY(i); l.tr=t; return OK; }
EXPORT int SetLayerPreMulti(u32 dev,u32 i,bool p){ Guard g; LAY(i); l.premul=p; return OK; }
#define ACCEPT(n) EXPORT int n(u32 dev,u32 i,...){ Guard g; LAY(i); (void)l; return OK; }
ACCEPT(SetLayerVisibleRegion) ACCEPT(SetLayerDirtyRegion)  ACCEPT(SetLayerMaskInfo) ACCEPT(SetLayerCompression) ACCEPT(SetLayerColorKey) ACCEPT(SetLayerPalette)
EXPORT int SetLayerPerFrameParameter(u32 dev,u32 i,const Str&key,const Vec<u8>&v){
  Guard g; LAY(i); float r=0.0f;
  if(strcmp(key.c(),"SDRBrightnessRatio")!=0||v.size()<4)return OK;
  memcpy(&r,v.b,4);
  float o=mdisp_sdr_ratio_to_linear_edr_gain(r);
  if(o>1.001f&&host_edr_active_locked()&&o>host_caps.current_edr_headroom){
    o=host_caps.current_edr_headroom;
  } else if(!host_edr_active_locked()){
    o=0.0f;
  }
  if(fabsf(o-l.over)>0.005f){
    static u32 said;
    if(said++<64)LOG(5,"layer %{public}u: edr_gain=%{public}.3fx (ratio=%{public}.4f)",i,(double)(o>1.0f?o:1.0f),(double)r);
  }
  l.over=o;
  return OK;
}
EXPORT int SetDisplayClientBuffer(u32 dev,const BufferHandle&h,int fence){ DEV; Guard g; if(fbfence>=0)close(fbfence); fbfence=fence; if(fbfd>=0){ close(fbfd); fbfd=-1; } hasfb=nb_from(&h,&fb); fb_fresh=hasfb; if(hasfb&&use_vsock&&h.fd>=0){ fbfd=fcntl(h.fd,F_DUPFD_CLOEXEC,0); mark_client_target(h.fd,fb.size); } return OK; }
static bool shows(const NB&n){ return d_screen(n.fmt,n.usage); }
static bool full(const Layer&l){
  bool dst_ok=!l.dst.x&&!l.dst.y&&
              ((l.dst.w==SW&&l.dst.h==SH)||
               (PHY_W>0&&PHY_H>0&&l.dst.w==PHY_W&&l.dst.h==PHY_H)||
               (BOOT_SW>0&&BOOT_SH>0&&l.dst.w==BOOT_SW&&l.dst.h==BOOT_SH));
  return dst_ok&&(!l.crop.w||(!l.crop.x&&!l.crop.y&&l.crop.w==(int)l.nb.w&&l.crop.h==(int)l.nb.h));
}
static bool is_cursor_layer(const Layer& l) {
  if (!l.used || !l.has || l.buf_fd < 0) return false;
  if (l.type != CURSOR && l.info_type != 3) return false;
  if (l.nb.fmt != 12u && l.nb.fmt != 20u) return false;
  if (l.nb.w == 0u || l.nb.h == 0u ||
      l.nb.w > kMacmonyDispMaxCursorDim || l.nb.h > kMacmonyDispMaxCursorDim) return false;
  if (l.tr != 0 || l.alpha == 0u) return false;
  return true;
}
static u64 hash_cursor_pixels(const u8* data, size_t n, bool* all_zero = nullptr) {
  // 4-way unrolled FNV-1a mix breaks the serial multiply dependency chain so
  // hashing a persistent-mapped 1 MiB 512x512 cursor takes ~25 us instead of
  // triggering 256 page faults + SMP TLB shootdowns per move.
  constexpr u64 kPrime = 1099511628211ull;
  u64 h0 = 14695981039346656037ull;
  u64 h1 = 14695981039346656037ull ^ 0x9E3779B97F4A7C15ull;
  u64 h2 = 14695981039346656037ull ^ 0xBF58476D1CE4E5B9ull;
  u64 h3 = 14695981039346656037ull ^ 0x94D049BB133111EBull;
  u64 nonzero = 0ull;
  size_t i = 0;
  for (; i + 32 <= n; i += 32) {
    u64 w0, w1, w2, w3;
    memcpy(&w0, data + i, 8);
    memcpy(&w1, data + i + 8, 8);
    memcpy(&w2, data + i + 16, 8);
    memcpy(&w3, data + i + 24, 8);
    nonzero |= (w0 | w1 | w2 | w3);
    h0 = (h0 ^ w0) * kPrime;
    h1 = (h1 ^ w1) * kPrime;
    h2 = (h2 ^ w2) * kPrime;
    h3 = (h3 ^ w3) * kPrime;
  }
  u64 h = ((h0 ^ (h1 >> 1)) * kPrime) ^ ((h2 ^ (h3 >> 1)) * kPrime);
  for (; i + 8 <= n; i += 8) {
    u64 w = 0;
    memcpy(&w, data + i, 8);
    nonzero |= w;
    h = (h ^ w) * kPrime;
  }
  for (; i < n; i++) {
    nonzero |= (u64)data[i];
    h = (h ^ (u64)data[i]) * kPrime;
  }
  if (all_zero) *all_zero = (nonzero == 0ull);
  return h;
}
struct CursorSnap {
  bool valid;
  int x, y;
  u32 w, h, stride, fmt;
  u64 buf_size;
  u64 buf_dev, buf_ino;
  bool premul;
  int fd;
  int fence;
  bool owns_fd;
};
static void cursor_map_release_locked() {
  if (cursor_map_ptr) {
    munmap(cursor_map_ptr, cursor_map_size);
    cursor_map_ptr = nullptr;
    cursor_map_size = 0;
  }
  if (cursor_map_fd >= 0) {
    close(cursor_map_fd);
    cursor_map_fd = -1;
  }
  cursor_map_dev = 0;
  cursor_map_ino = 0;
}
static void cursor_send_hide_locked() {
  if (!__atomic_load_n(&cursor_sent_visible, __ATOMIC_RELAXED)) return;
  __atomic_store_n(&cursor_sent_visible, false, __ATOMIC_RELEASE);
  cursor_sent_hash = 0;
  MacmonyDispCursorHeader ch = {0, 0, 0u, 0u, 0u, 0u, 0u, 0u};
  MacmonyDispHeader hdr = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_CURSOR, (u32)sizeof(ch), 0u, 0u};
  if (mdisp_validate_cursor(hdr, ch)) {
    (void)vsock_send_packet(hdr, &ch, sizeof(ch));
  }
}
static void vsock_emit_cursor(const CursorSnap& c) {
  if (c.fence >= 0) {
    pollfd p = {c.fence, POLLIN, 0};
    poll(&p, 1, 500);
    close(c.fence);
  }
  auto close_caller_fd = [&]() {
    if (c.owns_fd && c.fd >= 0) close(c.fd);
  };
  pthread_mutex_lock(&cursor_mu);
  if (!c.valid) {
    cursor_map_release_locked();
    close_caller_fd();
    cursor_send_hide_locked();
    pthread_mutex_unlock(&cursor_mu);
    return;
  }
  u64 pixel_bytes = (u64)c.stride * (u64)c.h;
  if (c.fd < 0 || !pixel_bytes || pixel_bytes > c.buf_size) {
    close_caller_fd();
    pthread_mutex_unlock(&cursor_mu);
    return;
  }
  // Reuse persistent mmap across cursor moves when the underlying BufferHandle
  // inode and size are unchanged to eliminate per-move page faults and TLB shootdowns.
  bool cache_hit = (cursor_map_ptr != nullptr && cursor_map_fd >= 0 &&
                    cursor_map_size == (size_t)pixel_bytes &&
                    c.buf_ino != 0ull && c.buf_dev == cursor_map_dev && c.buf_ino == cursor_map_ino);
  int active_fd = -1;
  void* mm = nullptr;
  bool unmap_after = false;
  bool close_active_after = false;
  if (cache_hit) {
    active_fd = cursor_map_fd;
    mm = cursor_map_ptr;
    close_caller_fd();
  } else {
    cursor_map_release_locked();
    int cache_fd = -1;
    if (c.buf_ino != 0ull) {
      cache_fd = c.owns_fd ? c.fd : fcntl(c.fd, F_DUPFD_CLOEXEC, 0);
    }
    int map_fd = (cache_fd >= 0) ? cache_fd : c.fd;
    void* mapped = mmap(nullptr, (size_t)pixel_bytes, PROT_READ, MAP_SHARED, map_fd, 0);
    if (mapped == MAP_FAILED) {
      if (cache_fd >= 0) close(cache_fd);
      else close_caller_fd();
      pthread_mutex_unlock(&cursor_mu);
      return;
    }
    if (cache_fd >= 0) {
      cursor_map_fd = cache_fd;
      cursor_map_ptr = mapped;
      cursor_map_size = (size_t)pixel_bytes;
      cursor_map_dev = c.buf_dev;
      cursor_map_ino = c.buf_ino;
      active_fd = cursor_map_fd;
      mm = cursor_map_ptr;
    } else {
      active_fd = c.fd;
      mm = mapped;
      unmap_after = true;
      close_active_after = c.owns_fd;
    }
  }
  cpu_sync(active_fd, false);
  bool all_zero = false;
  u64 h = hash_cursor_pixels((const u8*)mm, (size_t)pixel_bytes, &all_zero);
  if (all_zero) {
    // ScreenPointer::SetInvisible submits an all-transparent 512x512 cursor buffer:
    // hide the host hardware cursor with a 40-byte packet instead of sending 1 MiB of zeros.
    publish_cursor_pos_locked(false, 0, 0);
    cursor_send_hide_locked();
  } else {
    // ScreenPointer::Move passes (physX - w/2, physY - h/2) into UpdateHardwareCursor;
    // publish the exact HarmonyOS logical cursor hotspot for closed-loop zero-drift tracking.
    publish_cursor_pos_locked(true, c.x + (int32_t)(c.w / 2u), c.y + (int32_t)(c.h / 2u));
    bool vis = __atomic_load_n(&cursor_sent_visible, __ATOMIC_RELAXED);
    bool pixels_changed = !vis ||
                          c.w != cursor_sent_w || c.h != cursor_sent_h ||
                          c.stride != cursor_sent_stride ||
                          c.fmt != cursor_sent_fmt || h != cursor_sent_hash;
    bool pos_changed = !vis || c.x != cursor_sent_x || c.y != cursor_sent_y;
    if (pixels_changed || pos_changed) {
      u32 flags = MDISP_CURSOR_VISIBLE |
                  (pixels_changed ? MDISP_CURSOR_HAS_PIXELS : 0u) |
                  (c.premul ? MDISP_CURSOR_PREMULTIPLIED : 0u);
      u32 send_bytes = pixels_changed ? (u32)pixel_bytes : 0u;
      MacmonyDispCursorHeader ch = {c.x, c.y, c.w, c.h, c.stride, c.fmt, flags, send_bytes};
      MacmonyDispHeader hdr = {kMacmonyDispMagic, kMacmonyDispVersion, MDISP_CURSOR,
                               (u32)(sizeof(ch) + send_bytes), 0u, 0u};
      if (mdisp_validate_cursor(hdr, ch)) {
        if (vsock_send_packet(hdr, &ch, sizeof(ch), pixels_changed ? mm : nullptr, send_bytes)) {
          __atomic_store_n(&cursor_sent_visible, true, __ATOMIC_RELEASE);
          cursor_sent_x = c.x; cursor_sent_y = c.y;
          cursor_sent_w = c.w; cursor_sent_h = c.h; cursor_sent_stride = c.stride;
          cursor_sent_fmt = c.fmt; cursor_sent_hash = h;
          static u32 cur_logs;
          if (cur_logs++ < 8) {
            LOG(5, "hardcursor active: %{public}ux%{public}u fmt=%{public}u at %{public}d,%{public}d px=%{public}u",
                c.w, c.h, c.fmt, c.x, c.y, send_bytes);
          }
        }
      }
    }
  }
  cpu_sync(active_fd, true);
  if (unmap_after) {
    munmap(mm, (size_t)pixel_bytes);
    if (close_active_after) close(active_fd);
  }
  pthread_mutex_unlock(&cursor_mu);
}
static float read_buffer_mhdr_gain(int fd, u64 size) {
  if (fd < 0 || !size) return 0.0f;
  const off_t meta_off = (off_t)((size + 4095ull) & ~4095ull);
  struct stat st = {};
  if (fstat(fd, &st) != 0 || st.st_size < meta_off + 8192) return 0.0f;
  void* mm = mmap(nullptr, 8192, PROT_READ, MAP_SHARED, fd, meta_off);
  if (mm == MAP_FAILED) return 0.0f;
  MacmonyHdrMetaTag mhdr = {};
  __sync_synchronize();
  memcpy(&mhdr, (const u8*)mm + kMacmonyHdrMetaOffset, sizeof(mhdr));
  munmap(mm, 8192);
  if (mhdr.magic == kMacmonyHdrMetaMagic && mdisp_is_finite_f32(mhdr.edr_gain) &&
      mhdr.edr_gain > 1.001f && mhdr.edr_gain <= 16.0f) {
    return mhdr.edr_gain;
  }
  return 0.0f;
}
EXPORT int PrepareDisplayLayers(u32 dev,bool&flush){ DEV; Guard g; nstack=0; bool ok=false; shown=0; active_cursor=0;
  if(use_vsock){
    u32 active=0, only_id=0;
    for(u32 i=1;i<=64;i++){
      Layer&l=L[i];
      if(!l.used||(l.type==DEVICE&&!l.has))continue;
      if(is_cursor_layer(l)&&active_cursor==0){
        active_cursor=i;
        continue;
      }
      active++; only_id=i;
    }
    if(active==1){
      Layer&l=L[only_id];
      bool direct_fmt=(l.nb.fmt==11||l.nb.fmt==12||l.nb.fmt==19||l.nb.fmt==20||l.nb.fmt==34||l.nb.fmt==39);
      if(l.type==DEVICE&&l.has&&l.buf_fd>=0&&!l.tr&&l.alpha==255&&direct_fmt&&
         l.nb.w==(u32)SW&&l.nb.h==(u32)SH&&full(l)){
        ok=true; shown=only_id;
      }
    }
  } else {
    ok=true;
    for(u32 i=1;i<=64&&ok;i++){ Layer&l=L[i]; if(!l.used||(l.type==DEVICE&&!l.has))continue; bool plain=l.type==7; if(l.type==CLIENT||l.type==5||l.type==6||l.tr>3||(!plain&&(!l.has||!shows(l.nb)))||nstack==MAXL){ ok=false; break; } u32 k=nstack++; while(k&&L[stack[k-1]].z>l.z){ stack[k]=stack[k-1]; k--; } stack[k]=i; }
    if(!nstack)ok=false; if(!ok)nstack=0;
    if(ok&&nstack==1){ Layer&l=L[stack[0]]; if(l.type!=7&&!l.tr&&full(l)&&l.alpha==255&&(l.nb.fmt<24||l.nb.fmt==34||l.nb.fmt==39)){ shown=stack[0]; nstack=0; } }
  }
  static u64 sig; u64 h=ok; for(u32 i=1;i<=64;i++)if(L[i].used){ Layer&l=L[i]; u64 dw=(i==active_cursor)?0ull:(u64)l.dst.w; u64 dh=(i==active_cursor)?0ull:(u64)l.dst.h; h=h*1000003+(u64)(l.type*64+l.info_type*16+l.has*32+l.tr)*131+l.nb.fmt+l.z*977+dw*7+dh; } if(h!=sig){ sig=h; static int said; if(said++<60)for(u32 i=1;i<=64;i++)if(L[i].used){ Layer&l=L[i]; u32 lp=0,lt=0,lh=0; if(l.buf_fd>=0&&l.nb.size>0){ void*mm=mmap(nullptr,8192,PROT_READ,MAP_SHARED,l.buf_fd,(off_t)((l.nb.size+4095ull)&~4095ull)); if(mm!=MAP_FAILED){ for(u32 k=0;k<15u;k++){ const u8*e=(const u8*)mm+4u+k*512u; u32 kk=0,kl=0; memcpy(&kk,e,4); memcpy(&kl,e+4,4); if(kk==2u&&kl>=16u){ memcpy(&lp,e+8,4); memcpy(&lt,e+12,4); } if(kk==4u&&kl>=4u){ memcpy(&lh,e+8,4); } } munmap(mm,8192); } } LOG(5,"%{public}s layer %{public}u z %{public}u type %{public}d/%{public}d fmt %{public}u buf %{public}ux%{public}u at %{public}d,%{public}d %{public}dx%{public}d crop %{public}dx%{public}d turn %{public}d alpha %{public}u blend %{public}u has %{public}d cs=%{public}u/%{public}u hdr=%{public}u",ok?"mac":"guest",i,l.z,l.type,l.info_type,l.nb.fmt,l.nb.w,l.nb.h,l.dst.x,l.dst.y,l.dst.w,l.dst.h,l.crop.w,l.crop.h,l.tr,l.alpha,l.blend,l.has,lp,lt,lh); } }
  use_layer=ok; fb_fresh=false;
  for(u32 i=1;i<=64;i++)L[i].wanted_client=L[i].used&&!ok&&i!=active_cursor&&L[i].type!=CLIENT;
  flush=!ok; return OK; }
EXPORT int GetDisplayCompChange(u32 dev,Vec<u32>&ids,Vec<int>&types){ DEV; Guard g; u32 n=0; for(u32 i=1;i<=64;i++)n+=L[i].wanted_client; ids.resize(n); types.resize(n); n=0; for(u32 i=1;i<=64;i++)if(L[i].wanted_client){ ids.b[n]=i; types.b[n++]=CLIENT; } return OK; }
EXPORT int Commit(u32 dev,int&fence){ DEV; fence=-1; pthread_mutex_lock(&M);
  CursorSnap csnap = {};
  csnap.fd = -1; csnap.fence = -1; csnap.owns_fd = true;
  bool emit_commit_cursor = false;
  if (use_vsock) {
    bool direct_hwc = __atomic_load_n(&hwc_cursor_direct_active, __ATOMIC_ACQUIRE);
    if (active_cursor && is_cursor_layer(L[active_cursor])) {
      Layer& cl = L[active_cursor];
      if (direct_hwc) {
        // UpdateHardwareCursor is already delivering fresher pointer coordinates
        // directly from multimodalinput; avoid overwriting it with stale frame-rate
        // cursor coordinates while still releasing any layer acquire fence cleanly.
        if (cl.fence >= 0) { close(cl.fence); cl.fence = -1; }
      } else {
        emit_commit_cursor = true;
        csnap.valid = true;
        // HarmonyOS centers the pointer icon inside a 512x512 cursor layer and
        // clamps dst.x/dst.y at 0 with non-zero crop.x/crop.y near screen edges.
        // Subtract crop origin so host Metal places the full texture at exact
        // signed framebuffer coordinates and GPU-clips the edges cleanly.
        csnap.x = cl.dst.x - cl.crop.x;
        csnap.y = cl.dst.y - cl.crop.y;
        csnap.w = cl.nb.w; csnap.h = cl.nb.h;
        csnap.stride = cl.nb.stride; csnap.fmt = cl.nb.fmt;
        csnap.buf_size = cl.nb.size; csnap.premul = cl.premul;
        csnap.buf_dev = cl.buf_dev; csnap.buf_ino = cl.buf_ino;
        csnap.fd = fcntl(cl.buf_fd, F_DUPFD_CLOEXEC, 0);
        csnap.fence = cl.fence; cl.fence = -1;
      }
    } else if (!direct_hwc) {
      emit_commit_cursor = true;
    }
  }
  Frame f={}; f.fb_fd=-1; f.fence=-1; f.gamut=active_gamut;
  if(use_layer&&nstack){ for(u32 i=0;i<nstack;i++){ Layer&l=L[stack[i]]; PL&p=f.l[f.n]; if(!l.used)continue; p.nb=l.nb; p.dst[0]=l.dst.x; p.dst[1]=l.dst.y; p.dst[2]=l.dst.w; p.dst[3]=l.dst.h; p.crop[0]=l.crop.x; p.crop[1]=l.crop.y; p.crop[2]=l.crop.w?l.crop.w:(int)l.nb.w; p.crop[3]=l.crop.h?l.crop.h:(int)l.nb.h; p.alpha=l.alpha; p.blend=l.blend; p.flags=(l.type==7)|((u32)l.tr&3)<<2; p.color=l.color; f.over[f.n]=l.over; f.fences[f.n++]=l.fence; l.fence=-1; } if(f.n)f.nb=f.l[0].nb; else { pthread_mutex_unlock(&M); if(emit_commit_cursor)vsock_emit_cursor(csnap); return OK; } }
  else if(use_layer&&shown&&L[shown].used&&L[shown].has){
    f.nb=L[shown].nb;
    f.log_w=f.nb.w; f.log_h=f.nb.h;
    if(use_vsock&&L[shown].buf_fd>=0){ f.fb_fd=fcntl(L[shown].buf_fd,F_DUPFD_CLOEXEC,0); mark_client_target(L[shown].buf_fd,L[shown].nb.size); }
    // When L[shown].over > 1.0, render_service drew L[shown] UNDIMMED and asked
    // HWC to dim it by 1/over before boosting backlight -> net gain is 1.0x.
    // Otherwise use the exact per-buffer MHDR gain stamped by RSUniRenderThread.
    if(L[shown].over>1.001f){
      f.use_mhdr_gain=false;
      f.over[0]=0.0f;
    } else {
      f.use_mhdr_gain=true;
      f.over[0]=host_edr_active_locked()?display_over:0.0f;
    }
    f.fence=L[shown].fence; L[shown].fence=-1;
  }
  else if(hasfb&&(!use_vsock||fb_fresh)){
    f.nb=fb; f.fb_fd=fbfd>=0?fcntl(fbfd,F_DUPFD_CLOEXEC,0):-1;
    // In ROG mode (SW x SH != PHY_W x PHY_H), render_service composites layers
    // stretched into the physical-mode client target fb (PHY_W x PHY_H).
    // Report the active logical scene dimensions (SW x SH) whenever a full-screen
    // desktop layer matches SW x SH so the host keeps a rock-solid viewport across
    // 1-layer DEVICE <-> multi-layer CLIENT transitions (e.g. Browser WebView).
    f.log_w=fb.w; f.log_h=fb.h;
    if(SW>0&&SH>0&&((u32)SW!=fb.w||(u32)SH!=fb.h)){
      for(u32 i=1;i<=64;i++){
        if(!L[i].used||i==active_cursor||!L[i].has)continue;
        if(L[i].nb.w==(u32)SW&&L[i].nb.h==(u32)SH&&full(L[i])){
          f.log_w=(u32)SW; f.log_h=(u32)SH;
          break;
        }
      }
    }
    // In CLIENT composition, RSHardwareThread dimmed SDR layers by their
    // per-frame SDRBrightnessRatio (L[i].over) on this exact commit. Never
    // override with frame-ahead SetDisplayBacklight (backlight_over).
    float ov=display_over;
    for(u32 i=1;i<=64;i++)if(L[i].used&&i!=active_cursor&&L[i].over>ov)ov=L[i].over;
    if(ov<=1.001f&&(fb.fmt==34u||fb.fmt==39u)){
      for(u32 i=1;i<=64;i++){
        if(L[i].used&&i!=active_cursor&&L[i].has&&L[i].buf_fd>=0&&(L[i].nb.fmt==34u||L[i].nb.fmt==39u)){
          float g=read_buffer_mhdr_gain(L[i].buf_fd,L[i].nb.size);
          if(g>ov)ov=g;
        }
      }
    }
    f.use_mhdr_gain=false;
    f.over[0]=host_edr_active_locked()?ov:0.0f;
    f.fence=fbfence; fbfence=-1;
  }
  else {
    // CLIENT composition requested without a fresh client target on this commit:
    // keep the previous displayed frame instead of presenting a stale/uncomposited
    // layer buffer, while still delivering any hardware cursor update.
    for(u32 i=1;i<=64;i++)if(L[i].used&&L[i].fence>=0){ close(L[i].fence); L[i].fence=-1; }
    pthread_mutex_unlock(&M);
    if(emit_commit_cursor)vsock_emit_cursor(csnap);
    return OK;
  }
  if(emit_commit_cursor){
    // Emit hardware cursor update immediately (fire-and-forget, unlocked) so
    // pointer motion hits the 120 Hz Metal overlay with zero frame-queue wait.
    pthread_mutex_unlock(&M);
    vsock_emit_cursor(csnap);
    pthread_mutex_lock(&M);
  }
  while(qh-qt==16||(use_vsock&&X.submits-vsock_done_seq>=2))pthread_cond_wait(&CV,&M);
  f.seq=++X.submits; Qf[qh++&15]=f; if(!frames++)LOG(5,"first frame %{public}ux%{public}u format %{public}u usage=0x%{public}llx",f.nb.w,f.nb.h,f.nb.fmt,(unsigned long long)f.nb.usage); pthread_cond_broadcast(&CV);
  if(use_vsock){
    // Pipeline up to 1 frame in flight: wait until the previous frame (f.seq - 1)
    // has finished snapshotting on host Metal (MDISP_DONE) before Commit() returns.
    // Because HarmonyOS releases buffer N-1 (not active front buffer N) when
    // Commit(N) completes, this overlaps host snapshotBlit with next-frame rendering
    // while guaranteeing even a 2-buffer swapchain never overwrites an in-flight buffer.
    u64 wait_seq = (f.seq > 1u) ? (f.seq - 1u) : 0u;
    u32 slow_waits = 0;
    while(vsock_done_seq<wait_seq){
      timespec ts={};
      clock_gettime(CLOCK_REALTIME,&ts);
      ts.tv_sec+=2;
      if(pthread_cond_timedwait(&CV,&M,&ts)==ETIMEDOUT&&vsock_done_seq<wait_seq){
        if(++slow_waits<=8)LOG(6,"vsock Commit wait >2s seq=%{public}llu wait=%{public}llu done=%{public}llu",(unsigned long long)f.seq,(unsigned long long)wait_seq,(unsigned long long)vsock_done_seq);
      }
    }
  }
  fence=use_vsock?-1:hand(f.seq); pthread_mutex_unlock(&M); return OK; }
// Direct hardware cursor fast path invoked by multimodalinput (ScreenPointer::Move
// / SetInvisible) independent of render_service frame commits, delivering real-time
// HarmonyOS pointer updates at up to host refresh rate with zero frame-queue wait.
EXPORT int UpdateHardwareCursor(u32 dev, int x, int y, const BufferHandle* h) {
  DEV;
  if (!use_vsock) return UNSUPPORTED;
  if (!h || h->fd < 0) return BAD;
  NB nb = {};
  if (!nb_from(h, &nb)) return BAD;
  if (nb.fmt != 12u && nb.fmt != 20u) return BAD;
  if (nb.w == 0u || nb.h == 0u ||
      nb.w > kMacmonyDispMaxCursorDim || nb.h > kMacmonyDispMaxCursorDim) return BAD;
  u64 pixel_bytes = (u64)nb.stride * (u64)nb.h;
  if (!pixel_bytes || pixel_bytes > nb.size) return BAD;
  struct stat st = {};
  u64 buf_dev = 0, buf_ino = 0;
  if (fstat(h->fd, &st) == 0) {
    buf_dev = (u64)st.st_dev;
    buf_ino = (u64)st.st_ino;
  }
  CursorSnap csnap = {};
  csnap.valid = true;
  csnap.x = x;
  csnap.y = y;
  csnap.w = nb.w;
  csnap.h = nb.h;
  csnap.stride = nb.stride;
  csnap.fmt = nb.fmt;
  csnap.buf_size = nb.size;
  csnap.buf_dev = buf_dev;
  csnap.buf_ino = buf_ino;
  csnap.premul = true;
  csnap.fd = h->fd;
  csnap.fence = -1;
  csnap.owns_fd = false;
  __atomic_store_n(&hwc_cursor_direct_active, true, __ATOMIC_RELEASE);
  if (__atomic_load_n(&hwc_cursor_stats_enabled, __ATOMIC_RELAXED)) {
    __atomic_fetch_add(&hwc_cursor_frame_count, 1u, __ATOMIC_RELAXED);
  }
  vsock_emit_cursor(csnap);
  static u32 direct_logs;
  if (direct_logs++ < 8) {
    LOG(5, "UpdateHardwareCursor active: %{public}ux%{public}u fmt=%{public}u at %{public}d,%{public}d",
        nb.w, nb.h, nb.fmt, x, y);
  }
  return OK;
}
EXPORT int EnableHardwareCursorStats(u32 dev, bool enable) {
  DEV;
  if (!use_vsock) return UNSUPPORTED;
  pthread_mutex_lock(&cursor_mu);
  __atomic_store_n(&hwc_cursor_stats_enabled, enable, __ATOMIC_RELEASE);
  if (enable) {
    __atomic_store_n(&hwc_cursor_frame_count, 0u, __ATOMIC_RELAXED);
    __atomic_store_n(&hwc_cursor_vsync_count, 0u, __ATOMIC_RELAXED);
  }
  pthread_mutex_unlock(&cursor_mu);
  return OK;
}
EXPORT int GetHardwareCursorStats(u32 dev, u32& frameCount, u32& vsyncCount) {
  DEV;
  if (!use_vsock) return UNSUPPORTED;
  frameCount = __atomic_load_n(&hwc_cursor_frame_count, __ATOMIC_ACQUIRE);
  vsyncCount = __atomic_load_n(&hwc_cursor_vsync_count, __ATOMIC_ACQUIRE);
  return OK;
}
// the buffer shown before is free once the frame of the latest commit is on the screen
EXPORT int GetDisplayReleaseFence(u32 dev,Vec<u32>&ids,Vec<int>&fds){ DEV; pthread_mutex_lock(&M); u32 n=0,k[64]; for(u32 i=1;i<=64;i++)if(L[i].used&&L[i].has)k[n++]=i; u64 s=X.submits; ids.resize(n); fds.resize(n); for(u32 i=0;i<n;i++){ ids.b[i]=k[i]; fds.b[i]=use_vsock?-1:hand(s); } pthread_mutex_unlock(&M); return OK; }
#define NOPE(n) EXPORT int n(...){ return UNSUPPORTED; }
NOPE(CreateVirtualDisplay) NOPE(DestroyVirtualDisplay) NOPE(SetVirtualDisplayBuffer) NOPE(FastPresent) NOPE(GetDisplayIdentificationData) NOPE(GetDisplayVCPFeature) NOPE(SetDisplayVCPFeature) NOPE(SetTunnelLayerBuffer) NOPE(SetTunnelLayerId) NOPE(SetTunnelLayerPosition) NOPE(SetTunnelLayerProperty) NOPE(CommitTunnelLayer) NOPE(SetDisplayOverlayResolution) NOPE(GetLayerColor) NOPE(GetLayerAlpha) NOPE(GetLayerSize) NOPE(GetLayerColorKey) NOPE(GetLayerPalette) NOPE(GetLayerCompression) NOPE(SetLayerReadback) NOPE(InvokeLayerCmd) NOPE(GetDumpInfo) NOPE(UpdateConfig)
