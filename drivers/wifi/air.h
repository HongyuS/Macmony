// Host Wi-Fi connection and scan results written to /dev/msh/wifi and
// /dev/msh/wifi_scan by macmony_sysd. Empty when the host is not on Wi-Fi.
#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <fcntl.h>
#include <unistd.h>
#include <pthread.h>
#include <time.h>
#include <errno.h>
#include <poll.h>
#include <sys/socket.h>
#include <sys/un.h>
enum { WIFI_MAX_APS = 64 };
extern "C" int HiLogPrint(int type,int level,unsigned domain,const char*tag,const char*fmt,...);
#define LOG(...) HiLogPrint(3,4,0xD001566,"msh.wifi",__VA_ARGS__)
struct Air{ char ssid[33]; uint8_t bssid[6]; int rssi,freq,speed,sec,std; bool on; };
static inline bool parse_bssid(const char*v,uint8_t*out){ if(!v||!v[0])return false; unsigned m[6]; if(sscanf(v,"%x:%x:%x:%x:%x:%x",m,m+1,m+2,m+3,m+4,m+5)!=6)return false; for(int i=0;i<6;i++){ if(m[i]>255)return false; out[i]=(uint8_t)m[i]; } return true; }
static inline Air air(){ Air a={}; char b[600]; int f=open("/dev/msh/wifi",O_RDONLY|O_CLOEXEC); if(f<0)return a; long n=read(f,b,sizeof b-1); close(f); if(n<=0)return a; b[n]=0;
  for(char*l=b;*l;){ char*e=strchr(l,'\n'); if(e)*e=0; char*v=strchr(l,'='); if(v){ *v++=0; if(!strcmp(l,"ssid"))strncpy(a.ssid,v,32); else if(!strcmp(l,"rssi"))a.rssi=atoi(v); else if(!strcmp(l,"freq"))a.freq=atoi(v); else if(!strcmp(l,"speed"))a.speed=atoi(v); else if(!strcmp(l,"security"))a.sec=atoi(v); else if(!strcmp(l,"standard"))a.std=atoi(v); else if(!strcmp(l,"bssid"))parse_bssid(v,a.bssid); } if(!e)break; l=e+1; }
  a.on=a.ssid[0]&&a.freq>0; if(a.rssi>=0||a.rssi<-120)a.rssi=-60; return a; }
static inline int air_scan(Air*out,int cap){
  if(!out||cap<=0)return 0;
  Air cur=air(); int count=0;
  bool cur_placeholder=cur.on&&cur.bssid[0]==2&&!cur.bssid[1]&&!cur.bssid[2]&&!cur.bssid[3]&&!cur.bssid[4]&&!cur.bssid[5];
  if(cur.on&&count<cap)out[count++]=cur;
  int f=open("/dev/msh/wifi_scan",O_RDONLY|O_CLOEXEC); if(f<0)return count;
  char b[8192]; long n=read(f,b,sizeof b-1); close(f); if(n<=0)return count; b[n]=0;
  for(char*l=b;*l;){
    char*e=strchr(l,'\n'); if(e)*e=0;
    if(*l){
      char*c[6]; c[0]=l; int ok=1;
      for(int i=1;i<6;i++){ char*t=strchr(c[i-1],'\t'); if(!t){ ok=0; break; } *t=0; c[i]=t+1; }
      if(ok&&c[5][0]){
        Air a={};
        if(parse_bssid(c[0],a.bssid)){
          a.freq=atoi(c[1]); a.rssi=atoi(c[2]); a.sec=atoi(c[3]); a.std=atoi(c[4]);
          strncpy(a.ssid,c[5],32); a.ssid[32]=0;
          if(a.freq>0&&a.ssid[0]){
            if(a.rssi>=0||a.rssi<-120)a.rssi=-60;
            a.on=true;
            bool dup=false;
            if(cur_placeholder&&count>0&&!strcmp(out[0].ssid,a.ssid)){
              memcpy(out[0].bssid,a.bssid,6);
              cur_placeholder=false; dup=true;
            } else {
              for(int j=0;j<count;j++)if(!memcmp(out[j].bssid,a.bssid,6)){ dup=true; break; }
            }
            if(!dup&&count<cap)out[count++]=a;
          }
        }
      }
    }
    if(!e)break; l=e+1;
  }
  return count;
}
