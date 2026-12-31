// Video: replaces the vendor's libOMX_Core.z.so. A standard OpenMAX IL 1.1 core
// with one component per codec; the bitstream goes either to the macOS host
// VideoToolbox server over AF_VSOCK (vsock_video.h) or to the Android MediaCodec
// host over Unix socket (protocol/video.h), and decoded NV12/NV21/P010 pictures
// arrive in HarmonyOS shared screen buffers.
#include "link.h"
#include "ohos.h"
#include <linux/vm_sockets.h>
#include <sched.h>
#include <stdarg.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#ifndef MFD_CLOEXEC
#define MFD_CLOEXEC 1u
#endif
#ifndef SO_VM_SOCKETS_BUFFER_SIZE
#define SO_VM_SOCKETS_BUFFER_SIZE 0
#endif
#ifndef SO_VM_SOCKETS_BUFFER_MAX_SIZE
#define SO_VM_SOCKETS_BUFFER_MAX_SIZE 2
#endif
#define LOG(l,...) HiLogPrint(3,l,0xD001400,"mshvideo",__VA_ARGS__)
typedef int64_t i64;
#include "video.h"
#include "vsock_video.h"
#include "display/vsock_disp.h"
enum : u32 { OK=0, BadName=0x80001003, BadParam=0x80001005, NotImpl=0x80001006, NoRes=0x80001000, BadIndex=0x8000101A, NoMore=0x8000100E, BadState=0x80001018 };
enum { Loaded=1, Idle=2, Executing=3, Pause=4 }; enum { cState, cFlush, cDisable, cEnable }; enum { evDone, evError, evMark, evPort }; enum { fEOS=1, fCORRUPT=8, fSYNC=0x20, fCONFIG=0x80 };
struct Hdr { u32 size,ver; u8*buf; u32 alloc,filled,off; void*app,*plat,*inpriv,*outpriv,*mark,*markdata; u32 tick; i64 ts; u32 flags,outport,inport; }; static_assert(sizeof(Hdr)==112);
struct PortDef { u32 size,ver,port,dir,count,mincount,bufsize,enabled,populated,domain; const char*mime; void*native; u32 w,h; int stride; u32 slice,bitrate,rate,conceal,coding,color; void*win; u32 contiguous,align; }; static_assert(sizeof(PortDef)==112);
struct Comp; struct Calls { u32(*event)(Comp*,void*,u32,u32,u32,void*); u32(*emptied)(Comp*,void*,Hdr*); u32(*filled)(Comp*,void*,Hdr*); };
struct Table { u32 size,ver; void*priv,*app; u32(*version)(Comp*,char*,u32*,u32*,void*); u32(*command)(Comp*,u32,u32,void*); u32(*getp)(Comp*,u32,void*); u32(*setp)(Comp*,u32,const void*); u32(*getc)(Comp*,u32,void*); u32(*setc)(Comp*,u32,const void*); u32(*ext)(Comp*,const char*,u32*); u32(*state)(Comp*,u32*); u32(*tunnel)(Comp*,u32,void*,u32,void*);
  u32(*use)(Comp*,Hdr**,u32,void*,u32,u8*); u32(*alloc)(Comp*,Hdr**,u32,void*,u32); u32(*free_)(Comp*,u32,Hdr*); u32(*empty)(Comp*,Hdr*); u32(*fill)(Comp*,Hdr*); u32(*calls)(Comp*,Calls*,void*); u32(*deinit)(Comp*); u32(*egl)(Comp*,Hdr**,u32,void*,void*); u32(*role)(Comp*,u8*,u32); };
struct Kind { const char*name,*role; int codec,coding; bool enc; }; static const Kind kinds[]={ {"OMX.hisi.video.decoder.hevc","video_decoder.hevc",1,11,false}, {"OMX.hisi.video.decoder.avc","video_decoder.avc",0,7,false},
  {"OMX.hisi.video.encoder.hevc","video_encoder.hevc",1,11,true}, {"OMX.hisi.video.encoder.avc","video_encoder.avc",0,7,true},
};
struct Dyn { int type; BufferHandle*b; }; // a picture to encode: the buffer changes each time
template<class T,int N> struct Ring { T v[N]; u32 h=0,t=0; bool empty()const{ return h==t; } u32 n()const{ return h-t; } bool put(T x){ if(h-t==N)return false; v[h++%N]=x; return true; } T get(){ return v[t++%N]; } };
struct Cmd { u32 c,p; }; struct Ans { int status,ready,inflight; u32 w,h,pixfmt,cicp; int pad; i64 pts; };
enum { PHONE=1 };
static u32 next_id=1;

static int vsock_video_connect() {
  int s = socket(AF_VSOCK, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (s < 0) return -1;
  // Raise the Linux AF_VSOCK credit window from its 256 KiB default to 4 MiB so
  // cold first-revolution or CPU-fallback 4K 10-bit P010 frames do not stall on
  // ~100 credit-update round-trips per frame.
  u64 buf_sz = 4ull << 20;
  (void)setsockopt(s, AF_VSOCK, SO_VM_SOCKETS_BUFFER_MAX_SIZE, &buf_sz, sizeof(buf_sz));
  (void)setsockopt(s, AF_VSOCK, SO_VM_SOCKETS_BUFFER_SIZE, &buf_sz, sizeof(buf_sz));
  u32 port = kMacmonyVideoDefaultPort;
  if (const char* ep = getenv("MACMONY_VIDEO_VSOCK_PORT"); ep && ep[0]) {
    unsigned long parsed = strtoul(ep, nullptr, 10);
    if (parsed > 0 && parsed <= 0xFFFFFFFFul) port = (u32)parsed;
  }
  sockaddr_vm sa;
  memset(&sa, 0, sizeof sa);
  sa.svm_family = AF_VSOCK;
  sa.svm_cid = VMADDR_CID_HOST;
  sa.svm_port = port;
  if (connect(s, (sockaddr*)&sa, sizeof sa) < 0) {
    close(s);
    return -1;
  }
  return s;
}

static bool prefer_vsock_video() {
  const char* tr = getenv("MACMONY_VIDEO_TRANSPORT");
  if (tr && !strcmp(tr, "unix")) return false;
  if (tr && !strcmp(tr, "vsock")) return true;
  if (getenv("MACMONY_VIDEO_VSOCK_PORT") != nullptr) return true;
  return access(MSHDISP, F_OK) != 0;
}

static bool vsock_recv_reply(int fd, MacmonyVideoHeader& hdr, MacmonyVideoReply& rep) {
  if (!mvid_recv_all(fd, &hdr, sizeof hdr)) return false;
  if (hdr.magic != kMacmonyVideoMagic || hdr.version != kMacmonyVideoVersion) return false;
  if (hdr.payload_len < sizeof(MacmonyVideoReply) || hdr.payload_len > kMacmonyVideoMaxPayload) return false;
  if (!mvid_recv_all(fd, &rep, sizeof rep)) return false;
  return true;
}

static void swap_uv_row_in_place(u8* row_ptr, size_t len, u32 bpc) {
  if (bpc == 1u) {
    for (size_t x = 0; x + 1 < len; x += 2) {
      u8 t = row_ptr[x];
      row_ptr[x] = row_ptr[x + 1];
      row_ptr[x + 1] = t;
    }
  } else {
    for (size_t x = 0; x + 3 < len; x += 4) {
      u8 t0 = row_ptr[x], t1 = row_ptr[x + 1];
      row_ptr[x] = row_ptr[x + 2];
      row_ptr[x + 1] = row_ptr[x + 3];
      row_ptr[x + 2] = t0;
      row_ptr[x + 3] = t1;
    }
  }
}

static void copy_swap_uv_row(u8* dst, const u8* src, size_t len, u32 bpc) {
  if (bpc == 1u) {
    for (size_t x = 0; x + 1 < len; x += 2) {
      dst[x] = src[x + 1];
      dst[x + 1] = src[x];
    }
  } else {
    for (size_t x = 0; x + 3 < len; x += 4) {
      dst[x] = src[x + 2];
      dst[x + 1] = src[x + 3];
      dst[x + 2] = src[x];
      dst[x + 3] = src[x + 1];
    }
  }
}

static bool scatter_nv_frame_to_buffer(int sock_fd,
                                       const MacmonyVideoReply& rep,
                                       u32 color,
                                       BufferHandle* b,
                                       u8*& scratch,
                                       size_t& scratch_cap) {
  const size_t y_bytes = rep.y_bytes;
  const size_t uv_bytes = rep.uv_bytes;
  const size_t total = y_bytes + uv_bytes;
  const u32 bpc = (rep.pixel_format == MVID_PIXFMT_P010) ? 2u : 1u;
  const bool want_10 = (color == 35u || color == 36u);
  const bool swap_uv = (color == 25u || color == 36u);
  const u32 w = rep.width;
  const u32 h = rep.height;
  const size_t src_y_row = (size_t)w * bpc;
  const size_t src_uv_row = (size_t)((w + 1u) & ~1u) * bpc;
  const u32 uv_h = (h + 1u) / 2u;
  const size_t dst_stride = (size_t)b->stride;
  const size_t dst_uv_off = dst_stride * (size_t)((b->height + 1) & ~1);

  if (!b || b->fd < 0 || b->size <= 0 || want_10 != (bpc == 2u) ||
      src_y_row * h != y_bytes || src_uv_row * uv_h != uv_bytes ||
      dst_stride < src_y_row || dst_stride < src_uv_row ||
      dst_stride * h > dst_uv_off || dst_uv_off + dst_stride * uv_h > (size_t)b->size) {
    mvid_drain(sock_fd, total);
    return false;
  }

  void* mapped = mmap(nullptr, (size_t)b->size, PROT_READ | PROT_WRITE, MAP_SHARED, b->fd, 0);
  if (mapped == MAP_FAILED) {
    mvid_drain(sock_fd, total);
    return false;
  }

  // Ensure a reusable 1 MiB chunk buffer when stride padding requires row scattering,
  // collapsing ~3,120 per-row AF_VSOCK recv() syscalls into ~10 bulk reads.
  if (dst_stride != src_y_row || dst_stride != src_uv_row) {
    static constexpr size_t kChunkBytes = 1u << 20;
    const size_t max_row = src_y_row > src_uv_row ? src_y_row : src_uv_row;
    const size_t want_cap = max_row > kChunkBytes ? max_row : kChunkBytes;
    if (scratch_cap < want_cap) {
      u8* next = static_cast<u8*>(realloc(scratch, want_cap));
      if (next) {
        scratch = next;
        scratch_cap = want_cap;
      }
    }
  }

  cpu_sync(b->fd, false);
  u8* dst = static_cast<u8*>(mapped);
  bool ok = true;

  if (dst_stride == src_y_row) {
    ok = mvid_recv_all(sock_fd, dst, y_bytes);
  } else if (scratch && scratch_cap >= src_y_row && src_y_row > 0) {
    const u32 rows_per_chunk = (u32)(scratch_cap / src_y_row);
    for (u32 row = 0; row < h && ok; row += rows_per_chunk) {
      const u32 batch = (h - row < rows_per_chunk) ? (h - row) : rows_per_chunk;
      ok = mvid_recv_all(sock_fd, scratch, (size_t)batch * src_y_row);
      if (ok) {
        for (u32 r = 0; r < batch; ++r) {
          memcpy(dst + dst_stride * (size_t)(row + r), scratch + (size_t)r * src_y_row, src_y_row);
        }
      }
    }
  } else {
    for (u32 row = 0; row < h && ok; ++row) {
      ok = mvid_recv_all(sock_fd, dst + dst_stride * row, src_y_row);
    }
  }

  u8* uv_dst = dst + dst_uv_off;
  if (ok) {
    if (dst_stride == src_uv_row) {
      ok = mvid_recv_all(sock_fd, uv_dst, uv_bytes);
      if (ok && swap_uv) {
        for (u32 row = 0; row < uv_h; ++row) {
          swap_uv_row_in_place(uv_dst + dst_stride * row, src_uv_row, bpc);
        }
      }
    } else if (scratch && scratch_cap >= src_uv_row && src_uv_row > 0) {
      const u32 rows_per_chunk = (u32)(scratch_cap / src_uv_row);
      for (u32 row = 0; row < uv_h && ok; row += rows_per_chunk) {
        const u32 batch = (uv_h - row < rows_per_chunk) ? (uv_h - row) : rows_per_chunk;
        ok = mvid_recv_all(sock_fd, scratch, (size_t)batch * src_uv_row);
        if (ok) {
          for (u32 r = 0; r < batch; ++r) {
            u8* dst_row = uv_dst + dst_stride * (size_t)(row + r);
            const u8* src_row = scratch + (size_t)r * src_uv_row;
            if (swap_uv) {
              copy_swap_uv_row(dst_row, src_row, src_uv_row, bpc);
            } else {
              memcpy(dst_row, src_row, src_uv_row);
            }
          }
        }
      }
    } else {
      for (u32 row = 0; row < uv_h && ok; ++row) {
        u8* row_ptr = uv_dst + dst_stride * row;
        ok = mvid_recv_all(sock_fd, row_ptr, src_uv_row);
        if (ok && swap_uv) {
          swap_uv_row_in_place(row_ptr, src_uv_row, bpc);
        }
      }
    }
  }

  cpu_sync(b->fd, true);
  munmap(mapped, (size_t)b->size);
  return ok;
}

struct Comp:Table { const Kind*k; u32 id; pthread_mutex_t m=PTHREAD_MUTEX_INITIALIZER; pthread_cond_t cv; pthread_t th; bool stop=false; Calls cb{}; int st=Loaded,want=Loaded; PortDef port[2]; u32 have[2]={0,0}; bool changing=false,eos_in=false,eos_out=false,broken=false; Ring<Cmd,64> cmds; Ring<Hdr*,64> in,out; int ready=0,inflight=0; u32 crop[2]={0,0}; u64 nin=0,nout=0;
  // making films: what the system asked for, and the times of the pictures inside (the chip gets microseconds, the system may count in nanoseconds)
  u32 bitrate=10000000,control=1,gop=60,aspects=0; bool set=false,key=false; u32 kept[8][64]; u32 nkept=0; Ring<i64,128> times;
  u32 in_buf_type=8;
  bool use_vsock=false; int vsock_fd=-1; bool host_scanout_encode=false;
  u8* recv_scratch=nullptr; size_t recv_scratch_cap=0;
  u32 color_aspects[8]={0}; bool packed_input=false;
  static bool is_rgb_fmt(u32 f){ return f==12u||f==13u||f==20u||f==34u; }
  static bool is_yuv_fmt(u32 f){ return f==24u||f==25u||f==35u||f==36u; }
  static bool read_scanout_tag_for_encode(BufferHandle* b, u32& out_res_id) {
    out_res_id = 0;
    if (!b || b->fd < 0 || b->size <= 0 || !is_rgb_fmt((u32)b->format)) return false;
    const off_t meta_off = (off_t)(((u64)b->size + 4095ull) & ~4095ull);
    struct stat st{};
    if (fstat(b->fd, &st) != 0 || st.st_size < meta_off + 8192) return false;
    void* m = mmap(nullptr, 8192, PROT_READ, MAP_SHARED, b->fd, meta_off);
    if (m == MAP_FAILED) return false;
    MacmonyResourceTag tag{};
    __sync_synchronize();
    memcpy(&tag, (const u8*)m + kMacmonyResourceTagOffset, sizeof(tag));
    munmap(m, 8192);
    if (tag.magic == kMacmonyResourceTagMagic && tag.res_id != 0u &&
        tag.width == (u32)b->width && tag.height == (u32)b->height) {
      out_res_id = tag.res_id;
      return true;
    }
    return false;
  }
  bool vsock_set_encoder() {
    if (vsock_fd < 0) return false;
    MacmonyVideoSetReq req{
      port[0].w, port[0].h, port[0].color, bitrate, port[0].rate, gop, control, key ? 1u : 0u
    };
    key = false;
    set = true;
    MacmonyVideoHeader hdr{kMacmonyVideoMagic, kMacmonyVideoVersion, MVID_SET, (u32)sizeof(req), 0u};
    MacmonyVideoHeader rhdr{};
    MacmonyVideoReply rep{};
    if (!mvid_send_all(vsock_fd, &hdr, sizeof hdr) || !mvid_send_all(vsock_fd, &req, sizeof req) ||
        !vsock_recv_reply(vsock_fd, rhdr, rep)) {
      return false;
    }
    if (rhdr.payload_len > sizeof(rep)) mvid_drain(vsock_fd, rhdr.payload_len - sizeof(rep));
    return rep.status >= 0;
  }
  int vsock_enc_in(BufferHandle* b, const u8* raw_buf, u32 raw_len, i64 pts, u32 flags) {
    if (vsock_fd < 0) return -1;
    if (!b) {
      if (raw_buf && raw_len > 0) {
        if (raw_len > kMacmonyVideoMaxPayload - sizeof(MacmonyVideoInReq)) return -1;
        MacmonyVideoInReq req{pts, flags, port[0].color, port[0].w, port[0].h, raw_len, 0u};
        MacmonyVideoHeader hdr{kMacmonyVideoMagic, kMacmonyVideoVersion, MVID_IN, (u32)(sizeof(req) + raw_len), 0u};
        MacmonyVideoHeader rhdr{};
        MacmonyVideoReply rep{};
        if (!mvid_send_all(vsock_fd, &hdr, sizeof hdr) || !mvid_send_all(vsock_fd, &req, sizeof req) ||
            !mvid_send_all(vsock_fd, raw_buf, raw_len) || !vsock_recv_reply(vsock_fd, rhdr, rep)) return -1;
        if (rhdr.payload_len > sizeof(rep)) mvid_drain(vsock_fd, rhdr.payload_len - sizeof(rep));
        return rep.status;
      }
      return -1;
    }
    if (b->fd < 0 || b->size <= 0 || b->width <= 0 || b->height <= 0) return -1;
    const u32 fmt = (u32)b->format;
    const u32 w = (u32)b->width;
    const u32 h = (u32)b->height;
    u32 scanout_res_id = 0;
    if (host_scanout_encode && read_scanout_tag_for_encode(b, scanout_res_id)) {
      MacmonyVideoInReq req{pts, flags, fmt, w, h, 0u, scanout_res_id};
      MacmonyVideoHeader hdr{kMacmonyVideoMagic, kMacmonyVideoVersion, MVID_IN, (u32)sizeof(req), 0u};
      MacmonyVideoHeader rhdr{};
      MacmonyVideoReply rep{};
      if (!mvid_send_all(vsock_fd, &hdr, sizeof hdr) || !mvid_send_all(vsock_fd, &req, sizeof req) ||
          !vsock_recv_reply(vsock_fd, rhdr, rep)) return -1;
      if (rhdr.payload_len > sizeof(rep)) mvid_drain(vsock_fd, rhdr.payload_len - sizeof(rep));
      return rep.status;
    }
    size_t pack_bytes = 0;
    const size_t src_stride = (size_t)b->stride;
    if (is_yuv_fmt(fmt)) {
      const u32 bpc = (fmt == 35u || fmt == 36u) ? 2u : 1u;
      const size_t y_row = (size_t)w * bpc;
      const size_t uv_row = (size_t)((w + 1u) & ~1u) * bpc;
      const u32 uv_h = (h + 1u) / 2u;
      const size_t src_uv_off = src_stride * (size_t)((b->height + 1) & ~1);
      if (src_stride < y_row || src_stride < uv_row || src_uv_off + src_stride * uv_h > (size_t)b->size) return -1;
      pack_bytes = y_row * h + uv_row * uv_h;
    } else if (is_rgb_fmt(fmt)) {
      const size_t row_bytes = (size_t)w * 4u;
      if (src_stride < row_bytes || src_stride * h > (size_t)b->size) return -1;
      pack_bytes = row_bytes * h;
    } else {
      return -1;
    }
    if (pack_bytes > kMacmonyVideoMaxPayload - sizeof(MacmonyVideoInReq)) return -1;
    if (recv_scratch_cap < pack_bytes) {
      u8* next = static_cast<u8*>(realloc(recv_scratch, pack_bytes));
      if (!next) return -1;
      recv_scratch = next;
      recv_scratch_cap = pack_bytes;
    }
    void* mapped = mmap(nullptr, (size_t)b->size, PROT_READ, MAP_SHARED, b->fd, 0);
    if (mapped == MAP_FAILED) return -1;
    cpu_sync(b->fd, false);
    const u8* src = static_cast<const u8*>(mapped);
    if (is_yuv_fmt(fmt)) {
      const u32 bpc = (fmt == 35u || fmt == 36u) ? 2u : 1u;
      const size_t y_row = (size_t)w * bpc;
      const size_t uv_row = (size_t)((w + 1u) & ~1u) * bpc;
      const u32 uv_h = (h + 1u) / 2u;
      const size_t src_uv_off = src_stride * (size_t)((b->height + 1) & ~1);
      for (u32 r = 0; r < h; ++r) memcpy(recv_scratch + (size_t)r * y_row, src + (size_t)r * src_stride, y_row);
      u8* uv_dst = recv_scratch + y_row * h;
      const u8* uv_src = src + src_uv_off;
      for (u32 r = 0; r < uv_h; ++r) memcpy(uv_dst + (size_t)r * uv_row, uv_src + (size_t)r * src_stride, uv_row);
    } else {
      const size_t row_bytes = (size_t)w * 4u;
      for (u32 r = 0; r < h; ++r) memcpy(recv_scratch + (size_t)r * row_bytes, src + (size_t)r * src_stride, row_bytes);
    }
    munmap(mapped, (size_t)b->size);
    MacmonyVideoInReq req{pts, flags, fmt, w, h, (u32)pack_bytes, 0u};
    MacmonyVideoHeader hdr{kMacmonyVideoMagic, kMacmonyVideoVersion, MVID_IN, (u32)(sizeof(req) + pack_bytes), 0u};
    MacmonyVideoHeader rhdr{};
    MacmonyVideoReply rep{};
    if (!mvid_send_all(vsock_fd, &hdr, sizeof hdr) || !mvid_send_all(vsock_fd, &req, sizeof req) ||
        !mvid_send_all(vsock_fd, recv_scratch, pack_bytes) || !vsock_recv_reply(vsock_fd, rhdr, rep)) return -1;
    if (rhdr.payload_len > sizeof(rep)) mvid_drain(vsock_fd, rhdr.payload_len - sizeof(rep));
    return rep.status;
  }
  int vsock_enc_out(Hdr* h, bool eos, bool wait_flag, u32& out_flags) {
    out_flags = 0;
    if (vsock_fd < 0 || !h) return -1;
    MacmonyVideoOutReq req{port[0].color, eos ? 1u : 0u, wait_flag ? 1u : 0u, port[0].w, port[0].h, 0u, 0u, 0u};
    MacmonyVideoHeader hdr{kMacmonyVideoMagic, kMacmonyVideoVersion, MVID_OUT, (u32)sizeof(req), 0u};
    MacmonyVideoHeader rhdr{};
    MacmonyVideoReply rep{};
    if (!mvid_send_all(vsock_fd, &hdr, sizeof hdr) || !mvid_send_all(vsock_fd, &req, sizeof req) ||
        !vsock_recv_reply(vsock_fd, rhdr, rep)) return -1;
    const size_t extra = rhdr.payload_len - sizeof(rep);
    if (rep.status == VS_PIC) {
      if (rep.y_bytes != extra || rep.y_bytes > h->alloc) {
        if (extra > 0) mvid_drain(vsock_fd, extra);
        return -1;
      }
      if (rep.y_bytes > 0 && !mvid_recv_all(vsock_fd, h->buf, rep.y_bytes)) return -1;
      h->filled = rep.y_bytes;
      h->off = 0;
      out_flags = rep.reserved;
      h->flags = 0x10u | ((out_flags & 1u) ? fSYNC : 0u) | ((out_flags & 2u) ? fCONFIG : 0u);
      return VS_PIC;
    }
    if (extra > 0) mvid_drain(vsock_fd, extra);
    if (rep.status == VS_END) {
      h->filled = 0;
      h->off = 0;
      h->flags = fEOS;
      return VS_END;
    }
    return rep.status;
  }
  bool encoder(){ if(use_vsock)return vsock_set_encoder(); VMsg q; memset(&q,0,sizeof q); q.op=V_SET; q.w=(int)port[0].w; q.h=(int)port[0].h; q.color=port[0].color; q.size=bitrate; q.uv=port[0].rate; q.stride=(int)gop; q.wait=(int)control; q.ready=(int)aspects; q.flags=key; key=false; set=true; return v.ask(q)&&q.status>=0; }
  // The system counts in nanoseconds or in microseconds, from the start of the machine or of the film, and does not say which. Pictures of one film are never a second apart, so a step of a million is nanoseconds
  i64 t0=0,t1=0; int unit=0; i64 micros(i64 t){ if(!unit){ t0=t1=t; unit=1; } if(unit==1&&t-t1>=1000000)unit=1000; t1=t; return (t-t0)/unit; }
  BufferHandle* extract_enc_bh(Hdr* h) const {
    if (!h || !h->filled || !h->buf) return nullptr;
    if (in_buf_type == 4u) return (BufferHandle*)h->buf;
    if (in_buf_type == 8u && h->filled >= sizeof(Dyn)) return ((Dyn*)(h->buf + h->off))->b;
    return nullptr;
  }
  // one step of an encoder with m held: true when something was done
  bool film(){ if(!set&&!in.empty()){ Hdr*h=in.v[in.t%64]; BufferHandle*b=extract_enc_bh(h); if(b){ port[0].color=(u32)b->format; if(b->width>0&&b->height>0&&(!port[0].w||!port[0].h)){ port[0].w=(u32)b->width; port[0].h=(u32)b->height; } } } // what comes counts: HarmonyOS says NV12 and sends ten-bit or RGBA pictures
    if(!set&&in.empty())return false; if(!set||key){ pthread_mutex_unlock(&m); if(!encoder())LOG(6,"no encoder"); pthread_mutex_lock(&m); }
    if(!in.empty()&&!eos_in&&times.n()<100){ Hdr*h=in.v[in.t%64]; pthread_mutex_unlock(&m); int st=0; if(h->filled){ BufferHandle*b=extract_enc_bh(h); if(!once){ once=true; LOG(4,"first picture of a film: %{public}u bytes, bufType %{public}u, format %{public}d, %{public}dx%{public}d, time %{public}lld",h->filled,in_buf_type,b?b->format:(int)port[0].color,b?b->width:(int)port[0].w,b?b->height:(int)port[0].h,(long long)h->ts); }
      if(use_vsock){
        st=vsock_enc_in(b, (in_buf_type==2u)?(h->buf+h->off):nullptr, h->filled, micros(h->ts), h->flags);
        if(st<0)LOG(6,"vsock encoder rejected picture: format %{public}d",b?b->format:(int)port[0].color);
      } else {
        VMsg q; memset(&q,0,sizeof q); q.op=V_IN; if(b&&b->fd>=0){ q.color=(u32)b->format; q.w=b->width; q.h=b->height; q.stride=b->stride; q.uv=(u64)b->stride*((b->height+1)&~1); q.size=(u64)b->size; q.pts=micros(h->ts); st=v.ask(q,b->fd)?q.status:-1; } else st=-1; if(st<0)LOG(6,"a picture was not taken: format %{public}d, %{public}d",b?b->format:-1,q.err);
      } } pthread_mutex_lock(&m); if(st==VS_BUSY){ if(times.empty()){ nap(); return true; } } else { in.get(); if(h->flags&fEOS)eos_in=true; if(h->filled&&!st)times.put(h->ts); nin++; h->filled=0; pthread_mutex_unlock(&m); done(0,h); if(st<0&&!broken){ broken=true; event(evError,NoRes,0); } pthread_mutex_lock(&m); return true; } }
    if(!out.empty()&&!eos_out&&(!times.empty()||eos_in)){ Hdr*h=out.v[out.t%64]; pthread_mutex_unlock(&m); int st=-1; u32 out_flags=0; int out_err=0;
      if(use_vsock){
        st=vsock_enc_out(h,eos_in,in.empty(),out_flags);
      } else {
        VMsg q; memset(&q,0,sizeof q); q.op=V_OUT; q.eos=eos_in; q.wait=in.empty(); st=v.ask(q)?q.status:-1; out_flags=q.flags; out_err=q.err; if(st==VS_PIC&&q.size>h->alloc)st=-1; if(st==VS_PIC){ memcpy(h->buf,v.m,q.size); h->filled=(u32)q.size; h->flags=0x10|(q.flags&1?fSYNC:0)|(q.flags&2?fCONFIG:0); } else if(st==VS_END){ h->filled=0; h->flags=fEOS; } h->off=0;
      }
      pthread_mutex_lock(&m);
      if(st==VS_PIC||st==VS_END){ out.get(); h->ts=0; if(st==VS_PIC&&!(out_flags&2u)&&!times.empty())h->ts=times.get(); if(st==VS_END){ eos_out=true; LOG(4,"end of the film: %{public}u in, %{public}u out",(u32)nin,(u32)nout); } else if(!nout++)LOG(4,"first bytes of a film: %{public}u",h->filled); pthread_mutex_unlock(&m); done(1,h); pthread_mutex_lock(&m); return true; }
      if(st<0){ LOG(6,"encoding failed: %{public}d",out_err); broken=true; pthread_mutex_unlock(&m); event(evError,NoRes,0); pthread_mutex_lock(&m); } else nap(); return true; }
    return false; }
  bool once=false; Vid v; Ans told(VMsg&q,int fd=-1){ if(!v.ask(q,fd))return {-1}; return {q.status,q.ready,q.inflight,(u32)q.w,(u32)q.h,0u,0u,q.err,q.pts}; }

  Ans vsock_open() {
    int s = vsock_video_connect();
    if (s < 0) return {-1};
    MacmonyVideoOpenReq req{(u32)k->codec, k->enc ? 1u : 0u, port[0].w, port[0].h};
    MacmonyVideoHeader hdr{kMacmonyVideoMagic, kMacmonyVideoVersion, MVID_OPEN, (u32)sizeof(req), 0u};
    MacmonyVideoHeader rhdr{};
    MacmonyVideoReply rep{};
    if (!mvid_send_all(s, &hdr, sizeof hdr) || !mvid_send_all(s, &req, sizeof req) ||
        !vsock_recv_reply(s, rhdr, rep) || rep.status < 0) {
      close(s);
      return {-1, 0, 0, 0, 0, 0u, 0u, rep.err, 0};
    }
    if (rhdr.payload_len > sizeof(rep)) mvid_drain(s, rhdr.payload_len - sizeof(rep));
    vsock_fd = s;
    use_vsock = true;
    host_scanout_encode = k->enc && ((rep.reserved & kMacmonyVideoOpenFlagScanoutEncode) != 0u);
    return {rep.status, rep.ready, rep.inflight, rep.width, rep.height, rep.pixel_format, rep.reserved, rep.err, rep.pts};
  }

  Ans vsock_in(const void* data, size_t n, u64 pts, u64 flags) {
    if (vsock_fd < 0 || n > kMacmonyVideoMaxPayload - sizeof(MacmonyVideoInReq)) return {-1};
    MacmonyVideoInReq req{(i64)pts, (u32)flags, port[1].color, port[0].w, port[0].h, (u32)n, 0u};
    MacmonyVideoHeader hdr{kMacmonyVideoMagic, kMacmonyVideoVersion, MVID_IN, (u32)(sizeof(req) + n), 0u};
    MacmonyVideoHeader rhdr{};
    MacmonyVideoReply rep{};
    if (!mvid_send_all(vsock_fd, &hdr, sizeof hdr) || !mvid_send_all(vsock_fd, &req, sizeof req) ||
        (n && !mvid_send_all(vsock_fd, data, n)) || !vsock_recv_reply(vsock_fd, rhdr, rep)) {
      return {-1};
    }
    if (rhdr.payload_len > sizeof(rep)) mvid_drain(vsock_fd, rhdr.payload_len - sizeof(rep));
    if (rep.reserved != 0u) color_aspects[7] = rep.reserved;
    return {rep.status, rep.ready, rep.inflight, rep.width, rep.height, rep.pixel_format, rep.reserved, rep.err, rep.pts};
  }

  Ans vsock_simple(MacmonyVideoOp op) {
    if (vsock_fd < 0) return {0};
    MacmonyVideoHeader hdr{kMacmonyVideoMagic, kMacmonyVideoVersion, op, 0u, 0u};
    MacmonyVideoHeader rhdr{};
    MacmonyVideoReply rep{};
    bool ok = mvid_send_all(vsock_fd, &hdr, sizeof hdr) && vsock_recv_reply(vsock_fd, rhdr, rep);
    if (ok && rhdr.payload_len > sizeof(rep)) mvid_drain(vsock_fd, rhdr.payload_len - sizeof(rep));
    if (op == MVID_CLOSE) {
      close(vsock_fd);
      vsock_fd = -1;
    }
    if (!ok) return {-1};
    return {rep.status, rep.ready, rep.inflight, rep.width, rep.height, rep.pixel_format, rep.reserved, rep.err, rep.pts};
  }

  static bool read_video_tag(BufferHandle* b, u32 color, u32& out_y_res, u32& out_uv_res, void*& out_meta_map) {
    out_y_res = 0;
    out_uv_res = 0;
    out_meta_map = nullptr;
    if (!b || b->fd < 0 || b->size <= 0 ||
        (color != 24u && color != 25u && color != 35u && color != 36u)) return false;
    const off_t meta_off = (off_t)(((u64)b->size + 4095ull) & ~4095ull);
    struct stat st{};
    if (fstat(b->fd, &st) != 0 || st.st_size < meta_off + 8192) return false;
    void* m = mmap(nullptr, 8192, PROT_READ | PROT_WRITE, MAP_SHARED, b->fd, meta_off);
    if (m == MAP_FAILED) return false;
    MacmonyVideoResourceTag tag{};
    __sync_synchronize();
    memcpy(&tag, (const u8*)m + kMacmonyVideoTagOffset, sizeof(tag));
    const u32 want_fmt = (color == 35u || color == 36u) ? MVID_PIXFMT_P010 : MVID_PIXFMT_NV12;
    if (tag.magic == kMacmonyVideoTagMagic &&
        tag.y_res_id != 0u && tag.uv_res_id != 0u &&
        tag.width == (u32)b->width && tag.height == (u32)b->height &&
        tag.pixel_fmt == want_fmt) {
      out_y_res = tag.y_res_id;
      out_uv_res = tag.uv_res_id;
      out_meta_map = m;
      return true;
    }
    munmap(m, 8192);
    return false;
  }

  static void bump_shadow_write_gen(BufferHandle* b, void* existing_meta_map) {
    if (!b || b->fd < 0 || b->size <= 0) return;
    void* m = existing_meta_map;
    bool unmap_after = false;
    if (!m) {
      const off_t meta_off = (off_t)(((u64)b->size + 4095ull) & ~4095ull);
      struct stat st{};
      if (fstat(b->fd, &st) != 0 || st.st_size < meta_off + 8192) return;
      m = mmap(nullptr, 8192, PROT_READ | PROT_WRITE, MAP_SHARED, b->fd, meta_off);
      if (m == MAP_FAILED) return;
      unmap_after = true;
    }
    auto* t = (MacmonyShadowGenTag*)((u8*)m + kMacmonyShadowGenOffset);
    if (__atomic_load_n(&t->magic, __ATOMIC_ACQUIRE) != kMacmonyShadowGenMagic) {
      __atomic_store_n(&t->reserved, 0u, __ATOMIC_RELAXED);
      __atomic_store_n(&t->write_gen, 1ull, __ATOMIC_RELEASE);
      __atomic_store_n(&t->magic, kMacmonyShadowGenMagic, __ATOMIC_RELEASE);
    } else {
      __atomic_add_fetch(&t->write_gen, 1ull, __ATOMIC_ACQ_REL);
    }
    if (unmap_after) munmap(m, 8192);
  }

  // Shared 8 KiB BufferHandle metadata table layout (matching drivers/display/gralloc.cc).
  struct GrallocMeta {
    u32 lock;
    struct {
      u32 key;
      u32 len;
      u8 data[504];
    } e[15];
  };

  static void stamp_colorspace_meta(BufferHandle* b, void* existing_meta_map, u32 cicp) {
    const u8 iso_range = (u8)(cicp & 0xFFu);
    const u8 iso_prim  = (u8)((cicp >> 8) & 0xFFu);
    const u8 iso_trc   = (u8)((cicp >> 16) & 0xFFu);
    const u8 iso_mat   = (u8)((cicp >> 24) & 0xFFu);
    if ((iso_prim == 0u && iso_trc == 0u) || !b || b->fd < 0 || b->size <= 0) return;

    u32 cm_prim = 1u; // BT709
    switch (iso_prim) {
      case 9u:  cm_prim = 4u; break; // BT2020
      case 12u: cm_prim = 6u; break; // P3_D65
      case 1u:  cm_prim = 1u; break; // BT709
      case 5u:  cm_prim = 2u; break; // BT601_EBU
      case 6u:  cm_prim = 3u; break; // BT601_SMPTE_C
      default:  cm_prim = 1u; break;
    }
    u32 cm_trc = 1u; // BT709
    switch (iso_trc) {
      case 18u: cm_trc = 5u; break; // HLG
      case 16u: cm_trc = 4u; break; // PQ
      case 8u:  cm_trc = 3u; break; // LINEAR
      case 13u: cm_trc = 2u; break; // SRGB
      case 1u:  cm_trc = 1u; break; // BT709
      default:  cm_trc = 1u; break;
    }
    u32 cm_mat = 1u; // BT709
    switch (iso_mat) {
      case 9u: cm_mat = 4u; break; // BT2020
      case 1u: cm_mat = 1u; break; // BT709
      case 5u: cm_mat = 2u; break; // BT601_EBU
      case 6u: cm_mat = 3u; break; // BT601_SMPTE_C
      default: cm_mat = 1u; break;
    }
    const u32 cm_range = (iso_range == 1u) ? 1u : 2u; // 1=FULL, 2=LIMITED
    const u32 cs_info[4] = {cm_prim, cm_trc, cm_mat, cm_range};

    void* raw = existing_meta_map;
    bool unmap_after = false;
    if (!raw) {
      const off_t meta_off = (off_t)(((u64)b->size + 4095ull) & ~4095ull);
      struct stat st{};
      if (fstat(b->fd, &st) != 0 || st.st_size < meta_off + 8192) return;
      raw = mmap(nullptr, 8192, PROT_READ | PROT_WRITE, MAP_SHARED, b->fd, meta_off);
      if (raw == MAP_FAILED) return;
      unmap_after = true;
    }
    auto* meta = static_cast<GrallocMeta*>(raw);
    for (int i = 0; __atomic_exchange_n(&meta->lock, 1u, __ATOMIC_ACQUIRE) && i < 100000; ++i) {
      sched_yield();
    }
    // ATTRKEY_COLORSPACE_INFO = 1 -> stored as key + 1 = 2 in GrallocMeta.
    static constexpr u32 kStoredColorspaceKey = 2u;
    // ATTRKEY_HDR_METADATA_TYPE = 3 -> stored as key + 1 = 4 in GrallocMeta.
    // CM_HDR_Metadata_Type: 0 = CM_METADATA_NONE, 1 = CM_VIDEO_HLG, 2 = CM_VIDEO_HDR10.
    static constexpr u32 kStoredHdrMetadataTypeKey = 4u;
    const u32 hdr_meta_type = (iso_trc == 18u) ? 1u : ((iso_trc == 16u) ? 2u : 0u);
    auto write_meta_key = [&](u32 stored_key, const void* val, u32 val_len) {
      int slot = -1;
      for (int i = 0; i < 15; ++i) {
        if (meta->e[i].key == stored_key) { slot = i; break; }
        if (meta->e[i].key == 0u && slot < 0) slot = i;
      }
      if (slot >= 0) {
        meta->e[slot].key = stored_key;
        meta->e[slot].len = val_len;
        memcpy(meta->e[slot].data, val, val_len);
      }
    };
    write_meta_key(kStoredColorspaceKey, cs_info, sizeof(cs_info));
    write_meta_key(kStoredHdrMetadataTypeKey, &hdr_meta_type, sizeof(hdr_meta_type));
    __atomic_store_n(&meta->lock, 0u, __ATOMIC_RELEASE);
    if (unmap_after) munmap(raw, 8192);
  }

  Ans vsock_out(BufferHandle* b, bool eos, bool idle) {
    if (vsock_fd < 0 || !b || b->fd < 0) return {-1, 0, 0, 0, 0, 0u, 0u, -101, 0};
    u32 y_res_id = 0, uv_res_id = 0;
    void* meta_map = nullptr;
    read_video_tag(b, port[1].color, y_res_id, uv_res_id, meta_map);
    MacmonyVideoOutReq req{port[1].color, eos ? 1u : 0u, idle ? 1u : 0u,
                           (u32)b->width, (u32)b->height, (u32)b->stride,
                           y_res_id, uv_res_id};
    MacmonyVideoHeader hdr{kMacmonyVideoMagic, kMacmonyVideoVersion, MVID_OUT, (u32)sizeof(req), 0u};
    MacmonyVideoHeader rhdr{};
    MacmonyVideoReply rep{};
    if (!mvid_send_all(vsock_fd, &hdr, sizeof hdr) || !mvid_send_all(vsock_fd, &req, sizeof req)) {
      if (meta_map) munmap(meta_map, 8192);
      return {-1, 0, 0, 0, 0, 0u, 0u, -102, 0};
    }
    if (!vsock_recv_reply(vsock_fd, rhdr, rep)) {
      if (meta_map) munmap(meta_map, 8192);
      return {-1, 0, 0, 0, 0, 0u, 0u, -103, 0};
    }
    if (rep.reserved != 0u) color_aspects[7] = rep.reserved;
    const u32 active_cicp = rep.reserved ? rep.reserved : color_aspects[7];
    const size_t extra = rhdr.payload_len - sizeof(rep);
    if (rep.status == kMacmonyVideoStatusDirect) {
      if (extra > 0) mvid_drain(vsock_fd, extra);
      if (meta_map) {
        MacmonyVideoResourceTag tag{};
        memcpy(&tag, (const u8*)meta_map + kMacmonyVideoTagOffset, sizeof(tag));
        if (tag.magic == kMacmonyVideoTagMagic &&
            tag.y_res_id == y_res_id && tag.uv_res_id == uv_res_id) {
          tag.direct_gen += 1u;
          memcpy((u8*)meta_map + kMacmonyVideoTagOffset, &tag, sizeof(tag));
          __sync_synchronize();
        }
      }
      stamp_colorspace_meta(b, meta_map, active_cicp);
      if (meta_map) munmap(meta_map, 8192);
      return {VS_PIC, rep.ready, rep.inflight, rep.width, rep.height, rep.pixel_format, rep.reserved, rep.err, rep.pts};
    }
    if (rep.status == VS_PIC) {
      const size_t plane_bytes = (size_t)rep.y_bytes + (size_t)rep.uv_bytes;
      if (plane_bytes != extra || !scatter_nv_frame_to_buffer(vsock_fd, rep, port[1].color, b, recv_scratch, recv_scratch_cap)) {
        if (plane_bytes != extra) mvid_drain(vsock_fd, extra);
        if (meta_map) munmap(meta_map, 8192);
        return {-1, rep.ready, rep.inflight, rep.width, rep.height, rep.pixel_format, rep.reserved, -12, rep.pts};
      }
      bump_shadow_write_gen(b, meta_map);
      stamp_colorspace_meta(b, meta_map, active_cicp);
    } else if (extra > 0) {
      mvid_drain(vsock_fd, extra);
    }
    if (meta_map) munmap(meta_map, 8192);
    return {rep.status, rep.ready, rep.inflight, rep.width, rep.height, rep.pixel_format, rep.reserved, rep.err, rep.pts};
  }

  Ans ask(int op,const void*data=nullptr,size_t n=0,u64 pts=0,u64 flags=0){
    if(op==V_OPEN){
      if(prefer_vsock_video()){
        Ans a=vsock_open();
        if(a.status>=0)return a;
        if(getenv("MACMONY_VIDEO_TRANSPORT")&&!strcmp(getenv("MACMONY_VIDEO_TRANSPORT"),"vsock"))return a;
      }
      Ans a{}; a.status=v.open_(k->codec|(k->enc?2:0),k->enc?8<<20:2<<20)?0:-1; return a;
    }
    if(use_vsock){
      if(op==V_IN)return vsock_in(data,n,pts,flags);
      if(op==V_FLUSH)return vsock_simple(MVID_FLUSH);
      if(op==V_CLOSE)return vsock_simple(MVID_CLOSE);
      return {-1};
    }
    VMsg q; memset(&q,0,sizeof q); q.op=(u32)op; q.color=port[1].color; q.pts=(i64)pts; q.flags=(u32)flags; q.size=n; q.w=(int)port[0].w; q.h=(int)port[0].h;
    if(n&&!v.data(data,n))return {-1}; Ans a=told(q); if(op==V_CLOSE)v.shut(); return a;
  }
  Ans picture(BufferHandle*b,bool eos,bool idle){
    if(use_vsock)return vsock_out(b,eos,idle);
    VMsg q; memset(&q,0,sizeof q); q.op=V_OUT; q.color=port[1].color; q.eos=eos; q.wait=idle; q.w=b->width; q.h=b->height; q.stride=b->stride; q.uv=(u64)b->stride*((b->height+1)&~1); q.size=(u64)b->size; return told(q,b->fd);
  }
  void event(u32 e,u32 a,u32 b){ if(cb.event)cb.event(this,app,e,a,b,nullptr); }
  void done(int p,Hdr*h){ if(p)cb.filled(this,app,h); else cb.emptied(this,app,h); }
  void giveback(int p){ for(;;){ pthread_mutex_lock(&m); auto&q=p?out:in; Hdr*h=q.empty()?nullptr:q.get(); pthread_mutex_unlock(&m); if(!h)return; if(p){ h->filled=0; h->flags=0; } done(p,h); } }
  void wait(){ pthread_cond_wait(&cv,&m); }
  bool full(int p){ return !port[p].enabled||have[p]>=port[p].count; }
  void flush_host(){ Ans a=ask(V_FLUSH); (void)a; ready=inflight=0; eos_in=eos_out=false;
    while(!times.empty())times.get(); unit=0;
  }
  void command(Cmd c){ switch(c.c){
    case cState: { int s=(int)c.p; if(s==Idle&&st==Loaded){ pthread_mutex_lock(&m); while(!stop&&!(full(0)&&full(1)))wait(); pthread_mutex_unlock(&m); } else if(s==Idle){ flush_host(); giveback(0); giveback(1); } else if(s==Loaded){ pthread_mutex_lock(&m); while(!stop&&(have[0]||have[1]))wait(); pthread_mutex_unlock(&m); } pthread_mutex_lock(&m); st=s; pthread_mutex_unlock(&m); event(evDone,cState,c.p); break; }
    case cFlush: { flush_host(); for(u32 p=0;p<2;p++)if(c.p==p||c.p==~0u)giveback((int)p); for(u32 p=0;p<2;p++)if(c.p==p||c.p==~0u)event(evDone,cFlush,p); if(c.p==~0u)event(evDone,cFlush,~0u); break; }
    case cDisable: for(u32 p=0;p<2;p++)if(c.p==p||c.p==~0u){ port[p].enabled=0; giveback((int)p); pthread_mutex_lock(&m); while(!stop&&have[p])wait(); pthread_mutex_unlock(&m); event(evDone,cDisable,p); } break;
    case cEnable: for(u32 p=0;p<2;p++)if(c.p==p||c.p==~0u){ port[p].enabled=1; pthread_mutex_lock(&m); while(!stop&&st!=Loaded&&!full((int)p))wait(); pthread_mutex_unlock(&m); if(p)changing=false; event(evDone,cEnable,p); } break; } }
  void shape(const Ans&a){
    bool color_upgrade=(a.pixfmt==MVID_PIXFMT_P010&&(port[1].color==24u||port[1].color==25u));
    u32 nw=a.w?a.w:port[1].w;
    u32 nh=a.h?a.h:port[1].h;
    if(!nw||!nh)return;
    if(a.w&&a.h){ crop[0]=a.w; crop[1]=a.h; }
    bool size_changed=(nw!=port[1].w||nh!=port[1].h);
    if((size_changed||color_upgrade)&&!changing){
      u32 old_color=port[1].color;
      if(color_upgrade)port[1].color=(port[1].color==25u)?36u:35u;
      LOG(4,"size %{public}ux%{public}u fmt %{public}u -> %{public}ux%{public}u fmt %{public}u",port[1].w,port[1].h,old_color,nw,nh,port[1].color);
      set_size(1,nw,nh);
      changing=true;
      event(evPort,1,0);
    }
  }
  void set_size(int p,u32 w,u32 h){ PortDef&d=port[p]; d.w=w; d.h=h; if((p!=0)!=k->enc){ if(is_rgb_fmt(d.color)){ d.stride=(int)(w*4u); d.slice=h; u64 sz=(u64)w*h*4ull; d.bufsize=sz>0x7FFFFFFFull?0x7FFFFFFFu:(u32)sz; } else { const u32 bpc=(d.color==35u||d.color==36u)?2u:1u; d.stride=(int)(w*bpc); d.slice=h; u64 sz=(u64)w*h*3ull*bpc/2ull; d.bufsize=sz>0x7FFFFFFFull?0x7FFFFFFFu:(u32)sz; } } else { u64 z=(u64)w*h*3ull/4ull; if(z<(1ull<<20))z=1ull<<20; z=(z+4095ull)&~4095ull; if(z>(64ull<<20))z=64ull<<20; if(d.bufsize<(u32)z)d.bufsize=(u32)z; } }
  void work(){ prctl_name(); pthread_mutex_lock(&m); while(!stop){
      if(!cmds.empty()){ Cmd c=cmds.get(); pthread_mutex_unlock(&m); command(c); pthread_mutex_lock(&m); continue; }
      bool run=st==Executing&&!broken;
      if(k->enc){ if(!run||!film())wait(); continue; }
      if(run&&!out.empty()&&!changing&&port[1].enabled&&!eos_out&&(ready>0||inflight>0||eos_in)){ Hdr*h=out.v[out.t%64]; pthread_mutex_unlock(&m); auto*bh=(BufferHandle*)h->buf;
        Ans a={-1,0,0,0,0,0u,0u,-100,0}; if(bh&&bh->fd>=0)a=picture(bh,eos_in,in.empty()); if(a.status<0){ LOG(6,"no picture: %{public}d (bh=%{public}d fd=%{public}d %{public}dx%{public}d stride=%{public}d sz=%{public}d color=%{public}u)",a.pad,bh!=nullptr,bh?bh->fd:-1,bh?bh->width:0,bh?bh->height:0,bh?bh->stride:0,bh?bh->size:0,port[1].color); pthread_mutex_lock(&m); broken=true; pthread_mutex_unlock(&m); event(evError,NoRes,0); pthread_mutex_lock(&m); continue; } if(!a.status)shape(a); pthread_mutex_lock(&m);
         ready=a.ready; inflight=a.inflight; if(a.status==1||a.status==2){ out.get(); pthread_mutex_unlock(&m); h->off=0; h->ts=a.pts; h->flags=0; h->filled=a.status==1?(u32)bh->size:0; if(a.status==2){ h->flags=fEOS; eos_out=true; LOG(4,"end of stream: %{public}u in, %{public}u out",(u32)nin,(u32)nout); } else if(!nout++)LOG(4,"first picture"); done(1,h); pthread_mutex_lock(&m); continue; } }
      if(run&&!in.empty()&&!eos_in&&ready+inflight<5){ Hdr*h=in.v[in.t%64]; pthread_mutex_unlock(&m); Ans a{}; if(h->filled){ a=ask(V_IN,h->buf+h->off,h->filled,(u64)h->ts,h->flags); } pthread_mutex_lock(&m); if(a.status==3){ ready=a.ready; inflight=a.inflight; nap(); continue; } in.get(); pthread_mutex_unlock(&m); nin++; bool e=h->flags&fEOS; h->filled=0; pthread_mutex_lock(&m); if(a.status>=0){ ready=a.ready; inflight=a.inflight; } if(e)eos_in=true; pthread_mutex_unlock(&m); done(0,h); if(a.status<0){ LOG(6,"decoding failed: %{public}d",a.pad); event(evError,NoRes,0); broken=true; } shape(a); pthread_mutex_lock(&m); continue; }
      if(run&&(inflight>0||eos_in)&&!eos_out&&!out.empty())nap(); else wait(); } pthread_mutex_unlock(&m); ask(V_CLOSE); }
  void nap(){ timespec t; clock_gettime(CLOCK_MONOTONIC,&t); t.tv_nsec+=1000000; if(t.tv_nsec>=1000000000){ t.tv_sec++; t.tv_nsec-=1000000000; } pthread_cond_timedwait(&cv,&m,&t); }
  static void prctl_name(){ pthread_setname_np(pthread_self(),"msh-video"); }
  void wake(){ pthread_cond_broadcast(&cv); }
};
static bool ours(Comp*c){ return c&&c->k; }
static u32 c_version(Comp*c,char*n,u32*a,u32*b,void*){ strcpy(n,c->k->name); *a=*b=0x00000101; return OK; }
static u32 c_command(Comp*c,u32 cmd,u32 p,void*){ if(!ours(c)||cmd>cEnable)return BadParam; pthread_mutex_lock(&c->m); bool ok=c->cmds.put({cmd,p}); c->wake(); pthread_mutex_unlock(&c->m); return ok?OK:NoRes; }
// what an encoder is told and asked besides, kept as it came; 0: not one of these
static u32 e_get(Comp*c,u32 i,u32*u){ if(!c->k->enc)return 0; if(i==0x6fa00001){ u[3]=u[2]?2:8; return 1; } if(i==0x06000004){ u[3]=c->control; u[4]=c->bitrate; return 1; }
  if(i==0x0600000d||i==0x6fa00007){ u32 n=u[0]/4; if(n>64||n<5)return 0; /* a profile must be there before the first time it is set: without one HarmonyOS leaves out how often a key picture is wanted, and every picture became one */
    if(i==0x0600000d&&n>15){ u[14]=8; u[15]=0x800; } else if(i==0x6fa00007)u[3]=1;
    for(u32 k=0;k<c->nkept;k++)if(c->kept[k][0]==u[0]&&c->kept[k][63]==i)memcpy(u+2,c->kept[k]+2,(n-2)*4); return 1; } return 0; }
static u32 e_set(Comp*c,u32 i,const u32*u){ if(!c->k->enc)return 0; switch(i){
  case 0x6fa00002: LOG(4,"encoder port %{public}u uses buffer type %{public}u",u[2],u[3]); if(!u[2]){ if(u[3]!=8&&u[3]!=4&&u[3]!=2)return BadParam; c->in_buf_type=u[3]; return 1; } return u[3]==2?1:BadParam;
  case 0x6fa00004: { u32 f=u[3]?u[3]:u[4]; LOG(4,"encoder port %{public}u: %{public}u %{public}u",u[2],u[3],u[4]); if(!u[2]){ if(!Comp::is_yuv_fmt(f)&&!Comp::is_rgb_fmt(f))return BadParam; c->port[0].color=f; if(c->port[0].w&&c->port[0].h)c->set_size(0,c->port[0].w,c->port[0].h); } return 1; }
  case 0x06000004: c->control=u[3]==2?2:1; if(u[4])c->bitrate=u[4]; LOG(4,"%{public}u bits per second",c->bitrate); return 1;
  case 0x06000011: if(u[3]){ c->bitrate=u[3]; c->set=false; } return 1; case 0x06000012: if(u[3])c->port[0].rate=u[3]; return 1; case 0x06000013: c->key=true; return 1;
  case 0x0600000d: case 0x6fa00007: { u32 n=u[0]/4; if(n>62||n<5)return 0; u32 k=0; while(k<c->nkept&&c->kept[k][63]!=i)k++; if(k==8)return 0; if(k==c->nkept)c->nkept++; memcpy(c->kept[k],u,n*4); c->kept[k][63]=i; u32 g=i==0x0600000d?u[4]+1:u[5]; c->gop=g?g:1; LOG(4,"a key picture every %{public}u, profile %{public}x",c->gop,i==0x0600000d?(u[0]>=64?u[14]:0):u[3]); return 1; } } return 0; }
static u32 c_get(Comp*c,u32 i,void*v){ u32*u=(u32*)v; if(!ours(c)||!v)return BadParam;
  if(u32 e=e_get(c,i,u))return e==1?OK:e;
  switch(i){
  case 0x02000001: { u32 p=u[2]; if(p>1||u[0]<sizeof(PortDef))return BadParam; memcpy(v,&c->port[p],sizeof(PortDef)); return OK; }
  case 0x6fa00001: u[3]=u[2]==0?2:4; return OK;                             // input: shared memory, output: screen buffers
  case 0x6fa00003: *(u64*)(u+4)=0; return OK;
  case 0x6fa00008: { u32 n=u[0]/4; if(n>8)n=8; if(n>=3)memcpy(u+2,c->color_aspects+2,(n-2)*4); return OK; }
  case 0x6fa00009: return OK;
  case 0x6fa0001e: if(u[0]>=12)u[2]=c->packed_input?1u:0u; return OK;
  case 0x0700000f: u[3]=u[4]=0; u[5]=c->crop[0]?c->crop[0]:c->port[1].w; u[6]=c->crop[1]?c->crop[1]:c->port[1].h; return OK; }
  LOG(4,"get %{public}x size %{public}u: not supported",i,u[0]); return BadIndex; }
static u32 c_set(Comp*c,u32 i,const void*v){ auto*u=(const u32*)v; if(!ours(c)||!v)return BadParam;
  if(u32 e=e_set(c,i,u))return e==1?OK:e;
  switch(i){
  case 0x01000017: return OK;                                               // OMX_IndexParamStandardComponentRole
  case 0x02000001: { auto*d=(const PortDef*)v; if(d->port>1||d->size<sizeof(PortDef))return BadParam; PortDef&o=c->port[d->port]; if(d->bufsize&&d->port==0)o.bufsize=d->bufsize>64u<<20?64u<<20:d->bufsize; if(d->count>=1&&d->count<=32){ o.count=d->count; if(o.count<o.mincount)o.mincount=o.count; } o.rate=d->rate; if(d->w&&d->h&&d->w<=16384&&d->h<=16384){ c->set_size((int)d->port,d->w,d->h); if(!d->port)c->set_size(1,d->w,d->h); } LOG(4,"port %{public}u: %{public}ux%{public}u, %{public}u x %{public}u bytes, format %{public}u",d->port,o.w,o.h,o.count,o.bufsize,o.color); return OK; }
  case 0x6fa00002: LOG(4,"port %{public}u uses buffer type %{public}u",u[2],u[3]); return u[3]==(u[2]?4u:2u)?OK:BadParam;
  case 0x6fa00004: { u32 f=u[3]?u[3]:u[4]; LOG(4,"port %{public}u: %{public}u %{public}u",u[2],u[3],u[4]); if(u[2]==1){ if((f!=12||PHONE)&&f!=24&&f!=25&&f!=35&&f!=36)return BadParam; c->port[1].color=f; if(c->port[1].w&&c->port[1].h)c->set_size(1,c->port[1].w,c->port[1].h); } return OK; }
  case 0x6fa00008: { u32 n=u[0]/4; if(n>8)n=8; if(n>=3)memcpy(c->color_aspects,u,n*4); return OK; }
  case 0x6fa00009: return OK;                                               // FrameRateAdaptiveMode / working freq
  case 0x6fa0000a: return OK;
  case 0x6fa00010: return OK;                                               // low latency: the stream itself says how many pictures have to wait, nothing else is held back
  case 0x6fa00020: if(u[0]>=12)c->packed_input=(u[2]!=0); return OK;        // SetPackedInputFlag (HEIF/HCodec)
  case 0x6fa00028: if(!c->k->enc)break; LOG(4,"B-frame encoding requested (%{public}u): encoding without B-frames",u[0]>=12?u[2]:0u); return OK; // HarmonyOS requests B-frames when the codec capability list advertises them and aborts recording if rejected; a stream without B-frames plays normally
  case 0x08000003: return OK; }                                             // OperatingRate
  LOG(4,"set %{public}x size %{public}u: not supported",i,u[0]);
  if(c->k->enc){
    u32 n=u[0]/4; if(n>10)n=10;
    char t[128]; size_t o=0;
    for(u32 j=2;j<n&&o<sizeof t;j++){
      size_t rem=sizeof t-o;
      int w=snprintf(t+o,rem,"%x ",u[j]);
      if(w<0)break;
      if((size_t)w>=rem){ o=sizeof t-1; break; }
      o+=(size_t)w;
    }
    if(o>0)LOG(4,"  %{public}s",t);
  }
  return BadIndex; }
static u32 c_ext(Comp*,const char*n,u32*){ LOG(4,"extension %{public}s",n); return BadIndex; }
static u32 c_state(Comp*c,u32*s){ *s=(u32)c->st; return OK; }
static u32 c_buf(Comp*c,Hdr**o,u32 p,void*app,u32 n,u8*b){ if(!ours(c)||p>1||!o)return BadParam; auto*h=(Hdr*)calloc(1,sizeof(Hdr)); h->size=sizeof(Hdr); h->ver=c->ver; h->buf=b; h->alloc=n; h->app=app; h->inport=0; h->outport=1; *o=h; pthread_mutex_lock(&c->m); c->have[p]++; c->port[p].populated=c->have[p]>=c->port[p].count; c->wake(); pthread_mutex_unlock(&c->m); return OK; }
struct AllocBacking { u8* map; size_t len; int fd; };
static u32 c_alloc(Comp*c,Hdr**o,u32 p,void*app,u32 n){
  if((p&&!c->k->enc)||n==0||n>64u<<20)return BadParam;
  int fd=(int)syscall(__NR_memfd_create,"omx-buf",MFD_CLOEXEC);
  u8*b=nullptr;
  if(fd>=0){
    if(ftruncate(fd,(off_t)n)==0){
      void*m=mmap(nullptr,n,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
      if(m!=MAP_FAILED)b=(u8*)m;
    }
    if(!b){ close(fd); fd=-1; }
  }
  if(!b)b=(u8*)calloc(1,n);
  if(!b)return NoRes;
  u32 r=c_buf(c,o,p,app,n,b);
  if(r){ if(fd>=0){ munmap(b,n); close(fd); } else free(b); return r; }
  auto*ab=(AllocBacking*)calloc(1,sizeof(AllocBacking));
  if(ab){ ab->map=b; ab->len=n; ab->fd=fd; (*o)->plat=ab; }
  // CodecDMABuffer::AllocateBuffer passes a zeroed 16-byte stack out-param as pAppPrivate
  // and reads the allocated buffer fd from offset 0.
  if(fd>=0&&app&&((const u64*)app)[0]==0&&((const u64*)app)[1]==0){ *(int*)app=fd; }
  return OK;
}
static u32 c_free(Comp*c,u32 p,Hdr*h){
  if(!ours(c)||p>1||!h)return BadParam;
  if(auto*ab=(AllocBacking*)h->plat){
    if(ab->fd>=0){ munmap(ab->map,ab->len); close(ab->fd); } else free(ab->map);
    free(ab);
  }
  free(h); pthread_mutex_lock(&c->m); if(c->have[p])c->have[p]--; c->port[p].populated=0; c->wake(); pthread_mutex_unlock(&c->m); return OK;
}
static u32 c_queue(Comp*c,Hdr*h,int p){ if(!ours(c)||!h)return BadParam; if(!p&&(h->off>h->alloc||h->filled>h->alloc-h->off))return BadParam; pthread_mutex_lock(&c->m); bool ok=(p?c->out:c->in).put(h); c->wake(); pthread_mutex_unlock(&c->m); return ok?OK:NoRes; }
static u32 c_empty(Comp*c,Hdr*h){ return c_queue(c,h,0); } static u32 c_fill(Comp*c,Hdr*h){ return c_queue(c,h,1); }
static u32 c_calls(Comp*c,Calls*k,void*app){ c->cb=*k; c->app=app; return OK; }
static u32 c_deinit(Comp*){ return OK; } static u32 c_none(Comp*,u32,void*,u32,void*){ return NotImpl; } static u32 c_egl(Comp*,Hdr**,u32,void*,void*){ return NotImpl; }
static u32 c_role(Comp*c,u8*r,u32 i){ if(i)return NoMore; strcpy((char*)r,c->k->role); return OK; }
EXPORT u32 OMX_Init(){ return OK; } EXPORT u32 OMX_Deinit(){ return OK; }
EXPORT u32 OMX_ComponentNameEnum(char*n,u32 len,u32 i){ if(i>=sizeof kinds/sizeof*kinds)return NoMore; if(strlen(kinds[i].name)>=len)return BadParam; strcpy(n,kinds[i].name); return OK; }
EXPORT u32 OMX_GetRolesOfComponent(const char*n,u32*num,u8**roles){ for(auto&k:kinds)if(!strcmp(n,k.name)){ if(roles&&*num)strcpy((char*)roles[0],k.role); *num=1; return OK; } *num=0; return BadName; }
EXPORT u32 OMX_GetComponentsOfRole(const char*r,u32*num,u8**names){ for(auto&k:kinds)if(!strcmp(r,k.role)){ if(names&&*num)strcpy((char*)names[0],k.name); *num=1; return OK; } *num=0; return OK; }
EXPORT u32 OMX_SetupTunnel(void*,u32,void*,u32){ return NotImpl; } EXPORT u32 OMX_GetContentPipe(void**,const char*){ return NotImpl; }
EXPORT u32 OMX_GetHandle(void**out,char*name,void*app,Calls*cb){ const Kind*k=nullptr; for(auto&x:kinds)if(!strcmp(name,x.name))k=&x; if(!k){ LOG(4,"no %{public}s",name); return BadName; } 
  auto*c=new Comp; memset((void*)(Table*)c,0,sizeof(Table)); c->k=k; c->size=sizeof(Table); c->ver=0x00000101; c->app=app; c->cb=*cb; c->version=c_version; c->Table::command=c_command; c->getp=c->getc=c_get; c->setp=c->setc=c_set; c->ext=c_ext; c->state=c_state; c->tunnel=c_none; c->use=c_buf; c->alloc=c_alloc; c->free_=c_free; c->empty=c_empty; c->fill=c_fill; c->calls=c_calls; c->deinit=c_deinit; c->egl=c_egl; c->role=c_role;
  pthread_condattr_t ca; pthread_condattr_init(&ca); pthread_condattr_setclock(&ca,CLOCK_MONOTONIC); pthread_cond_init(&c->cv,&ca); c->id=__atomic_fetch_add(&next_id,1,__ATOMIC_RELAXED); for(int p=0;p<2;p++){ PortDef&d=c->port[p]; memset((void*)&d,0,sizeof d); d.size=sizeof d; d.ver=c->ver; d.port=p; d.dir=p; d.count=p?8:6; d.mincount=p?4:2; d.enabled=1; d.domain=1; d.coding=(p!=0)==k->enc?k->coding:0; d.color=(p!=0)==k->enc?0:24; c->set_size(p,1920,1080); }
  Ans a=c->ask(V_OPEN); if(a.status<0){ LOG(6,"the other side refused a decoder"); delete c; return NoRes; } if(pthread_create(&c->th,0,[](void*p)->void*{ ((Comp*)p)->work(); return nullptr; },c)){ delete c; return NoRes; } *out=(Table*)c; LOG(4,"%{public}s opened (%{public}s)",name,c->use_vsock?"vsock":"unix"); return OK; }
EXPORT u32 OMX_FreeHandle(void*h){ auto*c=(Comp*)(Table*)h; if(!ours(c))return BadParam; pthread_mutex_lock(&c->m); c->stop=true; c->wake(); pthread_mutex_unlock(&c->m); pthread_join(c->th,0); free(c->recv_scratch); c->recv_scratch=nullptr; c->recv_scratch_cap=0; c->k=nullptr; delete c; return OK; }
