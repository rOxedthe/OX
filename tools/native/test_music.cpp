// loads oxmusic.dll, plays a 2 s silent file, prints what it reports
#include <windows.h>
#include <cstdio>
#include <fstream>
#include <sstream>
typedef int (*F)(void*);
static std::string rd(const char* p){ std::ifstream f(p, std::ios::binary); std::ostringstream s; s << f.rdbuf(); return s.str(); }
int main(int c, char** v){
  HMODULE m = LoadLibraryA("oxmusic.dll"); if(!m){ printf("load failed %lu\n", GetLastError()); return 1; }
  F start=(F)GetProcAddress(m,"bm_start"), stop=(F)GetProcAddress(m,"bm_stop"), note=(F)GetProcAddress(m,"bm_notify_cmd"), has=(F)GetProcAddress(m,"bm_has_status_update");
  start(nullptr);
  for(int i=0;i<50;i++){ Sleep(100); if(has(nullptr)){ printf("%d ms: %s", i*100, rd("_runtime/status.txt").c_str()); if(i<30 && rd("_runtime/status.txt").find("READY")!=std::string::npos){
      std::string t=rd("_runtime/tracks.txt"); printf("tracks: %s", t.c_str()); { std::ofstream f("_runtime/cmd.txt", std::ios::binary); f << "1|PLAY|7|0.10|300|" << t.substr(0,t.find('\t')) << "\n"; } note(nullptr); } } }
  stop(nullptr); printf("stopped ok\n"); return 0; }
