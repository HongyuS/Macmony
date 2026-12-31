// HarmonyOS Vulkan ICD front-end. Delegates rendering to a configurable backend
// Mesa Vulkan ICD (such as lavapipe, virtio Venus, or Turnip) and adapts
// VK_OHOS_native_buffer and VK_OHOS_external_memory to Linux dma-bufs and sync files.
#define VK_NO_PROTOTYPES
#define VK_ENABLE_BETA_EXTENSIONS
#define VK_USE_PLATFORM_OHOS
#include <vulkan/vulkan.h>
#include <vulkan/vk_icd.h>
#include <drm/drm.h>
#include <drm/virtgpu_drm.h>
#include <pthread.h>
#include "link.h"
#include "display/vsock_disp.h"
#include "video/vsock_video.h"
#include "spirv_sanitize.h"
extern "C" int HiLogPrint(int type,int level,unsigned domain,const char*tag,const char*fmt,...);
#define LOG(l,...) HiLogPrint(3,l,0xD001400,"mshvk",__VA_ARGS__)
enum { ST_NATIVE_BUFFER=1000453001, ST_SWAPCHAIN_IMAGE=1000453002 }; // VK_OHOS_native_buffer is not in the public headers
struct VkNativeBufferOHOS { VkStructureType sType; const void*pNext; BufferHandle*handle; };
#define API static VKAPI_ATTR
static PFN_vkGetInstanceProcAddr tu_gipa; static PFN_GetPhysicalDeviceProcAddr tu_gpdpa; static PFN_vkGetDeviceProcAddr tu_gdpa; static VkInstance inst; static VkDevice dev0;
struct DevCaps { VkDevice dev; VkPhysicalDevice phys; bool rast_order_color_access; bool feedback_loop_layout; bool drm_format_modifier; bool dma_buf_import; bool dma_buf_export; bool opt_dmabuf_import; };
static DevCaps dev_caps[16]; static Lock dev_caps_lock;
static void dev_caps_set(VkDevice d,VkPhysicalDevice phys,bool rast_order,bool feedback_loop,bool drm_mod,bool dma_buf_import,bool dma_buf_export,bool opt_dmabuf_import){
  dev_caps_lock.lock();
  DevCaps*slot=nullptr;
  for(auto&c:dev_caps){ if(c.dev==d){ slot=&c; break; } if(!c.dev&&!slot)slot=&c; }
  if(slot){ slot->dev=d; slot->phys=phys; slot->rast_order_color_access=rast_order; slot->feedback_loop_layout=feedback_loop; slot->drm_format_modifier=drm_mod; slot->dma_buf_import=dma_buf_import; slot->dma_buf_export=dma_buf_export; slot->opt_dmabuf_import=opt_dmabuf_import; }
  dev_caps_lock.unlock();
}
static void dev_caps_clear(VkDevice d){
  dev_caps_lock.lock();
  for(auto&c:dev_caps)if(c.dev==d){ c={}; break; }
  dev_caps_lock.unlock();
}
static bool dev_supports_rast_order(VkDevice d){
  bool ok=false;
  dev_caps_lock.lock();
  for(auto&c:dev_caps)if(c.dev==d){ ok=c.rast_order_color_access; break; }
  dev_caps_lock.unlock();
  return ok;
}
static bool dev_supports_feedback_loop(VkDevice d){
  bool ok=false;
  dev_caps_lock.lock();
  for(auto&c:dev_caps)if(c.dev==d){ ok=c.feedback_loop_layout; break; }
  dev_caps_lock.unlock();
  return ok;
}
static bool dev_supports_drm_modifier(VkDevice d){
  bool ok=true;
  dev_caps_lock.lock();
  for(auto&c:dev_caps)if(c.dev==d){ ok=c.drm_format_modifier; break; }
  dev_caps_lock.unlock();
  return ok;
}
static bool dev_supports_dma_buf(VkDevice d){
  bool ok=true;
  dev_caps_lock.lock();
  for(auto&c:dev_caps)if(c.dev==d){ ok=c.dma_buf_import; break; }
  dev_caps_lock.unlock();
  return ok;
}
static bool dev_supports_dma_buf_export(VkDevice d){
  bool ok=false;
  dev_caps_lock.lock();
  for(auto&c:dev_caps)if(c.dev==d){ ok=c.dma_buf_export; break; }
  dev_caps_lock.unlock();
  return ok;
}
static bool dev_supports_opt_dmabuf_import(VkDevice d){
  bool ok=false;
  dev_caps_lock.lock();
  for(auto&c:dev_caps)if(c.dev==d){ ok=c.opt_dmabuf_import; break; }
  dev_caps_lock.unlock();
  return ok;
}
static bool is_render_service_proc(){
  static int rs=-1;
  int v=__atomic_load_n(&rs,__ATOMIC_ACQUIRE);
  if(v<0){
    char b[512];
    int f=open("/proc/self/cmdline",O_RDONLY|O_CLOEXEC);
    int n=f<0?0:(int)read(f,b,sizeof(b)-1);
    if(f>=0)close(f);
    if(n<0)n=0;
    for(int i=0;i<n;i++)if(b[i]=='\0')b[i]=' ';
    b[n]='\0';
    v=(strstr(b,"render_service")!=nullptr)?1:0;
    __atomic_store_n(&rs,v,__ATOMIC_RELEASE);
  }
  return v!=0;
}
// Opt-in per-frame Vulkan profiler (MACMONY_FRAME_PROFILE=1). Zero overhead when unset.
struct VkProfBucket {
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
static bool vk_profile_on(){
  static int en=-1;
  int v=__atomic_load_n(&en,__ATOMIC_ACQUIRE);
  if(v<0){
    const char*e=getenv("MACMONY_FRAME_PROFILE");
    v=(e&&e[0]&&strcmp(e,"0")!=0&&is_render_service_proc())?1:0;
    __atomic_store_n(&en,v,__ATOMIC_RELEASE);
  }
  return v!=0;
}
static pthread_mutex_t vk_prof_lock=PTHREAD_MUTEX_INITIALIZER;
static VkProfBucket vk_prof_submit, vk_prof_upload, vk_prof_readback, vk_prof_relwait;
static u64 vk_prof_win_ns;
static void vk_prof_record(VkProfBucket&b,u64 ns){
  u64 t=now();
  pthread_mutex_lock(&vk_prof_lock);
  b.push(ns);
  if(!vk_prof_win_ns)vk_prof_win_ns=t;
  if(t-vk_prof_win_ns>=2000000000ull&&(vk_prof_submit.count||vk_prof_upload.count||vk_prof_readback.count||vk_prof_relwait.count)){
    u32 sp50,sp95,sp99,smx, up50,up95,up99,umx, rp50,rp95,rp99,rmx, wp50,wp95,wp99,wmx;
    vk_prof_submit.percentiles(sp50,sp95,sp99,smx);
    vk_prof_upload.percentiles(up50,up95,up99,umx);
    vk_prof_readback.percentiles(rp50,rp95,rp99,rmx);
    vk_prof_relwait.percentiles(wp50,wp95,wp99,wmx);
    LOG(5,"MACMONY_VK_PROFILE submit(n=%{public}u p50=%{public}u.%{public}02u p95=%{public}u.%{public}02u p99=%{public}u.%{public}02u max=%{public}u.%{public}02ums) relwait(n=%{public}u p50=%{public}u.%{public}02u p95=%{public}u.%{public}02u p99=%{public}u.%{public}02u max=%{public}u.%{public}02ums) upload(n=%{public}u p50=%{public}u.%{public}02u p95=%{public}u.%{public}02u) readback(n=%{public}u p50=%{public}u.%{public}02u max=%{public}u.%{public}02ums)",
        vk_prof_submit.count,sp50/1000,(sp50%1000)/10,sp95/1000,(sp95%1000)/10,sp99/1000,(sp99%1000)/10,smx/1000,(smx%1000)/10,
        vk_prof_relwait.count,wp50/1000,(wp50%1000)/10,wp95/1000,(wp95%1000)/10,wp99/1000,(wp99%1000)/10,wmx/1000,(wmx%1000)/10,
        vk_prof_upload.count,up50/1000,(up50%1000)/10,up95/1000,(up95%1000)/10,
        vk_prof_readback.count,rp50/1000,(rp50%1000)/10,rmx/1000,(rmx%1000)/10);
    vk_prof_submit.reset(); vk_prof_upload.reset(); vk_prof_readback.reset(); vk_prof_relwait.reset();
    vk_prof_win_ns=t;
  }
  pthread_mutex_unlock(&vk_prof_lock);
}
static u32 virtgpu_dmabuf_to_res_id(int dmabuf_fd){
  static Lock dl;
  static int drm_fd=-1;
  if(dmabuf_fd<0)return 0;
  dl.lock();
  if(drm_fd<0)drm_fd=open("/dev/dri/renderD128",O_RDWR|O_CLOEXEC);
  int fd=drm_fd;
  dl.unlock();
  if(fd<0)return 0;
  struct drm_prime_handle ph={};
  ph.fd=dmabuf_fd;
  if(ioctl(fd,DRM_IOCTL_PRIME_FD_TO_HANDLE,&ph)!=0||ph.handle==0)return 0;
  struct drm_virtgpu_resource_info info={};
  info.bo_handle=ph.handle;
  u32 res_id=0;
  if(ioctl(fd,DRM_IOCTL_VIRTGPU_RESOURCE_INFO,&info)==0)res_id=info.res_handle;
  struct drm_gem_close gc={};
  gc.handle=ph.handle;
  ioctl(fd,DRM_IOCTL_GEM_CLOSE,&gc);
  return res_id;
}
static VkPhysicalDevice dev_phys(VkDevice d){
  VkPhysicalDevice p=VK_NULL_HANDLE;
  dev_caps_lock.lock();
  for(auto&c:dev_caps)if(c.dev==d){ p=c.phys; break; }
  dev_caps_lock.unlock();
  return p;
}
static bool mali;
static bool load(){
  static bool ok=[]{
    const char*env_icd=getenv("MACMONY_VK_ICD");
    void*l=nullptr;
    const char*chosen=nullptr;
    if(env_icd&&env_icd[0]&&strcmp(env_icd,"auto")!=0){
      chosen=env_icd;
      l=dlopen(chosen,RTLD_NOW|RTLD_LOCAL);
      if(!l){ LOG(6,"no driver %{public}s: %{public}s",chosen,dlerror()); return false; }
    } else {
      bool has_drm=access("/dev/dri/renderD128",R_OK|W_OK)==0;
      bool has_kgsl=access("/dev/kgsl-3d0",R_OK|W_OK)==0;
      const char*phone_icd=has_kgsl?"/vendor/lib64/passthrough/vulkan.tu.so":"/vendor/lib64/passthrough/vulkan.mali.so";
      const char*phone_alt=has_kgsl?"/vendor/lib64/passthrough/vulkan.mali.so":"/vendor/lib64/passthrough/vulkan.tu.so";
      const char*const drm_first[]={
        "/vendor/lib64/passthrough/libvulkan_virtio.so",
        "/vendor/lib64/passthrough/libvulkan_lvp.so",
        phone_icd,
        phone_alt,
      };
      const char*const sw_first[]={
        "/vendor/lib64/passthrough/libvulkan_lvp.so",
        "/vendor/lib64/passthrough/libvulkan_virtio.so",
        phone_icd,
        phone_alt,
      };
      const char*const*defaults=has_drm?drm_first:sw_first;
      for(int i=0;i<4;i++){
        l=dlopen(defaults[i],RTLD_NOW|RTLD_LOCAL);
        if(l){ chosen=defaults[i]; break; }
      }
      if(!l){ LOG(6,"no backend driver found: %{public}s",dlerror()); return false; }
    }
    mali=(chosen&&strstr(chosen,"vulkan.mali.so")!=nullptr);
    tu_gipa=(PFN_vkGetInstanceProcAddr)dlsym(l,"vk_icdGetInstanceProcAddr");
    tu_gpdpa=(PFN_GetPhysicalDeviceProcAddr)dlsym(l,"vk_icdGetPhysicalDeviceProcAddr");
    auto neg=(VkResult(*)(u32*))dlsym(l,"vk_icdNegotiateLoaderICDInterfaceVersion");
    u32 v=5; if(neg)neg(&v);
    if(!tu_gipa){ LOG(6,"driver %{public}s missing vk_icdGetInstanceProcAddr",chosen); return false; }
    LOG(4,"loaded backend Vulkan ICD: %{public}s",chosen);
    return true;
  }();
  return ok;
}
#define I(n) ((PFN_##n)tu_gipa(inst,#n))                                                        // the driver's own function
#define D(n) ([]{ static PFN_##n f; if(!f)f=(PFN_##n)tu_gdpa(dev0,#n); return f; }())
static const VkBaseInStructure*find(const void*p,int t){ for(auto*s=(const VkBaseInStructure*)p;s;s=s->pNext)if((int)s->sType==t)return s; return nullptr; }
// a chain without what only HarmonyOS knows. The structures belong to the caller, so the links are put back afterwards
struct Without { struct { VkBaseInStructure*at; const VkBaseInStructure*was; } u[16]; int n=0; const void*head; Without(const void*p){ head=p; VkBaseInStructure*prev=nullptr; for(auto*s=(VkBaseInStructure*)p;s;s=(VkBaseInStructure*)s->pNext){ int t=(int)s->sType; bool ours=t==ST_NATIVE_BUFFER||t==ST_SWAPCHAIN_IMAGE||(t>=1000452000&&t<1000453000)||t==VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO||t==VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO||t==VK_STRUCTURE_TYPE_EXTERNAL_FORMAT_OHOS||t==VK_STRUCTURE_TYPE_IMPORT_NATIVE_BUFFER_INFO_OHOS; if(!ours){ prev=s; continue; } if(!prev)head=s->pNext; else if(n<16){ u[n++]={prev,prev->pNext}; prev->pNext=s->pNext; } } } ~Without(){ while(n)n--,u[n].at->pNext=u[n].was; } };
// ---- what has to be remembered about a picture ----
struct VideoPlaneGroup {
  VkDevice owner_dev;
  u64 file_dev; u64 file_ino;
  u32 w; u32 h_px; int fmt;
  VkDeviceMemory owner_y_mem; VkDeviceMemory owner_uv_mem;
  int y_fd; int uv_fd;
  u32 y_res_id; u32 uv_res_id;
  u32 live_refs;
  u64 last_use_seq;
  bool retained;
  bool has_direct_content;
  VideoPlaneGroup*next;
};
struct Pic {
  u64 h; int fmt; VkDeviceMemory own;
  VkDevice dev; VkFormat vk_fmt;
  int shadow_fd; u32 w, h_px, stride, bpp; u64 buf_size; u64 usage;
  bool is_yuv; bool needs_upload; bool is_target;
  bool external_opt_img; bool can_export_direct; bool is_disjoint_yuv;
  bool direct_scanout; bool direct_shared_import; int direct_dmabuf_fd; u32 direct_res_id;
  bool video_direct; bool video_layout_ready;
  bool video_owns_imported_mem;
  VideoPlaneGroup* video_group;
  VkDeviceMemory video_y_mem; VkDeviceMemory video_uv_mem;
  int video_y_fd; int video_uv_fd;
  u32 video_y_res_id; u32 video_uv_res_id;
  u64 video_last_direct_gen;
  VkBuffer export_buf; VkDeviceMemory export_mem; void* export_map;
  int export_dmabuf_fd; u32 export_res_id; u64 export_size; u64 export_gen;
  u64 file_dev; u64 file_ino;
  VkQueue last_q; u32 last_qfam; VkImageLayout last_layout;
  u64 shadow_synced_gen;
  u64 last_uploaded_gen;
  void* tag_map;
  bool tag_map_failed;
  void* upload_map;
  bool export_failed;
  u32 refs;
  bool destroyed;
  bool keep_vk_image;
  u32 ever_uploaded;
  Pic*next;
};
static Pic*pics[1024]; static pthread_mutex_t pl=PTHREAD_MUTEX_INITIALIZER; static u32 slot(u64 h){ return (h>>4^h>>14)&1023; }
static VideoPlaneGroup*vpg_head=nullptr;
static u64 vpg_lru_seq=0;
static constexpr u32 kMaxRetainedVideoGroups=24u;
static void pic_lock(){ pthread_mutex_lock(&pl); }
static void pic_unlock(){ pthread_mutex_unlock(&pl); }
static void vpg_free_unlocked(VideoPlaneGroup*g){
  if(!g)return;
  if(g->y_fd>=0)close(g->y_fd);
  if(g->uv_fd>=0)close(g->uv_fd);
  if(g->owner_dev){
    if(g->owner_y_mem)D(vkFreeMemory)(g->owner_dev,g->owner_y_mem,nullptr);
    if(g->owner_uv_mem)D(vkFreeMemory)(g->owner_dev,g->owner_uv_mem,nullptr);
  }
  free(g);
}
static void vpg_destroy_dev(VkDevice d){
  VideoPlaneGroup*evict=nullptr;
  pic_lock();
  for(VideoPlaneGroup**pp=&vpg_head;*pp;){
    VideoPlaneGroup*g=*pp;
    if(g->owner_dev==d&&g->live_refs==0u){
      *pp=g->next;
      g->next=evict;
      evict=g;
    } else {
      pp=&g->next;
    }
  }
  pic_unlock();
  while(evict){
    VideoPlaneGroup*nx=evict->next;
    vpg_free_unlocked(evict);
    evict=nx;
  }
}
static void xfer_wait_uploads(VkDevice d);
static void pic_clear_tag(Pic&p);
static void pic_clear_video_tag(Pic&p);
static void*pic_ensure_tag_map(Pic*p);
struct RetainedExport { VkDevice d; VkBuffer buf; VkDeviceMemory mem; void*map; int dmabuf_fd; VkImage img; };
static RetainedExport retained_exports[4]={{nullptr,VK_NULL_HANDLE,VK_NULL_HANDLE,nullptr,-1,VK_NULL_HANDLE},{nullptr,VK_NULL_HANDLE,VK_NULL_HANDLE,nullptr,-1,VK_NULL_HANDLE},{nullptr,VK_NULL_HANDLE,VK_NULL_HANDLE,nullptr,-1,VK_NULL_HANDLE},{nullptr,VK_NULL_HANDLE,VK_NULL_HANDLE,nullptr,-1,VK_NULL_HANDLE}};
static u32 retained_next; static pthread_mutex_t ret_lock=PTHREAD_MUTEX_INITIALIZER;
static void retained_export_push(VkDevice d,VkBuffer buf,VkDeviceMemory mem,void*map,int dmabuf_fd,VkImage img=VK_NULL_HANDLE){
  RetainedExport evict={nullptr,VK_NULL_HANDLE,VK_NULL_HANDLE,nullptr,-1,VK_NULL_HANDLE};
  pthread_mutex_lock(&ret_lock);
  RetainedExport&slot=retained_exports[retained_next++&3u];
  if(slot.d)evict=slot;
  slot={d,buf,mem,map,dmabuf_fd,img};
  pthread_mutex_unlock(&ret_lock);
  if(evict.d){
    if(evict.map&&evict.mem)D(vkUnmapMemory)(evict.d,evict.mem);
    if(evict.img)D(vkDestroyImage)(evict.d,evict.img,nullptr);
    if(evict.buf)D(vkDestroyBuffer)(evict.d,evict.buf,nullptr);
    if(evict.mem)D(vkFreeMemory)(evict.d,evict.mem,nullptr);
    if(evict.dmabuf_fd>=0)close(evict.dmabuf_fd);
  }
}
static void retained_export_destroy_dev(VkDevice d){
  RetainedExport evict[4]={}; u32 n=0;
  pthread_mutex_lock(&ret_lock);
  for(auto&s:retained_exports)if(s.d==d){ evict[n++]=s; s={}; s.dmabuf_fd=-1; }
  pthread_mutex_unlock(&ret_lock);
  for(u32 i=0;i<n;i++){
    if(evict[i].map&&evict[i].mem)D(vkUnmapMemory)(d,evict[i].mem);
    if(evict[i].img)D(vkDestroyImage)(d,evict[i].img,nullptr);
    if(evict[i].buf)D(vkDestroyBuffer)(d,evict[i].buf,nullptr);
    if(evict[i].mem)D(vkFreeMemory)(d,evict[i].mem,nullptr);
    if(evict[i].dmabuf_fd>=0)close(evict[i].dmabuf_fd);
  }
}
static void pic_init_fds(Pic*p){
  p->shadow_fd=-1; p->export_dmabuf_fd=-1; p->direct_dmabuf_fd=-1;
  p->video_y_fd=-1; p->video_uv_fd=-1;
}
static void pic_add(u64 h,int fmt,VkDeviceMemory own,const Pic*sh=nullptr){
  Pic*p=(Pic*)calloc(1,sizeof(Pic));
  if(sh){
    *p=*sh;
    if(p->export_dmabuf_fd==0)p->export_dmabuf_fd=-1;
    if(p->direct_dmabuf_fd==0)p->direct_dmabuf_fd=-1;
    if(p->video_y_fd==0)p->video_y_fd=-1;
    if(p->video_uv_fd==0)p->video_uv_fd=-1;
  } else {
    pic_init_fds(p);
  }
  p->h=h; p->fmt=fmt; p->own=own;
  p->refs=1; p->destroyed=false; p->keep_vk_image=false; p->ever_uploaded=0;
  pic_lock(); p->next=pics[slot(h)]; pics[slot(h)]=p; pic_unlock();
}
static bool pic_get(u64 h,Pic*o){
  pic_lock();
  for(Pic*p=pics[slot(h)];p;p=p->next)if(p->h==h){ *o=*p; pic_unlock(); return true; }
  pic_unlock(); return false;
}
static Pic*pic_acquire(u64 h){
  pic_lock();
  for(Pic*p=pics[slot(h)];p;p=p->next)if(p->h==h&&!p->destroyed){
    p->refs++;
    pic_unlock();
    return p;
  }
  pic_unlock();
  return nullptr;
}
static void pic_finalize_destroy(Pic*p,VkDevice d,const VkAllocationCallbacks*c){
  if(!p)return;
  VkDevice dd=d?d:p->dev;
  if(dd&&__atomic_load_n(&p->ever_uploaded,__ATOMIC_ACQUIRE))xfer_wait_uploads(dd);
  bool keep_scanout=false;
  bool keep_direct=false;
  if(dd&&p->tag_map){
    u32 fb_magic=0;
    memcpy(&fb_magic,(const u8*)p->tag_map+kMacmonyClientTargetOffset,sizeof(fb_magic));
    if(fb_magic==kMacmonyClientTargetMagic){
      if(p->direct_scanout&&p->direct_res_id!=0u&&p->direct_dmabuf_fd>=0)keep_direct=true;
      else if(p->export_buf&&p->export_res_id!=0u)keep_scanout=true;
    }
  }
  bool clear_vtag_now=false;
  bool video_has_direct=false;
  if(p->video_direct){
    if(p->video_last_direct_gen>0ull)video_has_direct=true;
    if(!video_has_direct&&p->shadow_fd>=0&&p->buf_size>0){
      void*tm=pic_ensure_tag_map(p);
      if(tm){
        MacmonyVideoResourceTag cur={};
        __sync_synchronize();
        memcpy(&cur,(const u8*)tm+kMacmonyVideoTagOffset,sizeof(cur));
        if(cur.magic==kMacmonyVideoTagMagic&&
           cur.y_res_id==p->video_y_res_id&&cur.uv_res_id==p->video_uv_res_id&&
           cur.direct_gen>0ull){
          video_has_direct=true;
        }
      }
    }
    if(!p->video_group)clear_vtag_now=true;
  }
  if(clear_vtag_now)pic_clear_video_tag(*p);
  if(keep_direct){
    // Keep the most recent direct MTLHeap scanout resource alive across idle
    // VkImage cache trims so host Metal presentation never sees a freed res_id.
    VkImage ret_img=(!p->keep_vk_image&&p->own)?(VkImage)p->h:VK_NULL_HANDLE;
    retained_export_push(dd,VK_NULL_HANDLE,p->own,nullptr,p->direct_dmabuf_fd,ret_img);
    if(ret_img)p->keep_vk_image=true;
    p->own=VK_NULL_HANDLE;
    p->direct_dmabuf_fd=-1; p->direct_res_id=0;
    if(p->tag_map){ munmap(p->tag_map,8192); p->tag_map=nullptr; }
  } else if(keep_scanout){
    // Keep the most recent display scanout blobs alive across idle VkImage
    // cache trims so composer_host / host scanout capture never sees an
    // unref'd res_id while the frame is still displayed.
    retained_export_push(dd,p->export_buf,p->export_mem,p->export_map,p->export_dmabuf_fd);
    p->export_buf=VK_NULL_HANDLE; p->export_mem=VK_NULL_HANDLE;
    p->export_map=nullptr; p->export_dmabuf_fd=-1; p->export_res_id=0;
    if(p->tag_map){ munmap(p->tag_map,8192); p->tag_map=nullptr; }
  } else if(p->export_res_id!=0u||p->direct_res_id!=0u||p->tag_map){
    pic_clear_tag(*p);
  }
  if(p->upload_map&&p->buf_size>0){ munmap(p->upload_map,p->buf_size); p->upload_map=nullptr; }
  if(p->export_map&&p->export_mem&&dd)D(vkUnmapMemory)(dd,p->export_mem);
  if(p->export_buf&&dd)D(vkDestroyBuffer)(dd,p->export_buf,nullptr);
  if(p->export_mem&&dd)D(vkFreeMemory)(dd,p->export_mem,nullptr);
  if(p->export_dmabuf_fd>=0)close(p->export_dmabuf_fd);
  if(p->direct_dmabuf_fd>=0)close(p->direct_dmabuf_fd);
  if(!p->keep_vk_image&&dd&&p->h)D(vkDestroyImage)(dd,(VkImage)p->h,c);
  if(p->video_group){
    if(p->video_owns_imported_mem){
      if(p->video_y_mem&&dd)D(vkFreeMemory)(dd,p->video_y_mem,nullptr);
      if(p->video_uv_mem&&dd)D(vkFreeMemory)(dd,p->video_uv_mem,nullptr);
      if(p->video_y_fd>=0)close(p->video_y_fd);
      if(p->video_uv_fd>=0)close(p->video_uv_fd);
    }
    VideoPlaneGroup*g=p->video_group;
    VideoPlaneGroup*evict_self=nullptr;
    VideoPlaneGroup*evict_lru=nullptr;
    pic_lock();
    if(video_has_direct)g->has_direct_content=true;
    if(g->live_refs>0u)g->live_refs--;
    if(g->live_refs==0u){
      if(g->has_direct_content){
        g->retained=true;
        g->last_use_seq=++vpg_lru_seq;
        u32 nret=0u;
        VideoPlaneGroup*oldest=nullptr;
        for(VideoPlaneGroup*it=vpg_head;it;it=it->next){
          if(it->retained&&it->live_refs==0u){
            nret++;
            if(!oldest||it->last_use_seq<oldest->last_use_seq)oldest=it;
          }
        }
        if(nret>kMaxRetainedVideoGroups&&oldest&&oldest!=g){
          for(VideoPlaneGroup**pp=&vpg_head;*pp;pp=&(*pp)->next){
            if(*pp==oldest){ *pp=oldest->next; oldest->next=nullptr; evict_lru=oldest; break; }
          }
        }
      } else {
        for(VideoPlaneGroup**pp=&vpg_head;*pp;pp=&(*pp)->next){
          if(*pp==g){ *pp=g->next; g->next=nullptr; evict_self=g; break; }
        }
      }
    }
    pic_unlock();
    if(evict_self){
      pic_clear_video_tag(*p);
      vpg_free_unlocked(evict_self);
    }
    if(evict_lru)vpg_free_unlocked(evict_lru);
  } else {
    if(p->video_y_fd>=0)close(p->video_y_fd);
    if(p->video_uv_fd>=0)close(p->video_uv_fd);
    if(p->video_y_mem&&dd)D(vkFreeMemory)(dd,p->video_y_mem,nullptr);
    if(p->video_uv_mem&&dd)D(vkFreeMemory)(dd,p->video_uv_mem,nullptr);
  }
  if(p->shadow_fd>=0)close(p->shadow_fd);
  if(p->own&&dd)D(vkFreeMemory)(dd,p->own,nullptr);
  free(p);
}
static void pic_release(Pic*p){
  if(!p)return;
  bool last=false;
  pic_lock();
  if(p->refs>0)p->refs--;
  last=(p->refs==0);
  pic_unlock();
  if(last)pic_finalize_destroy(p,p->dev,nullptr);
}
static VkFormat vkfmt(int f){ switch(f){ case 3:return VK_FORMAT_R5G6B5_UNORM_PACK16; case 11:case 12:return VK_FORMAT_R8G8B8A8_UNORM; case 13:return VK_FORMAT_R8G8B8_UNORM; case 19:case 20:return VK_FORMAT_B8G8R8A8_UNORM; case 34:return VK_FORMAT_A2B10G10R10_UNORM_PACK32; case 39:return VK_FORMAT_R16G16B16A16_SFLOAT; case 24:case 25:return VK_FORMAT_G8_B8R8_2PLANE_420_UNORM; case 35:case 36:return VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16; } return VK_FORMAT_UNDEFINED; }
static bool is_yuv_vkfmt(VkFormat f){ return f==VK_FORMAT_G8_B8R8_2PLANE_420_UNORM||f==VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16||f==VK_FORMAT_G16_B16R16_2PLANE_420_UNORM; }
static bool is_yuv10_vkfmt(VkFormat f){ return f==VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16||f==VK_FORMAT_G16_B16R16_2PLANE_420_UNORM; }
static bool astc_block_dims(VkFormat f,u32&bw,u32&bh){
  switch((int)f){
    case VK_FORMAT_ASTC_4x4_UNORM_BLOCK:   case VK_FORMAT_ASTC_4x4_SRGB_BLOCK:   case 1000066000: bw=4;  bh=4;  return true;
    case VK_FORMAT_ASTC_5x4_UNORM_BLOCK:   case VK_FORMAT_ASTC_5x4_SRGB_BLOCK:   case 1000066001: bw=5;  bh=4;  return true;
    case VK_FORMAT_ASTC_5x5_UNORM_BLOCK:   case VK_FORMAT_ASTC_5x5_SRGB_BLOCK:   case 1000066002: bw=5;  bh=5;  return true;
    case VK_FORMAT_ASTC_6x5_UNORM_BLOCK:   case VK_FORMAT_ASTC_6x5_SRGB_BLOCK:   case 1000066003: bw=6;  bh=5;  return true;
    case VK_FORMAT_ASTC_6x6_UNORM_BLOCK:   case VK_FORMAT_ASTC_6x6_SRGB_BLOCK:   case 1000066004: bw=6;  bh=6;  return true;
    case VK_FORMAT_ASTC_8x5_UNORM_BLOCK:   case VK_FORMAT_ASTC_8x5_SRGB_BLOCK:   case 1000066005: bw=8;  bh=5;  return true;
    case VK_FORMAT_ASTC_8x6_UNORM_BLOCK:   case VK_FORMAT_ASTC_8x6_SRGB_BLOCK:   case 1000066006: bw=8;  bh=6;  return true;
    case VK_FORMAT_ASTC_8x8_UNORM_BLOCK:   case VK_FORMAT_ASTC_8x8_SRGB_BLOCK:   case 1000066007: bw=8;  bh=8;  return true;
    case VK_FORMAT_ASTC_10x5_UNORM_BLOCK:  case VK_FORMAT_ASTC_10x5_SRGB_BLOCK:  case 1000066008: bw=10; bh=5;  return true;
    case VK_FORMAT_ASTC_10x6_UNORM_BLOCK:  case VK_FORMAT_ASTC_10x6_SRGB_BLOCK:  case 1000066009: bw=10; bh=6;  return true;
    case VK_FORMAT_ASTC_10x8_UNORM_BLOCK:  case VK_FORMAT_ASTC_10x8_SRGB_BLOCK:  case 1000066010: bw=10; bh=8;  return true;
    case VK_FORMAT_ASTC_10x10_UNORM_BLOCK: case VK_FORMAT_ASTC_10x10_SRGB_BLOCK: case 1000066011: bw=10; bh=10; return true;
    case VK_FORMAT_ASTC_12x10_UNORM_BLOCK: case VK_FORMAT_ASTC_12x10_SRGB_BLOCK: case 1000066012: bw=12; bh=10; return true;
    case VK_FORMAT_ASTC_12x12_UNORM_BLOCK: case VK_FORMAT_ASTC_12x12_SRGB_BLOCK: case 1000066013: bw=12; bh=12; return true;
    default: return false;
  }
}
static bool is_compressed_vkfmt(VkFormat f){
  u32 bw=0,bh=0;
  if(astc_block_dims(f,bw,bh))return true;
  int v=(int)f;
  return v>=(int)VK_FORMAT_BC1_RGB_UNORM_BLOCK&&v<=(int)VK_FORMAT_EAC_R11G11_SNORM_BLOCK;
}
static bool format_supported(VkDevice d,VkFormat f,VkImageTiling tiling);
// Apple Metal / KosmicKrisp does not expose VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16,
// while VK_FORMAT_G16_B16R16_2PLANE_420_UNORM has the exact same MSB-aligned 16-bit memory layout
// (MTLPixelFormatR16Unorm + MTLPixelFormatRG16Unorm) as P010 with DISJOINT+SAMPLED support.
static VkFormat remap_p010_format(VkDevice d,VkFormat f,VkImageTiling tiling=VK_IMAGE_TILING_OPTIMAL){
  if(f==VK_FORMAT_G10X6_B10X6R10X6_2PLANE_420_UNORM_3PACK16&&!format_supported(d,f,tiling)&&format_supported(d,VK_FORMAT_G16_B16R16_2PLANE_420_UNORM,tiling))
    return VK_FORMAT_G16_B16R16_2PLANE_420_UNORM;
  return f;
}
static u32 pixel(VkFormat f){ switch((int)f){ case VK_FORMAT_R8_UNORM:return 1; case VK_FORMAT_R5G6B5_UNORM_PACK16:case VK_FORMAT_R8G8_UNORM:return 2; case VK_FORMAT_R8G8B8_UNORM:return 3; case VK_FORMAT_R16G16B16A16_SFLOAT:case VK_FORMAT_R16G16B16A16_UNORM:return 8; } return 4; }
static void pic_fill_file_id(Pic*p){
  if(!p||p->shadow_fd<0){ if(p){ p->file_dev=0; p->file_ino=0; } return; }
  struct stat st={};
  if(fstat(p->shadow_fd,&st)==0){ p->file_dev=(u64)st.st_dev; p->file_ino=(u64)st.st_ino; }
  else { p->file_dev=0; p->file_ino=0; }
}
static bool pic_update_shadow(u64 h,VkDevice d,VkFormat vf,int fmt,int dfd,u32 w,u32 h_px,u32 stride,u64 buf_size,u64 usage,bool is_yuv){
  pic_lock();
  for(Pic*p=pics[slot(h)];p;p=p->next)if(p->h==h){
    if(p->upload_map&&p->buf_size>0){ munmap(p->upload_map,p->buf_size); p->upload_map=nullptr; }
    if(p->tag_map){ munmap(p->tag_map,8192); p->tag_map=nullptr; }
    p->tag_map_failed=false;
    if(p->shadow_fd>=0)close(p->shadow_fd);
    p->dev=d; p->vk_fmt=vf; if(fmt)p->fmt=fmt;
    p->shadow_fd=dfd; p->w=w; p->h_px=h_px; p->stride=stride;
    p->bpp=is_yuv?(is_yuv10_vkfmt(vf)?2u:1u):pixel(vf); p->buf_size=buf_size; p->usage=usage; p->is_yuv=is_yuv;
    p->last_uploaded_gen=0;
    pic_fill_file_id(p);
    p->needs_upload=(!p->direct_scanout&&!p->is_target);
    pic_unlock(); return true;
  }
  pic_unlock(); return false;
}
static void pic_mark_upload(u64 h){
  pic_lock();
  for(Pic*p=pics[slot(h)];p;p=p->next)if(p->h==h&&!p->destroyed&&p->shadow_fd>=0&&!p->is_target&&p->export_gen==0){ p->needs_upload=true; break; }
  pic_unlock();
}

struct MemShadow { VkDeviceMemory mem; VkDevice dev; int fd; u32 w,h_px,stride; int fmt; u64 buf_size; u64 usage; int direct_dmabuf_fd; u32 direct_res_id; bool direct_shared_import; VkDeviceSize alloc_sz; bool host_visible; bool host_coherent; bool buf_populated; MemShadow*next; };
static MemShadow*mems[256]; static Lock ml;
static void mem_add(VkDeviceMemory m,VkDevice d,int fd,u32 w,u32 h_px,u32 st,int fmt,u64 sz,u64 usage,int direct_fd=-1,u32 direct_res_id=0,bool direct_shared_import=false,VkDeviceSize alloc_sz=0,bool host_visible=false,bool host_coherent=false){
  auto*e=(MemShadow*)calloc(1,sizeof(MemShadow));
  e->mem=m; e->dev=d; e->fd=fd; e->w=w; e->h_px=h_px; e->stride=st; e->fmt=fmt; e->buf_size=sz; e->usage=usage;
  e->direct_dmabuf_fd=direct_fd; e->direct_res_id=direct_res_id; e->direct_shared_import=direct_shared_import;
  e->alloc_sz=alloc_sz; e->host_visible=host_visible; e->host_coherent=host_coherent;
  u32 k=(u32)(((u64)m>>4^(u64)m>>12)&255);
  ml.lock(); e->next=mems[k]; mems[k]=e; ml.unlock();
}
static bool mem_get(VkDeviceMemory m,MemShadow*o,bool take=false){
  u32 k=(u32)(((u64)m>>4^(u64)m>>12)&255);
  ml.lock();
  for(MemShadow**p=&mems[k];*p;p=&(*p)->next)if((*p)->mem==m){
    MemShadow*q=*p; *o=*q; if(take){ *p=q->next; free(q); }
    ml.unlock(); return true;
  }
  ml.unlock(); return false;
}
static bool mem_mark_buf_populated(VkDeviceMemory m){
  u32 k=(u32)(((u64)m>>4^(u64)m>>12)&255);
  ml.lock();
  for(MemShadow*p=mems[k];p;p=p->next)if(p->mem==m){
    bool prev=p->buf_populated;
    p->buf_populated=true;
    ml.unlock();
    return !prev;
  }
  ml.unlock();
  return false;
}

struct QueueInfo { VkQueue q; VkDevice d; u32 qfam; pthread_mutex_t mu; };
static QueueInfo qinfos[32]; static pthread_mutex_t ql=PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t default_q_mu=PTHREAD_MUTEX_INITIALIZER;
static void qinfo_set(VkQueue q,VkDevice d,u32 qfam){
  pthread_mutex_lock(&ql);
  QueueInfo*slot=nullptr;
  for(auto&e:qinfos){ if(e.q==q){ slot=&e; break; } if(!e.q&&!slot)slot=&e; }
  if(slot){
    if(!slot->q)pthread_mutex_init(&slot->mu,nullptr);
    slot->q=q; slot->d=d; slot->qfam=qfam;
  }
  pthread_mutex_unlock(&ql);
}
static pthread_mutex_t*qinfo_get(VkQueue q,VkDevice*d,u32*qfam){
  pthread_mutex_lock(&ql);
  for(auto&e:qinfos)if(e.q==q){ *d=e.d; *qfam=e.qfam; pthread_mutex_t*m=&e.mu; pthread_mutex_unlock(&ql); return m; }
  pthread_mutex_unlock(&ql);
  *d=dev0; *qfam=0; return &default_q_mu;
}

struct ViewMap { VkImageView v; VkImage img; ViewMap*next; };
static ViewMap*vmaps[512]; static Lock vl;
struct DsMap { VkDescriptorSet ds; VkDescriptorPool pool; u32 n; u32 bindings[16]; VkImage imgs[16]; DsMap*next; };
static DsMap*dsmaps[512]; static Lock dsl;
static void ds_set(VkDescriptorSet ds,VkDescriptorPool pool,u32 binding,const VkImage*imgs,u32 n){
  if(!ds)return;
  u32 k=(u32)(((u64)ds>>4^(u64)ds>>12)&511);
  dsl.lock();
  DsMap*found=nullptr;
  for(DsMap*p=dsmaps[k];p;p=p->next)if(p->ds==ds){ found=p; break; }
  if(!found){
    if(!n){ dsl.unlock(); return; }
    found=(DsMap*)calloc(1,sizeof(DsMap));
    found->ds=ds; found->pool=pool; found->next=dsmaps[k]; dsmaps[k]=found;
  } else if(pool){
    found->pool=pool;
  }
  // Remove prior entries for this binding while preserving other bindings on dstSet.
  u32 keep=0;
  for(u32 i=0;i<found->n;i++){
    if(found->bindings[i]!=binding){
      found->bindings[keep]=found->bindings[i];
      found->imgs[keep]=found->imgs[i];
      keep++;
    }
  }
  found->n=keep;
  for(u32 i=0;i<n&&found->n<16;i++){
    bool dup=false; for(u32 j=0;j<found->n;j++)if(found->bindings[j]==binding&&found->imgs[j]==imgs[i]){ dup=true; break; }
    if(!dup){ found->bindings[found->n]=binding; found->imgs[found->n]=imgs[i]; found->n++; }
  }
  dsl.unlock();
}
static void ds_mark_bound(VkDescriptorSet ds){
  if(!ds)return;
  VkImage imgs[16]; u32 n=0;
  u32 k=(u32)(((u64)ds>>4^(u64)ds>>12)&511);
  dsl.lock();
  for(DsMap*p=dsmaps[k];p;p=p->next)if(p->ds==ds){
    n=p->n; for(u32 i=0;i<n;i++)imgs[i]=p->imgs[i];
    break;
  }
  dsl.unlock();
  for(u32 i=0;i<n;i++)pic_mark_upload((u64)imgs[i]);
}
static void ds_remove_one(VkDescriptorSet ds){
  if(!ds)return;
  u32 k=(u32)(((u64)ds>>4^(u64)ds>>12)&511);
  dsl.lock();
  for(DsMap**p=&dsmaps[k];*p;p=&(*p)->next)if((*p)->ds==ds){ DsMap*q=*p; *p=q->next; free(q); break; }
  dsl.unlock();
}
static void ds_remove_pool(VkDescriptorPool pool){
  if(!pool)return;
  dsl.lock();
  for(u32 k=0;k<512;k++){
    for(DsMap**p=&dsmaps[k];*p;){
      if((*p)->pool==pool){ DsMap*q=*p; *p=q->next; free(q); }
      else p=&(*p)->next;
    }
  }
  dsl.unlock();
}
static void view_add(VkImageView v,VkImage img){
  auto*e=(ViewMap*)calloc(1,sizeof(ViewMap)); e->v=v; e->img=img;
  u32 k=(u32)(((u64)v>>4^(u64)v>>12)&511);
  vl.lock(); e->next=vmaps[k]; vmaps[k]=e; vl.unlock();
}
static VkImage view_img(VkImageView v,bool take=false){
  u32 k=(u32)(((u64)v>>4^(u64)v>>12)&511);
  vl.lock();
  for(ViewMap**p=&vmaps[k];*p;p=&(*p)->next)if((*p)->v==v){
    ViewMap*q=*p; VkImage img=q->img; if(take){ *p=q->next; free(q); }
    vl.unlock(); return img;
  }
  vl.unlock(); return VK_NULL_HANDLE;
}

struct FbMap { VkFramebuffer fb; u32 n; VkImage imgs[8]; FbMap*next; };
static FbMap*fbmaps[256]; static Lock fbl;
static void fb_add(VkFramebuffer fb,u32 n,const VkImage*imgs){
  auto*e=(FbMap*)calloc(1,sizeof(FbMap)); e->fb=fb; e->n=n>8?8:n;
  for(u32 i=0;i<e->n;i++)e->imgs[i]=imgs[i];
  u32 k=(u32)(((u64)fb>>4^(u64)fb>>12)&255);
  fbl.lock(); e->next=fbmaps[k]; fbmaps[k]=e; fbl.unlock();
}
static bool fb_get(VkFramebuffer fb,FbMap*o,bool take=false){
  u32 k=(u32)(((u64)fb>>4^(u64)fb>>12)&255);
  fbl.lock();
  for(FbMap**p=&fbmaps[k];*p;p=&(*p)->next)if((*p)->fb==fb){
    FbMap*q=*p; *o=*q; if(take){ *p=q->next; free(q); }
    fbl.unlock(); return true;
  }
  fbl.unlock(); return false;
}

struct CmdTarget { VkCommandBuffer c; u32 n; VkImage imgs[4]; VkImageLayout layouts[4]; };
static CmdTarget cmd_targets[512]; static Lock ctl;
static void cmd_target_clear(VkCommandBuffer c){
  ctl.lock();
  for(auto&e:cmd_targets)if(e.c==c){ e={}; break; }
  ctl.unlock();
}
static void cmd_target_set(VkCommandBuffer c,VkImage img,VkImageLayout layout){
  ctl.lock();
  CmdTarget*slot=nullptr;
  for(auto&e:cmd_targets){ if(e.c==c){ slot=&e; break; } if(!e.c&&!slot)slot=&e; }
  if(slot){
    slot->c=c;
    bool dup=false;
    for(u32 i=0;i<slot->n;i++)if(slot->imgs[i]==img){ slot->layouts[i]=layout; dup=true; break; }
    if(!dup&&slot->n<4){ slot->imgs[slot->n]=img; slot->layouts[slot->n]=layout; slot->n++; }
  }
  ctl.unlock();
}
static u32 cmd_target_get(VkCommandBuffer c,VkImage*imgs,VkImageLayout*layouts,u32 cap){
  u32 out=0;
  ctl.lock();
  for(auto&e:cmd_targets)if(e.c==c){
    for(u32 i=0;i<e.n&&out<cap;i++){ imgs[out]=e.imgs[i]; layouts[out]=e.layouts[i]; out++; }
    break;
  }
  ctl.unlock();
  return out;
}

static int ext_of(const void*p){ auto*e=(const VkExternalFormatOHOS*)find(p,VK_STRUCTURE_TYPE_EXTERNAL_FORMAT_OHOS); return e?(int)e->externalFormat:0; }
typedef BufferHandle*(*gethandle_t)(const void*); static BufferHandle*handle_of(const void*b){ static gethandle_t f; if(!f){ f=(gethandle_t)dlsym(RTLD_DEFAULT,"OH_NativeBuffer_GetBufferHandle"); if(!f)if(void*l=dlopen("libsurface.z.so",RTLD_NOW))f=(gethandle_t)dlsym(l,"OH_NativeBuffer_GetBufferHandle"); } return f?f(b):nullptr; }
static u32 all_mem_types(VkDevice d){
  VkPhysicalDevice pd=dev_phys(d);
  if(!pd){ u32 n=1; if(I(vkEnumeratePhysicalDevices)(inst,&n,&pd)||!n)return 0; }
  VkPhysicalDeviceMemoryProperties mp={};
  I(vkGetPhysicalDeviceMemoryProperties)(pd,&mp);
  return mp.memoryTypeCount>=32?~0u:((1u<<mp.memoryTypeCount)-1u);
}
static u32 host_mem_types(VkDevice d){
  VkPhysicalDevice pd=dev_phys(d);
  if(!pd){ u32 n=1; if(I(vkEnumeratePhysicalDevices)(inst,&n,&pd)||!n)return 0; }
  VkPhysicalDeviceMemoryProperties mp={};
  I(vkGetPhysicalDeviceMemoryProperties)(pd,&mp);
  u32 coherent=0,visible=0;
  for(u32 i=0;i<mp.memoryTypeCount;i++){
    VkMemoryPropertyFlags pf=mp.memoryTypes[i].propertyFlags;
    if((pf&(VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT))==(VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT|VK_MEMORY_PROPERTY_HOST_COHERENT_BIT))coherent|=1u<<i;
    if(pf&VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT)visible|=1u<<i;
  }
  return coherent?coherent:visible;
}

static u32 device_only_mem_types(VkDevice d){
  VkPhysicalDevice pd=dev_phys(d);
  if(!pd){ u32 n=1; if(I(vkEnumeratePhysicalDevices)(inst,&n,&pd)||!n)return 0; }
  VkPhysicalDeviceMemoryProperties mp={};
  I(vkGetPhysicalDeviceMemoryProperties)(pd,&mp);
  u32 dev_only=0;
  for(u32 i=0;i<mp.memoryTypeCount;i++){
    VkMemoryPropertyFlags pf=mp.memoryTypes[i].propertyFlags;
    if((pf&VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)&&!(pf&VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT))dev_only|=1u<<i;
  }
  return dev_only;
}
static bool is_direct_scanout_fmt(VkFormat f){
  return f==VK_FORMAT_R8G8B8A8_UNORM||f==VK_FORMAT_B8G8R8A8_UNORM||
         f==VK_FORMAT_A2B10G10R10_UNORM_PACK32||f==VK_FORMAT_R16G16B16A16_SFLOAT;
}

struct UploadSlot {
  VkCommandBuffer cmd; VkFence fence;
  VkBuffer buf; VkDeviceMemory mem; void*map; u64 cap;
  bool busy;
};
struct ShadowXfer {
  VkDevice d; u32 qfam;
  VkCommandPool pool; VkCommandBuffer cmd; VkFence fence; VkFence present_fence;
  VkBuffer buf; VkDeviceMemory mem; void*map; u64 cap;
  UploadSlot up[4]; u32 up_next;
  VkFence sync_fences[8]; u32 sync_fence_at; bool sync_fence_failed;
};
static ShadowXfer xfers[8]; static pthread_mutex_t xfl=PTHREAD_MUTEX_INITIALIZER;
static void xfer_wait_uploads(VkDevice d){
  pthread_mutex_lock(&xfl);
  for(auto&x:xfers)if(x.d==d){
    for(auto&s:x.up){
      if(s.busy&&s.fence){
        D(vkWaitForFences)(d,1,&s.fence,VK_TRUE,3000000000ull);
        s.busy=false;
      }
    }
  }
  pthread_mutex_unlock(&xfl);
}
static void xfer_destroy_dev(VkDevice d){
  pthread_mutex_lock(&xfl);
  for(auto&x:xfers)if(x.d==d){
    for(auto&s:x.up){
      if(s.busy&&s.fence)D(vkWaitForFences)(d,1,&s.fence,VK_TRUE,3000000000ull);
      if(s.map&&s.mem)D(vkUnmapMemory)(d,s.mem);
      if(s.buf)D(vkDestroyBuffer)(d,s.buf,nullptr);
      if(s.mem)D(vkFreeMemory)(d,s.mem,nullptr);
      if(s.fence)D(vkDestroyFence)(d,s.fence,nullptr);
    }
    if(x.map&&x.mem)D(vkUnmapMemory)(d,x.mem);
    if(x.buf)D(vkDestroyBuffer)(d,x.buf,nullptr);
    if(x.mem)D(vkFreeMemory)(d,x.mem,nullptr);
    if(x.fence)D(vkDestroyFence)(d,x.fence,nullptr);
    if(x.present_fence)D(vkDestroyFence)(d,x.present_fence,nullptr);
    for(auto&sf:x.sync_fences)if(sf)D(vkDestroyFence)(d,sf,nullptr);
    if(x.pool)D(vkDestroyCommandPool)(d,x.pool,nullptr);
    x={};
  }
  pthread_mutex_unlock(&xfl);
}
static UploadSlot*xfer_upload_slot(ShadowXfer*x,VkDevice d,u64 need_bytes){
  UploadSlot*s=&x->up[x->up_next++&3u];
  if(!s->cmd){
    VkCommandBufferAllocateInfo cai={VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,nullptr,x->pool,VK_COMMAND_BUFFER_LEVEL_PRIMARY,1};
    if(D(vkAllocateCommandBuffers)(d,&cai,&s->cmd))return nullptr;
    VkFenceCreateInfo fci={VK_STRUCTURE_TYPE_FENCE_CREATE_INFO,nullptr,0};
    if(D(vkCreateFence)(d,&fci,nullptr,&s->fence))return nullptr;
  } else if(s->busy){
    D(vkWaitForFences)(d,1,&s->fence,VK_TRUE,3000000000ull);
    s->busy=false;
  }
  if(need_bytes>s->cap){
    if(s->map&&s->mem)D(vkUnmapMemory)(d,s->mem);
    if(s->buf)D(vkDestroyBuffer)(d,s->buf,nullptr);
    if(s->mem)D(vkFreeMemory)(d,s->mem,nullptr);
    s->map=nullptr; s->buf=VK_NULL_HANDLE; s->mem=VK_NULL_HANDLE; s->cap=0;
    u64 cap=(need_bytes+65535ull)&~65535ull;
    VkBufferCreateInfo bci={VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,nullptr,0,cap,VK_BUFFER_USAGE_TRANSFER_SRC_BIT,VK_SHARING_MODE_EXCLUSIVE,0,nullptr};
    if(D(vkCreateBuffer)(d,&bci,nullptr,&s->buf))return nullptr;
    VkMemoryRequirements mr={};
    D(vkGetBufferMemoryRequirements)(d,s->buf,&mr);
    u32 bits=mr.memoryTypeBits&host_mem_types(d);
    if(!bits){ D(vkDestroyBuffer)(d,s->buf,nullptr); s->buf=VK_NULL_HANDLE; return nullptr; }
    VkMemoryAllocateInfo mai={VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,nullptr,mr.size,(u32)__builtin_ctz(bits)};
    if(D(vkAllocateMemory)(d,&mai,nullptr,&s->mem)||D(vkBindBufferMemory)(d,s->buf,s->mem,0)||D(vkMapMemory)(d,s->mem,0,mr.size,0,&s->map)){
      if(s->buf)D(vkDestroyBuffer)(d,s->buf,nullptr);
      if(s->mem)D(vkFreeMemory)(d,s->mem,nullptr);
      s->buf=VK_NULL_HANDLE; s->mem=VK_NULL_HANDLE; s->map=nullptr;
      return nullptr;
    }
    s->cap=cap;
  }
  return s;
}
static const u8*pic_get_upload_map(Pic*p){
  if(!p||p->shadow_fd<0||p->buf_size==0)return nullptr;
  pic_lock();
  if(!p->upload_map){
    void*m=mmap(nullptr,p->buf_size,PROT_READ,MAP_SHARED,p->shadow_fd,0);
    if(m!=MAP_FAILED)p->upload_map=m;
  }
  void*mapped=p->upload_map;
  pic_unlock();
  return (const u8*)mapped;
}
static ShadowXfer*xfer_get(VkDevice d,u32 qfam,u64 need_bytes){
  ShadowXfer*x=nullptr;
  for(auto&e:xfers){ if(e.d==d&&e.qfam==qfam){ x=&e; break; } if(!e.d&&!x)x=&e; }
  if(!x)return nullptr;
  if(!x->d){
    VkCommandPoolCreateInfo pci={VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,nullptr,VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT,qfam};
    if(D(vkCreateCommandPool)(d,&pci,nullptr,&x->pool))return nullptr;
    VkCommandBufferAllocateInfo cai={VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,nullptr,x->pool,VK_COMMAND_BUFFER_LEVEL_PRIMARY,1};
    if(D(vkAllocateCommandBuffers)(d,&cai,&x->cmd)){ D(vkDestroyCommandPool)(d,x->pool,nullptr); x->pool=VK_NULL_HANDLE; return nullptr; }
    VkFenceCreateInfo fci={VK_STRUCTURE_TYPE_FENCE_CREATE_INFO,nullptr,0};
    if(D(vkCreateFence)(d,&fci,nullptr,&x->fence)){ D(vkDestroyCommandPool)(d,x->pool,nullptr); x->pool=VK_NULL_HANDLE; return nullptr; }
    if(D(vkCreateFence)(d,&fci,nullptr,&x->present_fence)){ D(vkDestroyFence)(d,x->fence,nullptr); x->fence=VK_NULL_HANDLE; D(vkDestroyCommandPool)(d,x->pool,nullptr); x->pool=VK_NULL_HANDLE; return nullptr; }
    x->d=d; x->qfam=qfam;
  }
  if(need_bytes>x->cap){
    if(x->map&&x->mem)D(vkUnmapMemory)(d,x->mem);
    if(x->buf)D(vkDestroyBuffer)(d,x->buf,nullptr);
    if(x->mem)D(vkFreeMemory)(d,x->mem,nullptr);
    x->map=nullptr; x->buf=VK_NULL_HANDLE; x->mem=VK_NULL_HANDLE; x->cap=0;
    u64 cap=(need_bytes+65535ull)&~65535ull;
    VkBufferCreateInfo bci={VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,nullptr,0,cap,VK_BUFFER_USAGE_TRANSFER_SRC_BIT|VK_BUFFER_USAGE_TRANSFER_DST_BIT,VK_SHARING_MODE_EXCLUSIVE,0,nullptr};
    if(D(vkCreateBuffer)(d,&bci,nullptr,&x->buf))return nullptr;
    VkMemoryRequirements mr={};
    D(vkGetBufferMemoryRequirements)(d,x->buf,&mr);
    u32 bits=mr.memoryTypeBits&host_mem_types(d);
    if(!bits){ D(vkDestroyBuffer)(d,x->buf,nullptr); x->buf=VK_NULL_HANDLE; return nullptr; }
    VkMemoryAllocateInfo mai={VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,nullptr,mr.size,(u32)__builtin_ctz(bits)};
    if(D(vkAllocateMemory)(d,&mai,nullptr,&x->mem)||D(vkBindBufferMemory)(d,x->buf,x->mem,0)||D(vkMapMemory)(d,x->mem,0,mr.size,0,&x->map)){
      if(x->buf)D(vkDestroyBuffer)(d,x->buf,nullptr);
      if(x->mem)D(vkFreeMemory)(d,x->mem,nullptr);
      x->buf=VK_NULL_HANDLE; x->mem=VK_NULL_HANDLE; x->map=nullptr;
      return nullptr;
    }
    x->cap=cap;
  }
  return x;
}
static void*pic_ensure_tag_map(Pic*p){
  if(!p||p->shadow_fd<0||p->buf_size==0||p->tag_map_failed)return nullptr;
  if(!p->tag_map){
    off_t meta_off=(off_t)((p->buf_size+4095ull)&~4095ull);
    struct stat st={};
    if(fstat(p->shadow_fd,&st)!=0||st.st_size<meta_off+8192){ p->tag_map_failed=true; return nullptr; }
    void*m=mmap(nullptr,8192,PROT_READ|PROT_WRITE,MAP_SHARED,p->shadow_fd,meta_off);
    if(m==MAP_FAILED){ p->tag_map_failed=true; return nullptr; }
    p->tag_map=m;
  }
  return p->tag_map;
}
static void pic_write_tag(Pic*p,const MacmonyResourceTag&tag){
  void*m=pic_ensure_tag_map(p);
  if(!m)return;
  memcpy((u8*)m+kMacmonyResourceTagOffset,&tag,sizeof(tag));
  __sync_synchronize();
}
static float query_tls_draw_edr_gain(){
  typedef float(*fn_t)();
  static fn_t fn=nullptr;
  fn_t f=__atomic_load_n(&fn,__ATOMIC_ACQUIRE);
  if(!f){
    f=(fn_t)dlsym(RTLD_DEFAULT,"macmony_luminance_last_draw_edr_gain");
    if(!f){
      void*h=dlopen("libluminance_ext.z.so",RTLD_NOLOAD|RTLD_NOW);
      if(!h)h=dlopen("/system/lib64/libluminance_ext.z.so",RTLD_NOLOAD|RTLD_NOW);
      if(h)f=(fn_t)dlsym(h,"macmony_luminance_last_draw_edr_gain");
    }
    if(f)__atomic_store_n(&fn,f,__ATOMIC_RELEASE);
  }
  if(!f)return 1.0f;
  float g=f();
  if(!(g>=1.0f&&g<=16.0f))return 1.0f;
  return g;
}
static void pic_write_hdr_meta(Pic*p,float edr_gain,u64 gen){
  void*m=pic_ensure_tag_map(p);
  if(!m)return;
  MacmonyHdrMetaTag tag={kMacmonyHdrMetaMagic,edr_gain,gen};
  memcpy((u8*)m+kMacmonyHdrMetaOffset,&tag,sizeof(tag));
  __sync_synchronize();
}
static void pic_bump_shadow_write_gen(Pic*p){
  void*m=pic_ensure_tag_map(p);
  if(!m)return;
  auto*t=(MacmonyShadowGenTag*)((u8*)m+kMacmonyShadowGenOffset);
  if(__atomic_load_n(&t->magic,__ATOMIC_ACQUIRE)!=kMacmonyShadowGenMagic){
    __atomic_store_n(&t->reserved,0u,__ATOMIC_RELAXED);
    __atomic_store_n(&t->write_gen,1ull,__ATOMIC_RELEASE);
    __atomic_store_n(&t->magic,kMacmonyShadowGenMagic,__ATOMIC_RELEASE);
  } else {
    __atomic_add_fetch(&t->write_gen,1ull,__ATOMIC_ACQ_REL);
  }
}
static u64 pic_read_shadow_write_gen(Pic*p){
  void*m=pic_ensure_tag_map(p);
  if(!m)return 0ull;
  auto*t=(const MacmonyShadowGenTag*)((const u8*)m+kMacmonyShadowGenOffset);
  if(__atomic_load_n(&t->magic,__ATOMIC_ACQUIRE)!=kMacmonyShadowGenMagic)return 0ull;
  return __atomic_load_n(&t->write_gen,__ATOMIC_ACQUIRE);
}
static void pic_write_video_tag(Pic*p,const MacmonyVideoResourceTag&tag){
  void*m=pic_ensure_tag_map(p);
  if(!m)return;
  memcpy((u8*)m+kMacmonyVideoTagOffset,&tag,sizeof(tag));
  __sync_synchronize();
}
static void pic_clear_video_tag(Pic&p){
  // Only clear MVRT if no other live Pic in this process shares these host
  // MTLHeap planes (e.g. RSUniRenderThread & RSHardwareThread cross-device share).
  bool shared_alive=false;
  if(p.video_y_res_id!=0u&&p.video_uv_res_id!=0u){
    pic_lock();
    for(u32 i=0;i<1024&&!shared_alive;i++){
      for(Pic*q=pics[i];q;q=q->next){
        if(q!=&p&&!q->destroyed&&q->video_direct&&
           q->video_y_res_id==p.video_y_res_id&&q->video_uv_res_id==p.video_uv_res_id){
          shared_alive=true;
          break;
        }
      }
    }
    pic_unlock();
  }
  if(shared_alive)return;
  auto clear_if_owned=[&](void*m){
    MacmonyVideoResourceTag cur={};
    __sync_synchronize();
    memcpy(&cur,(const u8*)m+kMacmonyVideoTagOffset,sizeof(cur));
    if(cur.magic==kMacmonyVideoTagMagic&&cur.y_res_id==p.video_y_res_id&&cur.uv_res_id==p.video_uv_res_id){
      memset((u8*)m+kMacmonyVideoTagOffset,0,sizeof(MacmonyVideoResourceTag));
      __sync_synchronize();
    }
  };
  if(p.tag_map){
    clear_if_owned(p.tag_map);
  } else if(p.shadow_fd>=0&&p.buf_size>0){
    off_t meta_off=(off_t)((p.buf_size+4095ull)&~4095ull);
    struct stat st={};
    if(fstat(p.shadow_fd,&st)==0&&st.st_size>=meta_off+8192){
      void*m=mmap(nullptr,8192,PROT_READ|PROT_WRITE,MAP_SHARED,p.shadow_fd,meta_off);
      if(m!=MAP_FAILED){ clear_if_owned(m); munmap(m,8192); }
    }
  }
}
static void pic_clear_tag(Pic&p){
  auto clear_if_owned=[&](void*m){
    MacmonyResourceTag cur={};
    __sync_synchronize();
    memcpy(&cur,(const u8*)m+kMacmonyResourceTagOffset,sizeof(cur));
    u32 owned_res=p.direct_res_id?p.direct_res_id:p.export_res_id;
    if(cur.magic==kMacmonyResourceTagMagic&&(owned_res==0u||cur.res_id==owned_res)){
      memset((u8*)m+kMacmonyResourceTagOffset,0,sizeof(MacmonyResourceTag));
      __sync_synchronize();
    }
  };
  if(p.tag_map){
    clear_if_owned(p.tag_map);
    munmap(p.tag_map,8192);
    p.tag_map=nullptr;
  } else if(p.shadow_fd>=0&&p.buf_size>0){
    off_t meta_off=(off_t)((p.buf_size+4095ull)&~4095ull);
    struct stat st={};
    if(fstat(p.shadow_fd,&st)==0&&st.st_size>=meta_off+8192){
      void*m=mmap(nullptr,8192,PROT_READ|PROT_WRITE,MAP_SHARED,p.shadow_fd,meta_off);
      if(m!=MAP_FAILED){
        clear_if_owned(m);
        munmap(m,8192);
      }
    }
  }
}
static bool pic_ensure_export(VkDevice d,Pic*p){
  if(p->export_buf!=VK_NULL_HANDLE&&p->export_res_id!=0u)return true;
  if(p->export_failed||!is_render_service_proc()||!dev_supports_dma_buf_export(d))return false;
  // Only export display framebuffer / HW composer client targets (HBM_USE_MEM_FB=1<<6,
  // HBM_USE_HW_COMPOSER=1<<10). Offscreen/app surfaces rendered by render_service subthreads
  // must still sync into their shared BufferHandle dma-buf so compositing threads can sample them.
  if((p->usage&((1ull<<6)|(1ull<<10)))==0ull){
    static u32 skip_log;
    if(skip_log++<8)LOG(5,"skip zero-copy for non-display surface %{public}ux%{public}u usage=0x%{public}llx",p->w,p->h_px,(unsigned long long)p->usage);
    return false;
  }
  if(p->is_yuv||p->shadow_fd<0||!p->w||!p->h_px||!p->bpp||(p->stride%p->bpp)!=0u)return false;
  auto get_mem_fd=D(vkGetMemoryFdKHR);
  if(!get_mem_fd){ p->export_failed=true; return false; }
  u64 raw_bytes=(u64)p->stride*(u64)p->h_px;
  if(!raw_bytes){ p->export_failed=true; return false; }
  u64 aligned_bytes=(raw_bytes+16383ull)&~16383ull;

  VkExternalMemoryBufferCreateInfo emb={VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_BUFFER_CREATE_INFO,nullptr,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
  VkBufferCreateInfo bci={VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,&emb,0,aligned_bytes,VK_BUFFER_USAGE_TRANSFER_DST_BIT,VK_SHARING_MODE_EXCLUSIVE,0,nullptr};
  VkBuffer buf=VK_NULL_HANDLE;
  VkResult r=D(vkCreateBuffer)(d,&bci,nullptr,&buf);
  if(r){
    static u32 fail_log; if(fail_log++<4)LOG(5,"zero-copy export vkCreateBuffer failed: %{public}d",r);
    p->export_failed=true; return false;
  }
  VkMemoryRequirements mr={};
  D(vkGetBufferMemoryRequirements)(d,buf,&mr);
  u32 bits=mr.memoryTypeBits&host_mem_types(d);
  if(!bits){ D(vkDestroyBuffer)(d,buf,nullptr); p->export_failed=true; return false; }
  u64 alloc_sz=mr.size>aligned_bytes?mr.size:aligned_bytes;
  alloc_sz=(alloc_sz+16383ull)&~16383ull;
  VkExportMemoryAllocateInfo emai={VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO,nullptr,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
  VkMemoryAllocateInfo mai={VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,&emai,alloc_sz,(u32)__builtin_ctz(bits)};
  VkDeviceMemory mem=VK_NULL_HANDLE;
  r=D(vkAllocateMemory)(d,&mai,nullptr,&mem);
  if(r||D(vkBindBufferMemory)(d,buf,mem,0)){
    if(mem)D(vkFreeMemory)(d,mem,nullptr);
    D(vkDestroyBuffer)(d,buf,nullptr);
    static u32 fail_log; if(fail_log++<4)LOG(5,"zero-copy export alloc/bind failed: %{public}d",r);
    p->export_failed=true; return false;
  }
  int dmabuf_fd=-1;
  VkMemoryGetFdInfoKHR gfi={VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR,nullptr,mem,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
  r=get_mem_fd(d,&gfi,&dmabuf_fd);
  u32 res_id=(r==VK_SUCCESS&&dmabuf_fd>=0)?virtgpu_dmabuf_to_res_id(dmabuf_fd):0u;
  if(res_id==0u){
    if(dmabuf_fd>=0)close(dmabuf_fd);
    D(vkDestroyBuffer)(d,buf,nullptr);
    D(vkFreeMemory)(d,mem,nullptr);
    static u32 fail_log; if(fail_log++<4)LOG(5,"zero-copy export dmabuf/res_id failed (r=%{public}d fd=%{public}d)",r,dmabuf_fd);
    p->export_failed=true; return false;
  }
  void*export_map=nullptr;
  if(D(vkMapMemory)(d,mem,0,alloc_sz,0,&export_map)!=VK_SUCCESS)export_map=nullptr;
  // Touch one byte of the mapped Venus blob once on creation so the guest
  // virtio-gpu kernel driver eagerly issues VIRTIO_GPU_CMD_RESOURCE_MAP_BLOB
  // into the host SHM BAR before composer_host sends MDISP_SHOW_RESOURCE.
  if(export_map){
    volatile u8 touch=*(const volatile u8*)export_map;
    (void)touch;
  }
  p->export_buf=buf;
  p->export_mem=mem;
  p->export_map=export_map;
  p->export_dmabuf_fd=dmabuf_fd;
  p->export_res_id=res_id;
  p->export_size=alloc_sz;
  static u32 ok_log;
  if(ok_log++<8)LOG(5,"zero-copy scanout buffer ready: res_id=%{public}u %{public}ux%{public}u stride=%{public}u usage=0x%{public}llx size=%{public}llu",res_id,p->w,p->h_px,p->stride,(unsigned long long)p->usage,(unsigned long long)alloc_sz);
  return true;
}
static bool shadow_zero_copy_readback(VkDevice d,VkQueue q,u32 qfam,Pic*p,VkImageLayout cur_layout,bool from_present){
  if(!p||!is_render_service_proc()||!dev_supports_dma_buf_export(d))return false;
  // Fast zero-copy path: VkImage itself is backed by an exported DEVICE_LOCAL
  // MTLHeap resource (direct_res_id != 0). Ensure GPU writes (and any video
  // texture reads in the same submit) have completed before publishing "MCRS",
  // with zero staging buffer and zero pixel copy.
  if(p->direct_scanout&&p->direct_res_id!=0u){
    // For display swapchain images already stamped as client targets ("MCFB"),
    // x_vkQueueSignalReleaseImageOHOS (from_present=true) always waits on the GPU
    // fence before composer_host presents the frame. Skipping the redundant mid-frame
    // vkWaitForFences during x_vkQueueSubmit eliminates 50% of GPU pipeline stalls.
    bool already_client_target=false;
    if(!from_present){
      pic_lock();
      if(!p->destroyed){
        void*tm=pic_ensure_tag_map(p);
        if(tm){
          u32 fb_magic=0;
          memcpy(&fb_magic,(const u8*)tm+kMacmonyClientTargetOffset,sizeof(fb_magic));
          already_client_target=(fb_magic==kMacmonyClientTargetMagic);
        }
      }
      pic_unlock();
    }
    if(!from_present&&!already_client_target){
      pthread_mutex_lock(&xfl);
      ShadowXfer*x=xfer_get(d,qfam,0);
      VkFence fence=x?x->present_fence:VK_NULL_HANDLE;
      bool temp_fence=false;
      if(!fence){
        VkFenceCreateInfo fci={VK_STRUCTURE_TYPE_FENCE_CREATE_INFO,nullptr,0};
        if(D(vkCreateFence)(d,&fci,nullptr,&fence)==VK_SUCCESS)temp_fence=true;
      } else {
        D(vkResetFences)(d,1,&fence);
      }
      VkSubmitInfo b={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,0,nullptr,nullptr,0,nullptr,0,nullptr};
      VkResult wr=fence?D(vkQueueSubmit)(q,1,&b,fence):VK_ERROR_OUT_OF_HOST_MEMORY;
      if(!wr)wr=D(vkWaitForFences)(d,1,&fence,VK_TRUE,3000000000ull);
      if(temp_fence&&fence)D(vkDestroyFence)(d,fence,nullptr);
      pthread_mutex_unlock(&xfl);
      if(wr!=VK_SUCCESS)return false;
    }
    bool tagged=false;
    bool is_client_target=false;
    float draw_edr_gain=(p->fmt==34||p->fmt==39)?query_tls_draw_edr_gain():1.0f;
    pic_lock();
    if(!p->destroyed){
      p->last_q=q;
      p->last_qfam=qfam;
      p->last_layout=(cur_layout==VK_IMAGE_LAYOUT_UNDEFINED)?VK_IMAGE_LAYOUT_GENERAL:cur_layout;
      p->is_target=true;
      p->needs_upload=false;
      MacmonyResourceTag tag={kMacmonyResourceTagMagic,p->direct_res_id,p->w,p->h_px,p->stride,(u32)p->fmt,++p->export_gen};
      pic_write_tag(p,tag);
      pic_write_hdr_meta(p,draw_edr_gain,tag.generation);
      if(p->tag_map){
        tagged=true;
        u32 fb_magic=0;
        memcpy(&fb_magic,(const u8*)p->tag_map+kMacmonyClientTargetOffset,sizeof(fb_magic));
        is_client_target=(fb_magic==kMacmonyClientTargetMagic);
      }
    }
    pic_unlock();
    if(tagged&&(is_client_target||from_present)){
      static u32 direct_log;
      if(direct_log++<8)LOG(5,"direct MTLHeap scanout active: res_id=%{public}u %{public}ux%{public}u stride=%{public}u fmt=%{public}d present=%{public}d",p->direct_res_id,p->w,p->h_px,p->stride,p->fmt,(int)from_present);
      return true;
    }
    // Frame 1 (before composer_host stamps "MCFB") or non-client-target offscreen
    // surface: fall through to CPU mirror into shadow_fd so other render_service
    // threads that sample this BufferHandle see live pixels.
    return false;
  }
  pthread_mutex_lock(&xfl);
  pic_lock();
  bool ready=pic_ensure_export(d,p);
  u64 gen=0;
  VkBuffer export_buf=VK_NULL_HANDLE;
  u32 res_id=0;
  void*export_map=nullptr;
  u64 export_size=0;
  if(ready){
    p->last_q=q;
    p->last_qfam=qfam;
    p->last_layout=(cur_layout==VK_IMAGE_LAYOUT_UNDEFINED)?VK_IMAGE_LAYOUT_GENERAL:cur_layout;
    p->is_target=true;
    p->needs_upload=false;
    gen=++p->export_gen;
    export_buf=p->export_buf;
    res_id=p->export_res_id;
    export_map=p->export_map;
    export_size=p->export_size;
  }
  pic_unlock();
  if(!ready){ pthread_mutex_unlock(&xfl); return false; }

  ShadowXfer*x=xfer_get(d,qfam,0);
  if(!x){ pthread_mutex_unlock(&xfl); return false; }
  D(vkResetFences)(d,1,&x->fence);
  VkCommandBufferBeginInfo bi={VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,nullptr,VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,nullptr};
  D(vkBeginCommandBuffer)(x->cmd,&bi);
  VkImage img=(VkImage)p->h;
  VkImageSubresourceRange rng={VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1};
  VkImageLayout src_l=(cur_layout==VK_IMAGE_LAYOUT_UNDEFINED)?VK_IMAGE_LAYOUT_GENERAL:cur_layout;
  VkImageMemoryBarrier b0={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,VK_ACCESS_MEMORY_WRITE_BIT,VK_ACCESS_TRANSFER_READ_BIT,src_l,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
  D(vkCmdPipelineBarrier)(x->cmd,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,0,0,nullptr,0,nullptr,1,&b0);
  VkBufferImageCopy bic={};
  bic.bufferRowLength=p->stride/p->bpp;
  bic.bufferImageHeight=p->h_px;
  bic.imageSubresource={VK_IMAGE_ASPECT_COLOR_BIT,0,0,1};
  bic.imageExtent={p->w,p->h_px,1};
  D(vkCmdCopyImageToBuffer)(x->cmd,img,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,export_buf,1,&bic);
  VkBufferMemoryBarrier bb={VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER,nullptr,VK_ACCESS_TRANSFER_WRITE_BIT,VK_ACCESS_HOST_READ_BIT,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,export_buf,0,VK_WHOLE_SIZE};
  VkImageMemoryBarrier b1={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,VK_ACCESS_TRANSFER_READ_BIT,VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,src_l,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
  D(vkCmdPipelineBarrier)(x->cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT|VK_PIPELINE_STAGE_HOST_BIT,0,0,nullptr,1,&bb,1,&b1);
  D(vkEndCommandBuffer)(x->cmd);
  VkSubmitInfo si={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,0,nullptr,nullptr,1,&x->cmd,0,nullptr};
  VkResult r=D(vkQueueSubmit)(q,1,&si,x->fence);
  if(!r)r=D(vkWaitForFences)(d,1,&x->fence,VK_TRUE,3000000000ull);
  pthread_mutex_unlock(&xfl);
  if(r!=VK_SUCCESS)return false;

  MacmonyResourceTag tag={kMacmonyResourceTagMagic,res_id,p->w,p->h_px,p->stride,(u32)p->fmt,gen};
  bool tagged=false;
  bool is_client_target=false;
  float draw_edr_gain=(p->fmt==34||p->fmt==39)?query_tls_draw_edr_gain():1.0f;
  pic_lock();
  if(!p->destroyed){
    pic_write_tag(p,tag);
    pic_write_hdr_meta(p,draw_edr_gain,gen);
    if(p->tag_map){
      tagged=true;
      u32 fb_magic=0;
      memcpy(&fb_magic,(const u8*)p->tag_map+kMacmonyClientTargetOffset,sizeof(fb_magic));
      is_client_target=(fb_magic==kMacmonyClientTargetMagic);
    }
  }
  pic_unlock();
  // If composer_host has NOT marked this BufferHandle as a display client target
  // ("MCFB"), it may be an offscreen/app surface sampled by another thread in
  // render_service; mirror pixels into shadow_fd from our already-mapped export_buf
  // (zero extra GPU submit) so compositing threads always see live pixels.
  if(tagged&&!is_client_target&&export_map&&p->shadow_fd>=0&&p->buf_size>0){
    u64 copy_bytes=(u64)p->stride*(u64)p->h_px;
    if(copy_bytes>p->buf_size)copy_bytes=p->buf_size;
    if(copy_bytes>export_size)copy_bytes=export_size;
    void*shm=mmap(nullptr,p->buf_size,PROT_READ|PROT_WRITE,MAP_SHARED,p->shadow_fd,0);
    if(shm!=MAP_FAILED){
      memcpy(shm,export_map,(size_t)copy_bytes);
      munmap(shm,p->buf_size);
      pic_lock();
      if(!p->destroyed){ pic_bump_shadow_write_gen(p); p->shadow_synced_gen=p->export_gen; }
      pic_unlock();
    }
  }
  return tagged;
}
static void shadow_transfer_impl(VkDevice d,VkQueue q,u32 qfam,Pic*p,bool upload,VkImageLayout cur_layout,bool from_present);
static void shadow_transfer(VkDevice d,VkQueue q,u32 qfam,Pic*p,bool upload,VkImageLayout cur_layout,bool from_present=false){
  if(!vk_profile_on()){
    shadow_transfer_impl(d,q,qfam,p,upload,cur_layout,from_present);
    return;
  }
  u64 t0=now();
  shadow_transfer_impl(d,q,qfam,p,upload,cur_layout,from_present);
  vk_prof_record(upload?vk_prof_upload:vk_prof_readback,now()-t0);
}
static void shadow_transfer_impl(VkDevice d,VkQueue q,u32 qfam,Pic*p,bool upload,VkImageLayout cur_layout,bool from_present){
  if(!p||p->shadow_fd<0||!p->w||!p->h_px||!p->buf_size)return;
  if(!upload&&shadow_zero_copy_readback(d,q,qfam,p,cur_layout,from_present))return;
  if(p->is_yuv){
    if(!upload||!is_yuv_vkfmt(p->vk_fmt))return;
    u32 uv_w=(p->w+1u)/2u, uv_h=(p->h_px+1u)/2u;
    if(!uv_w||!uv_h)return;
    u32 bpc=is_yuv10_vkfmt(p->vk_fmt)?2u:1u;
    u64 y_row=(u64)p->w*bpc, y_bytes=y_row*(u64)p->h_px;
    u64 uv_row=(u64)uv_w*2ull*bpc, uv_bytes=uv_row*(u64)uv_h;
    u64 uv_stage=(y_bytes+15ull)&~15ull;
    u64 total_stage=uv_stage+uv_bytes;
    u64 uv_src_base=(u64)p->stride*(u64)((p->h_px+1u)&~1u);
    pthread_mutex_lock(&xfl);
    ShadowXfer*x=xfer_get(d,qfam,0);
    UploadSlot*s=x?xfer_upload_slot(x,d,total_stage):nullptr;
    if(!s){ pthread_mutex_unlock(&xfl); return; }
    const u8*sp=pic_get_upload_map(p);
    if(!sp){ pthread_mutex_unlock(&xfl); return; }
    u8*dp=(u8*)s->map;
    if(p->stride==y_row&&y_bytes<=p->buf_size){
      memcpy(dp,sp,(size_t)y_bytes);
    } else {
      u64 cp_y=y_row<=p->stride?y_row:p->stride;
      for(u32 y=0;y<p->h_px;y++){
        u64 so=(u64)y*p->stride;
        if(so+cp_y>p->buf_size)break;
        memcpy(dp+(u64)y*y_row,sp+so,(size_t)cp_y);
      }
    }
    if(p->stride==uv_row&&uv_src_base+uv_bytes<=p->buf_size){
      memcpy(dp+uv_stage,sp+uv_src_base,(size_t)uv_bytes);
    } else {
      u64 cp_uv=uv_row<=p->stride?uv_row:p->stride;
      for(u32 y=0;y<uv_h;y++){
        u64 so=uv_src_base+(u64)y*p->stride;
        if(so+cp_uv>p->buf_size)break;
        memcpy(dp+uv_stage+(u64)y*uv_row,sp+so,(size_t)cp_uv);
      }
    }
    D(vkResetFences)(d,1,&s->fence);
    VkCommandBufferBeginInfo bi={VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,nullptr,VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,nullptr};
    D(vkBeginCommandBuffer)(s->cmd,&bi);
    VkImage img=(VkImage)p->h;
    VkImageSubresourceRange rng={VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1};
    VkImageMemoryBarrier b0={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,0,VK_ACCESS_TRANSFER_WRITE_BIT,VK_IMAGE_LAYOUT_UNDEFINED,VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
    D(vkCmdPipelineBarrier)(s->cmd,VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,0,0,nullptr,0,nullptr,1,&b0);
    VkBufferImageCopy bics[2]={};
    bics[0].bufferOffset=0;
    bics[0].imageSubresource={VK_IMAGE_ASPECT_PLANE_0_BIT,0,0,1};
    bics[0].imageExtent={p->w,p->h_px,1};
    bics[1].bufferOffset=uv_stage;
    bics[1].imageSubresource={VK_IMAGE_ASPECT_PLANE_1_BIT,0,0,1};
    bics[1].imageExtent={uv_w,uv_h,1};
    D(vkCmdCopyBufferToImage)(s->cmd,s->buf,img,VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,2,bics);
    VkImageMemoryBarrier b1={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,VK_ACCESS_TRANSFER_WRITE_BIT,VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_MEMORY_READ_BIT,VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
    D(vkCmdPipelineBarrier)(s->cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,0,0,nullptr,0,nullptr,1,&b1);
    D(vkEndCommandBuffer)(s->cmd);
    __atomic_store_n(&p->ever_uploaded,1u,__ATOMIC_RELEASE);
    VkSubmitInfo si={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,0,nullptr,nullptr,1,&s->cmd,0,nullptr};
    if(!D(vkQueueSubmit)(q,1,&si,s->fence)){ s->busy=true; p->video_layout_ready=true; }
    pthread_mutex_unlock(&xfl);
    return;
  }
  u32 astc_bw=0,astc_bh=0;
  if(astc_block_dims(p->vk_fmt,astc_bw,astc_bh)){
    if(!upload)return;
    u64 blocks_x=((u64)p->w+astc_bw-1ull)/astc_bw;
    u64 blocks_y=((u64)p->h_px+astc_bh-1ull)/astc_bh;
    u64 comp_bytes=blocks_x*blocks_y*16ull;
    if(!comp_bytes)return;
    pthread_mutex_lock(&xfl);
    ShadowXfer*x=xfer_get(d,qfam,0);
    UploadSlot*s=x?xfer_upload_slot(x,d,comp_bytes):nullptr;
    if(!s){ pthread_mutex_unlock(&xfl); return; }
    const u8*sp=pic_get_upload_map(p);
    if(!sp){ pthread_mutex_unlock(&xfl); return; }
    u64 src_off=0;
    if(p->buf_size>=comp_bytes+16ull&&sp[0]==0x13&&sp[1]==0xAB&&sp[2]==0xA1&&sp[3]==0x5C)src_off=16ull;
    u64 avail=(p->buf_size>src_off)?(p->buf_size-src_off):0;
    u64 copy_n=comp_bytes<=avail?comp_bytes:avail;
    if(copy_n>0)memcpy(s->map,sp+src_off,(size_t)copy_n);
    if(copy_n<comp_bytes)memset((u8*)s->map+copy_n,0,(size_t)(comp_bytes-copy_n));
    static u32 astc_log;
    if(astc_log++<8)LOG(5,"ASTC shadow upload: fmt=%{public}d %{public}ux%{public}u blocks=%{public}llux%{public}llu bytes=%{public}llu buf=%{public}llu hdr=%{public}d",(int)p->vk_fmt,p->w,p->h_px,(unsigned long long)blocks_x,(unsigned long long)blocks_y,(unsigned long long)comp_bytes,(unsigned long long)p->buf_size,(int)(src_off!=0));
    D(vkResetFences)(d,1,&s->fence);
    VkCommandBufferBeginInfo bi={VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,nullptr,VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,nullptr};
    D(vkBeginCommandBuffer)(s->cmd,&bi);
    VkImage img=(VkImage)p->h;
    VkImageSubresourceRange rng={VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1};
    VkImageMemoryBarrier b0={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,0,VK_ACCESS_TRANSFER_WRITE_BIT,VK_IMAGE_LAYOUT_UNDEFINED,VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
    D(vkCmdPipelineBarrier)(s->cmd,VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,0,0,nullptr,0,nullptr,1,&b0);
    VkBufferImageCopy bic={};
    bic.imageSubresource={VK_IMAGE_ASPECT_COLOR_BIT,0,0,1};
    bic.imageExtent={p->w,p->h_px,1};
    D(vkCmdCopyBufferToImage)(s->cmd,s->buf,img,VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,1,&bic);
    VkImageMemoryBarrier b1={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,VK_ACCESS_TRANSFER_WRITE_BIT,VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_MEMORY_READ_BIT,VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
    D(vkCmdPipelineBarrier)(s->cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,0,0,nullptr,0,nullptr,1,&b1);
    D(vkEndCommandBuffer)(s->cmd);
    __atomic_store_n(&p->ever_uploaded,1u,__ATOMIC_RELEASE);
    VkSubmitInfo si={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,0,nullptr,nullptr,1,&s->cmd,0,nullptr};
    if(!D(vkQueueSubmit)(q,1,&si,s->fence)){ s->busy=true; p->video_layout_ready=true; }
    pthread_mutex_unlock(&xfl);
    return;
  }
  if(is_compressed_vkfmt(p->vk_fmt))return;
  u64 row_bytes=(u64)p->w*(u64)p->bpp;
  u64 packed_bytes=row_bytes*(u64)p->h_px;
  if(!packed_bytes)return;
  pthread_mutex_lock(&xfl);
  if(upload){
    ShadowXfer*x=xfer_get(d,qfam,0);
    UploadSlot*s=x?xfer_upload_slot(x,d,packed_bytes):nullptr;
    if(!s){ pthread_mutex_unlock(&xfl); return; }
    const u8*sp=pic_get_upload_map(p);
    if(!sp){ pthread_mutex_unlock(&xfl); return; }
    u8*dp=(u8*)s->map;
    u64 cp_row=row_bytes<=p->stride?row_bytes:p->stride;
    if(p->stride==row_bytes&&packed_bytes<=p->buf_size){
      memcpy(dp,sp,(size_t)packed_bytes);
    } else {
      for(u32 y=0;y<p->h_px;y++){
        u64 so=(u64)y*p->stride;
        if(so+cp_row>p->buf_size)break;
        memcpy(dp+(u64)y*row_bytes,sp+so,(size_t)cp_row);
      }
    }
    D(vkResetFences)(d,1,&s->fence);
    VkCommandBufferBeginInfo bi={VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,nullptr,VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,nullptr};
    D(vkBeginCommandBuffer)(s->cmd,&bi);
    VkImage img=(VkImage)p->h;
    VkImageSubresourceRange rng={VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1};
    VkBufferImageCopy bic={};
    bic.imageSubresource={VK_IMAGE_ASPECT_COLOR_BIT,0,0,1};
    bic.imageExtent={p->w,p->h_px,1};
    VkImageMemoryBarrier b0={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,0,VK_ACCESS_TRANSFER_WRITE_BIT,VK_IMAGE_LAYOUT_UNDEFINED,VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
    D(vkCmdPipelineBarrier)(s->cmd,VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,0,0,nullptr,0,nullptr,1,&b0);
    D(vkCmdCopyBufferToImage)(s->cmd,s->buf,img,VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,1,&bic);
    VkImageMemoryBarrier b1={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,VK_ACCESS_TRANSFER_WRITE_BIT,VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_MEMORY_READ_BIT,VK_IMAGE_LAYOUT_TRANSFER_DST_OPTIMAL,VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
    D(vkCmdPipelineBarrier)(s->cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,0,0,nullptr,0,nullptr,1,&b1);
    D(vkEndCommandBuffer)(s->cmd);
    __atomic_store_n(&p->ever_uploaded,1u,__ATOMIC_RELEASE);
    VkSubmitInfo si={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,0,nullptr,nullptr,1,&s->cmd,0,nullptr};
    if(!D(vkQueueSubmit)(q,1,&si,s->fence)){ s->busy=true; p->video_layout_ready=true; }
    pthread_mutex_unlock(&xfl);
    return;
  }
  ShadowXfer*x=xfer_get(d,qfam,packed_bytes);
  if(!x){ pthread_mutex_unlock(&xfl); return; }
  D(vkResetFences)(d,1,&x->fence);
  VkCommandBufferBeginInfo bi={VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,nullptr,VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,nullptr};
  D(vkBeginCommandBuffer)(x->cmd,&bi);
  VkImage img=(VkImage)p->h;
  VkImageSubresourceRange rng={VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1};
  VkBufferImageCopy bic={};
  bic.imageSubresource={VK_IMAGE_ASPECT_COLOR_BIT,0,0,1};
  bic.imageExtent={p->w,p->h_px,1};
  VkImageLayout src_l=(cur_layout==VK_IMAGE_LAYOUT_UNDEFINED)?VK_IMAGE_LAYOUT_GENERAL:cur_layout;
  VkImageMemoryBarrier b0={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,VK_ACCESS_MEMORY_WRITE_BIT,VK_ACCESS_TRANSFER_READ_BIT,src_l,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
  D(vkCmdPipelineBarrier)(x->cmd,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,0,0,nullptr,0,nullptr,1,&b0);
  D(vkCmdCopyImageToBuffer)(x->cmd,img,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,x->buf,1,&bic);
  VkImageMemoryBarrier b1={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,VK_ACCESS_TRANSFER_READ_BIT,VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,src_l,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
  D(vkCmdPipelineBarrier)(x->cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,0,0,nullptr,0,nullptr,1,&b1);
  D(vkEndCommandBuffer)(x->cmd);
  VkSubmitInfo si={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,0,nullptr,nullptr,1,&x->cmd,0,nullptr};
  VkResult r=D(vkQueueSubmit)(q,1,&si,x->fence);
  if(!r)r=D(vkWaitForFences)(d,1,&x->fence,VK_TRUE,3000000000ull);
  if(!r){
    void*shm=mmap(nullptr,p->buf_size,PROT_READ|PROT_WRITE,MAP_SHARED,p->shadow_fd,0);
    if(shm!=MAP_FAILED){
      const u8*sp=(const u8*)x->map; u8*dp=(u8*)shm;
      u64 cp_row=row_bytes<=p->stride?row_bytes:p->stride;
      if(p->stride==row_bytes&&packed_bytes<=p->buf_size){
        memcpy(dp,sp,(size_t)packed_bytes);
      } else {
        for(u32 y=0;y<p->h_px;y++){
          u64 doff=(u64)y*p->stride;
          if(doff+cp_row>p->buf_size)break;
          memcpy(dp+doff,sp+(u64)y*row_bytes,(size_t)cp_row);
        }
      }
      munmap(shm,p->buf_size);
      pic_lock();
      if(!p->destroyed){ pic_bump_shadow_write_gen(p); p->shadow_synced_gen=p->export_gen; }
      pic_unlock();
    }
  }
  pthread_mutex_unlock(&xfl);
}
static void pic_sync_direct_to_shadow_fd(Pic*p){
  if(!p)return;
  VkQueue pq=VK_NULL_HANDLE; VkDevice pd=VK_NULL_HANDLE; u32 pqfam=0;
  bool direct=false; int sfd=-1; u32 w=0,h_px=0,stride=0,bpp=0; u64 buf_size=0;
  pic_lock();
  if(!p->destroyed&&p->shadow_fd>=0&&p->w&&p->h_px&&p->buf_size&&!p->is_yuv&&p->export_gen!=p->shadow_synced_gen){
    pq=p->last_q; pd=p->dev; pqfam=p->last_qfam;
    direct=p->direct_scanout; sfd=p->shadow_fd;
    w=p->w; h_px=p->h_px; stride=p->stride; bpp=p->bpp; buf_size=p->buf_size;
  }
  pic_unlock();
  if(!pq||sfd<0)return;
  pthread_mutex_t*pqmu=qinfo_get(pq,&pd,&pqfam);
  u64 row_bytes=(u64)w*(u64)bpp;
  u64 packed_bytes=row_bytes*(u64)h_px;
  if(!packed_bytes)return;
  pthread_mutex_lock(pqmu);
  u64 target_gen=0;
  VkImageLayout last_layout=VK_IMAGE_LAYOUT_GENERAL;
  void*export_map=nullptr; u64 export_size=0;
  bool need_sync=false;
  pic_lock();
  if(!p->destroyed&&p->shadow_fd>=0&&p->export_gen!=p->shadow_synced_gen){
    target_gen=p->export_gen;
    last_layout=p->last_layout;
    direct=p->direct_scanout;
    export_map=p->export_map;
    export_size=p->export_size;
    sfd=p->shadow_fd;
    need_sync=true;
  }
  pic_unlock();
  if(!need_sync){
    pthread_mutex_unlock(pqmu);
    return;
  }
  if(!direct&&export_map){
    u64 copy_bytes=(u64)stride*(u64)h_px;
    if(copy_bytes>buf_size)copy_bytes=buf_size;
    if(copy_bytes>export_size)copy_bytes=export_size;
    void*shm=mmap(nullptr,buf_size,PROT_READ|PROT_WRITE,MAP_SHARED,sfd,0);
    if(shm!=MAP_FAILED){
      memcpy(shm,export_map,(size_t)copy_bytes);
      munmap(shm,buf_size);
      pic_lock();
      if(!p->destroyed){ pic_bump_shadow_write_gen(p); p->shadow_synced_gen=target_gen; }
      pic_unlock();
    }
    pthread_mutex_unlock(pqmu);
    return;
  }
  pthread_mutex_lock(&xfl);
  ShadowXfer*x=xfer_get(pd,pqfam,packed_bytes);
  if(!x){ pthread_mutex_unlock(&xfl); pthread_mutex_unlock(pqmu); return; }
  D(vkResetFences)(pd,1,&x->fence);
  VkCommandBufferBeginInfo bi={VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,nullptr,VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,nullptr};
  D(vkBeginCommandBuffer)(x->cmd,&bi);
  VkImage img=(VkImage)p->h;
  VkImageSubresourceRange rng={VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1};
  VkBufferImageCopy bic={};
  bic.imageSubresource={VK_IMAGE_ASPECT_COLOR_BIT,0,0,1};
  bic.imageExtent={w,h_px,1};
  VkImageLayout src_l=(last_layout==VK_IMAGE_LAYOUT_UNDEFINED)?VK_IMAGE_LAYOUT_GENERAL:last_layout;
  VkImageMemoryBarrier b0={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,VK_ACCESS_MEMORY_WRITE_BIT,VK_ACCESS_TRANSFER_READ_BIT,src_l,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
  D(vkCmdPipelineBarrier)(x->cmd,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,VK_PIPELINE_STAGE_TRANSFER_BIT,0,0,nullptr,0,nullptr,1,&b0);
  D(vkCmdCopyImageToBuffer)(x->cmd,img,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,x->buf,1,&bic);
  VkImageMemoryBarrier b1={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,VK_ACCESS_TRANSFER_READ_BIT,VK_ACCESS_MEMORY_READ_BIT|VK_ACCESS_MEMORY_WRITE_BIT,VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL,src_l,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
  D(vkCmdPipelineBarrier)(x->cmd,VK_PIPELINE_STAGE_TRANSFER_BIT,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,0,0,nullptr,0,nullptr,1,&b1);
  D(vkEndCommandBuffer)(x->cmd);
  VkSubmitInfo si={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,0,nullptr,nullptr,1,&x->cmd,0,nullptr};
  VkResult r=D(vkQueueSubmit)(pq,1,&si,x->fence);
  if(!r)r=D(vkWaitForFences)(pd,1,&x->fence,VK_TRUE,3000000000ull);
  if(!r){
    void*shm=mmap(nullptr,buf_size,PROT_READ|PROT_WRITE,MAP_SHARED,sfd,0);
    if(shm!=MAP_FAILED){
      const u8*sp=(const u8*)x->map; u8*dp=(u8*)shm;
      u64 cp_row=row_bytes<=stride?row_bytes:stride;
      if(stride==row_bytes&&packed_bytes<=buf_size){
        memcpy(dp,sp,(size_t)packed_bytes);
      } else {
        for(u32 y=0;y<h_px;y++){
          u64 doff=(u64)y*stride;
          if(doff+cp_row>buf_size)break;
          memcpy(dp+doff,sp+(u64)y*row_bytes,(size_t)cp_row);
        }
      }
      munmap(shm,buf_size);
      pic_lock();
      if(!p->destroyed){ pic_bump_shadow_write_gen(p); p->shadow_synced_gen=target_gen; }
      pic_unlock();
    }
  }
  pthread_mutex_unlock(&xfl);
  pthread_mutex_unlock(pqmu);
}
static void sync_inproc_direct_producers(VkDevice consumer_dev,const VkImage*skip_imgs,u32 nskip){
  if(!is_render_service_proc())return;
  Pic*dirty[16]; u32 nd=0;
  Pic*prods[16]; u32 np=0;
  pic_lock();
  for(u32 j=0;j<1024&&nd<16;j++){
    for(Pic*p=pics[j];p&&nd<16;p=p->next){
      if(!p->destroyed&&(p->direct_scanout||p->export_map!=nullptr)&&p->export_gen>0&&
         p->export_gen!=p->shadow_synced_gen&&p->last_q!=VK_NULL_HANDLE&&p->file_ino){
        dirty[nd++]=p;
      }
    }
  }
  if(nd>0){
    for(u32 i=0;i<1024&&np<16;i++){
      for(Pic*c=pics[i];c&&np<16;c=c->next){
        if(c->dev!=consumer_dev||c->destroyed||c->shadow_fd<0||c->is_yuv||c->is_target||c->direct_shared_import||c->export_gen>0||!c->file_ino)continue;
        bool skip=false;
        for(u32 k=0;k<nskip;k++)if((VkImage)c->h==skip_imgs[k]){ skip=true; break; }
        if(skip)continue;
        for(u32 m=0;m<nd&&np<16;m++){
          Pic*p=dirty[m];
          if(p!=c&&p->file_dev==c->file_dev&&p->file_ino==c->file_ino){
            bool dup=false; for(u32 q=0;q<np;q++)if(prods[q]==p){ dup=true; break; }
            if(!dup){ p->refs++; prods[np++]=p; }
          }
        }
      }
    }
  }
  pic_unlock();
  for(u32 i=0;i<np;i++){
    pic_sync_direct_to_shadow_fd(prods[i]);
    pic_release(prods[i]);
  }
}
static bool bind_disjoint_video_planes(VkDevice d,VkImage img,int fmt,Pic*p){
  auto get_mr2=D(vkGetImageMemoryRequirements2);
  if(!get_mr2)get_mr2=D(vkGetImageMemoryRequirements2KHR);
  auto bind2=D(vkBindImageMemory2);
  if(!bind2)bind2=D(vkBindImageMemory2KHR);
  auto get_mem_fd=D(vkGetMemoryFdKHR);
  auto get_fd_props=D(vkGetMemoryFdPropertiesKHR);
  u32 dev_bits=device_only_mem_types(d);
  if(!get_mr2||!bind2||!get_mem_fd||!dev_bits)return false;

  const VkImageAspectFlagBits aspects[2]={VK_IMAGE_ASPECT_PLANE_0_BIT,VK_IMAGE_ASPECT_PLANE_1_BIT};
  VkDeviceMemory pmem[2]={VK_NULL_HANDLE,VK_NULL_HANDLE};
  int pfd[2]={-1,-1};
  u32 presid[2]={0,0};
  VideoPlaneGroup*group=nullptr;
  bool owns_imported=false;
  bool reused_peer=false;

  // Check if a live or retained VideoPlaneGroup already owns direct MTLHeap
  // planes for this exact BufferHandle inode.
  // - On the same VkDevice, bind directly to the refcounted owner VkDeviceMemory
  //   (no duplicate VkImportMemoryFdInfoKHR or premature vkFreeMemory).
  // - Across VkDevices (e.g. RSUniRenderThread <-> RSHardwareThread), import via
  //   dma-buf while holding a live ref on the owner VideoPlaneGroup so its
  //   MTLHeap never frees out from under cross-device consumers.
  // - When RSImageCache destroys & recreates a VkImage for a paused direct video
  //   (such as SCBWallpaper3), rebinding the retained VideoPlaneGroup preserves
  //   the last direct-blitted frame instead of falling back to stale/empty shadow_fd.
  if(p->file_ino!=0ull){
    MacmonyVideoResourceTag cur_vtag={};
    bool has_cur_vtag=false;
    if(void*tm=pic_ensure_tag_map(p)){
      __sync_synchronize();
      memcpy(&cur_vtag,(const u8*)tm+kMacmonyVideoTagOffset,sizeof(cur_vtag));
      has_cur_vtag=(cur_vtag.magic==kMacmonyVideoTagMagic&&cur_vtag.y_res_id!=0u&&cur_vtag.uv_res_id!=0u);
    }

    VideoPlaneGroup*cand=nullptr;
    bool same_dev=false;
    VkDeviceMemory cand_mem[2]={VK_NULL_HANDLE,VK_NULL_HANDLE};
    int peer_fd[2]={-1,-1};
    u32 peer_res[2]={0,0};

    pic_lock();
    for(VideoPlaneGroup*g=vpg_head;g;g=g->next){
      if(g->file_dev!=p->file_dev||g->file_ino!=p->file_ino||
         g->w!=p->w||g->h_px!=p->h_px||g->fmt!=fmt||
         g->y_res_id==0u||g->uv_res_id==0u)continue;
      // For retained (zero-live-ref) groups, require the incoming BufferHandle's
      // MVRT tag to still match (prevents false hits on recycled memfd inodes).
      if(g->live_refs==0u){
        if(!g->retained||!has_cur_vtag||
           cur_vtag.y_res_id!=g->y_res_id||cur_vtag.uv_res_id!=g->uv_res_id)continue;
      }
      if(g->owner_dev==d){
        g->live_refs++;
        g->retained=false;
        g->last_use_seq=++vpg_lru_seq;
        cand=g;
        same_dev=true;
        cand_mem[0]=g->owner_y_mem;
        cand_mem[1]=g->owner_uv_mem;
        peer_res[0]=g->y_res_id;
        peer_res[1]=g->uv_res_id;
        break;
      } else if(get_fd_props&&g->y_fd>=0&&g->uv_fd>=0){
        peer_fd[0]=fcntl(g->y_fd,F_DUPFD_CLOEXEC,0);
        peer_fd[1]=fcntl(g->uv_fd,F_DUPFD_CLOEXEC,0);
        if(peer_fd[0]>=0&&peer_fd[1]>=0){
          g->live_refs++;
          g->retained=false;
          g->last_use_seq=++vpg_lru_seq;
          cand=g;
          same_dev=false;
          peer_res[0]=g->y_res_id;
          peer_res[1]=g->uv_res_id;
          break;
        }
        if(peer_fd[0]>=0){ close(peer_fd[0]); peer_fd[0]=-1; }
        if(peer_fd[1]>=0){ close(peer_fd[1]); peer_fd[1]=-1; }
      }
    }
    pic_unlock();

    if(cand&&same_dev){
      VkBindImagePlaneMemoryInfo pbi[2]={
        {VK_STRUCTURE_TYPE_BIND_IMAGE_PLANE_MEMORY_INFO,nullptr,VK_IMAGE_ASPECT_PLANE_0_BIT},
        {VK_STRUCTURE_TYPE_BIND_IMAGE_PLANE_MEMORY_INFO,nullptr,VK_IMAGE_ASPECT_PLANE_1_BIT},
      };
      VkBindImageMemoryInfo bi[2]={
        {VK_STRUCTURE_TYPE_BIND_IMAGE_MEMORY_INFO,&pbi[0],img,cand_mem[0],0},
        {VK_STRUCTURE_TYPE_BIND_IMAGE_MEMORY_INFO,&pbi[1],img,cand_mem[1],0},
      };
      if(bind2(d,2,bi)==VK_SUCCESS){
        reused_peer=true;
        group=cand;
        owns_imported=false;
        presid[0]=peer_res[0];
        presid[1]=peer_res[1];
      } else {
        VideoPlaneGroup*drop_cand=nullptr;
        pic_lock();
        if(cand->live_refs>0u)cand->live_refs--;
        if(cand->live_refs==0u){
          if(cand->has_direct_content){
            cand->retained=true;
          } else {
            for(VideoPlaneGroup**pp=&vpg_head;*pp;pp=&(*pp)->next){
              if(*pp==cand){ *pp=cand->next; cand->next=nullptr; drop_cand=cand; break; }
            }
          }
        }
        pic_unlock();
        if(drop_cand)vpg_free_unlocked(drop_cand);
      }
    } else if(cand&&!same_dev&&peer_fd[0]>=0&&peer_fd[1]>=0){
      bool imp_ok=true;
      for(int i=0;i<2&&imp_ok;i++){
        VkMemoryFdPropertiesKHR fdp={VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR,nullptr,0};
        if(get_fd_props(d,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,peer_fd[i],&fdp)!=VK_SUCCESS||fdp.memoryTypeBits==0u){
          imp_ok=false;
          break;
        }
        VkImagePlaneMemoryRequirementsInfo pmri={VK_STRUCTURE_TYPE_IMAGE_PLANE_MEMORY_REQUIREMENTS_INFO,nullptr,aspects[i]};
        VkImageMemoryRequirementsInfo2 imri={VK_STRUCTURE_TYPE_IMAGE_MEMORY_REQUIREMENTS_INFO_2,&pmri,img};
        VkMemoryRequirements2 mr2={VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2,nullptr,{}};
        get_mr2(d,&imri,&mr2);
        u32 bits=mr2.memoryRequirements.memoryTypeBits&fdp.memoryTypeBits&dev_bits;
        if(!bits)bits=mr2.memoryRequirements.memoryTypeBits&fdp.memoryTypeBits;
        int imp_fd=fcntl(peer_fd[i],F_DUPFD_CLOEXEC,0);
        if(!bits||!mr2.memoryRequirements.size||imp_fd<0){ if(imp_fd>=0)close(imp_fd); imp_ok=false; break; }
        VkImportMemoryFdInfoKHR imfi={VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR,nullptr,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,imp_fd};
        VkMemoryAllocateInfo mai={VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,&imfi,mr2.memoryRequirements.size,(u32)__builtin_ctz(bits)};
        if(D(vkAllocateMemory)(d,&mai,nullptr,&pmem[i])!=VK_SUCCESS){
          close(imp_fd);
          imp_ok=false;
          break;
        }
        pfd[i]=peer_fd[i];
        peer_fd[i]=-1;
        presid[i]=peer_res[i];
      }
      if(imp_ok){
        VkBindImagePlaneMemoryInfo pbi[2]={
          {VK_STRUCTURE_TYPE_BIND_IMAGE_PLANE_MEMORY_INFO,nullptr,VK_IMAGE_ASPECT_PLANE_0_BIT},
          {VK_STRUCTURE_TYPE_BIND_IMAGE_PLANE_MEMORY_INFO,nullptr,VK_IMAGE_ASPECT_PLANE_1_BIT},
        };
        VkBindImageMemoryInfo bi[2]={
          {VK_STRUCTURE_TYPE_BIND_IMAGE_MEMORY_INFO,&pbi[0],img,pmem[0],0},
          {VK_STRUCTURE_TYPE_BIND_IMAGE_MEMORY_INFO,&pbi[1],img,pmem[1],0},
        };
        if(bind2(d,2,bi)==VK_SUCCESS){
          reused_peer=true;
          group=cand;
          owns_imported=true;
        }
      }
      for(int i=0;i<2;i++)if(peer_fd[i]>=0)close(peer_fd[i]);
      if(!reused_peer){
        for(int i=0;i<2;i++){
          if(pfd[i]>=0){ close(pfd[i]); pfd[i]=-1; }
          if(pmem[i]){ D(vkFreeMemory)(d,pmem[i],nullptr); pmem[i]=VK_NULL_HANDLE; }
          presid[i]=0;
        }
        VideoPlaneGroup*drop_cand=nullptr;
        pic_lock();
        if(cand->live_refs>0u)cand->live_refs--;
        if(cand->live_refs==0u){
          if(cand->has_direct_content){
            cand->retained=true;
          } else {
            for(VideoPlaneGroup**pp=&vpg_head;*pp;pp=&(*pp)->next){
              if(*pp==cand){ *pp=cand->next; cand->next=nullptr; drop_cand=cand; break; }
            }
          }
        }
        pic_unlock();
        if(drop_cand)vpg_free_unlocked(drop_cand);
      }
    }
  }

  if(!reused_peer){
    for(int i=0;i<2;i++){
      VkImagePlaneMemoryRequirementsInfo pmri={VK_STRUCTURE_TYPE_IMAGE_PLANE_MEMORY_REQUIREMENTS_INFO,nullptr,aspects[i]};
      VkImageMemoryRequirementsInfo2 imri={VK_STRUCTURE_TYPE_IMAGE_MEMORY_REQUIREMENTS_INFO_2,&pmri,img};
      VkMemoryRequirements2 mr2={VK_STRUCTURE_TYPE_MEMORY_REQUIREMENTS_2,nullptr,{}};
      get_mr2(d,&imri,&mr2);
      u32 bits=mr2.memoryRequirements.memoryTypeBits&dev_bits;
      if(!bits||!mr2.memoryRequirements.size)goto fail;
      VkExportMemoryAllocateInfo emai={VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO,nullptr,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
      VkMemoryAllocateInfo mai={VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,&emai,mr2.memoryRequirements.size,(u32)__builtin_ctz(bits)};
      if(D(vkAllocateMemory)(d,&mai,nullptr,&pmem[i])!=VK_SUCCESS)goto fail;
      VkMemoryGetFdInfoKHR gfi={VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR,nullptr,pmem[i],VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
      if(get_mem_fd(d,&gfi,&pfd[i])!=VK_SUCCESS||pfd[i]<0)goto fail;
      presid[i]=virtgpu_dmabuf_to_res_id(pfd[i]);
      if(presid[i]==0u)goto fail;
    }

    {
      VkBindImagePlaneMemoryInfo pbi[2]={
        {VK_STRUCTURE_TYPE_BIND_IMAGE_PLANE_MEMORY_INFO,nullptr,VK_IMAGE_ASPECT_PLANE_0_BIT},
        {VK_STRUCTURE_TYPE_BIND_IMAGE_PLANE_MEMORY_INFO,nullptr,VK_IMAGE_ASPECT_PLANE_1_BIT},
      };
      VkBindImageMemoryInfo bi[2]={
        {VK_STRUCTURE_TYPE_BIND_IMAGE_MEMORY_INFO,&pbi[0],img,pmem[0],0},
        {VK_STRUCTURE_TYPE_BIND_IMAGE_MEMORY_INFO,&pbi[1],img,pmem[1],0},
      };
      if(bind2(d,2,bi)!=VK_SUCCESS)goto fail;
    }

    group=(VideoPlaneGroup*)calloc(1,sizeof(VideoPlaneGroup));
    if(!group)goto fail;
    group->owner_dev=d;
    group->file_dev=p->file_dev;
    group->file_ino=p->file_ino;
    group->w=p->w;
    group->h_px=p->h_px;
    group->fmt=fmt;
    group->owner_y_mem=pmem[0];
    group->owner_uv_mem=pmem[1];
    group->y_fd=pfd[0];
    group->uv_fd=pfd[1];
    group->y_res_id=presid[0];
    group->uv_res_id=presid[1];
    group->live_refs=1u;
    pic_lock();
    group->last_use_seq=++vpg_lru_seq;
    group->next=vpg_head;
    vpg_head=group;
    pic_unlock();
    // Ownership of owner_y_mem/uv_mem and y_fd/uv_fd moved to VideoPlaneGroup.
    pmem[0]=pmem[1]=VK_NULL_HANDLE;
    pfd[0]=pfd[1]=-1;
    owns_imported=false;
  }

  p->video_direct=true;
  p->video_layout_ready=false;
  p->video_group=group;
  p->video_owns_imported_mem=owns_imported;
  p->video_y_mem=owns_imported?pmem[0]:VK_NULL_HANDLE;
  p->video_uv_mem=owns_imported?pmem[1]:VK_NULL_HANDLE;
  p->video_y_fd=owns_imported?pfd[0]:-1;
  p->video_uv_fd=owns_imported?pfd[1]:-1;
  p->video_y_res_id=presid[0]; p->video_uv_res_id=presid[1];
  p->video_last_direct_gen=0;
  if(!reused_peer){
    // Brand-new MTLHeap planes are empty: always start direct_gen at 0 so
    // flush_pending_uploads never skips CPU upload onto uninitialized planes.
    MacmonyVideoResourceTag vtag={
      kMacmonyVideoTagMagic,presid[0],presid[1],p->w,p->h_px,
      (fmt==35||fmt==36)?MVID_PIXFMT_P010:MVID_PIXFMT_NV12,0ull
    };
    pic_write_video_tag(p,vtag);
    static u32 vlog;
    if(vlog++<8)LOG(5,"direct MTLHeap video planes ready: y_res=%{public}u uv_res=%{public}u %{public}ux%{public}u fmt=%{public}d",presid[0],presid[1],p->w,p->h_px,fmt);
  } else {
    static u32 slog;
    if(slog++<16)LOG(5,"direct MTLHeap video planes shared: y_res=%{public}u uv_res=%{public}u %{public}ux%{public}u fmt=%{public}d same_dev=%{public}d",presid[0],presid[1],p->w,p->h_px,fmt,(int)!owns_imported);
  }
  return true;

fail:
  for(int i=0;i<2;i++){
    if(pfd[i]>=0)close(pfd[i]);
    if(pmem[i])D(vkFreeMemory)(d,pmem[i],nullptr);
  }
  return false;
}
static void transition_video_layout_once(VkDevice d,VkQueue q,u32 qfam,Pic*p){
  pthread_mutex_lock(&xfl);
  ShadowXfer*x=xfer_get(d,qfam,0);
  UploadSlot*s=x?xfer_upload_slot(x,d,0):nullptr;
  if(!s){ pthread_mutex_unlock(&xfl); return; }
  D(vkResetFences)(d,1,&s->fence);
  VkCommandBufferBeginInfo bi={VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,nullptr,VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,nullptr};
  D(vkBeginCommandBuffer)(s->cmd,&bi);
  VkImage img=(VkImage)p->h;
  VkImageSubresourceRange rng={VK_IMAGE_ASPECT_COLOR_BIT,0,1,0,1};
  VkImageMemoryBarrier b={VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER,nullptr,0,VK_ACCESS_SHADER_READ_BIT|VK_ACCESS_MEMORY_READ_BIT,VK_IMAGE_LAYOUT_UNDEFINED,VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,VK_QUEUE_FAMILY_IGNORED,VK_QUEUE_FAMILY_IGNORED,img,rng};
  D(vkCmdPipelineBarrier)(s->cmd,VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT,VK_PIPELINE_STAGE_ALL_COMMANDS_BIT,0,0,nullptr,0,nullptr,1,&b);
  D(vkEndCommandBuffer)(s->cmd);
  __atomic_store_n(&p->ever_uploaded,1u,__ATOMIC_RELEASE);
  VkSubmitInfo si={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,0,nullptr,nullptr,1,&s->cmd,0,nullptr};
  if(!D(vkQueueSubmit)(q,1,&si,s->fence)){ s->busy=true; p->video_layout_ready=true; }
  pthread_mutex_unlock(&xfl);
}
static VkResult shadow_bind(VkDevice d,VkImage img,VkFormat fmt,const BufferHandle*h,VkDeviceMemory*out_mem,Pic*out_pic,bool external_opt_img=false,bool is_disjoint_yuv=false,u32 img_w=0,u32 img_h=0){
  memset(out_pic,0,sizeof(*out_pic)); pic_init_fds(out_pic);
  out_pic->external_opt_img=external_opt_img;
  out_pic->is_disjoint_yuv=is_disjoint_yuv;
  int dfd=fcntl(h->fd,F_DUPFD_CLOEXEC,0);
  if(dfd<0)return VK_ERROR_INVALID_EXTERNAL_HANDLE;
  off_t fsz=lseek(dfd,0,SEEK_END);
  bool yuv=is_yuv_vkfmt(fmt);
  bool comp=is_compressed_vkfmt(fmt);
  out_pic->dev=d;
  out_pic->vk_fmt=fmt;
  out_pic->shadow_fd=dfd;
  out_pic->w=(comp&&img_w)?img_w:(u32)h->width;
  out_pic->h_px=(comp&&img_h)?img_h:(u32)h->height;
  out_pic->stride=(u32)h->stride;
  out_pic->bpp=yuv?(is_yuv10_vkfmt(fmt)?2u:1u):pixel(fmt);
  u64 bsz=h->size>0?(u64)h->size:(fsz>0?(u64)fsz:0);
  if(fsz>0&&bsz>(u64)fsz)bsz=(u64)fsz;
  out_pic->buf_size=bsz;
  out_pic->usage=h->usage;
  out_pic->is_yuv=yuv;
  pic_fill_file_id(out_pic);
  out_pic->needs_upload=true;

  if(is_disjoint_yuv){
    if(bind_disjoint_video_planes(d,img,h->format,out_pic)){
      *out_mem=VK_NULL_HANDLE;
      return VK_SUCCESS;
    }
    close(dfd); out_pic->shadow_fd=-1;
    return VK_ERROR_OUT_OF_DEVICE_MEMORY;
  }

  VkMemoryRequirements mr={};
  D(vkGetImageMemoryRequirements)(d,img,&mr);
  if(!mr.memoryTypeBits){ close(dfd); out_pic->shadow_fd=-1; return VK_ERROR_OUT_OF_DEVICE_MEMORY; }

  // Export display target OPTIMAL VkImage directly via DEVICE_LOCAL
  // MTLHeap so host Metal samples the rendered image with zero GPU copy.
  VkDeviceMemory mem=VK_NULL_HANDLE;
  bool want_direct=external_opt_img&&!yuv&&is_render_service_proc()&&dev_supports_dma_buf_export(d)&&
                   is_direct_scanout_fmt(fmt)&&((h->usage&((1ull<<6)|(1ull<<10)))!=0ull);
  if(want_direct){
    u32 dev_bits=mr.memoryTypeBits&device_only_mem_types(d);
    auto get_mem_fd=D(vkGetMemoryFdKHR);
    if(dev_bits&&get_mem_fd){
      VkMemoryDedicatedAllocateInfo dai={VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,nullptr,img,VK_NULL_HANDLE};
      VkExportMemoryAllocateInfo emai={VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO,&dai,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
      VkMemoryAllocateInfo mai={VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,&emai,mr.size,(u32)__builtin_ctz(dev_bits)};
      if(D(vkAllocateMemory)(d,&mai,nullptr,&mem)==VK_SUCCESS){
        if(D(vkBindImageMemory)(d,img,mem,0)==VK_SUCCESS){
          int exp_fd=-1;
          VkMemoryGetFdInfoKHR gfi={VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR,nullptr,mem,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
          if(get_mem_fd(d,&gfi,&exp_fd)==VK_SUCCESS&&exp_fd>=0){
            u32 res_id=virtgpu_dmabuf_to_res_id(exp_fd);
            if(res_id!=0u){
              out_pic->direct_scanout=true;
              out_pic->direct_dmabuf_fd=exp_fd;
              out_pic->direct_res_id=res_id;
              out_pic->needs_upload=false;
              *out_mem=mem;
              return VK_SUCCESS;
            }
            close(exp_fd);
          }
          // Bound successfully even if export failed: fall back cleanly to export_buf path.
          *out_mem=mem;
          return VK_SUCCESS;
        }
        D(vkFreeMemory)(d,mem,nullptr);
        mem=VK_NULL_HANDLE;
      }
    }
  }

  VkMemoryAllocateInfo ai={VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,nullptr,mr.size,(u32)__builtin_ctz(mr.memoryTypeBits)};
  VkResult r=D(vkAllocateMemory)(d,&ai,nullptr,&mem);
  if(r){ close(dfd); out_pic->shadow_fd=-1; return r; }
  r=D(vkBindImageMemory)(d,img,mem,0);
  if(r){ D(vkFreeMemory)(d,mem,nullptr); close(dfd); out_pic->shadow_fd=-1; return r; }
  *out_mem=mem;
  return VK_SUCCESS;
}
// ---- memory: a HarmonyOS buffer is a dma-buf (or staging-backed when backend lacks dma-buf import) ----
static u32 fd_types(VkDevice d,int fd){
  if(!dev_supports_dma_buf(d))return all_mem_types(d);
  VkMemoryFdPropertiesKHR p={VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR,nullptr,0};
  auto f=D(vkGetMemoryFdPropertiesKHR);
  return f&&!f(d,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,fd,&p)?p.memoryTypeBits:0;
}
// Buffers for the screen are marked for the Mali driver (drivers/mali/mali.patch): the display reads memory only, so what the GPU draws into them must not stay in caches it shares with the CPU
static const VkBaseInStructure for_screen={(VkStructureType)1000999001,nullptr};
static VkResult import(VkDevice d,const BufferHandle*h,const void*next,VkDeviceMemory*o){ const int fd=h->fd; VkBaseInStructure mark=for_screen; if(mali&&d_screen((u32)h->format,h->usage)){ mark.pNext=(const VkBaseInStructure*)next; next=&mark; } off_t n=lseek(fd,0,SEEK_END); u32 bits=fd_types(d,fd); int c=fcntl(fd,F_DUPFD_CLOEXEC,0); if(n<=0||!bits||c<0){ if(c>=0)close(c); return VK_ERROR_INVALID_EXTERNAL_HANDLE; } VkImportMemoryFdInfoKHR im={VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR,next,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,c}; VkMemoryAllocateInfo a={VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,&im,(VkDeviceSize)n,(u32)__builtin_ctz(bits)}; VkResult r=D(vkAllocateMemory)(d,&a,nullptr,o); if(r){ close(c); LOG(6,"import of %{public}lld bytes: %{public}d",(long long)n,r); } return r; }
static void mem_type_props(VkDevice d,u32 idx,bool&host_visible,bool&host_coherent){
  host_visible=false; host_coherent=false;
  VkPhysicalDevice pd=dev_phys(d);
  if(!pd){ u32 n=1; if(I(vkEnumeratePhysicalDevices)(inst,&n,&pd)||!n)return; }
  VkPhysicalDeviceMemoryProperties mp={};
  I(vkGetPhysicalDeviceMemoryProperties)(pd,&mp);
  if(idx<mp.memoryTypeCount){
    VkMemoryPropertyFlags pf=mp.memoryTypes[idx].propertyFlags;
    host_visible=(pf&VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT)!=0;
    host_coherent=(pf&VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)!=0;
  }
}
static bool populate_native_buffer_mem(VkDevice d,VkDeviceMemory mem,VkDeviceSize alloc_sz,int fd,u64 buf_size,bool host_visible,bool host_coherent){
  if(!mem||!host_visible||fd<0||!alloc_sz)return false;
  struct stat st={};
  if(fstat(fd,&st)!=0||st.st_size<=0)return false;
  u64 src_sz=(buf_size>0&&buf_size<=(u64)st.st_size)?buf_size:(u64)st.st_size;
  if(!src_sz)return false;
  void*src=mmap(nullptr,(size_t)src_sz,PROT_READ,MAP_SHARED,fd,0);
  if(src==MAP_FAILED)return false;
  void*dst=nullptr;
  VkResult mr=D(vkMapMemory)(d,mem,0,VK_WHOLE_SIZE,0,&dst);
  bool ok=(mr==VK_SUCCESS&&dst!=nullptr);
  if(ok){
    u64 copy_n=src_sz<(u64)alloc_sz?src_sz:(u64)alloc_sz;
    if(copy_n>0)memcpy(dst,src,(size_t)copy_n);
    if(copy_n<(u64)alloc_sz)memset((u8*)dst+copy_n,0,(size_t)((u64)alloc_sz-copy_n));
    if(!host_coherent){
      VkMappedMemoryRange rng={VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE,nullptr,mem,0,VK_WHOLE_SIZE};
      D(vkFlushMappedMemoryRanges)(d,1,&rng);
    }
    D(vkUnmapMemory)(d,mem);
  }
  munmap(src,(size_t)src_sz);
  return ok;
}
API VkResult x_vkAllocateMemory(VkDevice d,const VkMemoryAllocateInfo*a,const VkAllocationCallbacks*c,VkDeviceMemory*o){
  if(auto*im=(const VkImportNativeBufferInfoOHOS*)find(a->pNext,VK_STRUCTURE_TYPE_IMPORT_NATIVE_BUFFER_INFO_OHOS)){
    BufferHandle*h=handle_of(im->buffer);
    if(!h)return VK_ERROR_INVALID_EXTERNAL_HANDLE;
    Without w(a->pNext);
    if(!dev_supports_dma_buf(d)){
      VkMemoryAllocateInfo k=*a;
      k.pNext=w.head;
      off_t fsz=h->fd>=0?lseek(h->fd,0,SEEK_END):0;
      if(!k.allocationSize&&fsz>0)k.allocationSize=(VkDeviceSize)fsz;
      VkExportMemoryAllocateInfo emai={VK_STRUCTURE_TYPE_EXPORT_MEMORY_ALLOCATE_INFO,nullptr,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
      VkImportMemoryFdInfoKHR imfi={VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR,nullptr,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,-1};
      bool exported_direct=false;
      bool imported_direct=false;
      u32 imported_direct_res=0u;
      bool is_disjoint_target=false;
      bool is_buffer_target=false;
      if(auto*ded=(const VkMemoryDedicatedAllocateInfo*)find(w.head,VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO)){
        if(ded->image){
          Pic dp={}; pic_init_fds(&dp);
          bool has_dp=pic_get((u64)ded->image,&dp);
          if(has_dp&&dp.is_disjoint_yuv){
            // DISJOINT YUV planes are allocated & bound in x_vkBindImageMemory;
            // allocate a tiny non-dedicated placeholder handle for the caller.
            is_disjoint_target=true;
            k.pNext=nullptr;
            k.allocationSize=4096;
            u32 all_bits=all_mem_types(d);
            if(all_bits&&!(all_bits&(1u<<k.memoryTypeIndex)))k.memoryTypeIndex=(u32)__builtin_ctz(all_bits);
          } else {
            VkMemoryRequirements mr={};
            D(vkGetImageMemoryRequirements)(d,ded->image,&mr);
            if(mr.size>k.allocationSize)k.allocationSize=mr.size;
            if(has_dp&&dp.external_opt_img&&!dp.is_yuv&&is_render_service_proc()&&dev_supports_dma_buf_export(d)&&
               is_direct_scanout_fmt(dp.vk_fmt)&&((h->usage&((1ull<<6)|(1ull<<10)))!=0ull)){
              // If another VkDevice in render_service already owns a direct MTLHeap
              // scanout image for this exact BufferHandle inode (e.g. RSUniRenderThread's
              // UI layer sampled by RSHardwareThread during 2-layer video playback),
              // import its dma-buf directly to avoid 20+ MB GPU->CPU->GPU readbacks.
              struct stat hst={};
              auto get_fd_props=D(vkGetMemoryFdPropertiesKHR);
              if(get_fd_props&&h->fd>=0&&fstat(h->fd,&hst)==0&&hst.st_ino!=0){
                int peer_fd=-1;
                u32 peer_res=0u;
                pic_lock();
                for(u32 pi=0;pi<1024&&peer_fd<0;pi++){
                  for(Pic*q=pics[pi];q;q=q->next){
                    if(!q->destroyed&&q->direct_scanout&&!q->is_yuv&&
                       q->file_dev==(u64)hst.st_dev&&q->file_ino==(u64)hst.st_ino&&
                       q->w==(u32)h->width&&q->h_px==(u32)h->height&&q->fmt==h->format&&
                       q->direct_dmabuf_fd>=0&&q->direct_res_id!=0u){
                      peer_fd=fcntl(q->direct_dmabuf_fd,F_DUPFD_CLOEXEC,0);
                      peer_res=q->direct_res_id;
                      break;
                    }
                  }
                }
                pic_unlock();
                if(peer_fd>=0){
                  VkMemoryFdPropertiesKHR fdp={VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR,nullptr,0};
                  u32 bits=0u;
                  if(get_fd_props(d,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,peer_fd,&fdp)==VK_SUCCESS&&fdp.memoryTypeBits!=0u){
                    bits=mr.memoryTypeBits&fdp.memoryTypeBits&device_only_mem_types(d);
                    if(!bits)bits=mr.memoryTypeBits&fdp.memoryTypeBits;
                  }
                  if(bits){
                    imfi.pNext=k.pNext;
                    imfi.fd=peer_fd;
                    k.pNext=&imfi;
                    k.memoryTypeIndex=(u32)__builtin_ctz(bits);
                    imported_direct=true;
                    imported_direct_res=peer_res;
                  } else {
                    close(peer_fd);
                  }
                }
              }
              if(!imported_direct&&dp.can_export_direct){
                u32 dev_bits=mr.memoryTypeBits&device_only_mem_types(d);
                if(dev_bits){
                  emai.pNext=k.pNext;
                  k.pNext=&emai;
                  k.memoryTypeIndex=(u32)__builtin_ctz(dev_bits);
                  exported_direct=true;
                }
              }
            }
            if(!exported_direct&&!imported_direct&&mr.memoryTypeBits&&!(mr.memoryTypeBits&(1u<<k.memoryTypeIndex)))k.memoryTypeIndex=(u32)__builtin_ctz(mr.memoryTypeBits);
          }
        } else if(ded->buffer){
          // DDGR imports OH_NativeBuffer blobs into VkBuffer (e.g. compressed ASTC
          // texture atlases in Photos Month/Year views via UploadCompressedDataFromNativeBuffer).
          // Allocate HOST_VISIBLE|HOST_COHERENT memory so we can populate the buffer
          // directly from the BufferHandle backing fd without staging copies.
          is_buffer_target=true;
          VkMemoryRequirements bmr={};
          D(vkGetBufferMemoryRequirements)(d,ded->buffer,&bmr);
          if(bmr.size>k.allocationSize)k.allocationSize=bmr.size;
          u32 hbits=bmr.memoryTypeBits&host_mem_types(d);
          if(hbits)k.memoryTypeIndex=(u32)__builtin_ctz(hbits);
          else if(bmr.memoryTypeBits&&!(bmr.memoryTypeBits&(1u<<k.memoryTypeIndex)))k.memoryTypeIndex=(u32)__builtin_ctz(bmr.memoryTypeBits);
        }
      } else if(h->format==38){
        // Non-dedicated GRAPHIC_PIXEL_FMT_BLOB import: prefer host-visible memory
        // so x_vkBindBufferMemory can populate it from the backing fd on bind.
        u32 hbits=host_mem_types(d);
        if(hbits&&!(hbits&(1u<<k.memoryTypeIndex)))k.memoryTypeIndex=(u32)__builtin_ctz(hbits);
      }
      VkResult r=D(vkAllocateMemory)(d,&k,c,o);
      if(r&&imported_direct){
        if(imfi.fd>=0){ close(imfi.fd); imfi.fd=-1; }
        imported_direct=false;
        imported_direct_res=0u;
        k.pNext=w.head;
        r=D(vkAllocateMemory)(d,&k,c,o);
      }
      if(r&&exported_direct){
        exported_direct=false;
        k.pNext=w.head;
        r=D(vkAllocateMemory)(d,&k,c,o);
      }
      if(!r&&h->fd>=0){
        u64 bsz=h->size>0?(u64)h->size:(fsz>0?(u64)fsz:0);
        if(fsz>0&&bsz>(u64)fsz)bsz=(u64)fsz;
        bool is_hv=false,is_hc=false;
        mem_type_props(d,k.memoryTypeIndex,is_hv,is_hc);
        if(is_buffer_target){
          bool ok=populate_native_buffer_mem(d,*o,k.allocationSize,h->fd,bsz,is_hv,is_hc);
          static u32 nbuf_log;
          if(nbuf_log++<8)LOG(5,"native buffer VkBuffer shadow copy: size=%{public}llu alloc=%{public}llu fmt=%{public}d ok=%{public}d",(unsigned long long)bsz,(unsigned long long)k.allocationSize,h->format,(int)ok);
          return r;
        }
        int direct_fd=-1;
        u32 direct_res=0;
        if(imported_direct){
          direct_res=imported_direct_res;
          static u32 rgb_sh_log;
          if(rgb_sh_log++<8)LOG(5,"direct MTLHeap RGB layer shared across VkDevice: res_id=%{public}u %{public}ux%{public}u fmt=%{public}d",direct_res,(u32)h->width,(u32)h->height,h->format);
        } else if(exported_direct&&!is_disjoint_target){
          auto get_mem_fd=D(vkGetMemoryFdKHR);
          if(get_mem_fd){
            VkMemoryGetFdInfoKHR gfi={VK_STRUCTURE_TYPE_MEMORY_GET_FD_INFO_KHR,nullptr,*o,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
            if(get_mem_fd(d,&gfi,&direct_fd)==VK_SUCCESS&&direct_fd>=0){
              direct_res=virtgpu_dmabuf_to_res_id(direct_fd);
              if(!direct_res){ close(direct_fd); direct_fd=-1; }
            }
          }
        }
        int dfd=fcntl(h->fd,F_DUPFD_CLOEXEC,0);
        if(dfd>=0)mem_add(*o,d,dfd,(u32)h->width,(u32)h->height,(u32)h->stride,h->format,bsz,h->usage,direct_fd,direct_res,imported_direct,k.allocationSize,is_hv,is_hc);
        else if(direct_fd>=0)close(direct_fd);
      } else if(r&&imported_direct&&imfi.fd>=0){
        close(imfi.fd);
      }
      return r;
    }
    return import(d,h,w.head,o);
  }
  Without w(a->pNext); VkMemoryAllocateInfo k=*a; k.pNext=w.head; return D(vkAllocateMemory)(d,&k,c,o);
}
API VkResult x_vkBindBufferMemory(VkDevice d,VkBuffer buf,VkDeviceMemory mem,VkDeviceSize off){
  VkResult r=D(vkBindBufferMemory)(d,buf,mem,off);
  if(!r&&!dev_supports_dma_buf(d)&&mem){
    MemShadow ms={};
    if(mem_get(mem,&ms)&&!ms.buf_populated&&ms.fd>=0&&mem_mark_buf_populated(mem)){
      populate_native_buffer_mem(d,mem,ms.alloc_sz,ms.fd,ms.buf_size,ms.host_visible,ms.host_coherent);
    }
  }
  return r;
}
API VkResult x_vkBindBufferMemory2(VkDevice d,u32 n,const VkBindBufferMemoryInfo*b){
  auto go=D(vkBindBufferMemory2); if(!go)go=D(vkBindBufferMemory2KHR);
  if(!go)return VK_ERROR_FEATURE_NOT_PRESENT;
  VkResult r=go(d,n,b);
  if(!r&&!dev_supports_dma_buf(d)&&b){
    for(u32 i=0;i<n;i++){
      if(!b[i].memory)continue;
      MemShadow ms={};
      if(mem_get(b[i].memory,&ms)&&!ms.buf_populated&&ms.fd>=0&&mem_mark_buf_populated(b[i].memory)){
        populate_native_buffer_mem(d,b[i].memory,ms.alloc_sz,ms.fd,ms.buf_size,ms.host_visible,ms.host_coherent);
      }
    }
  }
  return r;
}
API void x_vkFreeMemory(VkDevice d,VkDeviceMemory m,const VkAllocationCallbacks*c){
  MemShadow ms={};
  if(m&&mem_get(m,&ms,true)){
    if(ms.fd>=0)close(ms.fd);
    if(ms.direct_dmabuf_fd>=0)close(ms.direct_dmabuf_fd);
  }
  D(vkFreeMemory)(d,m,c);
}
static bool format_supported(VkDevice d,VkFormat f,VkImageTiling tiling){
  if(f==VK_FORMAT_UNDEFINED)return false;
  VkPhysicalDevice pd=dev_phys(d);
  if(!pd)return true;
  VkFormatProperties fp={};
  I(vkGetPhysicalDeviceFormatProperties)(pd,f,&fp);
  VkFormatFeatureFlags feats=(tiling==VK_IMAGE_TILING_LINEAR)?fp.linearTilingFeatures:fp.optimalTilingFeatures;
  return feats!=0;
}
// Apple Metal / KosmicKrisp does not expose 24-bit depth formats (D24_UNORM_S8_UINT /
// X8_D24_UNORM_PACK32), while HarmonyOS DDGR requests them for stencil-clipped passes.
// Transparently remap unsupported 24-bit depth formats to their 32-bit float equivalents
// across image, image view, and render pass creation.
static VkFormat remap_depth_format(VkDevice d,VkFormat f,VkImageTiling tiling=VK_IMAGE_TILING_OPTIMAL){
  if(f==VK_FORMAT_D24_UNORM_S8_UINT&&!format_supported(d,f,tiling)&&format_supported(d,VK_FORMAT_D32_SFLOAT_S8_UINT,tiling))
    return VK_FORMAT_D32_SFLOAT_S8_UINT;
  if(f==VK_FORMAT_X8_D24_UNORM_PACK32&&!format_supported(d,f,tiling)&&format_supported(d,VK_FORMAT_D32_SFLOAT,tiling))
    return VK_FORMAT_D32_SFLOAT;
  return f;
}
// ---- pictures ----
// A picture for a HarmonyOS buffer that is only named when the memory comes: its rows are those of the buffer this thread asked about just before
static __thread struct { int w,h; u32 stride; } asked;
API VkResult x_vkCreateImage(VkDevice d,const VkImageCreateInfo*ci,const VkAllocationCallbacks*c,VkImage*o){ auto*nb=(const VkNativeBufferOHOS*)find(ci->pNext,ST_NATIVE_BUFFER); auto*ex=(const VkExternalMemoryImageCreateInfo*)find(ci->pNext,VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO); int ext=ext_of(ci->pNext); bool shared=nb||ext||(ex&&(ex->handleTypes&VK_EXTERNAL_MEMORY_HANDLE_TYPE_OH_NATIVE_BUFFER_BIT_OHOS))||find(ci->pNext,ST_SWAPCHAIN_IMAGE); // not DMA_BUF images: Mesa Zink's YUV video frames carry their own plane offsets
  bool use_fb_loop=dev_supports_feedback_loop(d)&&!dev_supports_rast_order(d);
  auto extra_usage=[&](VkFormat fmt,VkImageUsageFlags u)->VkImageUsageFlags{
    bool yuv=is_yuv_vkfmt(fmt);
    bool comp=is_compressed_vkfmt(fmt);
    if(yuv||comp||(u&(VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT|VK_IMAGE_USAGE_TRANSIENT_ATTACHMENT_BIT)))return 0;
    VkImageUsageFlags add=0;
    // DDGR binds images as input/storage attachments even when VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT
    // was omitted; Mesa lavapipe requires PIPE_BIND_SHADER_IMAGE to populate view->planes[p].iv.
    if(!(u&(VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT|VK_IMAGE_USAGE_STORAGE_BIT)))add|=VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT;
    if(use_fb_loop&&!(u&VK_IMAGE_USAGE_ATTACHMENT_FEEDBACK_LOOP_BIT_EXT))add|=VK_IMAGE_USAGE_ATTACHMENT_FEEDBACK_LOOP_BIT_EXT;
    return add;
  };
  if(!shared){
    VkImageCreateInfo k=*ci;
    k.format=remap_p010_format(d,remap_depth_format(d,k.format,k.tiling),k.tiling);
    if(!k.extent.width||!k.extent.height||!k.extent.depth||!format_supported(d,k.format,k.tiling)){
      static u32 ulog;
      if(ulog++<16)LOG(5,"reject unsupported image format %{public}d tiling %{public}d (%{public}ux%{public}u)",k.format,k.tiling,k.extent.width,k.extent.height);
      return VK_ERROR_FORMAT_NOT_SUPPORTED;
    }
    VkImageUsageFlags add=extra_usage(k.format,k.usage);
    if(add){
      VkImageCreateInfo k2=k; k2.usage|=add;
      if(!D(vkCreateImage)(d,&k2,c,o))return VK_SUCCESS;
    }
    return D(vkCreateImage)(d,&k,c,o);
  }
  const BufferHandle*h=nb?nb->handle:nullptr; VkImageCreateInfo k=*ci; int fmt=h?h->format:ext; if(k.format==VK_FORMAT_UNDEFINED)k.format=vkfmt(fmt);
  k.format=remap_p010_format(d,k.format,VK_IMAGE_TILING_OPTIMAL);
  bool yuv=is_yuv_vkfmt(k.format);
  bool comp=is_compressed_vkfmt(k.format);
  VkImageUsageFlags add=extra_usage(k.format,k.usage);
  k.usage|=add;
  Without w(ci->pNext);
  if(!dev_supports_dma_buf(d)){
    k.pNext=w.head;
    k.tiling=VK_IMAGE_TILING_OPTIMAL;
    if(!k.extent.width||!k.extent.height||!k.extent.depth||!format_supported(d,k.format,k.tiling)){
      static u32 ulog;
      if(ulog++<16)LOG(5,"reject unsupported shared format %{public}d (ohos=%{public}d, %{public}ux%{public}u)",k.format,fmt,k.extent.width,k.extent.height);
      return VK_ERROR_FORMAT_NOT_SUPPORTED;
    }
    if(yuv||comp){
      k.usage&=~(VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT|VK_IMAGE_USAGE_INPUT_ATTACHMENT_BIT|VK_IMAGE_USAGE_STORAGE_BIT|VK_IMAGE_USAGE_ATTACHMENT_FEEDBACK_LOOP_BIT_EXT);
      k.usage|=VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    } else {
      k.usage|=VK_IMAGE_USAGE_TRANSFER_SRC_BIT|VK_IMAGE_USAGE_TRANSFER_DST_BIT;
    }
    bool external_opt_img=false;
    bool is_disjoint_yuv=false;
    VkExternalMemoryImageCreateInfo ext_opt={VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,w.head,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
    bool can_mtl_export=is_render_service_proc()&&dev_supports_dma_buf_export(d)&&device_only_mem_types(d)!=0u;
    bool want_disjoint_yuv=yuv&&can_mtl_export&&(fmt==24||fmt==25||fmt==35||fmt==36);
    bool is_color_att=(ci->usage&VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT)!=0u;
    bool want_direct_scanout=!yuv&&!comp&&can_mtl_export&&is_direct_scanout_fmt(k.format)&&
                             ((ci->usage&(VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT|VK_IMAGE_USAGE_SAMPLED_BIT))!=0u)&&
                             (!h||((h->usage&((1ull<<6)|(1ull<<10)))!=0ull));

    VkResult r=VK_ERROR_INITIALIZATION_FAILED;
    if(want_disjoint_yuv){
      VkImageCreateInfo kd=k;
      kd.flags|=VK_IMAGE_CREATE_DISJOINT_BIT;
      kd.pNext=&ext_opt;
      r=D(vkCreateImage)(d,&kd,c,o);
      if(!r){ external_opt_img=true; is_disjoint_yuv=true; }
    } else if(want_direct_scanout){
      VkImageCreateInfo ke=k;
      ke.pNext=&ext_opt;
      r=D(vkCreateImage)(d,&ke,c,o);
      if(!r){ external_opt_img=true; }
    }
    if(r)r=D(vkCreateImage)(d,&k,c,o);
    if(r&&add){ k.usage=ci->usage|((yuv||comp)?VK_IMAGE_USAGE_TRANSFER_DST_BIT:(VK_IMAGE_USAGE_TRANSFER_SRC_BIT|VK_IMAGE_USAGE_TRANSFER_DST_BIT)); r=D(vkCreateImage)(d,&k,c,o); }
    if(r){ k.usage=ci->usage; r=D(vkCreateImage)(d,&k,c,o); }
    if(r){ LOG(6,"shadow picture %{public}ux%{public}u format %{public}d: %{public}d",k.extent.width,k.extent.height,k.format,r); return r; }
    VkDeviceMemory own=VK_NULL_HANDLE; Pic sh={}; pic_init_fds(&sh); sh.dev=d; sh.vk_fmt=k.format; sh.w=k.extent.width; sh.h_px=k.extent.height; sh.is_yuv=yuv;
    sh.external_opt_img=external_opt_img; sh.can_export_direct=external_opt_img&&is_color_att; sh.is_disjoint_yuv=is_disjoint_yuv;
    if(h&&h->fd>=0){
      r=shadow_bind(d,*o,k.format,h,&own,&sh,sh.can_export_direct,is_disjoint_yuv,k.extent.width,k.extent.height);
      if(r&&is_disjoint_yuv){
        // Graceful fallback to single-plane shadow image if disjoint export fails.
        D(vkDestroyImage)(d,*o,c);
        is_disjoint_yuv=false; external_opt_img=false;
        r=D(vkCreateImage)(d,&k,c,o);
        if(!r)r=shadow_bind(d,*o,k.format,h,&own,&sh,false,false,k.extent.width,k.extent.height);
      }
      if(r){ D(vkDestroyImage)(d,*o,c); return r; }
    }
    pic_add((u64)*o,fmt,own,&sh);
    return VK_SUCCESS;
  }
  u32 px=yuv?(k.format==VK_FORMAT_G8_B8R8_2PLANE_420_UNORM?1:2):pixel(k.format); u64 st=h?(u64)h->stride:yuv?(k.extent.width*px+255)&~255ull:asked.w==(int)k.extent.width&&asked.h==(int)k.extent.height&&asked.stride>=k.extent.width*px?asked.stride:d_row(k.extent.width*px,px); VkSubresourceLayout pls[2]; memset(pls,0,sizeof pls); pls[0].rowPitch=pls[1].rowPitch=st; pls[1].offset=st*((k.extent.height+1)&~1u); // as drivers/display/gralloc.cc lays them out
  VkImageDrmFormatModifierExplicitCreateInfoEXT m={VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT,w.head,0,yuv?2u:1u,pls};
  VkExternalMemoryImageCreateInfo e={VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,dev_supports_drm_modifier(d)?(const void*)&m:w.head,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
  k.pNext=&e; k.tiling=dev_supports_drm_modifier(d)?VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT:VK_IMAGE_TILING_LINEAR;
  VkResult r=D(vkCreateImage)(d,&k,c,o);
  if(r&&add){
    k.usage=ci->usage;
    r=D(vkCreateImage)(d,&k,c,o);
  }
  if(r){ LOG(6,"picture %{public}ux%{public}u format %{public}d: %{public}d",k.extent.width,k.extent.height,k.format,r); return r; }
  VkDeviceMemory own=VK_NULL_HANDLE; if(h&&h->fd>=0){ r=import(d,h,nullptr,&own); if(!r)r=D(vkBindImageMemory)(d,*o,own,0); if(r){ D(vkDestroyImage)(d,*o,c); if(own)D(vkFreeMemory)(d,own,nullptr); return r; } } pic_add((u64)*o,fmt,own); return VK_SUCCESS; }
API void x_vkDestroyImage(VkDevice d,VkImage i,const VkAllocationCallbacks*c){
  if(!i){ D(vkDestroyImage)(d,i,c); return; }
  Pic*q=nullptr;
  bool finalize_now=false;
  for(;;){
    pic_lock();
    for(Pic**pp=&pics[slot((u64)i)];*pp;pp=&(*pp)->next){
      if((*pp)->h==(u64)i){
        if(c&&(*pp)->refs>1){
          (*pp)->destroyed=true;
          pic_unlock();
          sched_yield();
          goto retry_destroy;
        }
        q=*pp;
        *pp=q->next;
        q->next=nullptr;
        q->destroyed=true;
        if(!q->dev)q->dev=d;
        if(q->refs>0)q->refs--;
        finalize_now=(q->refs==0);
        break;
      }
    }
    pic_unlock();
    break;
  retry_destroy:;
  }
  if(!q){ D(vkDestroyImage)(d,i,c); return; }
  if(finalize_now)pic_finalize_destroy(q,d,c);
}
static bool attach_mem_shadow(VkDevice d,VkImage img,VkDeviceMemory mem,bool bind_disjoint_now=false){
  if(dev_supports_dma_buf(d))return false;
  MemShadow ms={};
  if(!mem_get(mem,&ms)||ms.fd<0)return false;
  int dfd=fcntl(ms.fd,F_DUPFD_CLOEXEC,0);
  if(dfd<0)return false;
  int direct_fd=(ms.direct_dmabuf_fd>=0&&ms.direct_res_id!=0u)?fcntl(ms.direct_dmabuf_fd,F_DUPFD_CLOEXEC,0):-1;
  VkFormat ms_vf=remap_p010_format(d,vkfmt(ms.fmt),VK_IMAGE_TILING_OPTIMAL);
  bool bound_disjoint=false;
  pic_lock();
  Pic*found=nullptr;
  for(Pic*p=pics[slot((u64)img)];p;p=p->next)if(p->h==(u64)img){ found=p; break; }
  if(found){
    VkFormat vf=(ms_vf!=VK_FORMAT_UNDEFINED)?ms_vf:found->vk_fmt;
    bool yuv=is_yuv_vkfmt(vf);
    bool comp=is_compressed_vkfmt(vf);
    if(found->upload_map&&found->buf_size>0){ munmap(found->upload_map,found->buf_size); found->upload_map=nullptr; }
    if(found->tag_map){ munmap(found->tag_map,8192); found->tag_map=nullptr; }
    found->tag_map_failed=false;
    if(found->shadow_fd>=0)close(found->shadow_fd);
    if(found->direct_dmabuf_fd>=0)close(found->direct_dmabuf_fd);
    found->dev=d; found->vk_fmt=vf; if(ms.fmt)found->fmt=ms.fmt;
    found->shadow_fd=dfd;
    if(!comp||!found->w||!found->h_px){ found->w=ms.w; found->h_px=ms.h_px; }
    found->stride=ms.stride;
    found->bpp=yuv?(is_yuv10_vkfmt(vf)?2u:1u):pixel(vf); found->buf_size=ms.buf_size; found->usage=ms.usage; found->is_yuv=yuv;
    found->last_uploaded_gen=0;
    pic_fill_file_id(found);
    if(!comp&&direct_fd>=0){ found->direct_scanout=true; found->direct_shared_import=false; found->direct_dmabuf_fd=direct_fd; found->direct_res_id=ms.direct_res_id; found->needs_upload=false; }
    else if(!comp&&ms.direct_shared_import&&ms.direct_res_id!=0u){ found->direct_scanout=false; found->direct_shared_import=true; found->direct_dmabuf_fd=-1; found->direct_res_id=ms.direct_res_id; found->needs_upload=false; }
    else { if(direct_fd>=0)close(direct_fd); found->direct_scanout=false; found->direct_shared_import=false; found->direct_dmabuf_fd=-1; found->direct_res_id=0; found->needs_upload=comp||!found->is_target; }
    bool need_disjoint=bind_disjoint_now&&found->is_disjoint_yuv&&!found->video_direct;
    if(need_disjoint)found->refs++;
    pic_unlock();
    if(need_disjoint){
      bound_disjoint=bind_disjoint_video_planes(d,img,ms.fmt,found);
      pic_release(found);
    }
    return bound_disjoint;
  }
  pic_unlock();
  VkFormat vf=ms_vf;
  bool yuv=is_yuv_vkfmt(vf);
  Pic sh={}; pic_init_fds(&sh); sh.dev=d; sh.vk_fmt=vf; sh.shadow_fd=dfd; sh.w=ms.w; sh.h_px=ms.h_px;
  sh.stride=ms.stride; sh.bpp=yuv?(is_yuv10_vkfmt(vf)?2u:1u):pixel(vf); sh.buf_size=ms.buf_size; sh.usage=ms.usage; sh.is_yuv=yuv;
  pic_fill_file_id(&sh);
  if(direct_fd>=0){ sh.direct_scanout=true; sh.direct_shared_import=false; sh.direct_dmabuf_fd=direct_fd; sh.direct_res_id=ms.direct_res_id; sh.needs_upload=false; }
  else if(ms.direct_shared_import&&ms.direct_res_id!=0u){ sh.direct_scanout=false; sh.direct_shared_import=true; sh.direct_dmabuf_fd=-1; sh.direct_res_id=ms.direct_res_id; sh.needs_upload=false; }
  else { sh.needs_upload=true; }
  pic_add((u64)img,ms.fmt,VK_NULL_HANDLE,&sh);
  return false;
}
API VkResult x_vkBindImageMemory(VkDevice d,VkImage img,VkDeviceMemory mem,VkDeviceSize off){
  Pic p={}; pic_init_fds(&p);
  if(!dev_supports_dma_buf(d)&&pic_get((u64)img,&p)&&p.is_disjoint_yuv){
    return attach_mem_shadow(d,img,mem,true)?VK_SUCCESS:VK_ERROR_OUT_OF_DEVICE_MEMORY;
  }
  VkResult r=D(vkBindImageMemory)(d,img,mem,off);
  if(!r)attach_mem_shadow(d,img,mem,false);
  return r;
}
API VkResult x_vkBindImageMemory2(VkDevice d,u32 n,const VkBindImageMemoryInfo*b){ for(u32 i=0;i<n;i++){ auto*nb=(const VkNativeBufferOHOS*)find(b[i].pNext,ST_NATIVE_BUFFER); Pic p={}; pic_init_fds(&p); if(nb&&nb->handle){ if(pic_get((u64)b[i].image,&p)&&(p.own||p.video_direct))continue; VkDeviceMemory m=VK_NULL_HANDLE; Pic sh={}; pic_init_fds(&sh); VkResult r=VK_SUCCESS;
      if(!dev_supports_dma_buf(d)){ VkFormat bf=p.vk_fmt?p.vk_fmt:remap_p010_format(d,vkfmt(p.fmt?p.fmt:nb->handle->format),VK_IMAGE_TILING_OPTIMAL); r=shadow_bind(d,b[i].image,bf,nb->handle,&m,&sh,p.external_opt_img,p.is_disjoint_yuv,p.w,p.h_px); }
      else { r=import(d,nb->handle,nullptr,&m); if(!r)r=D(vkBindImageMemory)(d,b[i].image,m,0); }
      if(r)return r;
      Pic*old=nullptr;
      pic_lock();
      for(Pic**pp=&pics[slot((u64)b[i].image)];*pp;pp=&(*pp)->next)if((*pp)->h==(u64)b[i].image){ old=*pp; *pp=old->next; old->next=nullptr; old->destroyed=true; old->keep_vk_image=true; break; }
      pic_unlock();
      int fmt_keep=(old&&old->fmt)?old->fmt:nb->handle->format;
      if(old)pic_release(old);
      pic_add((u64)b[i].image,fmt_keep,m,sh.shadow_fd>=0?&sh:nullptr);
      continue; } if(!b[i].memory)continue;
    if(!dev_supports_dma_buf(d)&&pic_get((u64)b[i].image,&p)&&p.is_disjoint_yuv){
      if(!attach_mem_shadow(d,b[i].image,b[i].memory,true))return VK_ERROR_OUT_OF_DEVICE_MEMORY;
      continue;
    }
    if(VkResult r=D(vkBindImageMemory2)(d,1,b+i))return r; attach_mem_shadow(d,b[i].image,b[i].memory,false); } return VK_SUCCESS; }
API VkResult x_vkCreateImageView(VkDevice d,const VkImageViewCreateInfo*c,const VkAllocationCallbacks*a,VkImageView*o){
  VkImageViewCreateInfo v=*c; Pic p={}; p.shadow_fd=-1;
  bool has=pic_get((u64)v.image,&p);
  if(v.format==VK_FORMAT_UNDEFINED&&has)v.format=p.vk_fmt?p.vk_fmt:vkfmt(p.fmt);
  v.format=remap_p010_format(d,remap_depth_format(d,v.format));
  if((v.format==VK_FORMAT_D32_SFLOAT_S8_UINT||v.format==VK_FORMAT_D32_SFLOAT||v.format==VK_FORMAT_D24_UNORM_S8_UINT||v.format==VK_FORMAT_X8_D24_UNORM_PACK32)&&v.subresourceRange.aspectMask==VK_IMAGE_ASPECT_COLOR_BIT){
    v.subresourceRange.aspectMask=VK_IMAGE_ASPECT_DEPTH_BIT;
  }
  VkResult r=D(vkCreateImageView)(d,&v,a,o);
  if(!r&&has&&p.shadow_fd>=0)view_add(*o,v.image);
  return r;
}
API void x_vkDestroyImageView(VkDevice d,VkImageView v,const VkAllocationCallbacks*a){
  if(v)view_img(v,true);
  D(vkDestroyImageView)(d,v,a);
}
API VkResult x_vkCreateFramebuffer(VkDevice d,const VkFramebufferCreateInfo*c,const VkAllocationCallbacks*a,VkFramebuffer*o){
  VkResult r=D(vkCreateFramebuffer)(d,c,a,o);
  if(!r&&!dev_supports_dma_buf(d)&&c->attachmentCount&&c->pAttachments){
    VkImage sh[8]; u32 ns=0;
    for(u32 i=0;i<c->attachmentCount&&ns<8;i++){
      VkImage img=view_img(c->pAttachments[i]);
      if(img)sh[ns++]=img;
    }
    if(ns)fb_add(*o,ns,sh);
  }
  return r;
}
API void x_vkDestroyFramebuffer(VkDevice d,VkFramebuffer fb,const VkAllocationCallbacks*a){
  FbMap fm={};
  if(fb)fb_get(fb,&fm,true);
  D(vkDestroyFramebuffer)(d,fb,a);
}
API void x_vkUpdateDescriptorSets(VkDevice d,u32 nw,const VkWriteDescriptorSet*w,u32 nc,const VkCopyDescriptorSet*cp){
  if(!dev_supports_dma_buf(d)&&nw&&w){
    for(u32 i=0;i<nw;i++){
      if(!w[i].pImageInfo)continue;
      if(w[i].descriptorType==VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER||w[i].descriptorType==VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE||w[i].descriptorType==VK_DESCRIPTOR_TYPE_STORAGE_IMAGE){
        VkImage bound[16]; u32 nb=0;
        for(u32 j=0;j<w[i].descriptorCount;j++){
          VkImage img=view_img(w[i].pImageInfo[j].imageView);
          if(img){
            pic_mark_upload((u64)img);
            if(nb<16)bound[nb++]=img;
          }
        }
        if(w[i].dstSet)ds_set(w[i].dstSet,VK_NULL_HANDLE,w[i].dstBinding,bound,nb);
      }
    }
  }
  D(vkUpdateDescriptorSets)(d,nw,w,nc,cp);
}
API VkResult x_vkAllocateDescriptorSets(VkDevice d,const VkDescriptorSetAllocateInfo*ai,VkDescriptorSet*sets){
  VkResult r=D(vkAllocateDescriptorSets)(d,ai,sets);
  if(!r&&!dev_supports_dma_buf(d)&&ai&&sets){
    for(u32 i=0;i<ai->descriptorSetCount;i++){
      u32 k=(u32)(((u64)sets[i]>>4^(u64)sets[i]>>12)&511);
      dsl.lock();
      DsMap*found=nullptr;
      for(DsMap*p=dsmaps[k];p;p=p->next)if(p->ds==sets[i]){ found=p; break; }
      if(!found){
        found=(DsMap*)calloc(1,sizeof(DsMap));
        found->ds=sets[i]; found->next=dsmaps[k]; dsmaps[k]=found;
      }
      found->pool=ai->descriptorPool; found->n=0;
      dsl.unlock();
    }
  }
  return r;
}
API VkResult x_vkFreeDescriptorSets(VkDevice d,VkDescriptorPool pool,u32 count,const VkDescriptorSet*sets){
  if(sets)for(u32 i=0;i<count;i++)ds_remove_one(sets[i]);
  return D(vkFreeDescriptorSets)(d,pool,count,sets);
}
API VkResult x_vkResetDescriptorPool(VkDevice d,VkDescriptorPool pool,VkDescriptorPoolResetFlags flags){
  ds_remove_pool(pool);
  return D(vkResetDescriptorPool)(d,pool,flags);
}
API void x_vkDestroyDescriptorPool(VkDevice d,VkDescriptorPool pool,const VkAllocationCallbacks*a){
  ds_remove_pool(pool);
  D(vkDestroyDescriptorPool)(d,pool,a);
}
API void x_vkCmdPushDescriptorSetKHR(VkCommandBuffer c,VkPipelineBindPoint bp,VkPipelineLayout layout,u32 set,u32 nw,const VkWriteDescriptorSet*w){
  if(nw&&w){
    for(u32 i=0;i<nw;i++){
      if(!w[i].pImageInfo)continue;
      if(w[i].descriptorType==VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER||w[i].descriptorType==VK_DESCRIPTOR_TYPE_SAMPLED_IMAGE||w[i].descriptorType==VK_DESCRIPTOR_TYPE_STORAGE_IMAGE){
        for(u32 j=0;j<w[i].descriptorCount;j++){
          VkImage img=view_img(w[i].pImageInfo[j].imageView);
          if(img)pic_mark_upload((u64)img);
        }
      }
    }
  }
  if(auto go=D(vkCmdPushDescriptorSetKHR))go(c,bp,layout,set,nw,w);
}
API void x_vkGetDeviceQueue(VkDevice d,u32 qf,u32 qi,VkQueue*q){
  D(vkGetDeviceQueue)(d,qf,qi,q);
  if(q&&*q)qinfo_set(*q,d,qf);
}
API void x_vkGetDeviceQueue2(VkDevice d,const VkDeviceQueueInfo2*i,VkQueue*q){
  D(vkGetDeviceQueue2)(d,i,q);
  if(q&&*q&&i)qinfo_set(*q,d,i->queueFamilyIndex);
}
// 25 and 36 are HarmonyOS' formats with red-difference first (NV21, what cameras give); Vulkan only knows the other order, so the two are exchanged here
API VkResult x_vkCreateSamplerYcbcrConversion(VkDevice d,const VkSamplerYcbcrConversionCreateInfo*c,const VkAllocationCallbacks*a,VkSamplerYcbcrConversion*o){ VkSamplerYcbcrConversionCreateInfo v=*c; int e=ext_of(c->pNext); Without w(c->pNext); if(v.format==VK_FORMAT_UNDEFINED)v.format=vkfmt(e?e:24); v.format=remap_p010_format(d,v.format); if(e==25||e==36){ v.components.r=VK_COMPONENT_SWIZZLE_B; v.components.b=VK_COMPONENT_SWIZZLE_R; } v.pNext=w.head; return D(vkCreateSamplerYcbcrConversion)(d,&v,a,o); }
API VkResult x_vkGetPhysicalDeviceImageFormatProperties2(VkPhysicalDevice p,const VkPhysicalDeviceImageFormatInfo2*i,VkImageFormatProperties2*o){ auto*e=(const VkPhysicalDeviceExternalImageFormatInfo*)find(i->pNext,VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO); bool ohos=e&&e->handleType==VK_EXTERNAL_MEMORY_HANDLE_TYPE_OH_NATIVE_BUFFER_BIT_OHOS; if(!ohos)return I(vkGetPhysicalDeviceImageFormatProperties2)(p,i,o); VkPhysicalDeviceImageFormatInfo2 k=*i; k.pNext=nullptr; VkResult r=I(vkGetPhysicalDeviceImageFormatProperties2)(p,&k,o); if(!r){ if(auto*x=(VkExternalImageFormatProperties*)find(o->pNext,VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES))x->externalMemoryProperties={VK_EXTERNAL_MEMORY_FEATURE_DEDICATED_ONLY_BIT|VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT,(VkExternalMemoryHandleTypeFlags)e->handleType,(VkExternalMemoryHandleTypeFlags)e->handleType}; if(auto*u=(VkNativeBufferUsageOHOS*)find(o->pNext,VK_STRUCTURE_TYPE_NATIVE_BUFFER_USAGE_OHOS))u->OHOSNativeBufferUsage=0x300; } return r; }
// ---- HarmonyOS' own entries ----
API VkResult x_vkGetNativeBufferPropertiesOHOS(VkDevice d,const OH_NativeBuffer*b,VkNativeBufferPropertiesOHOS*o){ BufferHandle*h=handle_of(b); if(!h||h->fd<0)return VK_ERROR_INVALID_EXTERNAL_HANDLE; o->allocationSize=(VkDeviceSize)lseek(h->fd,0,SEEK_END); o->memoryTypeBits=fd_types(d,h->fd); asked={h->width,h->height,(u32)h->stride}; if(auto*f=(VkNativeBufferFormatPropertiesOHOS*)find(o->pNext,VK_STRUCTURE_TYPE_NATIVE_BUFFER_FORMAT_PROPERTIES_OHOS)){ int m=h->format; bool yuv=m==24||m==25||m==35||m==36; f->format=yuv?VK_FORMAT_UNDEFINED:vkfmt(m); f->externalFormat=f->format==VK_FORMAT_UNDEFINED?(u64)m:0;
  f->formatFeatures=VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT|VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT|VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BLEND_BIT|VK_FORMAT_FEATURE_BLIT_SRC_BIT|VK_FORMAT_FEATURE_BLIT_DST_BIT|VK_FORMAT_FEATURE_SAMPLED_IMAGE_FILTER_LINEAR_BIT|VK_FORMAT_FEATURE_TRANSFER_SRC_BIT|VK_FORMAT_FEATURE_TRANSFER_DST_BIT|(yuv?VK_FORMAT_FEATURE_MIDPOINT_CHROMA_SAMPLES_BIT|VK_FORMAT_FEATURE_SAMPLED_IMAGE_YCBCR_CONVERSION_LINEAR_FILTER_BIT:0);
  f->samplerYcbcrConversionComponents={}; // a colour conversion on a picture that is not video makes HarmonyOS throw the picture away
  f->suggestedYcbcrModel=yuv?((m==35||m==36)?VK_SAMPLER_YCBCR_MODEL_CONVERSION_YCBCR_2020:VK_SAMPLER_YCBCR_MODEL_CONVERSION_YCBCR_709):VK_SAMPLER_YCBCR_MODEL_CONVERSION_RGB_IDENTITY; f->suggestedYcbcrRange=yuv?VK_SAMPLER_YCBCR_RANGE_ITU_NARROW:VK_SAMPLER_YCBCR_RANGE_ITU_FULL; f->suggestedXChromaOffset=f->suggestedYChromaOffset=yuv?VK_CHROMA_LOCATION_MIDPOINT:VK_CHROMA_LOCATION_COSITED_EVEN; } return o->memoryTypeBits?VK_SUCCESS:VK_ERROR_INVALID_EXTERNAL_HANDLE; }
API VkResult x_vkGetMemoryNativeBufferOHOS(VkDevice,const VkMemoryGetNativeBufferInfoOHOS*,OH_NativeBuffer**){ return VK_ERROR_FEATURE_NOT_PRESENT; }
API VkResult x_vkGetSwapchainGrallocUsageOHOS(VkDevice,VkFormat,VkImageUsageFlags,u64*u){ *u=0x100|0x200|8; return VK_SUCCESS; }
// OHOS Flutter's Impeller swapchain (KHRSwapchainImplVK) acquires an image with render_ready,
// waits on render_ready once for an image write barrier, then waits on render_ready a second time
// in Present()'s layout-transition vkQueueSubmit (1 command buffer) on the same queue without re-signaling it.
// Track only semaphores temporarily imported by vkAcquireImageOHOS and forgive at most one duplicate wait on the same queue.
struct AcqSem { VkSemaphore s; VkQueue q; int st; u64 gen; }; // 0: unused, 1: acquired, 2: consumed once on q
static AcqSem acqs[64]; static u32 acq_at; static int nacq; static u64 acq_gen; static Lock acql;
static void acq_set(VkSemaphore s){ if(!s)return; acql.lock(); AcqSem*z=nullptr,*old=nullptr; for(auto&e:acqs){ if(e.st&&e.s==s){ e.q=VK_NULL_HANDLE; e.st=1; e.gen=++acq_gen; acql.unlock(); return; } if(!e.st&&!z)z=&e; else if(e.st==2&&!old)old=&e; } AcqSem*e=z?z:old?old:&acqs[acq_at++&63]; if(!e->st)__atomic_add_fetch(&nacq,1,__ATOMIC_ACQ_REL); *e={s,VK_NULL_HANDLE,1,++acq_gen}; acql.unlock(); }
static void acq_clear(VkSemaphore s){ if(!s||!__atomic_load_n(&nacq,__ATOMIC_ACQUIRE))return; acql.lock(); for(auto&e:acqs)if(e.st&&e.s==s){ e={}; __atomic_sub_fetch(&nacq,1,__ATOMIC_ACQ_REL); break; } acql.unlock(); }
static void acq_snap(AcqSem out[64]){ acql.lock(); memcpy(out,acqs,sizeof acqs); acql.unlock(); }
static bool acq_sim_wait(AcqSem snap[64],u64&dirty,VkSemaphore s,VkQueue q){ if(!s)return false; for(int i=0;i<64;i++)if(snap[i].st&&snap[i].s==s){ dirty|=1ull<<i; if(snap[i].st==1){ snap[i].st=2; snap[i].q=q; return false; } bool same=snap[i].st==2&&snap[i].q==q; snap[i].st=0; return same; } return false; }
static void acq_sim_clear(AcqSem snap[64],u64&dirty,VkSemaphore s){ if(!s)return; for(int i=0;i<64;i++)if(snap[i].st&&snap[i].s==s){ snap[i].st=0; dirty|=1ull<<i; return; } }
static void acq_commit(const AcqSem snap[64],u64 dirty){ if(!dirty)return; acql.lock(); for(int i=0;i<64;i++)if(dirty>>i&1){ auto&cur=acqs[i]; if(cur.st&&cur.s==snap[i].s&&cur.gen==snap[i].gen){ if(!snap[i].st){ cur={}; __atomic_sub_fetch(&nacq,1,__ATOMIC_ACQ_REL); } else { cur.st=snap[i].st; cur.q=snap[i].q; cur.gen=++acq_gen; } } } acql.unlock(); }
static void acq_log_drop(){ static u32 dropped; u32 c=__atomic_add_fetch(&dropped,1,__ATOMIC_RELAXED); if(c<=3)LOG(5,"dropping duplicate wait on swapchain acquire semaphore (count=%{public}u)",c); }
static size_t submit_pnext_size(VkStructureType t){ switch((int)t){ case VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO: return sizeof(VkTimelineSemaphoreSubmitInfo); case VK_STRUCTURE_TYPE_DEVICE_GROUP_SUBMIT_INFO: return sizeof(VkDeviceGroupSubmitInfo); case VK_STRUCTURE_TYPE_PROTECTED_SUBMIT_INFO: return sizeof(VkProtectedSubmitInfo); case VK_STRUCTURE_TYPE_PERFORMANCE_QUERY_SUBMIT_INFO_KHR: return sizeof(VkPerformanceQuerySubmitInfoKHR); case VK_STRUCTURE_TYPE_FRAME_BOUNDARY_EXT: return sizeof(VkFrameBoundaryEXT); default: return 0; } }
static bool submit_pnext_wait_ext(const VkBaseInStructure*s){ if((int)s->sType==VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO){ auto*t=(const VkTimelineSemaphoreSubmitInfo*)s; return t->waitSemaphoreValueCount&&t->pWaitSemaphoreValues; } if((int)s->sType==VK_STRUCTURE_TYPE_DEVICE_GROUP_SUBMIT_INFO){ auto*g=(const VkDeviceGroupSubmitInfo*)s; return g->waitSemaphoreCount&&g->pWaitSemaphoreDeviceIndices; } return false; }
static bool add_ok(size_t&a,size_t b){ if(b>~(size_t)0-a)return false; a+=b; return true; }
static VkResult submit_dedup_acq(VkQueue q,u32 n,const VkSubmitInfo*b,VkFence f){
  if(!n||!b||!__atomic_load_n(&nacq,__ATOMIC_ACQUIRE))return D(vkQueueSubmit)(q,n,b,f);
  size_t tw=0,ts=0; for(u32 i=0;i<n;i++){ if(!add_ok(tw,b[i].pWaitSemaphores?b[i].waitSemaphoreCount:0)||!add_ok(ts,b[i].pSignalSemaphores?b[i].signalSemaphoreCount:0))return VK_ERROR_OUT_OF_HOST_MEMORY; }
  if(!tw&&!ts)return D(vkQueueSubmit)(q,n,b,f);
  u8 ds[64]; u8*dr=tw<=64?ds:(u8*)calloc(tw,1); if(!dr)return VK_ERROR_OUT_OF_HOST_MEMORY; bool any=false;
  AcqSem snap[64]; acq_snap(snap); u64 dirty=0;
  size_t o=0; for(u32 i=0;i<n;i++){ u32 wc=b[i].pWaitSemaphores?b[i].waitSemaphoreCount:0; for(u32 j=0;j<wc;j++){ bool d=acq_sim_wait(snap,dirty,b[i].pWaitSemaphores[j],q); dr[o+j]=d; any|=d; } if(b[i].pSignalSemaphores)for(u32 j=0;j<b[i].signalSemaphoreCount;j++)acq_sim_clear(snap,dirty,b[i].pSignalSemaphores[j]); o+=wc; }
  if(!any){ if(dr!=ds)free(dr); VkResult r=D(vkQueueSubmit)(q,n,b,f); if(!r)acq_commit(snap,dirty); return r; }
  size_t pbytes=0,tvn=0,dgn=0; u8 bks[16]; u8*bk=n<=16?bks:(u8*)calloc(n,1); if(!bk){ if(dr!=ds)free(dr); return VK_ERROR_OUT_OF_HOST_MEMORY; }
  o=0; bool can_drop=false;
  for(u32 i=0;i<n;i++){ u32 cnt=b[i].pWaitSemaphores?b[i].waitSemaphoreCount:0; bool d_i=false; for(u32 j=0;j<cnt;j++)d_i|=dr[o+j]!=0;
    if(d_i){ const VkBaseInStructure*last=nullptr; for(auto*s=(const VkBaseInStructure*)b[i].pNext;s;s=s->pNext)if(submit_pnext_wait_ext(s))last=s;
      bool ok=true; size_t nb=0,nt=0,nd=0;
      if(last)for(auto*s=(const VkBaseInStructure*)b[i].pNext;s;s=s->pNext){ size_t sz=submit_pnext_size(s->sType); if(!sz){ LOG(5,"keeping submit with unknown pNext sType=%{public}d before wait extension",(int)s->sType); ok=false; break; }
        size_t al=(sz+7)&~(size_t)7; if(!add_ok(nb,al)){ ok=false; break; }
        if((int)s->sType==VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO){ auto*t=(const VkTimelineSemaphoreSubmitInfo*)s; if(t->waitSemaphoreValueCount&&t->pWaitSemaphoreValues&&!add_ok(nt,t->waitSemaphoreValueCount<cnt?t->waitSemaphoreValueCount:cnt)){ ok=false; break; } }
        else if((int)s->sType==VK_STRUCTURE_TYPE_DEVICE_GROUP_SUBMIT_INFO){ auto*g=(const VkDeviceGroupSubmitInfo*)s; if(g->waitSemaphoreCount&&g->pWaitSemaphoreDeviceIndices&&!add_ok(nd,g->waitSemaphoreCount<cnt?g->waitSemaphoreCount:cnt)){ ok=false; break; } }
        if(s==last)break; }
      if(ok&&add_ok(pbytes,nb)&&add_ok(tvn,nt)&&add_ok(dgn,nd)){ bk[i]=last?2:1; can_drop=true; } }
    o+=cnt; }
  if(!can_drop){ if(bk!=bks)free(bk); if(dr!=ds)free(dr); VkResult r=D(vkQueueSubmit)(q,n,b,f); if(!r)acq_commit(snap,dirty); return r; }
  acq_log_drop();
  VkSubmitInfo sbs[16]; VkSubmitInfo*sb=n<=16?sbs:(VkSubmitInfo*)calloc(n,sizeof *sb);
  VkSemaphore wss[64]; VkSemaphore*ws=tw<=64?wss:(VkSemaphore*)calloc(tw,sizeof *ws);
  VkPipelineStageFlags sms[64]; VkPipelineStageFlags*sm=tw<=64?sms:(VkPipelineStageFlags*)calloc(tw,sizeof *sm);
  alignas(8) u8 pbs[512]; u8*pb=pbytes<=512?pbs:(u8*)calloc(pbytes,1);
  u64 tvs[64]; u64*tv=tvn<=64?tvs:(u64*)calloc(tvn,sizeof *tv);
  u32 dgs[64]; u32*dg=dgn<=64?dgs:(u32*)calloc(dgn,sizeof *dg);
  if(!sb||!ws||!sm||!pb||!tv||!dg){ if(dg!=dgs)free(dg); if(tv!=tvs)free(tv); if(pb!=pbs)free(pb); if(sm!=sms)free(sm); if(ws!=wss)free(ws); if(sb!=sbs)free(sb); if(bk!=bks)free(bk); if(dr!=ds)free(dr); return VK_ERROR_OUT_OF_HOST_MEMORY; }
  o=0; size_t wo=0,po=0,to=0,go_i=0;
  for(u32 i=0;i<n;i++){ sb[i]=b[i]; u32 cnt=b[i].pWaitSemaphores?b[i].waitSemaphoreCount:0;
    if(bk[i]){ u32 k=0; for(u32 j=0;j<cnt;j++)if(!dr[o+j]){ ws[wo+k]=b[i].pWaitSemaphores[j]; sm[wo+k]=b[i].pWaitDstStageMask?b[i].pWaitDstStageMask[j]:0; k++; }
      sb[i].waitSemaphoreCount=k; sb[i].pWaitSemaphores=k?ws+wo:nullptr; sb[i].pWaitDstStageMask=k&&b[i].pWaitDstStageMask?sm+wo:nullptr;
      if(bk[i]==2){ const VkBaseInStructure*last=nullptr; for(auto*s=(const VkBaseInStructure*)b[i].pNext;s;s=s->pNext)if(submit_pnext_wait_ext(s))last=s;
        VkBaseOutStructure*head=nullptr,*prev=nullptr;
        for(auto*s=(const VkBaseInStructure*)b[i].pNext;s;s=s->pNext){ size_t sz=submit_pnext_size(s->sType),al=(sz+7)&~(size_t)7;
          auto*c=(VkBaseOutStructure*)(pb+po); po+=al; memcpy(c,s,sz); c->pNext=(VkBaseOutStructure*)s->pNext;
          if((int)s->sType==VK_STRUCTURE_TYPE_TIMELINE_SEMAPHORE_SUBMIT_INFO){ auto*t=(VkTimelineSemaphoreSubmitInfo*)c; if(t->waitSemaphoreValueCount&&t->pWaitSemaphoreValues){ u32 tn=t->waitSemaphoreValueCount<cnt?t->waitSemaphoreValueCount:cnt,tk=0; for(u32 j=0;j<tn;j++)if(!dr[o+j])tv[to+tk++]=t->pWaitSemaphoreValues[j]; t->waitSemaphoreValueCount=tk; t->pWaitSemaphoreValues=tk?tv+to:nullptr; to+=tk; } }
          else if((int)s->sType==VK_STRUCTURE_TYPE_DEVICE_GROUP_SUBMIT_INFO){ auto*g=(VkDeviceGroupSubmitInfo*)c; if(g->waitSemaphoreCount&&g->pWaitSemaphoreDeviceIndices){ u32 gn=g->waitSemaphoreCount<cnt?g->waitSemaphoreCount:cnt,gk=0; for(u32 j=0;j<gn;j++)if(!dr[o+j])dg[go_i+gk++]=g->pWaitSemaphoreDeviceIndices[j]; g->waitSemaphoreCount=gk; g->pWaitSemaphoreDeviceIndices=gk?dg+go_i:nullptr; go_i+=gk; } }
          if(!head)head=c; if(prev)prev->pNext=c; prev=c; if(s==last)break; }
        sb[i].pNext=head; }
      wo+=k; }
    o+=cnt; }
  VkResult r=D(vkQueueSubmit)(q,n,sb,f);
  if(dg!=dgs)free(dg); if(tv!=tvs)free(tv); if(pb!=pbs)free(pb); if(sm!=sms)free(sm); if(ws!=wss)free(ws); if(sb!=sbs)free(sb); if(bk!=bks)free(bk); if(dr!=ds)free(dr);
  if(!r)acq_commit(snap,dirty);
  return r;
}
static VkResult submit2_dedup_acq(PFN_vkQueueSubmit2 go,VkQueue q,u32 n,const VkSubmitInfo2*b,VkFence f){
  if(!n||!b||!__atomic_load_n(&nacq,__ATOMIC_ACQUIRE))return go(q,n,b,f);
  size_t tw=0,ts=0; for(u32 i=0;i<n;i++){ if(!add_ok(tw,b[i].pWaitSemaphoreInfos?b[i].waitSemaphoreInfoCount:0)||!add_ok(ts,b[i].pSignalSemaphoreInfos?b[i].signalSemaphoreInfoCount:0))return VK_ERROR_OUT_OF_HOST_MEMORY; }
  if(!tw&&!ts)return go(q,n,b,f);
  u8 ds[64]; u8*dr=tw<=64?ds:(u8*)calloc(tw,1); if(!dr)return VK_ERROR_OUT_OF_HOST_MEMORY; bool any=false;
  AcqSem snap[64]; acq_snap(snap); u64 dirty=0;
  size_t o=0; for(u32 i=0;i<n;i++){ u32 wc=b[i].pWaitSemaphoreInfos?b[i].waitSemaphoreInfoCount:0; for(u32 j=0;j<wc;j++){ bool d=acq_sim_wait(snap,dirty,b[i].pWaitSemaphoreInfos[j].semaphore,q); dr[o+j]=d; any|=d; } if(b[i].pSignalSemaphoreInfos)for(u32 j=0;j<b[i].signalSemaphoreInfoCount;j++)acq_sim_clear(snap,dirty,b[i].pSignalSemaphoreInfos[j].semaphore); o+=wc; }
  if(!any){ if(dr!=ds)free(dr); VkResult r=go(q,n,b,f); if(!r)acq_commit(snap,dirty); return r; }
  acq_log_drop();
  VkSubmitInfo2 sbs[16]; VkSubmitInfo2*sb=n<=16?sbs:(VkSubmitInfo2*)calloc(n,sizeof *sb);
  VkSemaphoreSubmitInfo wis[64]; VkSemaphoreSubmitInfo*wi=tw<=64?wis:(VkSemaphoreSubmitInfo*)calloc(tw,sizeof *wi);
  if(!sb||!wi){ if(wi!=wis)free(wi); if(sb!=sbs)free(sb); if(dr!=ds)free(dr); return VK_ERROR_OUT_OF_HOST_MEMORY; }
  o=0; size_t wo=0;
  for(u32 i=0;i<n;i++){ sb[i]=b[i]; u32 cnt=b[i].pWaitSemaphoreInfos?b[i].waitSemaphoreInfoCount:0; bool d_i=false; for(u32 j=0;j<cnt;j++)d_i|=dr[o+j]!=0;
    if(d_i){ u32 k=0; for(u32 j=0;j<cnt;j++)if(!dr[o+j])wi[wo+k++]=b[i].pWaitSemaphoreInfos[j];
      sb[i].waitSemaphoreInfoCount=k; sb[i].pWaitSemaphoreInfos=k?wi+wo:nullptr; wo+=k; }
    o+=cnt; }
  VkResult r=go(q,n,sb,f);
  if(wi!=wis)free(wi); if(sb!=sbs)free(sb); if(dr!=ds)free(dr);
  if(!r)acq_commit(snap,dirty);
  return r;
}
API void x_vkDestroySemaphore(VkDevice d,VkSemaphore s,const VkAllocationCallbacks*c){ acq_clear(s); D(vkDestroySemaphore)(d,s,c); }
API VkResult x_vkImportSemaphoreFdKHR(VkDevice d,const VkImportSemaphoreFdInfoKHR*i){ VkResult r=D(vkImportSemaphoreFdKHR)(d,i); if(!r&&i)acq_clear(i->semaphore); return r; }
API VkResult x_vkQueueBindSparse(VkQueue q,u32 n,const VkBindSparseInfo*b,VkFence f){ if(!n||!b||!__atomic_load_n(&nacq,__ATOMIC_ACQUIRE))return D(vkQueueBindSparse)(q,n,b,f);
  size_t tw=0,ts=0; for(u32 i=0;i<n;i++){ if(!add_ok(tw,b[i].pWaitSemaphores?b[i].waitSemaphoreCount:0)||!add_ok(ts,b[i].pSignalSemaphores?b[i].signalSemaphoreCount:0))return VK_ERROR_OUT_OF_HOST_MEMORY; }
  if(!tw&&!ts)return D(vkQueueBindSparse)(q,n,b,f);
  AcqSem snap[64]; acq_snap(snap); u64 dirty=0;
  for(u32 i=0;i<n;i++){ if(b[i].pWaitSemaphores)for(u32 j=0;j<b[i].waitSemaphoreCount;j++)acq_sim_clear(snap,dirty,b[i].pWaitSemaphores[j]); if(b[i].pSignalSemaphores)for(u32 j=0;j<b[i].signalSemaphoreCount;j++)acq_sim_clear(snap,dirty,b[i].pSignalSemaphores[j]); }
  VkResult r=D(vkQueueBindSparse)(q,n,b,f);
  if(!r)acq_commit(snap,dirty);
  return r;
}
API VkResult x_vkAcquireImageOHOS(VkDevice d,VkImage img,int fd,VkSemaphore s,VkFence f){
  Pic pic={}; pic.shadow_fd=-1;
  bool is_shadow=img&&pic_get((u64)img,&pic)&&pic.shadow_fd>=0;
  auto imp_sem=D(vkImportSemaphoreFdKHR);
  auto imp_fnc=D(vkImportFenceFdKHR);
  bool can_import_sem=!s||imp_sem!=nullptr;
  bool can_import_fnc=!f||imp_fnc!=nullptr;
  if(is_shadow||(!s&&!f)||!can_import_sem||!can_import_fnc){
    if(fd>=0){ pollfd p={fd,POLLIN,0}; poll(&p,1,3000); close(fd); fd=-1; }
    if(is_shadow&&!pic.direct_scanout&&!pic.is_target)pic_mark_upload((u64)img);
    if(!s&&!f)return VK_SUCCESS;
    if(!can_import_sem||!can_import_fnc){
      VkQueue q=VK_NULL_HANDLE; D(vkGetDeviceQueue)(d,0,0,&q);
      if(q){
        VkDevice qd=d; u32 qfam=0; pthread_mutex_t*qmu=qinfo_get(q,&qd,&qfam);
        pthread_mutex_lock(qmu);
        VkSubmitInfo si={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,0,nullptr,nullptr,0,nullptr,s?1u:0u,s?&s:nullptr};
        VkResult sr=D(vkQueueSubmit)(q,1,&si,f);
        pthread_mutex_unlock(qmu);
        if(!sr&&s)acq_set(s);
        return sr;
      }
      return VK_SUCCESS;
    }
  }
  VkResult r=VK_SUCCESS;
  int g=s&&f&&fd>=0?fcntl(fd,F_DUPFD_CLOEXEC,0):fd;
  if(s){ VkImportSemaphoreFdInfoKHR i={VK_STRUCTURE_TYPE_IMPORT_SEMAPHORE_FD_INFO_KHR,nullptr,s,VK_SEMAPHORE_IMPORT_TEMPORARY_BIT,VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,g}; r=imp_sem(d,&i); if(!r)acq_set(s); else if(g>=0)close(g); }
  if(f){ int q=s?fd:g; VkImportFenceFdInfoKHR i={VK_STRUCTURE_TYPE_IMPORT_FENCE_FD_INFO_KHR,nullptr,f,VK_FENCE_IMPORT_TEMPORARY_BIT,VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT,q}; VkResult z=imp_fnc(d,&i); if(z&&q>=0)close(q); if(!r)r=z; }
  return r;
}
API VkResult x_vkQueueSignalReleaseImageOHOS(VkQueue q,u32 n,const VkSemaphore*w,VkImage img,int*fd){
  static VkSemaphore ring[32]; static u32 at; static pthread_mutex_t l=PTHREAD_MUTEX_INITIALIZER;
  VkPipelineStageFlags st[16]; for(auto&x:st)x=VK_PIPELINE_STAGE_ALL_COMMANDS_BIT;
  if(n>16)n=16;
  if(fd)*fd=-1;
  if(w)for(u32 i=0;i<n;i++)acq_clear(w[i]);
  VkDevice d=dev0; u32 qfam=0; pthread_mutex_t*qmu=qinfo_get(q,&d,&qfam);
  Pic*pic=img?pic_acquire((u64)img):nullptr;
  bool is_shadow=pic&&pic->shadow_fd>=0;
  auto get_sem_fd=D(vkGetSemaphoreFdKHR);
  auto get_fence_fd=D(vkGetFenceFdKHR);
  if(is_shadow||!get_sem_fd){
    bool can_async_sync_fd=false;
    if(is_shadow&&pic->direct_scanout&&pic->direct_res_id!=0u&&
       is_render_service_proc()&&get_fence_fd&&fd){
      pic_lock();
      if(!pic->destroyed){
        void*tm=pic_ensure_tag_map(pic);
        if(tm){
          u32 fb_magic=0;
          memcpy(&fb_magic,(const u8*)tm+kMacmonyClientTargetOffset,sizeof(fb_magic));
          can_async_sync_fd=(fb_magic==kMacmonyClientTargetMagic);
        }
      }
      pic_unlock();
    }
    pthread_mutex_lock(qmu);
    u64 tw0=vk_profile_on()?now():0;
    if(can_async_sync_fd){
      // Use VK_KHR_external_fence_fd (SYNC_FD) instead of semaphore export:
      // Mesa Venus vn_GetFenceFdKHR exports the kernel sync_file FD without
      // calling vn_wsi_sync_wait, keeping RSUniRenderThread 100% non-blocking
      // while composer_host's show thread polls the real GPU completion fence.
      pthread_mutex_lock(&xfl);
      ShadowXfer*x=xfer_get(d,qfam,0);
      VkFence efence=VK_NULL_HANDLE;
      if(x&&!x->sync_fence_failed){
        VkFence&slot=x->sync_fences[x->sync_fence_at++&7u];
        if(!slot){
          VkExportFenceCreateInfo efci={VK_STRUCTURE_TYPE_EXPORT_FENCE_CREATE_INFO,nullptr,VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT};
          VkFenceCreateInfo fci={VK_STRUCTURE_TYPE_FENCE_CREATE_INFO,&efci,0};
          if(D(vkCreateFence)(d,&fci,nullptr,&slot)!=VK_SUCCESS){
            slot=VK_NULL_HANDLE;
            x->sync_fence_failed=true;
          }
        }
        efence=slot;
      }
      if(efence){
        VkSubmitInfo b={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,n,w,st,0,nullptr,0,nullptr};
        VkResult r=D(vkQueueSubmit)(q,1,&b,efence);
        if(!r){
          VkFenceGetFdInfoKHR g={VK_STRUCTURE_TYPE_FENCE_GET_FD_INFO_KHR,nullptr,efence,VK_EXTERNAL_FENCE_HANDLE_TYPE_SYNC_FD_BIT};
          int out_fd=-1;
          VkResult gr=get_fence_fd(d,&g,&out_fd);
          // Per VK_KHR_external_fence_fd, VK_SUCCESS with out_fd == -1 means
          // the fence is already signaled (GPU work already complete), which is
          // valid and maps directly to OHOS acquire fence -1 (already signaled).
          if(!gr){
            *fd=out_fd;
            pthread_mutex_unlock(&xfl);
            if(tw0)vk_prof_record(vk_prof_relwait,now()-tw0);
            shadow_transfer(d,q,qfam,pic,false,VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,true);
            static u32 async_log;
            if(async_log++<4)LOG(5,"async SYNC_FD fence present active: res_id=%{public}u fd=%{public}d",pic->direct_res_id,out_fd);
            pthread_mutex_unlock(qmu);
            pic_release(pic);
            return VK_SUCCESS;
          }
          if(x)x->sync_fence_failed=true;
          // Wait semaphores w[0..n-1] were already consumed by the submit above;
          // wait on efence directly before returning synchronously.
          D(vkWaitForFences)(d,1,&efence,VK_TRUE,3000000000ull);
          D(vkResetFences)(d,1,&efence);
          pthread_mutex_unlock(&xfl);
          if(tw0)vk_prof_record(vk_prof_relwait,now()-tw0);
          shadow_transfer(d,q,qfam,pic,false,VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,true);
          pthread_mutex_unlock(qmu);
          pic_release(pic);
          return VK_SUCCESS;
        } else {
          if(x)x->sync_fence_failed=true;
        }
      }
      pthread_mutex_unlock(&xfl);
    }
    pthread_mutex_lock(&xfl);
    ShadowXfer*x=xfer_get(d,qfam,0);
    VkFence fence=x?x->present_fence:VK_NULL_HANDLE;
    bool temp_fence=false;
    if(!fence){
      VkFenceCreateInfo fci={VK_STRUCTURE_TYPE_FENCE_CREATE_INFO,nullptr,0};
      if(D(vkCreateFence)(d,&fci,nullptr,&fence)==VK_SUCCESS)temp_fence=true;
    } else {
      D(vkResetFences)(d,1,&fence);
    }
    VkSubmitInfo b={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,n,w,st,0,nullptr,0,nullptr};
    VkResult r=fence?D(vkQueueSubmit)(q,1,&b,fence):VK_ERROR_OUT_OF_HOST_MEMORY;
    if(!r)r=D(vkWaitForFences)(d,1,&fence,VK_TRUE,3000000000ull);
    if(tw0)vk_prof_record(vk_prof_relwait,now()-tw0);
    if(temp_fence&&fence)D(vkDestroyFence)(d,fence,nullptr);
    pthread_mutex_unlock(&xfl);
    if(!r&&is_shadow)shadow_transfer(d,q,qfam,pic,false,VK_IMAGE_LAYOUT_PRESENT_SRC_KHR,true);
    pthread_mutex_unlock(qmu);
    if(pic)pic_release(pic);
    return r;
  }
  if(pic)pic_release(pic);
  pthread_mutex_lock(qmu);
  pthread_mutex_lock(&l);
  VkSemaphore&s=ring[at++&31]; if(!s){ VkExportSemaphoreCreateInfo e={VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO,nullptr,VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT}; VkSemaphoreCreateInfo c={VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO,&e,0}; if(D(vkCreateSemaphore)(d,&c,nullptr,&s))s=VK_NULL_HANDLE; }
  VkSubmitInfo b={VK_STRUCTURE_TYPE_SUBMIT_INFO,nullptr,n,w,st,0,nullptr,fd&&s?1u:0u,&s}; VkResult r=D(vkQueueSubmit)(q,1,&b,VK_NULL_HANDLE); if(!r&&fd&&s){ VkSemaphoreGetFdInfoKHR g={VK_STRUCTURE_TYPE_SEMAPHORE_GET_FD_INFO_KHR,nullptr,s,VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT}; r=get_sem_fd(d,&g,fd); }
  pthread_mutex_unlock(&l);
  pthread_mutex_unlock(qmu);
  return r;
}
static void flush_pending_uploads(VkDevice d,VkQueue q,u32 qfam,const VkImage*skip_imgs,u32 nskip){
  for(u32 round=0;round<8;round++){
    Pic*batch[64]; bool layout_only[64]; u32 nb=0;
    pic_lock();
    for(u32 i=0;i<1024&&nb<64;i++){
      for(Pic*p=pics[i];p&&nb<64;p=p->next){
        if(p->dev!=d||p->destroyed||p->shadow_fd<0)continue;
        bool skip=false;
        for(u32 k=0;k<nskip;k++)if((VkImage)p->h==skip_imgs[k]){ skip=true; break; }
        if(skip){
          // Clear pending upload on active render targets so subsequent submits
          // never overwrite freshly rendered swapchain pixels with stale shadow_fd.
          p->needs_upload=false;
          p->is_target=true;
          continue;
        }
        if(p->is_target||p->direct_shared_import||p->export_gen>0){
          p->needs_upload=false;
          continue;
        }
        bool want=p->needs_upload;
        bool want_layout_only=false;
        u64 wg=pic_read_shadow_write_gen(p);
        u64 dg=0ull;
        bool direct_tag_matches=false;
        if(p->is_yuv&&p->video_direct){
          void*tm=pic_ensure_tag_map(p);
          if(tm){
            MacmonyVideoResourceTag vtag={};
            __sync_synchronize();
            memcpy(&vtag,(const u8*)tm+kMacmonyVideoTagOffset,sizeof(vtag));
            if(vtag.magic==kMacmonyVideoTagMagic&&
               vtag.y_res_id==p->video_y_res_id&&vtag.uv_res_id==p->video_uv_res_id){
              direct_tag_matches=true;
              dg=vtag.direct_gen;
            } else if(vtag.magic==kMacmonyVideoTagMagic&&p->video_y_res_id!=0u&&p->video_uv_res_id!=0u&&
                      (vtag.y_res_id!=p->video_y_res_id||vtag.uv_res_id!=p->video_uv_res_id)){
              // Fallback safety net if cross-device plane import was unavailable:
              // reclaim MVRT ownership so omx.cc resumes blitting into this active consumer's planes.
              MacmonyVideoResourceTag reclaimed=vtag;
              reclaimed.y_res_id=p->video_y_res_id;
              reclaimed.uv_res_id=p->video_uv_res_id;
              reclaimed.direct_gen=0ull;
              pic_write_video_tag(p,reclaimed);
            }
          }
        }
        if(direct_tag_matches&&dg>p->video_last_direct_gen){
          // A newer zero-copy host GPU blit landed directly in our MTLHeap planes.
          // Skip CPU upload; only transition image layout once on first direct use.
          p->video_last_direct_gen=dg;
          if(p->video_group){
            p->video_group->has_direct_content=true;
            p->video_group->last_use_seq=++vpg_lru_seq;
          }
          if(wg>0ull)p->last_uploaded_gen=wg;
          p->needs_upload=false;
          if(!p->video_layout_ready){
            want_layout_only=true;
          } else {
            static u32 dlog;
            if(dlog++<4)LOG(5,"direct MTLHeap video skip upload active: y_res=%{public}u uv_res=%{public}u gen=%{public}llu",p->video_y_res_id,p->video_uv_res_id,(unsigned long long)dg);
            continue;
          }
        } else if(wg>0ull){
          want=(wg!=p->last_uploaded_gen);
        } else if(direct_tag_matches&&dg>0ull){
          // No newer CPU write (wg==0) and a direct blit already populated this slot.
          if(p->video_group)p->video_group->last_use_seq=++vpg_lru_seq;
          want=false;
        }
        if(want_layout_only){
          p->refs++;
          layout_only[nb]=true;
          batch[nb++]=p;
        } else if(want){
          p->needs_upload=false;
          if(wg>0ull)p->last_uploaded_gen=wg;
          p->refs++;
          layout_only[nb]=false;
          batch[nb++]=p;
        } else {
          p->needs_upload=false;
        }
      }
    }
    pic_unlock();
    for(u32 i=0;i<nb;i++){
      Pic*p=batch[i];
      if(!p->destroyed){
        if(layout_only[i]){
          if(!p->video_layout_ready)transition_video_layout_once(d,q,qfam,p);
          static u32 dlog;
          if(dlog++<4)LOG(5,"direct MTLHeap video skip upload active: y_res=%{public}u uv_res=%{public}u gen=%{public}llu",p->video_y_res_id,p->video_uv_res_id,(unsigned long long)p->video_last_direct_gen);
        } else {
          shadow_transfer(d,q,qfam,p,true,VK_IMAGE_LAYOUT_UNDEFINED);
        }
      }
      pic_release(p);
    }
    if(nb<64)break;
  }
}
API VkResult x_vkQueueSubmit(VkQueue q,u32 n,const VkSubmitInfo*submits,VkFence fence){
  VkDevice d=dev0; u32 qfam=0; pthread_mutex_t*qmu=qinfo_get(q,&d,&qfam);
  if(dev_supports_dma_buf(d))return submit_dedup_acq(q,n,submits,fence);
  VkImage targets[16]; VkImageLayout tlayouts[16]; u32 nt=0;
  for(u32 i=0;i<n;i++){
    for(u32 j=0;j<submits[i].commandBufferCount;j++){
      VkImage ti[4]; VkImageLayout tl[4];
      u32 got=cmd_target_get(submits[i].pCommandBuffers[j],ti,tl,4);
      for(u32 m=0;m<got&&nt<16;m++){
        bool dup=false; for(u32 k=0;k<nt;k++)if(targets[k]==ti[m]){ tlayouts[k]=tl[m]; dup=true; break; }
        if(!dup){ targets[nt]=ti[m]; tlayouts[nt++]=tl[m]; }
      }
    }
  }
  Pic*tpics[16]={};
  for(u32 k=0;k<nt;k++)tpics[k]=pic_acquire((u64)targets[k]);
  sync_inproc_direct_producers(d,targets,nt);
  pthread_mutex_lock(qmu);
  flush_pending_uploads(d,q,qfam,targets,nt);
  u64 ts0=vk_profile_on()?now():0;
  VkResult r=submit_dedup_acq(q,n,submits,fence);
  if(ts0)vk_prof_record(vk_prof_submit,now()-ts0);
  if(!r&&nt){
    for(u32 k=0;k<nt;k++){
      if(tpics[k]&&tpics[k]->shadow_fd>=0){
        shadow_transfer(d,q,qfam,tpics[k],false,tlayouts[k]);
      }
    }
  }
  pthread_mutex_unlock(qmu);
  for(u32 k=0;k<nt;k++)if(tpics[k])pic_release(tpics[k]);
  return r;
}
API VkResult x_vkQueueSubmit2(VkQueue q,u32 n,const VkSubmitInfo2*submits,VkFence fence){
  auto go=D(vkQueueSubmit2); if(!go)go=D(vkQueueSubmit2KHR);
  if(!go)return VK_ERROR_FEATURE_NOT_PRESENT;
  VkDevice d=dev0; u32 qfam=0; pthread_mutex_t*qmu=qinfo_get(q,&d,&qfam);
  if(dev_supports_dma_buf(d))return submit2_dedup_acq(go,q,n,submits,fence);
  VkImage targets[16]; VkImageLayout tlayouts[16]; u32 nt=0;
  for(u32 i=0;i<n;i++){
    for(u32 j=0;j<submits[i].commandBufferInfoCount;j++){
      VkImage ti[4]; VkImageLayout tl[4];
      u32 got=cmd_target_get(submits[i].pCommandBufferInfos[j].commandBuffer,ti,tl,4);
      for(u32 m=0;m<got&&nt<16;m++){
        bool dup=false; for(u32 k=0;k<nt;k++)if(targets[k]==ti[m]){ tlayouts[k]=tl[m]; dup=true; break; }
        if(!dup){ targets[nt]=ti[m]; tlayouts[nt++]=tl[m]; }
      }
    }
  }
  Pic*tpics[16]={};
  for(u32 k=0;k<nt;k++)tpics[k]=pic_acquire((u64)targets[k]);
  sync_inproc_direct_producers(d,targets,nt);
  pthread_mutex_lock(qmu);
  flush_pending_uploads(d,q,qfam,targets,nt);
  u64 ts0=vk_profile_on()?now():0;
  VkResult r=submit2_dedup_acq(go,q,n,submits,fence);
  if(ts0)vk_prof_record(vk_prof_submit,now()-ts0);
  if(!r&&nt){
    for(u32 k=0;k<nt;k++){
      if(tpics[k]&&tpics[k]->shadow_fd>=0){
        shadow_transfer(d,q,qfam,tpics[k],false,tlayouts[k]);
      }
    }
  }
  pthread_mutex_unlock(qmu);
  for(u32 k=0;k<nt;k++)if(tpics[k])pic_release(tpics[k]);
  return r;
}
API VkResult x_vkSetFrontWindowStatusHUAWEI(VkDevice,void*){ return VK_SUCCESS; }
// ---- instance and device ----
API VkResult x_vkCreateInstance(const VkInstanceCreateInfo*c,const VkAllocationCallbacks*a,VkInstance*o){ if(!load())return VK_ERROR_INCOMPATIBLE_DRIVER; VkResult r=((PFN_vkCreateInstance)tu_gipa(nullptr,"vkCreateInstance"))(c,a,o); if(!r)inst=*o; else LOG(6,"instance: %{public}d",r); return r; }
static const VkExtensionProperties own[]={{"VK_OHOS_native_buffer",11},{"VK_OHOS_external_memory",1}};
static const char*const need[]={"VK_KHR_external_memory_fd","VK_EXT_external_memory_dma_buf","VK_EXT_image_drm_format_modifier","VK_KHR_external_semaphore_fd","VK_KHR_external_fence_fd","VK_KHR_push_descriptor"};
API VkResult x_vkEnumerateDeviceExtensionProperties(VkPhysicalDevice p,const char*layer,u32*n,VkExtensionProperties*o){ auto f=I(vkEnumerateDeviceExtensionProperties); u32 k=0; VkResult r=f(p,layer,&k,nullptr); if(r)return r; VkExtensionProperties*t=(VkExtensionProperties*)calloc(k+2,sizeof(VkExtensionProperties)); f(p,layer,&k,t); memcpy(t+k,own,sizeof own); k+=2; if(!o)*n=k; else { u32 c=*n<k?*n:k; memcpy(o,t,c*sizeof *t); *n=c; r=c<k?VK_INCOMPLETE:VK_SUCCESS; } free(t); return r; }
static bool has_dev_ext(const VkExtensionProperties*avail,u32 avail_n,const char*name){
  if(!avail)return true;
  for(u32 i=0;i<avail_n;i++)if(!strcmp(avail[i].extensionName,name))return true;
  return false;
}
API VkResult x_vkCreateDevice(VkPhysicalDevice p,const VkDeviceCreateInfo*c,const VkAllocationCallbacks*a,VkDevice*o){
  VkExtensionProperties*avail=nullptr; u32 avail_n=0;
  if(auto enum_ext=I(vkEnumerateDeviceExtensionProperties)){
    if(!enum_ext(p,nullptr,&avail_n,nullptr)&&avail_n){
      avail=(VkExtensionProperties*)calloc(avail_n,sizeof(VkExtensionProperties));
      if(avail&&enum_ext(p,nullptr,&avail_n,avail)){ free(avail); avail=nullptr; avail_n=0; }
    }
  }
  bool has_rast_ext=avail&&has_dev_ext(avail,avail_n,VK_EXT_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_EXTENSION_NAME);
  bool has_fb_ext=avail&&has_dev_ext(avail,avail_n,VK_EXT_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_EXTENSION_NAME);
  bool has_drm_mod=!avail||has_dev_ext(avail,avail_n,"VK_EXT_image_drm_format_modifier");
  bool has_dma_buf_ext=!avail||(has_dev_ext(avail,avail_n,"VK_KHR_external_memory_fd")&&has_dev_ext(avail,avail_n,"VK_EXT_external_memory_dma_buf"));
  VkFormatProperties rgba_fp={};
  if(auto gpdfp=I(vkGetPhysicalDeviceFormatProperties))gpdfp(p,VK_FORMAT_R8G8B8A8_UNORM,&rgba_fp);
  bool linear_color_att=(rgba_fp.linearTilingFeatures&VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT)!=0;
  bool has_dma_buf_import=has_dma_buf_ext&&has_drm_mod&&linear_color_att;
  bool has_dma_buf_export=has_dma_buf_ext;
  bool has_opt_dmabuf_import=false;
  if(has_dma_buf_ext){
    auto gpifp2=I(vkGetPhysicalDeviceImageFormatProperties2);
    if(!gpifp2)gpifp2=I(vkGetPhysicalDeviceImageFormatProperties2KHR);
    if(gpifp2){
      VkPhysicalDeviceExternalImageFormatInfo eifi={VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO,nullptr,VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT};
      VkPhysicalDeviceImageFormatInfo2 ifi2={VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,&eifi,VK_FORMAT_R8G8B8A8_UNORM,VK_IMAGE_TYPE_2D,VK_IMAGE_TILING_OPTIMAL,VK_IMAGE_USAGE_SAMPLED_BIT|VK_IMAGE_USAGE_TRANSFER_DST_BIT,0};
      VkExternalImageFormatProperties eifp={VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES,nullptr,{}};
      VkImageFormatProperties2 ifp2={VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2,&eifp,{}};
      if(gpifp2(p,&ifi2,&ifp2)==VK_SUCCESS){
        has_opt_dmabuf_import=(eifp.externalMemoryProperties.externalMemoryFeatures&VK_EXTERNAL_MEMORY_FEATURE_IMPORTABLE_BIT)!=0;
      }
    }
  }
  bool rast_feature_ok=false;
  bool fb_feature_ok=false;
  auto gpdf2=I(vkGetPhysicalDeviceFeatures2);
  if(!gpdf2)gpdf2=I(vkGetPhysicalDeviceFeatures2KHR);
  if(has_rast_ext){
    rast_feature_ok=true;
    if(gpdf2){
      VkPhysicalDeviceRasterizationOrderAttachmentAccessFeaturesEXT rf={VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_FEATURES_EXT,nullptr,VK_FALSE,VK_FALSE,VK_FALSE};
      VkPhysicalDeviceFeatures2 f2={VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,&rf,{}};
      gpdf2(p,&f2);
      rast_feature_ok=(rf.rasterizationOrderColorAttachmentAccess==VK_TRUE);
    }
  }
  if(!rast_feature_ok&&has_fb_ext){
    fb_feature_ok=true;
    if(gpdf2){
      VkPhysicalDeviceAttachmentFeedbackLoopLayoutFeaturesEXT ff={VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_FEATURES_EXT,nullptr,VK_FALSE};
      VkPhysicalDeviceFeatures2 f2={VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,&ff,{}};
      gpdf2(p,&f2);
      fb_feature_ok=(ff.attachmentFeedbackLoopLayout==VK_TRUE);
    }
  }
  bool enable_rast=has_rast_ext&&rast_feature_ok;
  bool enable_fb=!enable_rast&&has_fb_ext&&fb_feature_ok;
  bool ubsl_feature_ok=false;
  if(gpdf2){
    VkPhysicalDeviceUniformBufferStandardLayoutFeatures uf={VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_UNIFORM_BUFFER_STANDARD_LAYOUT_FEATURES,nullptr,VK_FALSE};
    VkPhysicalDeviceFeatures2 f2={VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,&uf,{}};
    gpdf2(p,&f2);
    ubsl_feature_ok=(uf.uniformBufferStandardLayout==VK_TRUE);
  }
  VkDeviceCreateInfo k=*c;
  const char**e=(const char**)calloc(k.enabledExtensionCount+16,sizeof(char*));
  u32 n=0;
  for(u32 i=0;i<c->enabledExtensionCount;i++){
    const char*ext=c->ppEnabledExtensionNames[i];
    if(!strstr(ext,"_OHOS_")&&!strstr(ext,"_HUAWEI_"))e[n++]=ext;
  }
  for(auto*s:need){
    if(!has_dev_ext(avail,avail_n,s)){ LOG(5,"backend lacks optional extension %{public}s",s); continue; }
    bool have=false; for(u32 i=0;i<n;i++)have|=!strcmp(e[i],s);
    if(!have)e[n++]=s;
  }
  if(enable_rast){
    bool have=false;
    for(u32 i=0;i<n;i++)have|=!strcmp(e[i],VK_EXT_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_EXTENSION_NAME);
    if(!have)e[n++]=VK_EXT_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_EXTENSION_NAME;
  }
  if(enable_fb){
    bool have=false;
    for(u32 i=0;i<n;i++)have|=!strcmp(e[i],VK_EXT_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_EXTENSION_NAME);
    if(!have)e[n++]=VK_EXT_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_EXTENSION_NAME;
  }
  VkPhysicalDeviceUniformBufferStandardLayoutFeatures ubsl_feat={VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_UNIFORM_BUFFER_STANDARD_LAYOUT_FEATURES,(void*)k.pNext,VK_TRUE};
  if(ubsl_feature_ok&&!find(k.pNext,VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES)&&!find(k.pNext,VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_UNIFORM_BUFFER_STANDARD_LAYOUT_FEATURES)){
    if(has_dev_ext(avail,avail_n,VK_KHR_UNIFORM_BUFFER_STANDARD_LAYOUT_EXTENSION_NAME)){
      bool have=false;
      for(u32 i=0;i<n;i++)have|=!strcmp(e[i],VK_KHR_UNIFORM_BUFFER_STANDARD_LAYOUT_EXTENSION_NAME);
      if(!have)e[n++]=VK_KHR_UNIFORM_BUFFER_STANDARD_LAYOUT_EXTENSION_NAME;
    }
    k.pNext=&ubsl_feat;
  }
  VkPhysicalDeviceRasterizationOrderAttachmentAccessFeaturesEXT rast_feat={VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_FEATURES_EXT,(void*)k.pNext,VK_TRUE,VK_FALSE,VK_FALSE};
  bool rast_enabled=false;
  if(enable_rast){
    if(auto*caller_rf=(const VkPhysicalDeviceRasterizationOrderAttachmentAccessFeaturesEXT*)find(k.pNext,VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_FEATURES_EXT)){
      rast_enabled=(caller_rf->rasterizationOrderColorAttachmentAccess==VK_TRUE);
    } else {
      k.pNext=&rast_feat;
      rast_enabled=true;
    }
  }
  VkPhysicalDeviceAttachmentFeedbackLoopLayoutFeaturesEXT fb_feat={VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_FEATURES_EXT,(void*)k.pNext,VK_TRUE};
  bool fb_enabled=false;
  if(enable_fb){
    if(auto*caller_ff=(const VkPhysicalDeviceAttachmentFeedbackLoopLayoutFeaturesEXT*)find(k.pNext,VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ATTACHMENT_FEEDBACK_LOOP_LAYOUT_FEATURES_EXT)){
      fb_enabled=(caller_ff->attachmentFeedbackLoopLayout==VK_TRUE);
    } else {
      k.pNext=&fb_feat;
      fb_enabled=true;
    }
  }
  k.enabledExtensionCount=n; k.ppEnabledExtensionNames=e;
  tu_gdpa=I(vkGetDeviceProcAddr);
  VkResult r=I(vkCreateDevice)(p,&k,a,o);
  if(!r){
    if(!dev0)dev0=*o;
    dev_caps_set(*o,p,rast_enabled,fb_enabled,has_drm_mod,has_dma_buf_import,has_dma_buf_export,has_opt_dmabuf_import);
    LOG(4,"device created (rast_order=%{public}d, feedback_loop=%{public}d, drm_mod=%{public}d, dma_buf_import=%{public}d, dma_buf_export=%{public}d, opt_dmabuf_import=%{public}d)",(int)rast_enabled,(int)fb_enabled,(int)has_drm_mod,(int)has_dma_buf_import,(int)has_dma_buf_export,(int)has_opt_dmabuf_import);
  } else {
    LOG(6,"device: %{public}d",r);
    for(u32 i=0;i<n;i++)LOG(5,"asked for %{public}s",e[i]);
  }
  free(e); free(avail);
  return r;
}
static void blur_destroy_dev(VkDevice d);
API void x_vkDestroyDevice(VkDevice d,const VkAllocationCallbacks*a){
  blur_destroy_dev(d);
  vpg_destroy_dev(d);
  retained_export_destroy_dev(d);
  xfer_destroy_dev(d);
  dev_caps_clear(d);
  D(vkDestroyDevice)(d,a);
}
#include "blur.h"
// ---- entry points ----
// A shader that reads the pixel it draws over (an input attachment that is also the target): DDGR counts the edges of its paths that way, triangle over triangle.
// Huawei's GPU keeps their order by itself, others only where the pipeline asks for it; without it icons and other paths vanish.
static VkShaderModule fetchers[256]; static struct Cnt{ int v; void operator++(int){ __atomic_add_fetch(&v,1,__ATOMIC_ACQ_REL); } void operator--(int){ __atomic_sub_fetch(&v,1,__ATOMIC_ACQ_REL); } operator int(){ return __atomic_load_n(&v,__ATOMIC_ACQUIRE); } } nfetch;
API VkResult x_vkCreateShaderModule(VkDevice d,const VkShaderModuleCreateInfo*c,const VkAllocationCallbacks*a,VkShaderModule*o){
  VkShaderModuleCreateInfo sanitized={};
  const VkShaderModuleCreateInfo*use=c;
  SpirvSanitizeResult san={SPIRV_SANITIZE_UNCHANGED,nullptr,0,0};
  if(c&&c->pCode&&c->codeSize){
    san=spirv_sanitize_array_stride_zero(c->pCode,c->codeSize);
    if(san.status==SPIRV_SANITIZE_MODIFIED){
      sanitized=*c;
      sanitized.pCode=san.words;
      sanitized.codeSize=san.word_count*sizeof(uint32_t);
      use=&sanitized;
      static u32 logged;
      if(logged++<16)LOG(4,"stripped %{public}zu invalid ArrayStride 0 decoration(s)",san.stripped_count);
    }
  }
  VkResult r=D(vkCreateShaderModule)(d,use,a,o);
  if(!r&&use&&spirv_has_input_attachment_capability(use->pCode,use->codeSize)){
    for(auto&f:fetchers){
      VkShaderModule z=VK_NULL_HANDLE;
      if(__atomic_compare_exchange_n(&f,&z,*o,false,__ATOMIC_ACQ_REL,__ATOMIC_RELAXED)){ nfetch++; break; }
    }
  }
  if(san.words)free(san.words);
  return r;
}
API void x_vkDestroyShaderModule(VkDevice d,VkShaderModule m,const VkAllocationCallbacks*a){ if(m&&nfetch)for(auto&f:fetchers)if(__atomic_load_n(&f,__ATOMIC_ACQUIRE)==m){ __atomic_store_n(&f,(VkShaderModule)VK_NULL_HANDLE,__ATOMIC_RELEASE); nfetch--; } D(vkDestroyShaderModule)(d,m,a); }
API VkResult x_vkCreateGraphicsPipelines(VkDevice d,VkPipelineCache pc,u32 n,const VkGraphicsPipelineCreateInfo*ci,const VkAllocationCallbacks*a,VkPipeline*o){
  bool use_rast=dev_supports_rast_order(d);
  bool use_fb=!use_rast&&dev_supports_feedback_loop(d);
  if(!nfetch||!n||(!use_rast&&!use_fb))return D(vkCreateGraphicsPipelines)(d,pc,n,ci,a,o);
  VkGraphicsPipelineCreateInfo k_stack[16]; VkPipelineColorBlendStateCreateInfo b_stack[16];
  VkGraphicsPipelineCreateInfo*k=n<=16?k_stack:(VkGraphicsPipelineCreateInfo*)malloc(n*sizeof(*k));
  VkPipelineColorBlendStateCreateInfo*b=n<=16?b_stack:(VkPipelineColorBlendStateCreateInfo*)malloc(n*sizeof(*b));
  if(!k||!b){ if(k&&k!=k_stack)free(k); if(b&&b!=b_stack)free(b); return D(vkCreateGraphicsPipelines)(d,pc,n,ci,a,o); }
  for(u32 i=0;i<n;i++){
    k[i]=ci[i];
    bool reads=false;
    for(u32 j=0;j<k[i].stageCount;j++)if(k[i].pStages[j].stage==VK_SHADER_STAGE_FRAGMENT_BIT&&k[i].pStages[j].module)for(auto&f:fetchers)reads|=__atomic_load_n(&f,__ATOMIC_ACQUIRE)==k[i].pStages[j].module;
    if(reads){
      if(use_rast&&k[i].pColorBlendState){
        b[i]=*k[i].pColorBlendState;
        b[i].flags|=VK_PIPELINE_COLOR_BLEND_STATE_CREATE_RASTERIZATION_ORDER_ATTACHMENT_ACCESS_BIT_EXT;
        k[i].pColorBlendState=&b[i];
      } else if(use_fb){
        k[i].flags|=VK_PIPELINE_CREATE_COLOR_ATTACHMENT_FEEDBACK_LOOP_BIT_EXT;
      }
    }
  }
  VkResult r=D(vkCreateGraphicsPipelines)(d,pc,n,k,a,o);
  if(k!=k_stack)free(k);
  if(b!=b_stack)free(b);
  return r;
}

// Smaller and smaller copies of a picture (its mip levels): DDGR halves the sides until both are 0, although a side is never less than 1. For a picture of 150 x 1250 the ninth level is asked for as 0 x 4.
// Turnip takes the last column to be 0-1, the GPU writes 16384 pixels a row far behind the picture and hangs, and with it HarmonyOS' whole screen (the clock's list did it). A side of 0 becomes 1; what cannot be put right is left out.
static bool thick(VkOffset3D*o){ if(o[0].x==o[1].x){ if(o[0].x)return false; o[1].x=1; } if(o[0].y==o[1].y){ if(o[0].y)return false; o[1].y=1; } return true; }
template<class R> static bool thin(const R*r,u32 n){ auto none=[](const VkOffset3D*o){ return o[0].x==o[1].x||o[0].y==o[1].y; }; for(u32 i=0;i<n;i++)if(none(r[i].srcOffsets)||none(r[i].dstOffsets))return true; return false; }
API void x_vkCmdBlitImage(VkCommandBuffer c,VkImage s,VkImageLayout sl,VkImage t,VkImageLayout tl,u32 n,const VkImageBlit*r,VkFilter f){ if(!thin(r,n)){ D(vkCmdBlitImage)(c,s,sl,t,tl,n,r,f); return; } for(u32 i=0;i<n;i++){ VkImageBlit k=r[i]; if(thick(k.srcOffsets)&&thick(k.dstOffsets))D(vkCmdBlitImage)(c,s,sl,t,tl,1,&k,f); } }
API void x_vkCmdBlitImage2(VkCommandBuffer c,const VkBlitImageInfo2*b){ auto go=D(vkCmdBlitImage2); if(!go)go=D(vkCmdBlitImage2KHR); if(!thin(b->pRegions,b->regionCount)){ go(c,b); return; } for(u32 i=0;i<b->regionCount;i++){ VkImageBlit2 k=b->pRegions[i]; VkBlitImageInfo2 o=*b; o.regionCount=1; o.pRegions=&k; if(thick(k.srcOffsets)&&thick(k.dstOffsets))go(c,&o); } }

struct Ent { const char*n; PFN_vkVoidFunction f; };
#define E(n) {#n,(PFN_vkVoidFunction)x_##n}
static VKAPI_ATTR PFN_vkVoidFunction x_vkGetInstanceProcAddr(VkInstance,const char*n); static VKAPI_ATTR PFN_vkVoidFunction x_vkGetDeviceProcAddr(VkDevice,const char*n);
// 0 for the renderer, because with a tile size it leaves out everything between several changed places and counts on an addition of Huawei's to keep it.
// When the clock and the text cursor changed together, the box around both lost its icons, texts and windows.
API void x_vkGetRenderAreaGranularity(VkDevice d,VkRenderPass p,VkExtent2D*g){
  static int rs=-1;
  int v=__atomic_load_n(&rs,__ATOMIC_ACQUIRE);
  if(v<0){
    char b[512]; int f=open("/proc/self/cmdline",O_RDONLY|O_CLOEXEC),n=f<0?0:(int)read(f,b,sizeof(b)-1);
    if(f>=0)close(f);
    if(n<0)n=0;
    for(int i=0;i<n;i++)if(!b[i])b[i]=' ';
    b[n]=0;
    v=(strstr(b,"render_service")!=nullptr||strstr(b,"sceneboard")!=nullptr)?1:0;
    __atomic_store_n(&rs,v,__ATOMIC_RELEASE);
  }
  if(v)*g={0,0}; else D(vkGetRenderAreaGranularity)(d,p,g);
}
static const Ent mine[]={E(vkGetInstanceProcAddr),E(vkGetRenderAreaGranularity),E(vkGetDeviceProcAddr),E(vkCreateInstance),E(vkCreateDevice),E(vkDestroyDevice),E(vkEnumerateDeviceExtensionProperties),E(vkGetPhysicalDeviceImageFormatProperties2),{"vkGetPhysicalDeviceImageFormatProperties2KHR",(PFN_vkVoidFunction)x_vkGetPhysicalDeviceImageFormatProperties2},E(vkAllocateMemory),E(vkFreeMemory),E(vkBindBufferMemory),E(vkBindBufferMemory2),{"vkBindBufferMemory2KHR",(PFN_vkVoidFunction)x_vkBindBufferMemory2},E(vkCreateImage),E(vkDestroyImage),E(vkBindImageMemory),E(vkBindImageMemory2),{"vkBindImageMemory2KHR",(PFN_vkVoidFunction)x_vkBindImageMemory2},E(vkCreateImageView),E(vkDestroyImageView),E(vkCreateFramebuffer),E(vkDestroyFramebuffer),E(vkUpdateDescriptorSets),E(vkAllocateDescriptorSets),E(vkFreeDescriptorSets),E(vkResetDescriptorPool),E(vkDestroyDescriptorPool),E(vkCmdBindDescriptorSets),E(vkCmdPushDescriptorSetKHR),E(vkGetDeviceQueue),E(vkGetDeviceQueue2),E(vkDestroySemaphore),E(vkImportSemaphoreFdKHR),E(vkQueueSubmit),E(vkQueueSubmit2),{"vkQueueSubmit2KHR",(PFN_vkVoidFunction)x_vkQueueSubmit2},E(vkQueueBindSparse),E(vkCreateSamplerYcbcrConversion),{"vkCreateSamplerYcbcrConversionKHR",(PFN_vkVoidFunction)x_vkCreateSamplerYcbcrConversion},
 E(vkQueryHpsEffectTypeHUAWEI),E(vkGetBlurImageSizeHUAWEI),E(vkCmdDrawImageEffectHUAWEI),E(vkCmdBeginRenderPass),E(vkCmdBeginRenderPass2),{"vkCmdBeginRenderPass2KHR",(PFN_vkVoidFunction)x_vkCmdBeginRenderPass2},E(vkBeginCommandBuffer),E(vkEndCommandBuffer),E(vkCmdPushConstants),E(vkCreateRenderPass),E(vkCreateRenderPass2),{"vkCreateRenderPass2KHR",(PFN_vkVoidFunction)x_vkCreateRenderPass2},E(vkDestroyRenderPass),E(vkCmdBindPipeline),E(vkCmdSetViewport),E(vkCmdSetScissor),E(vkCreateShaderModule),E(vkDestroyShaderModule),E(vkCreateGraphicsPipelines),E(vkCmdBlitImage),E(vkCmdBlitImage2),{"vkCmdBlitImage2KHR",(PFN_vkVoidFunction)x_vkCmdBlitImage2},E(vkGetNativeBufferPropertiesOHOS),E(vkGetMemoryNativeBufferOHOS),E(vkGetSwapchainGrallocUsageOHOS),E(vkAcquireImageOHOS),E(vkQueueSignalReleaseImageOHOS),E(vkSetFrontWindowStatusHUAWEI)};
static PFN_vkVoidFunction look(const char*n){ for(auto&e:mine)if(!strcmp(e.n,n))return e.f; return nullptr; }
static VKAPI_ATTR PFN_vkVoidFunction x_vkGetInstanceProcAddr(VkInstance i,const char*n){ if(!n||!load())return nullptr; if(auto f=look(n))return f; return tu_gipa(i,n); }
static VKAPI_ATTR PFN_vkVoidFunction x_vkGetDeviceProcAddr(VkDevice d,const char*n){ if(!n)return nullptr; if(auto f=look(n))return f; if(!tu_gdpa)tu_gdpa=I(vkGetDeviceProcAddr); return tu_gdpa(d,n); }
EXPORT PFN_vkVoidFunction vk_icdGetInstanceProcAddr(VkInstance i,const char*n){ return x_vkGetInstanceProcAddr(i,n); }
EXPORT PFN_vkVoidFunction vkGetInstanceProcAddr(VkInstance i,const char*n){ return x_vkGetInstanceProcAddr(i,n); }
EXPORT PFN_vkVoidFunction vkGetDeviceProcAddr(VkDevice d,const char*n){ return x_vkGetDeviceProcAddr(d,n); }
EXPORT PFN_vkVoidFunction vk_icdGetPhysicalDeviceProcAddr(VkInstance i,const char*n){ if(!load())return nullptr; if(!strncmp(n,"vkGetPhysicalDevice",19)||!strcmp(n,"vkEnumerateDeviceExtensionProperties")||!strcmp(n,"vkCreateDevice"))if(auto f=look(n))return f; return tu_gpdpa?tu_gpdpa(i,n):nullptr; }
EXPORT VkResult vk_icdNegotiateLoaderICDInterfaceVersion(u32*v){ if(*v>5)*v=5; return VK_SUCCESS; }
