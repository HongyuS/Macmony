// Shared guest driver utilities: dma-buf heap allocation, cache sync,
// futex spinlock, monotonic clock, and tight row-stride helper.
#pragma once
typedef __UINT64_TYPE__ u64;
typedef __INT64_TYPE__ i64_;
typedef __UINT32_TYPE__ u32;
typedef __UINT8_TYPE__ u8;
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sched.h>
#include <sys/syscall.h>
#include <linux/futex.h>
#include <time.h>
#include <unistd.h>
#include <dlfcn.h>
#ifdef SYSTEM_NEW
void*operator new(size_t n); void operator delete(void*p)noexcept;
#else
void*operator new(size_t n){ return calloc(1,n); } void operator delete(void*p)noexcept{ free(p); } void operator delete(void*p,size_t)noexcept{ free(p); }
#endif
#define EXPORT extern "C" __attribute__((visibility("default")))
struct Lock {
  u32 v=0;
  void lock(){
    u32 c=0;
    if(__atomic_compare_exchange_n(&v,&c,1u,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED))return;
    for(int spin=0;spin<64;spin++){
      if(__atomic_load_n(&v,__ATOMIC_RELAXED)==0u){
        c=0;
        if(__atomic_compare_exchange_n(&v,&c,1u,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED))return;
      }
      asm volatile("yield");
    }
    do {
      if(c==2u||__atomic_compare_exchange_n(&v,&c,2u,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED)){
        syscall(SYS_futex,&v,FUTEX_WAIT_PRIVATE,2u,nullptr,nullptr,0);
      }
      c=0;
    } while(!__atomic_compare_exchange_n(&v,&c,2u,false,__ATOMIC_ACQUIRE,__ATOMIC_RELAXED));
  }
  void unlock(){
    if(__atomic_sub_fetch(&v,1u,__ATOMIC_RELEASE)!=0u){
      __atomic_store_n(&v,0u,__ATOMIC_RELEASE);
      syscall(SYS_futex,&v,FUTEX_WAKE_PRIVATE,1,nullptr,nullptr,0);
    }
  }
};
struct NB { u32 id; u64 off,size; u32 w,h,stride,fmt; u64 usage; }; // off: inode naming a dma-buf across processes
struct BufferHandle { int fd,width,stride,height,size,format; u64 usage; void*virAddr; u64 phyAddr; u32 reserveFds,reserveInts; int reserve[]; };
static inline u32 d_bpp(u32 f){ switch(f){ case 0:case 40:return 1; case 3:case 4:case 5:case 6:case 7:case 8:case 9:case 10:case 14:case 15:case 16:case 17:case 18:case 21:case 30:case 31:case 32:case 33:case 41:return 2; case 13:return 3; case 39:return 8; } return 4; }
// Tight 64-byte (128-byte for 64bpp) row alignment matching HarmonyOS render/CPU consumers.
static inline u32 d_tight(u32 bytes,u32 bpp){ u32 a=bpp==8?128:64; return (bytes+a-1)&~(a-1); }
static u64 now(){ timespec t; clock_gettime(CLOCK_MONOTONIC,&t); return t.tv_sec*1000000000ull+t.tv_nsec; }
static bool nb_from(const BufferHandle*h,NB*n){ struct stat st; if(!h||h->fd<0||fstat(h->fd,&st))return false; *n=NB{1,(u64)st.st_ino,(u64)h->size,(u32)h->width,(u32)h->height,(u32)h->stride,(u32)h->format,h->usage}; return true; }
struct HeapAlloc { u64 len; u32 fd,fd_flags; u64 heap_flags; };
static int heap_alloc(u64 n){ static int h=-1; if(h<0)h=open("/dev/dma_heap/system",O_RDONLY|O_CLOEXEC); HeapAlloc a={(n+4095)&~4095ull,0,O_RDWR|O_CLOEXEC,0}; if(h<0||ioctl(h,_IOWR('H',0,HeapAlloc),&a))return -1; return (int)a.fd; }
static int plain_alloc(u64 n){ return heap_alloc(n); }
struct BufSync { u64 flags; };
static void cpu_sync(int fd,bool end){ BufSync s={3ull|(end?4:0)}; ioctl(fd,_IOW('b',0,BufSync),&s); }
